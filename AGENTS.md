# AGENTS.md

`setup-role.sh` is run by customers, as an administrator of their AWS account, to give GlueOps access through an IAM role. Treat every change as security-sensitive.

## Repo map

- `setup-role.sh`: the script. Runs in AWS CloudShell with only `bash`, `aws` and `jq`.
- `tests/run.sh`: builds a test image, starts moto (a mock AWS) and runs `tests/test.sh`. `tests/bin/aws` wraps the CLI to simulate failures.
- `.github/workflows/`: CI (ShellCheck and tests) and release-please.

## Test

```bash
tests/run.sh
docker run --rm -v "$PWD":/mnt koalaman/shellcheck:v0.12.0 setup-role.sh tests/run.sh tests/test.sh tests/bin/aws
```

moto does not enforce trust policies or external IDs. After changing the trust policy, also test in a real AWS account: assuming the role from the hub must work with the external ID and fail without it.

## Rules

- This repo is public. GlueOps' production hub account ID belongs in the README. Never commit customer names, real tenant account IDs or external IDs.
- Never delete or recreate an existing role: EKS cluster admin is tied to the role that created the cluster.
- Never write to AWS before the user confirms and the backup succeeds, and only treat `NoSuchEntity` as "role absent".
- Releases are immutable, so a fix always needs a new release. release-please updates the version in `setup-role.sh` and `README.md`.
- Use Conventional Commits.

## Decisions

- The role has `AdministratorAccess`. Customers use a dedicated account, which is the boundary.
- The trust principal is the hub account's `:root`, so roles inside the hub can change without customers updating anything.
- For now the script generates the external ID and the customer sends it back, so GlueOps checks the account and that the ID is unused. Later GlueOps will generate it and pass `--external-id`.
- Without `--external-id`, the script keeps the role's current ID, because a new one would cut off access.
- External IDs are not secret, so the script prints them.
- Statements with the Sid `GlueOpsAccess` belong to the script, so a changed hub account replaces them.
- `release-please-config.json` follows the GlueOps template in `GlueOps/skills`, plus `extra-files`.
- The hub account ID is not built into the script, because production and dev use different hubs. The README publishes only the production one, and the script points customers there before they confirm.
- There is no option to skip confirmation.
- Unusual trust policies stop the script instead of being merged.
- The script removes the role's old trust in its own account by default, because anyone there who can assume roles could become an administrator. For an existing customer, running it is therefore the switch to the hub. It never touches or mentions the old IAM user; the README covers deleting it.
