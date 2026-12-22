# aws-customer-access

`setup-role.sh` gives GlueOps access to one AWS account through an IAM role. There are no IAM users or access keys to share.

## What it grants

It creates a role, `glueops-captain-role`, with the AWS managed policy `AdministratorAccess`. It trusts GlueOps' AWS account, and only when it sends the role's external ID, a random value that is different for every account.

**GlueOps can administer everything in the account**, so use a dedicated AWS account with nothing else in it. What GlueOps does there is recorded in your CloudTrail.

## GlueOps' AWS account

**Production account ID: `775752986630`**

This is the `--hub-account-id` in the command below. If you were given a command with a different one, stop and contact GlueOps.

## Run it

You need:

- To be signed in to the AWS account GlueOps will manage, as an administrator. This is usually **not** your organization's management account.
- [GlueOps' AWS account ID](#glueops-aws-account).

Open [AWS CloudShell](https://console.aws.amazon.com/cloudshell/home) in that account and run:

<!-- x-release-please-start-version -->
```bash
curl -fsSLo setup-role.sh https://raw.githubusercontent.com/GlueOps/aws-customer-access/refs/tags/v2.0.0/setup-role.sh \
  && bash setup-role.sh --hub-account-id 775752986630
```
<!-- x-release-please-end -->

It asks for the ID of the AWS account to give access to, shows what it will change, and changes nothing until you answer `y`. To read it first, open `setup-role.sh` after downloading. Release tags are immutable, so a version never changes.

When it finishes, send GlueOps the role ARN and external ID it prints. Neither is a password.

| Option | Purpose |
|---|---|
| `--tenant-account-id` | The AWS account to give GlueOps access to. The script stops if you are signed in to a different one. |
| `--external-id` | The external ID to use, as a UUID. If you leave it out, the script keeps the role's current one or generates one. |
| `--hub-account-id` | [GlueOps' AWS account ID](#glueops-aws-account). |
| `--role-name` | Use a different role name. If GlueOps already runs a cluster in the account, keep the role that created it. |

### If the role already exists

The script updates it in place. If the role trusts your own account as a whole, which is how GlueOps used it with an access key, the script removes that trust. Anyone else in your account who uses the role that way, such as people using Switch Role or your own CI, loses it too. It keeps all other trust. It prints a command to undo each change. It stops without changing anything if the policy is one it does not know how to edit safely.

Running it again is safe: if everything is already set up, it changes nothing.

### Backups

Before changing anything, the script saves a folder in your home directory, such as `~/glueops-backup-111122223333-20260102T030405Z`:

- `iam-details.json`: the account's IAM users, groups, roles and policies, as they were.
- `trust-policy.json`: the role's old trust policy, if it changed.

The folder has no passwords or secret keys, but it does describe who has access to your account, so keep it private. **Download it if you ran this in CloudShell**: AWS deletes CloudShell files after 120 days without use, or when the session ends if CloudShell runs in a VPC.

## Remove the old user and key

If GlueOps used an access key in this account before, the script stops that key from using the role, but the IAM user is still an administrator. **Wait until GlueOps confirms that the new access works**, then in the IAM console:

1. Open the old user (`captain-deployment-svc-account` or `dev-deployment-svc-account`) and **deactivate** its access key. You can reactivate it if something breaks.
2. After a week or so, delete the user.

If you set up the role with v1.0.1 or older, run the script again as well. Those versions left the old trust in place.

## Revoke access

This stops GlueOps from starting new sessions:

1. In the IAM console, open the role and choose **Trust relationships**, then **Edit trust policy**.
2. In every statement that names GlueOps' AWS account, change `"Effect": "Allow"` to `"Effect": "Deny"`. AWS does not accept a policy with no statements, so don't delete the only one.
3. If the [old user and key](#remove-the-old-user-and-key) still exist, delete them too. They are a separate way in.

To end current sessions as well, choose **Revoke sessions** on the role. Deleting the role also removes access, but GlueOps may lose Kubernetes admin on clusters that role created, even if you recreate it.

---

## For GlueOps engineers

### Onboard an account

1. Send the customer the command above with `--tenant-account-id` added.
2. They send back the role ARN and external ID. Before using them, **check that the account in the ARN is the one you expected, and that neither that account nor the external ID is already in another customer's record**. Then save both in the customer's record.
3. Test it from the hub. Add this to `~/.aws/config`, where `glueops-access` is your hub SSO profile:

   ```ini
   [profile acmecorp]
   source_profile = glueops-access
   role_arn = arn:aws:iam::111122223333:role/glueops-captain-role
   external_id = 00000000-0000-0000-0000-000000000000
   ```

   ```bash
   aws sts get-caller-identity --profile acmecorp
   ```

4. Remove `external_id` from the profile and run it again. **It must fail with `AccessDenied`.** Then put it back.

For GlueOps' own dev and test accounts, use the dev hub's account ID and SSO profile instead of production.

A custom `--role-name` must also be allowed by the hub's IAM permissions.

`aws eks update-kubeconfig --role-arn` cannot send an external ID. Use `aws eks update-kubeconfig --name captain-cluster --profile acmecorp` instead.

### Migrate an account from access keys

Accounts set up with `legacy-prod-account-setup.sh` have an IAM user with an access key, and a role that trusts its own account.

**Running the script is the switch**: OpenTofu and kubectl stop working with the old key straight away.

1. Upgrade the EKS module to a version that supports external IDs, and set a new external ID (`uuidgen`) on it. If the script has already been run in the account, use the ID it printed instead. The old key keeps working until step 3.
2. Make sure your hub login works, and agree on a time with the customer.
3. Have the customer run the script with `--external-id` set to the ID from step 1. Without it, the script generates a different one. If the cluster uses a role other than `glueops-captain-role`, add `--role-name` too.
4. Test access from the hub, as above. Run OpenTofu with the **hub** profile (`AWS_PROFILE=glueops-access`), not the customer's, and move kubeconfigs to `--profile`. Clear the old keys from your shell and any `.env` file, because they override the profile, but keep a copy until step 5: AWS never shows a secret key again. Check that `tofu plan` and `kubectl` work.
5. Tell the customer that the new access works, and send them the steps to [remove the old user and key](#remove-the-old-user-and-key).

If the hub can't get in, ask the customer to run the undo command that the script printed. The old key then works again.

### Troubleshooting

| Problem | Likely cause |
|---|---|
| Access from the hub fails with `AccessDenied` | The external ID doesn't match, the hub permissions don't allow the role name, or the customer's organization policies block it. Changes can also take a minute to apply. |
| `you are signed in to account ...` | CloudShell is open in the wrong account. |
| Lost the external ID | It is in the role's trust policy. |

## Development

```bash
tests/run.sh   # needs only Docker
```
