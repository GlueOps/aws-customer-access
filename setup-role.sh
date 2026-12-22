#!/usr/bin/env bash
# Gives GlueOps access to one AWS account through an IAM role. See README.md.
set -euo pipefail
umask 077

VERSION="2.0.0" # x-release-please-version
DEFAULT_ROLE_NAME="glueops-captain-role"

export AWS_PAGER=""

usage() {
  cat <<USAGE
Usage: bash setup-role.sh [options]

Creates or updates an IAM role that lets GlueOps administer this AWS account.
Shows every change and asks before making it. Asks for the account IDs if you leave them out.

  --tenant-account-id ID   AWS account to give GlueOps access to (12 digits)
  --external-id UUID       external ID (default: keep the role's current one, or generate one)
  --hub-account-id ID      GlueOps' AWS account (12 digits)
  --role-name NAME         role to create or update (default: $DEFAULT_ROLE_NAME)
  --help                   show this help
USAGE
}

say() { printf '%s\n' "$*" >&2; }
die() { say "ERROR: $*"; exit 1; }
usage_error() { say "ERROR: $*"; say "Run with --help for usage."; exit 2; }

valid_account_id() { [[ "$1" =~ ^[0-9]{12}$ ]]; }
valid_external_id() { [[ "$1" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; }

# get_value <flag> <validator> <current value> <prompt>
get_value() {
  local flag="$1" validator="$2" value="$3" prompt="$4"
  if [[ -n "$value" ]]; then
    "$validator" "$value" || usage_error "$flag is not valid: $value"
  fi
  while [[ -z "$value" ]]; do
    read -rp "$prompt: " value || usage_error "missing $flag"
    if ! "$validator" "$value"; then
      say "That is not valid. Try again."
      value=""
    fi
  done
  printf '%s' "$value"
}

confirm() {
  local answer=""
  read -rp "$1 [y/N] " answer || true
  if [[ ! "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    say "No changes made."
    exit 1
  fi
}

# Prints the role as JSON, or nothing if it does not exist. Any other error stops the script.
get_role() {
  local output
  if output=$(aws iam get-role --role-name "$role_name" --output json 2>&1); then
    jq '.Role' <<<"$output"
  elif [[ "$output" != *"(NoSuchEntity)"* ]]; then
    die "could not read role $role_name: $output"
  fi
}

# Sorts a trust policy's statements into what this script recognizes. A policy field can be a single
# value or a list, and a bare account ID means the same as its :root ARN.
analyze_trust() {
  jq --arg hub "$hub_account_id" --arg tenant "$tenant_account_id" '
    def list: if type == "array" then . else [.] end;
    def principals: (.Principal // {}) | if type == "object" then (.AWS // [] | list) else [.] end;
    def in_account($id): . == $id or test("^arn:[^:]+:(iam|sts)::" + $id + ":");
    def is_root($id): . == $id or test("^arn:[^:]+:iam::" + $id + ":root$");
    def plain: .Effect == "Allow" and (.Action | list) == ["sts:AssumeRole"]
      and (.Principal | type == "object" and keys == ["AWS"]) and (principals | length) == 1
      and (keys - ["Sid", "Effect", "Principal", "Action", "Condition"]) == [];
    def unconditional: (.Condition // {}) == {};
    def external_ids: .Condition.StringEquals["sts:ExternalId"] // empty | list;
    def only_external_id: unconditional
      or ((.Condition | keys) == ["StringEquals"] and (.Condition.StringEquals | keys) == ["sts:ExternalId"]);

    def trusts($id): any(principals[]; in_account($id));
    # The Sid also marks statements from an earlier run that used a different hub account.
    def ours: trusts($hub) or .Sid == "GlueOpsAccess";

    # Trust in the tenant account itself, which GlueOps used with an IAM user before it had a hub account.
    def old_trust: plain and unconditional and (principals[0] | is_root($tenant));

    (.Statement | list) as $all
    | [$all[] | select(ours)] as $ours
    | [$all[] | select(old_trust)] as $old
    | {
        others: ($all - $ours - $old),
        old: $old,
        ours: $ours,
        unsupported: [$all[] | select(
          has("NotPrincipal")
          or (.Effect == "Allow" and any(principals[]; . == "*"))
          or (ours and ((plain and only_external_id) | not)))],
        deleted_principals: [$all[] | principals[] | select(test("^A(ID|RO)A[A-Z0-9]+$"))],
        external_ids: [$ours[] | external_ids[]],
        current_external_ids: ([$ours[] | select(trusts($hub)) | external_ids[]] | unique),
        hub_without_external_id: any($ours[]; trusts($hub) and unconditional),
        hub_is_root: all($ours[]; all(principals[]; is_root($hub))),
        replaced_hubs: [$ours[] | select(trusts($hub) | not) | principals[]]
      }'
}

stop_if_unsupported() {
  local unsupported deleted
  unsupported=$(jq '.unsupported' <<<"$analysis")
  if [[ $(jq 'length' <<<"$unsupported") -gt 0 ]]; then
    say "$unsupported"
    die "the trust policy of $role_name has the statements above, which this script does not edit. No changes made. Contact GlueOps."
  fi
  deleted=$(jq -r '.deleted_principals | join(", ")' <<<"$analysis")
  if [[ -n "$deleted" ]]; then
    die "the trust policy of $role_name names users or roles that were deleted ($deleted), so AWS would reject an update. Remove them first. No changes made."
  fi
}

# Saves the account's IAM users, groups, roles and policies, so any change can be reverted by hand.
backup_iam() {
  backup_dir="$HOME/glueops-backup-$tenant_account_id-$(date -u +%Y%m%dT%H%M%SZ)"
  # The CLI can exit 0 after a partial write, such as on a full disk, so check that the file is complete.
  if ! mkdir "$backup_dir" || ! aws iam get-account-authorization-details --output json \
    --filter User Role Group LocalManagedPolicy >"$backup_dir/iam-details.json" \
    || ! jq -es '.[0].RoleDetailList' "$backup_dir/iam-details.json" >/dev/null; then
    die "could not back up the current IAM settings. No changes made."
  fi
  say "Current IAM settings saved in $backup_dir"
}

write_trust() {
  local current backup
  current=$(get_role | jq -S '.AssumeRolePolicyDocument')
  if [[ "$current" != "$(jq -S . <<<"$old_policy")" ]]; then
    die "the trust policy changed while this script was running. No changes made. Run it again."
  fi
  backup="$backup_dir/trust-policy.json"
  printf '%s\n' "$old_policy" >"$backup" || die "could not save the old trust policy. No changes made."
  aws iam update-assume-role-policy --role-name "$role_name" --policy-document "$new_policy" >&2 \
    || die "could not update the trust policy. The old one is unchanged."
  say "Trust policy updated. To undo it, run:"
  say "  aws iam update-assume-role-policy --role-name '$role_name' --policy-document 'file://$backup'"
}

attach_admin() {
  aws iam attach-role-policy --role-name "$role_name" --policy-arn "$admin_policy_arn" >&2 \
    || die "role $role_name exists but AdministratorAccess could not be attached. Fix the error above and run this script again to finish."
}

show_target() {
  say ""
  say "AWS account:  $tenant_account_id"
  say "Signed in as: $caller_arn"
  say "Action:       $1"
}

show_grant() {
  say "This gives AWS account $hub_account_id full administrator access to this account."
  say "Check that it is GlueOps' account, listed at https://github.com/GlueOps/aws-customer-access#glueops-aws-account"
}

show_policies() {
  say ""
  say "Trust policy before:"
  say "$old_policy"
  say ""
  say "Trust policy after:"
  say "$new_policy"
}

finish() {
  say ""
  say "Done. Send both of these to GlueOps. They will confirm that access works:"
  printf 'Role ARN:    %s\nExternal ID: %s\n' "$1" "$external_id"
}

generate_external_id() {
  # macOS has no /proc.
  external_id=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen) || die "could not generate an external ID. Pass one with --external-id."
}

make_hub_statement() {
  jq -n --arg arn "arn:$partition:iam::$hub_account_id:root" --arg id "$external_id" '{
    Sid: "GlueOpsAccess",
    Effect: "Allow",
    Principal: {AWS: $arn},
    Action: "sts:AssumeRole",
    Condition: {StringEquals: {"sts:ExternalId": $id}}
  }'
}

setup_role() {
  local role role_arn attached has_admin trust_ok=false replaced_ids replaced_hubs
  local hub_statement
  role=$(get_role)

  if [[ -z "$role" ]]; then
    if [[ -z "$external_id" ]]; then generate_external_id; fi
    hub_statement=$(make_hub_statement)
    new_policy=$(jq '{Version: "2012-10-17", Statement: [.]}' <<<"$hub_statement")
    show_target "CREATE new role $role_name"
    say ""
    show_grant
    say "If you expected this role to exist already, stop and check the account and role name."
    say ""
    say "Trust policy:"
    say "$new_policy"
    say ""
    confirm "Create this role in account $tenant_account_id?"
    backup_iam
    role_arn=$(aws iam create-role --role-name "$role_name" --description "GlueOps access" \
      --assume-role-policy-document "$new_policy" --query Role.Arn --output text) \
      || die "could not create the role."
    attach_admin
    finish "$role_arn"
    return
  fi

  role_arn=$(jq -r '.Arn' <<<"$role")
  old_policy=$(jq '.AssumeRolePolicyDocument' <<<"$role")
  analysis=$(analyze_trust <<<"$old_policy")
  if [[ -z "$external_id" ]]; then
    # Keep the current ID, because a new one would cut off GlueOps' access.
    case $(jq '.current_external_ids | length' <<<"$analysis") in
      0) generate_external_id ;;
      1)
        external_id=$(jq -r '.current_external_ids[0]' <<<"$analysis")
        valid_external_id "$external_id" \
          || die "the current external ID of $role_name is not a UUID: $external_id. Choose a new one with --external-id. No changes made."
        ;;
      *) die "$role_name has more than one external ID for GlueOps. Choose which to keep with --external-id. No changes made." ;;
    esac
  fi
  hub_statement=$(make_hub_statement)
  attached=$(aws iam list-attached-role-policies --role-name "$role_name" --output json) \
    || die "could not list the policies attached to $role_name."
  has_admin=$(jq --arg arn "$admin_policy_arn" 'any(.AttachedPolicies[]; .PolicyArn == $arn)' <<<"$attached")

  if jq -e --arg id "$external_id" '.unsupported == [] and .old == [] and .hub_is_root and (.ours | length) == 1
      and .external_ids == [$id]' <<<"$analysis" >/dev/null; then
    trust_ok=true
  fi
  if [[ "$trust_ok" == true && "$has_admin" == true ]]; then
    say "Role $role_name is already set up. No changes made."
    finish "$role_arn"
    return
  fi

  show_target "UPDATE existing role $role_name"
  say "Attached policies: $(jq -r '[.AttachedPolicies[].PolicyName] | join(", ") | if . == "" then "none" else . end' <<<"$attached")"
  if jq -e 'has("PermissionsBoundary")' <<<"$role" >/dev/null; then
    say "Permissions boundary: $(jq -r '.PermissionsBoundary.PermissionsBoundaryArn' <<<"$role") (this may limit GlueOps)"
  fi
  say ""
  show_grant

  if [[ "$trust_ok" == false ]]; then
    stop_if_unsupported
    new_policy=$(jq --argjson analysis "$analysis" --argjson hub "$hub_statement" \
      '.Statement = $analysis.others + [$hub]' <<<"$old_policy")
    show_policies
    replaced_ids=$(jq -r --arg id "$external_id" '.external_ids - [$id] | join(", ")' <<<"$analysis")
    replaced_hubs=$(jq -r '.replaced_hubs | join(", ")' <<<"$analysis")
    say ""
    if [[ -n "$replaced_hubs" ]]; then
      say "WARNING: this removes access for $replaced_hubs, set up by an earlier run,"
      say "and gives it to GlueOps account $hub_account_id instead."
    fi
    if [[ -n "$replaced_ids" ]]; then
      say "WARNING: this replaces the external ID $replaced_ids with $external_id."
      say "GlueOps loses access until it uses the new one."
    fi
    if [[ $(jq '.hub_without_external_id' <<<"$analysis") == true ]]; then
      say "WARNING: GlueOps is currently trusted without an external ID. This change requires one,"
      say "so GlueOps loses access until you send it the external ID."
    fi
    if [[ $(jq '.old | length' <<<"$analysis") -gt 0 ]]; then
      say "WARNING: this removes the role's trust in this account itself, which GlueOps' old access key uses."
      say "OpenTofu and kubectl stop working with that key. GlueOps must be ready to use the new access."
      say "Anyone else in this account who uses this role loses it too, unless another statement names them."
    fi
    say "All other trust stays as it is."
  fi
  if [[ "$has_admin" == false ]]; then
    say "AdministratorAccess is not attached to this role and will be added."
    if [[ $(jq '[.others[] | select(.Effect == "Allow")] | length' <<<"$analysis") -gt 0 ]]; then
      say ""
      say "WARNING: these also trust principals other than GlueOps, who will become administrators too:"
      say "$(jq '[.others[] | select(.Effect == "Allow")]' <<<"$analysis")"
    fi
  fi
  say ""
  confirm "Apply this to account $tenant_account_id?"

  backup_iam
  if [[ "$trust_ok" == false ]]; then write_trust; fi
  if [[ "$has_admin" == false ]]; then
    attach_admin
    say "AdministratorAccess attached. To undo it, run:"
    say "  aws iam detach-role-policy --role-name '$role_name' --policy-arn '$admin_policy_arn'"
  fi
  finish "$role_arn"
}

main() {
  local identity caller_account
  tenant_account_id="" external_id="" hub_account_id="" role_name="$DEFAULT_ROLE_NAME"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --help) usage; exit 0 ;;
      --tenant-account-id | --external-id | --hub-account-id | --role-name) ;;
      *) usage_error "unknown option: $1" ;;
    esac
    if [[ -z "${2:-}" || "$2" == --* ]]; then usage_error "$1 needs a value"; fi
    case "$1" in
      --tenant-account-id) tenant_account_id="$2" ;;
      --external-id) external_id="$2" ;;
      --hub-account-id) hub_account_id="$2" ;;
      --role-name) role_name="$2" ;;
    esac
    shift 2
  done

  if [[ ! "$role_name" =~ ^[A-Za-z0-9_+=,.@-]{1,64}$ ]]; then
    usage_error "--role-name is not valid: $role_name"
  fi
  command -v aws >/dev/null || die "the aws CLI is required. Run this in AWS CloudShell."
  command -v jq >/dev/null || die "jq is required. Run this in AWS CloudShell."

  say "GlueOps AWS access setup, version $VERSION"
  tenant_account_id=$(get_value --tenant-account-id valid_account_id "$tenant_account_id" \
    "AWS account ID to give GlueOps access to (12 digits)")
  hub_account_id=$(get_value --hub-account-id valid_account_id "$hub_account_id" \
    "GlueOps' AWS account ID (12 digits, provided by GlueOps)")
  if [[ -n "$external_id" ]] && ! valid_external_id "$external_id"; then
    usage_error "--external-id is not valid: $external_id"
  fi
  if [[ "$tenant_account_id" == "$hub_account_id" ]]; then
    usage_error "the tenant account and the GlueOps account are the same"
  fi

  identity=$(aws sts get-caller-identity --output json) || die "could not identify the current AWS account. Are you signed in?"
  caller_account=$(jq -r '.Account' <<<"$identity")
  caller_arn=$(jq -r '.Arn' <<<"$identity")
  if [[ "$caller_account" != "$tenant_account_id" ]]; then
    die "you are signed in to account $caller_account, not $tenant_account_id. No changes made."
  fi
  partition=$(cut -d: -f2 <<<"$caller_arn")
  admin_policy_arn="arn:$partition:iam::aws:policy/AdministratorAccess"

  setup_role
}

# Kept on the last line so that a partial download runs nothing.
main "$@"
