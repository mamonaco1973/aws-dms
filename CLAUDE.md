# CLAUDE.md — aws-dms

## Project Overview

This project demonstrates **AWS Database Migration Service (DMS)** by migrating
the **Sakila** sample database from a MySQL RDS instance (source) to a
PostgreSQL RDS instance (target).

Sakila is MySQL's official sample database — a DVD rental store schema with
actors, films, customers, rentals, payments, and inventory. It exercises a
broad range of data types and relationships, making it a realistic migration
source. The goal is to show DMS performing a heterogeneous full-load migration
(MySQL → PostgreSQL) with automatic schema and data type conversion.

The infrastructure is deployed in two phases, each with its own local
Terraform state:

1. **RDS** (`01-rds/`) — MySQL and PostgreSQL RDS instances, web admin UIs
   (phpMyAdmin for the MySQL source, pgweb for the PostgreSQL target), VPC,
   secrets, and IAM.
2. **DMS** (`02-dms/`) — DMS service roles, replication subnet group and
   instance, source/target endpoints, and a full-load task from MySQL
   `sakila` to PostgreSQL with data validation enabled.

## Project Structure

```
aws-dms/
├── 01-rds/                    # Phase 1: RDS instances and admin UIs
│   ├── scripts/
│   │   ├── install_pgweb.sh   # pgweb 0.17.0 on port 80; creates the empty
│   │   │                      #   sakila DB; writes /root/sakila-db.status
│   │   └── install-phpmyadmin.sh  # phpMyAdmin on port 80; loads Sakila into
│   │                              #   MySQL; writes /root/sakila.status
│   ├── main.tf                # AWS provider (us-east-2)
│   ├── networking.tf          # VPC 10.0.0.0/24, two public subnets
│   │                          #   (us-east-2a/2b), IGW, route table
│   ├── postgres.tf            # PostgreSQL 18 RDS instance + DB subnet group
│   ├── mysql.tf               # MySQL 8.4 RDS instance + parameter group
│   ├── pgweb.tf               # Ubuntu 26.04 AMI lookup; pgweb EC2
│   ├── phpmyadmin.tf          # phpMyAdmin EC2 (Ubuntu 26.04, t3.medium)
│   ├── secret.tf              # Random passwords; Secrets Manager entries for
│   │                          #   postgres-credentials and mysql-credentials
│   ├── security.tf            # rds_sg (TCP/3306, TCP/5432), http_sg (TCP/80)
│   └── role.tf                # IAM role EC2SSMRole-PGWeb-Admin with SSM
│                              #   access for pgweb and phpMyAdmin instances
├── 02-dms/                    # Phase 2: the migration
│   ├── main.tf                # AWS + time providers (us-east-2)
│   ├── data.tf                # Looks up rds-vpc, subnets and both secrets
│   │                          #   by name (no shared state with 01-rds)
│   ├── iam.tf                 # dms-vpc-role, dms-cloudwatch-logs-role,
│   │                          #   30s IAM propagation wait
│   ├── security.tf            # dms-sg (egress only)
│   ├── dms.tf                 # Subnet group, replication instance, MySQL
│   │                          #   source + Postgres target endpoints, task
│   └── outputs.tf             # ARNs used by apply.sh
├── apply.sh                   # 01-rds, wait for both status files (SSM),
│                              #   02-dms, test endpoints, run task,
│                              #   validate.sh
├── check_env.sh               # Validates aws, terraform, jq and AWS auth
├── destroy.sh                 # Stops task if running; 02-dms then 01-rds
├── validate.sh                # URLs, sign-in fields, per-table DMS stats;
│                              #   fails unless all 16 tables validated
└── make_diagram.py            # Generates architecture-{light,dark}.svg
```

## Deployment Workflow

### Prerequisites

- `terraform` >= 1.5.0
- `aws` CLI configured with credentials for us-east-2
- `jq`, `curl`

### Deploy

```bash
./apply.sh       # check_env, 01-rds, wait for both DBs, 02-dms, run task,
                 #   validate.sh
```

Re-running `apply.sh` is safe: a task that already ran is restarted with
`reload-target`.

### Destroy

```bash
./destroy.sh     # Stop task if running, destroy 02-dms, then 01-rds
```

## Phase Details

### Phase 1 — RDS (`01-rds/`) — us-east-2

