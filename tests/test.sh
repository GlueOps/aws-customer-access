#!/usr/bin/env bash
# Each test uses its own role, so they run in parallel. moto does not enforce trust policies or
# external IDs: these tests check what the script writes, not what AWS then allows.
set -uo pipefail
cd "$(dirname "$0")/.." || exit

export AWS_ENDPOINT_URL=http://127.0.0.1:5000 AWS_DEFAULT_REGION=us-west-2 AWS_PAGER=""
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
TENANT=123456789012 HUB=444455556666 OTHER=777788889999
ID=11111111-2222-3333-4444-555555555555 ID2=99999999-2222-3333-4444-555555555555
ADMIN=arn:aws:iam::aws:policy/AdministratorAccess
LEGACY='{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::'$TENANT':root"},"Action":"sts:AssumeRole"}'
VENDOR='{"Effect":"Allow","Principal":{"AWS":["arn:aws:iam::'$OTHER':root"]},"Action":["sts:AssumeRole"]}'

hub() {
  jq -nc --arg id "$1" --arg principal "${2:-arn:aws:iam::$HUB:root}" '{Effect: "Allow", Principal: {AWS: $principal}, Action: "sts:AssumeRole"}
    + if $id == "" then {} else {Condition: {StringEquals: {"sts:ExternalId": $id}}} end'
}
policy() { local IFS=,; printf '{"Version":"2012-10-17","Statement":[%s]}' "$*"; }
make_role() { aws iam create-role --role-name "$ROLE" --assume-role-policy-document "$1" >/dev/null || exit 1; }
make_admin() { aws iam attach-role-policy --role-name "$ROLE" --policy-arn "$ADMIN" || exit 1; }
trust() { aws iam get-role --role-name "$ROLE" --query Role.AssumeRolePolicyDocument --output json; }
is_admin() { grep -q "$ADMIN" <<<"$(aws iam list-attached-role-policies --role-name "$ROLE" --output text)"; }

# run <answer> <args...>: sets $code, $out (stdout) and $err (stderr)
run() {
  local answer="$1"; shift
  out=$(PATH="$PWD/tests/bin:$PATH" bash setup-role.sh "$@" 2>"$HOME/err" <<<"$answer"); code=$?
  err=$(<"$HOME/err")
}
setup() { run "$1" --tenant-account-id $TENANT --hub-account-id $HUB --external-id "${2:-$ID}" --role-name "$ROLE"; }

fail() { echo "  $*"; echo "  exit=$code"; echo "$err"; exit 1; }
expect_code() { [[ $code -eq $1 ]] || fail "expected exit $1"; }
expect_err() { [[ "$err" == *"$1"* ]] || fail "expected message: $1"; }
expect_no_err() { [[ "$err" != *"$1"* ]] || fail "unexpected message: $1"; }
expect_out() { [[ "$out" == "Role ARN:    arn:aws:iam::$TENANT:role/$ROLE"$'\n'"External ID: $1" ]] || fail "expected the ARN and external ID $1, got: $out"; }
backups() { find "$HOME" -maxdepth 1 -name "glueops-backup-$TENANT-*"; }
# Compares principals and external IDs, which is what decides access.
expect_trust() {
  local got; got=$(trust | jq -c '[.Statement | if type=="array" then .[] else . end | [(.Principal.AWS | if type=="array" then .[0] else . end), .Condition.StringEquals["sts:ExternalId"]]]')
  [[ "$got" == "$1" ]] || fail "expected trust $1, got $got"
}
unchanged() { [[ "$(trust | jq -Sc .)" == "$(jq -Sc . <<<"$1")" ]] || fail "trust policy changed"; }
T_LEGACY='["arn:aws:iam::'$TENANT':root",null]' T_VENDOR='["arn:aws:iam::'$OTHER':root",null]'
T_HUB='["arn:aws:iam::'$HUB':root","'$ID'"]' T_HUB2='["arn:aws:iam::'$HUB':root","'$ID2'"]'

