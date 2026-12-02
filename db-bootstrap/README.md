# Spectra — database bootstrap and day-to-day database work

Two parts:

- **[One-time bootstrap](#gotcha-rds_iam-disables-password-auth-never-grant-app-roles-to-the-master)**
  of a new environment (below).
- **[Day-to-day work with `spectra-db.sh`](#day-to-day-database-work-spectra-dbsh)** from
  AWS CloudShell: migrations, queries, seeding, and
  [rotating the fleet enrolment secret](#rotating-the-fleet-enrolment-secret).

One-time setup that carves the single shared RDS instance into isolated
per-environment databases + IAM-auth roles, and loads the schema.

- `01_bootstrap.sql` — creates `spectra_prod` / `spectra_stag` databases and the
  passwordless `spectra_prod_app` / `spectra_stag_app` roles (`GRANT rds_iam`).
- `run-bootstrap.sh` — fetches the master password from Secrets Manager, runs
  `01_bootstrap.sql`, enables `pgcrypto`, and applies `agent-api/db/migrations`
  into each database **as the owning app role**.

Idempotent — safe to re-run. Production runs PostgreSQL 17 (RDS); CI checks every migration against PostgreSQL 17.

## Gotcha: rds_iam disables password auth (never grant app roles to the master)

On RDS, any role that is a member of `rds_iam` can only authenticate with IAM
tokens — its password login is disabled. This bootstrap therefore never grants an
app role to the master, and the master (not the app role) owns the databases.

If the master ever shows `PAM authentication failed for user spectra_admin`, it
became a (transitive) `rds_iam` member. Recover with an IAM token, then re-run:

```bash
ENDPOINT=<db_address>
TOKEN="$(aws rds generate-db-auth-token --hostname "$ENDPOINT" --port 5432 --region us-east-1 --username spectra_admin)"
curl -fsSL -o rds-ca.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
PGPASSWORD="$TOKEN" psql "host=$ENDPOINT port=5432 dbname=postgres user=spectra_admin sslmode=verify-full sslrootcert=rds-ca.pem" \
  -c "REVOKE spectra_prod_app FROM spectra_admin;" \
  -c "REVOKE spectra_stag_app FROM spectra_admin;"
```

## Do I need the migrations now?

No. `01_bootstrap.sql` (databases + roles) is enough for now; the schema migrations
in `agent-api/db/migrations` create *application* tables that only the agent-api /
worker / portal use, so run them in Phase 1. Create roles + DBs only with
`SKIP_MIGRATIONS=1 ./run-bootstrap.sh`, or skip the whole bootstrap until Phase 1 -
the remaining Phase 0 app cells don't touch the database.

## Why it must run inside the VPC

The RDS instance is private (`publicly_accessible = false`) and its security group
allows ingress **only from the ECS security group** (`global-network` output
`ecs_security_group_id`). So the machine you run this from must be **inside the VPC
and using that ECS security group** (or you temporarily add its SG to the RDS SG).

## Values you need

| Var | Where |
|---|---|
| `DB_HOST` | `global-data` output `db_address` |
| `SECRET_ID` | `global-data` output `db_master_secret_arn` |
| ECS SG (for the runner) | `global-network` output `ecs_security_group_id` |
| private subnet | `global-network` output `private_subnet_ids` |

Get outputs from Scalr (the workspace's Outputs tab) or `terraform output` in that root.

## Run it — Option A: AWS CloudShell VPC environment (recommended, no standing cost)

1. AWS Console -> CloudShell -> **Actions -> Create VPC environment**. Pick the Spectra
   VPC, a **private subnet**, and the **ECS security group**.
2. In the shell:
   ```bash
   sudo dnf install -y postgresql15   # psql client
   git clone <your-repo> && cd <repo>/infra/db-bootstrap   # or upload these files
   export DB_HOST='<db_address>'
   export SECRET_ID='<db_master_secret_arn>'
   export AWS_REGION=us-east-1
   ./run-bootstrap.sh
   ```

## Run it — Option B: throwaway EC2 via SSM Session Manager

1. Launch a `t3.micro` in a **private subnet** with the **ECS security group** and an
   instance profile granting `AmazonSSMManagedInstanceCore` + `secretsmanager:GetSecretValue`
   on the master secret.
2. `aws ssm start-session --target <id>`, install `postgresql` + `awscli`, copy these
   files over, set the env vars as above, run `./run-bootstrap.sh`, then **terminate** it.

## Run it — Option C: ECS run-task (later)

Once an app cell's cluster exists, run a one-off task from a `postgres`-client image
with these files, env vars, and a task role allowed to read the secret. Good for
re-running as part of CI.

## After bootstrap

Each environment has its own database + role, authenticated by short-lived IAM
tokens (no passwords). The ECS task role already carries `rds-db:connect` scoped to
`dbuser/<db_name>_app` (added in the app cells), so services connect with a token as
`spectra_prod_app` / `spectra_stag_app`.

---

# Day-to-day database work: `spectra-db.sh`

`spectra-db.sh` is the tool for everything after the first bootstrap: applying
migrations, looking at data, seeding, and managing the fleet enrolment secret.
It connects as the **master** user, so - like the bootstrap - it must run
**inside the VPC with the ECS security group**. The way to do that with nothing
left running is an **AWS CloudShell VPC environment**.

It finds everything itself (database endpoint, master password, migration
files), so there is nothing to export. Only `S3_BASE` is needed, and only for
`migrate`.

## One-time: create the CloudShell VPC environment

1. AWS Console, region **us-east-1** -> **CloudShell**.
2. **Actions -> Create VPC environment**:

   | Field | Value |
   |---|---|
   | Name | `spectra-db` |
   | VPC | the Spectra VPC (`spectra-global-network`) |
   | Subnet | one of its **private** subnets (`global-network` output `private_subnet_ids`) |
   | Security group | `spectra-global-network-ecs-sg` (`global-network` output `ecs_security_group_id`) |

   It must be the ECS security group: the database accepts connections from
   nothing else.
3. Your AWS user needs: `rds:DescribeDBInstances`, `secretsmanager:GetSecretValue`
   on the database master secret, `secretsmanager:PutSecretValue` on the
   `spectra-*-01/agent-enrollment-secret` secrets (for `enroll-secret`), and
   read access to the artifacts bucket below. An administrator has all of it.

A VPC environment **shuts down after about 15 minutes idle and keeps no files**.
Every session therefore starts by downloading the script again (next step).

To open it later: CloudShell -> the environment selector at the top -> `spectra-db`.

## Publish the script (from your Mac, after any change to it)

The CloudShell session downloads the script and the migrations from S3. Push
them there whenever `spectra-db.sh` or a migration changes:

```bash
cd ~/Projects/Spectra/infra/db-bootstrap
./spectra-db.sh publish <db_artifacts_s3_base>
```

`<db_artifacts_s3_base>` is the `db_artifacts_s3_base` output of the
`spectra-global-data` workspace (Scalr -> the workspace -> Outputs). It looks
like `s3://<bucket>/spectra-db`.

## Start every CloudShell session with

```bash
aws s3 cp <db_artifacts_s3_base>/spectra-db.sh . && chmod +x spectra-db.sh
```

The first command that talks to the database installs a `psql` client and
downloads Amazon's RDS certificate bundle (see [TLS](#tls-to-the-database)).

## Commands

| Command | What it does |
|---|---|
| `S3_BASE=<db_artifacts_s3_base> ./spectra-db.sh migrate` | apply pending migrations to both databases |
| `./spectra-db.sh status` | which migrations are applied where |
| `./spectra-db.sh psql spectra_prod` | interactive SQL shell (`\q` to leave) |
| `./spectra-db.sh sql spectra_prod "<statement>"` | run one statement |
| `./spectra-db.sh seed spectra_prod` | create the organization row (first time only) |
| `./spectra-db.sh allowlist spectra_prod machines.csv` | import machines and employees |
| `./spectra-db.sh portal-admin spectra_prod you@e2msolutions.com` | create the first portal admin |
| `./spectra-db.sh enroll-secret spectra_prod spectra-prod-01/agent-enrollment-secret` | **add** a new fleet enrolment secret; the old one keeps working |
| `./spectra-db.sh enroll-secrets spectra_prod` | list fleet secrets, their state and how often each is used |
| `./spectra-db.sh revoke-old-secrets spectra_prod` | revoke every fleet secret except the newest |

Use `spectra_stag` instead of `spectra_prod` for staging (and
`spectra-stag-01/agent-enrollment-secret` for its secret).

## Running queries

Read-only examples, safe to run any time:

```bash
# machines per agent version and platform
./spectra-db.sh sql spectra_prod "SELECT coalesce(agent_version,'(none)') AS version, os, count(*) AS machines FROM device WHERE revoked_at IS NULL GROUP BY 1,2 ORDER BY 1 DESC;"

# who runs which version
./spectra-db.sh sql spectra_prod "SELECT d.hostname, e.full_name, d.agent_version, d.last_seen_at FROM device d LEFT JOIN employee e ON e.id = d.employee_id WHERE d.revoked_at IS NULL ORDER BY e.full_name NULLS LAST;"

# active machines silent for 7+ days
./spectra-db.sh sql spectra_prod "SELECT hostname, agent_version, last_seen_at FROM device WHERE revoked_at IS NULL AND (last_seen_at IS NULL OR last_seen_at < now() - interval '7 days') ORDER BY last_seen_at NULLS FIRST;"

# machines waiting in the Pending queue
./spectra-db.sh sql spectra_prod "SELECT hostname, agent_version, attempts, last_seen_at FROM device_pending WHERE rejected_at IS NULL ORDER BY last_seen_at DESC;"
```

Put the whole statement in **double quotes** and use single quotes inside it,
as above. The version query sorts text, so it would put 1.10.0 before 1.9.0;
the portal's **Devices > Agent versions** screen compares versions properly.

For anything longer, `./spectra-db.sh psql spectra_prod` and type SQL directly.
Changing data by hand is almost never right - the portal has a screen for
nearly everything - so treat the shell as read-only unless you are certain.

## Rotating the fleet enrolment secret

Every agent **re-enrols with the secret from its MSI each time its service
starts**. So the old secret must keep working until every machine has an MSI
with the new one - revoke it too early and each machine still on the old MSI
stops reporting at its next reboot, with no error anyone sees. Rotation is
therefore add -> roll out -> confirm -> revoke.

Production shown; staging is the same with `spectra_stag`,
`spectra-stag-01/agent-enrollment-secret` and `build-msi.sh staging`.

**1. CloudShell VPC: add the new secret.** It is stored in Secrets Manager and
registered in the database; the old one stays live.

```bash
aws s3 cp <db_artifacts_s3_base>/spectra-db.sh . && chmod +x spectra-db.sh
./spectra-db.sh enroll-secret spectra_prod spectra-prod-01/agent-enrollment-secret
./spectra-db.sh enroll-secrets spectra_prod
```

Expect two `LIVE` rows. Note the old row's `uses` number.

**2. Your Mac: build the MSI that carries it.** The build reads the secret from
Secrets Manager, so build *after* step 1.

```bash
cd ~/Projects/Spectra/agent
./packaging/build-msi.sh prod
shasum -a 256 build/e2m-device-mgmt-<version>-prod-amd64.msi
```

**3. Roll it out** through Endpoint Central (pilot group, then everyone). Track
it in the portal under **Devices > Agent versions**.

**4. CloudShell VPC: confirm nothing uses the old secret.** Once every active
machine shows the new version, run this twice, a few hours apart:

```bash
aws s3 cp <db_artifacts_s3_base>/spectra-db.sh . && chmod +x spectra-db.sh
./spectra-db.sh enroll-secrets spectra_prod
```

When the old row's `uses` has stopped growing between the two runs, no machine
enrols with it any more.

**5. CloudShell VPC: revoke the old secret.**

```bash
./spectra-db.sh revoke-old-secrets spectra_prod
./spectra-db.sh enroll-secrets spectra_prod
```

Expect one `LIVE` row; the others show `revoked <date>`.

Only after step 4. A machine still on an old MSI cannot re-enrol once its secret
is revoked, and drops out at its next restart until it gets the new MSI.

**After a staging rotation**, also put the new staging secret into
`agent/packaging/macos/e2m-device-mgmt.json` on the build Mac (used for test-Mac
packages):

```bash
aws secretsmanager get-secret-value --secret-id spectra-stag-01/agent-enrollment-secret \
  --query SecretString --output text
```

## TLS to the database

Both scripts connect with `sslmode=verify-full`: the database certificate must
chain to Amazon's RDS CA bundle **and** name the endpoint, so nothing between
CloudShell and the database can read the master password. The bundle is
downloaded once to `~/.spectra/rds-global-bundle.pem` from
`https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem`.

- `RDS_CA_BUNDLE=/path/to/bundle.pem` uses a copy you already have.
- `DB_TLS_VERIFY=false` falls back to encrypted-but-unverified. It is an
  emergency switch for a broken bundle, never a setting.