- VPC `rds-vpc` (`10.0.0.0/24`)
- Public subnet `rds-subnet-1` (`10.0.0.0/26`, `us-east-2a`)
- Public subnet `rds-subnet-2` (`10.0.0.64/26`, `us-east-2b`)
- Internet Gateway and route table for public access

**MySQL RDS** (`mysql-rds-instance`) — DMS source:
- Engine: MySQL 8.4, `db.t4g.micro`, `gp3`, single-AZ; publicly accessible
- Master user: `admin`; initial database: `mydb`
- Custom parameter group: `log_bin_trust_function_creators = 1` (Sakila's
  schema script creates triggers and functions; RDS admin has no SUPER)
- Credentials in Secrets Manager: `mysql-credentials`
  (`user`, `password`, `endpoint`)

**PostgreSQL RDS** (`postgres-rds-instance`) — DMS target:
- Engine: PostgreSQL 18 (latest minor), `db.t4g.micro`, `gp3`, single-AZ;
  publicly accessible; forces SSL
- Master user: `postgres`; RDS creates only the default `postgres` database
- The pgweb host creates an empty `sakila` database at boot (DMS can't
  create databases); DMS creates its tables in `public` and loads all data
- Credentials in Secrets Manager: `postgres-credentials`
  (`user`, `password`, `endpoint`)

**phpMyAdmin EC2** (`phpmyadmin-rds`) — source admin UI:
- Ubuntu 26.04 (PHP 8.5), `t3.medium`, `rds-subnet-1`, public IP
- `install-phpmyadmin.sh` at boot (Terraform `templatefile`):
  - Installs phpMyAdmin on TCP/80 (root redirects to `/phpmyadmin/`)
  - Downloads `sakila-db.zip` from `downloads.mysql.com` and loads
    `sakila-schema.sql` then `sakila-data.sql` into MySQL `sakila`
  - Writes `/root/sakila.status`: `done`, or `failed` via an ERR trap;
    `apply.sh` reads it over SSM Run Command before starting DMS

**pgweb EC2** (`pgweb-deployment`) — target admin UI:
- Ubuntu 26.04, `t3.medium`, `rds-subnet-1`, public IP
- `install_pgweb.sh` (Terraform `templatefile`, so bash expansions are
  `$${...}`): pgweb 0.17.0 as a systemd service on TCP/80; starts
  unconnected (sign in from its form). Then waits for PostgreSQL and runs
  `CREATE DATABASE sakila` (skipped if it exists) over `sslmode=require`.
  Writes `/root/sakila-db.status`: `done`, or `failed` via an ERR trap;
  `apply.sh` reads it over SSM. Depends on the RDS instance, so it boots
  after PostgreSQL is created.

### Phase 2 — DMS (`02-dms/`) — us-east-2

- **IAM**: `dms-vpc-role` (AmazonDMSVPCManagementRole) and
  `dms-cloudwatch-logs-role` (AmazonDMSCloudWatchLogsRole). Fixed,
  account-wide names that DMS looks up; a `time_sleep` waits 30s for IAM
  propagation before the subnet group is created.
- **Replication subnet group** `dms-subnet-group` — both rds-vpc subnets
- **Replication instance** `dms-replication-instance` — `dms.t3.medium`,
  engine 3.6.1, 50 GB, single-AZ, not publicly accessible, `dms-sg`
- **Source endpoint** `mysql-source` — MySQL, port 3306, database `sakila`,
  credentials from `mysql-credentials`, `ssl_mode = none`
- **Target endpoint** `postgres-target` — PostgreSQL, port 5432, database
  `sakila`, credentials from `postgres-credentials`, `ssl_mode = require`
- **Replication task** `sakila-full-load` — `full-load`, selection rule
  `sakila.%`, transformation rule renaming schema `sakila` → `public` (else
  tables land in `sakila.sakila.*`), `TargetTablePrepMode =
  DROP_AND_CREATE`, limited LOB mode (64 KB), row-level validation, CloudWatch logging. Created stopped
  (`start_replication_task = false`); `apply.sh` starts it.

## Sakila Database

Sakila is MySQL's official sample database representing a DVD rental store.
Key tables migrated by DMS:

| Table | Rows (approx) | Description |
|---|---|---|
| `actor` | 200 | Actor names |
| `film` | 1000 | Film titles, descriptions, ratings |
| `film_actor` | 5462 | Actor-film join |
| `category` | 16 | Film categories |
| `inventory` | 4581 | Physical copies |
| `customer` | 599 | Customer records |
| `rental` | 16044 | Rental transactions |
| `payment` | 16044 | Payment records |
| `address` / `city` / `country` | 603/600/109 | Location data |