test_create() {
  setup y; expect_code 0; expect_err "CREATE new role $ROLE"; expect_err "gives AWS account $HUB full administrator"; expect_trust "[$T_HUB]"; is_admin || fail "not admin"
  expect_out $ID
}
test_default_role_name() {
  ROLE=glueops-captain-role
  run y --tenant-account-id $TENANT --hub-account-id $HUB --external-id $ID; expect_code 0; expect_trust "[$T_HUB]"
}
test_prompts_for_missing_values() {
  run "$(printf '%s\n' bad $TENANT $HUB y)" --external-id $ID --role-name "$ROLE"; expect_code 0; expect_err "Try again"; expect_trust "[$T_HUB]"
}
test_declined_create() { setup n; expect_code 1; expect_err "No changes made"; [[ -z "$(backups)" ]] || fail "backup made after n"; trust 2>/dev/null && fail "role was created"; return 0; }
test_no_answer_is_no() {
  out=$(bash setup-role.sh --tenant-account-id $TENANT --hub-account-id $HUB --external-id $ID --role-name "$ROLE" 2>"$HOME/err" </dev/null); code=$?
  err=$(<"$HOME/err"); expect_code 1; expect_err "No changes made"
}
test_rerun_changes_nothing() {
  setup y; expect_code 0
  FAIL_COMMAND="iam update-assume-role-policy" setup n; expect_code 0; expect_err "already set up"
  expect_out $ID
}
test_update_keeps_other_trust() {
  make_role "$(policy "$LEGACY" "$VENDOR")"; make_admin
  setup y; expect_code 0; expect_err "UPDATE existing role"; expect_err "stop working with that key"
  expect_trust "[$T_VENDOR,$T_HUB]"
}
test_statement_as_object() {
  make_role '{"Version":"2012-10-17","Statement":'"$LEGACY"'}'; make_admin
  setup y; expect_code 0; expect_trust "[$T_HUB]"
}
test_service_principal_is_kept() {
  make_role "$(policy '{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}')"
  setup y; expect_code 0; [[ $(trust | jq -r '.Statement[0].Principal.Service') == ec2.amazonaws.com ]] || fail "service trust lost"
}
test_backup_before_update() {
  local before dir user; before=$(policy "$LEGACY"); user="user-$ROLE"; make_role "$before"
  aws iam create-user --user-name "$user" >/dev/null; aws iam attach-user-policy --user-name "$user" --policy-arn "$ADMIN"
  setup y; expect_code 0; dir=$(backups); expect_err "saved in $dir"
  [[ "$dir" =~ -[0-9]{8}T[0-9]{6}Z$ ]] || fail "no timestamp: $dir"
  [[ $(stat -c %a "$dir" "$dir/iam-details.json" "$dir/trust-policy.json" | xargs) == "700 600 600" ]] || fail "backup is readable by others"
  [[ "$(jq -Sc . "$dir/trust-policy.json")" == "$(jq -Sc . <<<"$before")" ]] || fail "trust policy not saved"
  jq -e --arg r "$ROLE" --arg h "$HUB" '.RoleDetailList[] | select(.RoleName == $r) | (.AssumeRolePolicyDocument | tostring | contains($h) | not) and .AttachedManagedPolicies == []' "$dir/iam-details.json" >/dev/null || fail "role was not saved as it was before"
  jq -e --arg u "$user" '.UserDetailList[] | select(.UserName == $u) | .AttachedManagedPolicies[0].PolicyName == "AdministratorAccess"' "$dir/iam-details.json" >/dev/null || fail "user not saved"
}
test_backup_before_create() { setup y; expect_code 0; jq -e .UserDetailList "$(backups)/iam-details.json" >/dev/null || fail "no backup"; }
test_failed_backup_stops_update() {
  local before; before=$(policy "$LEGACY"); make_role "$before"
  FAIL_COMMAND="iam get-account-authorization-details" setup y; expect_code 1; expect_err "could not back up"; unchanged "$before"; is_admin && fail "admin attached"; return 0
}
test_failed_backup_stops_create() {
  FAIL_COMMAND="iam get-account-authorization-details" setup y; expect_code 1; expect_err "could not back up"; trust 2>/dev/null && fail "role was created"; return 0
}
test_truncated_backup_stops() {
  TRUNCATED_BACKUP='{"RoleDetailList": [{"Ro' setup y; expect_code 1; expect_err "could not back up"; trust 2>/dev/null && fail "role was created"; return 0
}
test_empty_backup_stops() {
  TRUNCATED_BACKUP=' ' setup y; expect_code 1; expect_err "could not back up"; trust 2>/dev/null && fail "role was created"; return 0
}
test_undo_admin() {
  make_role "$(policy "$(hub $ID)")"; setup y; expect_code 0
  eval "$(grep -F 'aws iam detach-role-policy' <<<"$err")"; is_admin && fail "still admin"; return 0
}
test_rerun_removes_old_trust() {
  make_role "$(policy "$LEGACY" "$(hub $ID)")"; make_admin
  setup n; expect_code 1; expect_trust "[$T_LEGACY,$T_HUB]"
  setup_without_id y; expect_code 0; expect_out $ID; expect_trust "[$T_HUB]"
}
test_old_trust_with_empty_condition() {
  make_role "$(policy "$(jq -c '.Condition = {}' <<<"$LEGACY")")"; make_admin; setup y; expect_code 0; expect_trust "[$T_HUB]"
}
test_keeps_other_tenant_trust() {
  local role='{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::'$TENANT':role/app"},"Action":"sts:AssumeRole"}'
  local mfa; mfa=$(jq -c '.Condition = {Bool: {"aws:MultiFactorAuthPresent": "true"}}' <<<"$LEGACY")
  local shared='{"Effect":"Allow","Principal":{"AWS":["arn:aws:iam::'$TENANT':root","arn:aws:iam::'$OTHER':root"]},"Action":"sts:AssumeRole"}'
  local deny; deny=$(jq -c '.Effect = "Deny"' <<<"$LEGACY")
  local before; before=$(policy "$role" "$mfa" "$shared" "$deny"); make_role "$before"; make_admin
  setup y; expect_code 0; expect_no_err "stop working"
  [[ "$(trust | jq -Sc '.Statement[:-1]')" == "$(jq -Sc '.Statement' <<<"$before")" ]] || fail "other trust in the tenant account was lost"
}
test_undo_restores_policy() {
  local before; before=$(policy "$LEGACY"); make_role "$before"; make_admin
  setup y; expect_code 0
  eval "$(grep -F 'aws iam update-assume-role-policy' <<<"$err")"; unchanged "$before"
}
setup_without_id() { run "$1" --tenant-account-id $TENANT --hub-account-id "${2:-$HUB}" --role-name "$ROLE"; }
current_id() { trust | jq -r '.Statement[-1].Condition.StringEquals["sts:ExternalId"]'; }
test_generates_external_id() {
  setup_without_id y; expect_code 0
  local first; first=$(current_id)
  [[ "$first" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || fail "not a UUID: $first"
  expect_out "$first"
  setup_without_id n; expect_code 0; expect_err "already set up"; expect_out "$first"
  ROLE="$ROLE-2"; setup_without_id y; expect_code 0; [[ "$(current_id)" != "$first" ]] || fail "same ID generated twice"
}
test_generates_external_id_when_migrating() {
  make_role "$(policy "$LEGACY")"; make_admin
  setup_without_id y; expect_code 0; expect_out "$(current_id)"; [[ "$(current_id)" == *-*-*-*-* ]] || fail "no ID set"
}
test_keeps_external_id_when_updating() {
  make_role "$(policy "$(hub $ID)" "$(hub "" arn:aws:iam::$HUB:role/ci)")"
  setup_without_id y; expect_code 0; expect_out $ID; expect_trust "[$T_HUB]"
}
test_new_hub_gets_new_external_id() {
  setup y; setup_without_id y $OTHER; expect_code 0; [[ "$(current_id)" != "$ID" ]] || fail "reused the old hub's ID"
}
test_stops_on_weak_current_external_id() {
  local before; before=$(policy "$(hub glueops)"); make_role "$before"; make_admin
  setup_without_id y; expect_code 1; expect_err "not a UUID"; unchanged "$before"
  setup y; expect_code 0; expect_trust "[$T_HUB]"
}
test_generates_external_id_without_proc() {
  sed 's#/proc/sys/kernel/random/uuid#/nonexistent#' setup-role.sh >"$HOME/setup-role.sh"; mkdir "$HOME/bin"
  printf '#!/bin/sh\necho 0AAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE\n' >"$HOME/bin/uuidgen"; chmod +x "$HOME/bin/uuidgen"
  out=$(PATH="$HOME/bin:$PATH" bash "$HOME/setup-role.sh" --tenant-account-id $TENANT --hub-account-id $HUB --role-name "$ROLE" 2>"$HOME/err" <<<y); code=$?
  err=$(<"$HOME/err"); expect_code 0; expect_out 0AAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE
}
test_stops_on_several_external_ids() {
  local before; before=$(policy "$(hub $ID)" "$(hub $ID2)"); make_role "$before"; make_admin
  setup_without_id y; expect_code 1; expect_err "more than one external ID"; unchanged "$before"
}
test_different_external_id() {
  make_role "$(policy "$(hub $ID)")"; make_admin
  setup n $ID2; expect_code 1; expect_err "replaces the external ID $ID"; expect_no_err "removes access for"; expect_trust "[$T_HUB]"
  setup y $ID2; expect_code 0; expect_trust "[$T_HUB2]"
}
test_hub_without_external_id_is_replaced() {
  make_role "$(policy "$(hub $ID)" "$(hub "" $HUB)" "$LEGACY")"; make_admin
  setup y; expect_code 0; expect_err "without an external ID"; expect_err "loses access until you send"; expect_trust "[$T_HUB]"
}
test_hub_role_principal_is_replaced() {
  make_role "$(policy "$(hub $ID arn:aws:iam::$HUB:role/ci)")"; make_admin
  setup y; expect_code 0; expect_trust "[$T_HUB]"
}
test_missing_admin_is_attached() {
  make_role "$(policy "$(hub $ID)" "$(jq -c '.Effect = "Deny"' <<<"$VENDOR")")"
  setup y; expect_code 0; expect_err "AdministratorAccess is not attached"; expect_no_err "become administrators"; is_admin || fail "not admin"
}
test_warns_when_others_become_admin() {
  make_role "$(policy "$VENDOR" "$(hub $ID)")"
  setup n; expect_code 1; expect_err "will become administrators too"; expect_err "$OTHER"; is_admin && fail "admin attached"; return 0
}
test_changed_hub_is_replaced() {
  setup y; expect_code 0
  run y --tenant-account-id $TENANT --hub-account-id $OTHER --external-id $ID --role-name "$ROLE"
  expect_code 0; expect_err "removes access for arn:aws:iam::$HUB:root"; expect_trust '[["arn:aws:iam::'$OTHER':root","'$ID'"]]'
}
test_partial_create_can_be_finished() {
  FAIL_COMMAND="iam attach-role-policy" setup y; expect_code 1; expect_err "run this script again to finish"
  setup y; expect_code 0; is_admin || fail "not admin"
}
unsupported() {
  local before; before=$(policy "$1"); make_role "$before"; make_admin
  setup y; expect_code 1; expect_err "does not edit"; unchanged "$before"
}
test_stops_on_shared_principals() { unsupported '{"Effect":"Allow","Principal":{"AWS":["'$HUB'","'$OTHER'"]},"Action":"sts:AssumeRole"}'; }
test_stops_on_public_trust() { unsupported '{"Effect":"Allow","Principal":"*","Action":"sts:AssumeRole"}'; }
test_stops_on_public_trust_beside_correct_hub() { unsupported "$(hub $ID),"'{"Effect":"Allow","Principal":{"AWS":"*"},"Action":"sts:AssumeRole"}'; }
test_stops_on_hub_deny() { unsupported '{"Effect":"Deny","Principal":{"AWS":"'$HUB'"},"Action":"sts:AssumeRole"}'; }
test_stops_on_extra_conditions() { unsupported '{"Effect":"Allow","Principal":{"AWS":"'$HUB'"},"Action":"sts:AssumeRole","Condition":{"Bool":{"aws:MultiFactorAuthPresent":"true"}}}'; }
test_stops_on_not_principal() { unsupported '{"Effect":"Allow","NotPrincipal":{"AWS":"'$OTHER'"},"Action":"sts:AssumeRole"}'; }
test_stops_on_edited_glueops_statement() { unsupported '{"Sid":"GlueOpsAccess","Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}'; }
test_stops_on_revoked_statement_for_old_hub() { unsupported "$(hub $ID arn:aws:iam::$OTHER:root | jq -c '.Sid = "GlueOpsAccess" | .Effect = "Deny"')"; }
test_empty_condition_is_no_external_id() {
  make_role "$(policy "$(hub "" | jq -c '.Condition = {}')")"; make_admin; setup y; expect_code 0; expect_err "without an external ID"; expect_trust "[$T_HUB]"
}
test_stops_on_extra_string_condition() { unsupported "$(hub $ID | jq -c '.Condition.StringEquals["aws:PrincipalOrgID"] = "o-example"')"; }
test_stops_on_deleted_principal() {
  local before; before=$(policy '{"Effect":"Allow","Principal":{"AWS":"AIDAEXAMPLEEXAMPLE123"},"Action":"sts:AssumeRole"}')
  make_role "$before"; make_admin; setup y; expect_code 1; expect_err "AIDAEXAMPLEEXAMPLE123"; unchanged "$before"
}
test_access_denied_is_not_absent() { FAIL_COMMAND="iam get-role" setup y; expect_code 1; expect_err "could not read role"; expect_err "AccessDenied"; }
test_concurrent_edit_stops() {
  local edited; edited=$(policy "$LEGACY" "$VENDOR"); make_role "$(policy "$LEGACY")"; make_admin
  EDIT_AFTER_FIRST_READ="$HOME/edited" EDIT_POLICY="$edited" setup y; expect_code 1; expect_err "changed while"; unchanged "$edited"
}
test_wrong_account() { run y --tenant-account-id $OTHER --hub-account-id $HUB --external-id $ID; expect_code 1; expect_err "not $OTHER"; }
test_bad_arguments() {
  run y --tenant-account-id 123; expect_code 2
  run y --external-id; expect_code 2; expect_err "needs a value"
  run y --external-id --role-name; expect_code 2; expect_err "needs a value"
  run y --nope; expect_code 2; expect_err "unknown option"
  run y --role-name 'a b'; expect_code 2
  run y --tenant-account-id $TENANT --hub-account-id $HUB --external-id nope; expect_code 2
  run y --tenant-account-id $HUB --hub-account-id $HUB --external-id $ID; expect_code 2; expect_err "are the same"
  run y --help; expect_code 0
}

ready=false
for _ in $(seq 60); do aws sts get-caller-identity >/dev/null 2>&1 && { ready=true; break; }; sleep 0.5; done
[[ "$ready" == true ]] || { echo "moto did not start"; exit 1; }

results=$(mktemp -d)
tests=$(compgen -A function test_)
for t in $tests; do
  while (( $(jobs -rp | wc -l) >= 6 )); do wait -n; done
  ( export HOME="$results/$t.home" ROLE="${t//_/-}"; mkdir "$HOME"; code=0 err=""; "$t" ) >"$results/$t.log" 2>&1 && touch "$results/$t.ok" &
done
wait
failed=0
for t in $tests; do
  if [[ -e "$results/$t.ok" ]]; then echo "ok   $t"; else echo "FAIL $t"; cat "$results/$t.log"; failed=$((failed + 1)); fi
done
echo "$(wc -w <<<"$tests") tests, $failed failed"
[[ $failed -eq 0 ]]