Type mapping DMS 3.6.1 produced on PostgreSQL 18 (checked on a live run):

| MySQL (Sakila) | PostgreSQL | Example |
|---|---|---|
| `SMALLINT/MEDIUMINT/INT` (signed) | `smallint`/`integer` | `actor.actor_id` |
| `MEDIUMINT UNSIGNED` | `bigint` (widened for the unsigned range) | `rental.inventory_id` |
| `TINYINT(1)` / `BOOLEAN` | `smallint` (not boolean) | `customer.active` |
| `YEAR` | `smallint` | `film.release_year` |
| `DECIMAL` | `numeric` | `payment.amount` |
| `DATETIME` / `TIMESTAMP` | `timestamp without time zone` | `rental.rental_date` |
| `ENUM` | `varchar(n)`, n = longest value | `film.rating` → `varchar(5)` |
| `SET` | `varchar(n)`, comma-separated | `film.special_features` |
| `TEXT` | `varchar(65535)` | `film.description` |
| `BLOB` | `bytea` | `staff.picture` |
| `GEOMETRY` | `bytea` (MySQL internal WKB, 25 bytes per point) | `address.location` |

Only tables and primary keys move (16 PKs). No foreign keys, secondary
indexes, defaults or AUTO_INCREMENT sequences are created, and views,
triggers, procedures and functions stay on MySQL.

## Important Notes

- **Phase order**: 02-dms finds 01-rds resources by name (`rds-vpc`,
  `rds-subnet-1/2`, both secrets). Apply 01-rds first, destroy it last.

- **Wait for both databases before starting DMS**: the Sakila load
  (phpMyAdmin host) and `CREATE DATABASE sakila` (pgweb host) run in user
  data after Terraform returns. Starting the task earlier copies a partial
  source or fails on a missing target database. `apply.sh` polls
  `/root/sakila.status` and `/root/sakila-db.status` over SSM.

- **DMS creates the target tables**: with `DROP_AND_CREATE`, DMS builds
  each target table from the source definition in the `sakila` database's
  `public` schema (via the rename rule). Only tables and primary keys
  move (see the type table above).

- **Account-wide DMS roles**: `dms-vpc-role` and `dms-cloudwatch-logs-role`
  are created and destroyed by this lab. If another stack in the account
  owns them, import them or remove `02-dms/iam.tf`.

- **Region**: This project uses `us-east-2` (Ohio), not `us-east-1`.
  All `AWS_DEFAULT_REGION` exports and Terraform provider configs must
  target `us-east-2`.

- **Local Terraform state only** — no backend configured. Never commit
  `*.tfstate` or `*.tfstate.backup`.

- **Secret deletion**: Both Secrets Manager secrets use
  `recovery_window_in_days = 0` — deletion is immediate on `terraform
  destroy`. No recovery window.

## Key IAM Resources

| Resource | Purpose |
|---|---|
| `dms-vpc-role` | Lets DMS manage the replication instance's ENIs |
| `dms-cloudwatch-logs-role` | Lets the DMS task write CloudWatch logs |
| `EC2SSMRole-PGWeb-Admin` | EC2 instance role for pgweb and phpMyAdmin |
| `AmazonSSMManagedInstanceCore` | SSM Session Manager access |
| `AmazonSSMFullAccess` | Full SSM access (should be scoped down for prod) |

## Code Commenting Standards

Claude should apply consistent, professional commenting when modifying code.

### General Rules

- Keep comment lines **≤ 80 characters**
- Do **not change code behavior**
- Preserve existing variable names and structure
- Comments should explain **intent**, not restate obvious code
- Prefer concise, structured comments

### Terraform Files

```hcl
# ================================================================================
# Section Name
# Description of resources created in this block
# ================================================================================
```

Comments should explain **why infrastructure exists**, not repeat the resource
definition.

### Shell Scripts

```bash
# ================================================================================
# Section Name
# Purpose of this block
# ================================================================================

# ------------------------------------------------------------------------------
# Subsection Name
# Brief operational note
# ------------------------------------------------------------------------------
```

- Preserve strict bash style: `set -euo pipefail`
- Keep scripts idempotent where possible
- Explain why a command block exists, not what obvious flags do
