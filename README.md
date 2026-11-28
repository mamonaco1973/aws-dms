# AWS DMS: migrating MySQL to PostgreSQL

A heterogeneous migration with **AWS Database Migration Service**, built
with Terraform and run end to end by one script. The source is
[Sakila](https://dev.mysql.com/doc/sakila/en/), MySQL's DVD-rental sample
database, on **RDS for MySQL 8.4**. The target is an empty **RDS for
PostgreSQL 18** instance. A DMS full-load task creates the tables on
PostgreSQL, copies every row, then checks each table against the source
row by row. **phpMyAdmin** shows the source and **pgweb** shows the
target, so you can compare the two sides in a browser.

| Piece | Where | Role |
|---|---|---|
| **MySQL source** | `rds-subnet-1`/`-2` | `mysql-rds-instance`, MySQL 8.4, `db.t4g.micro`; holds `sakila` |
| **PostgreSQL target** | `rds-subnet-1`/`-2` | `postgres-rds-instance`, PostgreSQL 18, `db.t4g.micro`; starts empty |
| **Replication instance** | `rds-subnet-1`/`-2`, no public IP | `dms-replication-instance`, `dms.t3.medium`, engine 3.6.1 |
| **Endpoints** | DMS | `mysql-source` (database `sakila`) and `postgres-target` (database `sakila`, SSL required) |
| **Task** | DMS | `sakila-full-load`: full load, drop-and-create, row-level validation |
| **phpmyadmin-rds** | `rds-subnet-1` | Ubuntu 26.04, `t3.medium`; phpMyAdmin for the source, and loads Sakila at boot |
| **pgweb-deployment** | `rds-subnet-1` | Ubuntu 26.04, `t3.medium`; pgweb 0.17.0 for the target, and creates the empty `sakila` database at boot |
| **Secrets Manager** | regional | `mysql-credentials` and `postgres-credentials`: user, password, endpoint |

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="architecture-dark.svg">
  <img alt="apply.sh polls the phpMyAdmin host over SSM until it has loaded the Sakila sample database into the MySQL 8.4 RDS source, then starts the DMS task and polls it. The DMS replication instance reads every Sakila table from MySQL and creates and fills matching tables in the sakila database on the PostgreSQL 18 RDS target, which the pgweb host created empty at boot, using credentials from Secrets Manager and writing its log to CloudWatch Logs. A browser reaches phpMyAdmin for the source and pgweb for the target over HTTP." src="architecture-light.svg">
</picture>

Regenerate with `python3 make_diagram.py`.

- **`01-rds/`** is the network (`rds-vpc`, 10.0.0.0/24, with `rds-subnet-1`
  in us-east-2a and `rds-subnet-2` in us-east-2b), both databases, the
  credentials, and the two admin hosts.
- **`02-dms/`** is the migration: the two DMS service roles, the replication
  subnet group and instance, both endpoints, and the task. It has its own
  Terraform state and finds everything from `01-rds/` by name.

## How it runs

`apply.sh` runs these steps in order:

1. **Phase 1.** Terraform builds `01-rds/`. Each database gets a
   24-character password, stored in its secret.
2. **Load the source.** The phpMyAdmin host's user data installs phpMyAdmin
   and the MySQL client, downloads Sakila and loads its schema and data. It
   then writes `/root/sakila.status` (`done` or `failed`). This happens after
   Terraform returns, so `apply.sh` reads that file over SSM Run Command and
   waits for `done`. Starting DMS earlier would copy a half-loaded database.
3. **Create the target database.** The pgweb host's user data installs
   pgweb and `psql`, then creates an empty `sakila` database on PostgreSQL,
   separate from the default `postgres` database. DMS creates schemas and
   tables but not databases, so this has to happen first. The host writes
   `/root/sakila-db.status`, and `apply.sh` waits for `done` the same way.
4. **Phase 2.** Terraform builds `02-dms/`. It first creates `dms-vpc-role`
   and `dms-cloudwatch-logs-role`, waits 30 seconds for IAM to propagate,
   then creates the subnet group, the replication instance (about 10
   minutes), the endpoints and the task. The task is created stopped.
5. **Test the endpoints.** `aws dms test-connection` from the replication
   instance to each database. A network, password or SSL problem shows up
   here, by name, before any data moves.
6. **Run the task.** `start-replication` on a new task. On a re-run the task
   has already finished, so it gets `reload-target` instead, which reloads
   every table from scratch.
7. **Wait.** The load itself takes about a minute. Validation then compares
   every row on both sides, and the task stops by itself with
   `FULL_LOAD_ONLY_FINISHED`.
8. **Validate.** `validate.sh` prints the results below.

### The task

| Setting | Value | Why |
|---|---|---|
| Migration type | `full-load` | One copy, then stop. No ongoing replication, so MySQL needs no binlog settings. |
| Table mapping | include `sakila.%` | Every table. Views, triggers, procedures and functions aren't tables, so they don't move. |
| Schema rename | `sakila` → `public` | DMS names the target schema after the source database. The rename puts the tables in the `sakila` database's `public` schema, so they read `film`, not `sakila.sakila.film`. |
| `TargetTablePrepMode` | `DROP_AND_CREATE` | DMS builds each target table from the source definition, so PostgreSQL needs no schema up front, and a re-run starts clean. |
| LOB mode | limited, 64 KB | Covers `staff.picture` (BLOB) and `address.location` (GEOMETRY). |
| Validation | row level | After each table loads, DMS compares source and target row by row and records `Validated` or the mismatch count. |
| Logging | on | The task log goes to CloudWatch Logs (`dms-tasks-dms-replication-instance`). |

## What DMS changes on the way

DMS converts the schema as well as copying data, and the result isn't a
faithful copy of the MySQL design. These are the types it produced on this
lab's last run:

| MySQL (Sakila) | PostgreSQL | Example |
|---|---|---|
| `SMALLINT`, `MEDIUMINT`, `INT` (signed) | `smallint`, `integer` | `actor.actor_id` |
| `MEDIUMINT UNSIGNED` | `bigint`, widened to hold the unsigned range | `rental.inventory_id` |
| `TINYINT(1)` / `BOOLEAN` | `smallint`, **not** `boolean` | `customer.active` |
| `YEAR` | `smallint` | `film.release_year` |
| `DECIMAL` | `numeric` | `payment.amount` |
| `DATETIME`, `TIMESTAMP` | `timestamp without time zone` | `rental.rental_date` |
| `ENUM` | `varchar(n)`, n = the longest value | `film.rating` → `varchar(5)` |
| `SET` | `varchar(n)`, values comma-separated | `film.special_features` |
| `TEXT` | `varchar(65535)` | `film.description` |
| `BLOB` | `bytea` | `staff.picture` |
| `GEOMETRY` | `bytea` (MySQL's internal format, not PostGIS; see [the demo](#demo-fixing-a-type-dms-cant-convert)) | `address.location` |

What DMS doesn't bring over:

- **Foreign keys and secondary indexes.** Only the 16 primary keys arrive.
- **Defaults and `AUTO_INCREMENT`.** The id columns are plain integers with
  no sequence behind them, so inserting without an id fails.
- **Views, triggers, stored procedures and functions.** Sakila has all four,
  and they stay on MySQL.

For a real migration you'd create the target schema yourself, with
`TargetTablePrepMode = DO_NOTHING` so DMS keeps your definitions, or with
the AWS Schema Conversion Tool. Full load moves the data, and the schema
needs its own step.

## Security groups

```
internet ─80───────▶ phpmyadmin-rds, pgweb-deployment
internet ─3306─────▶ MySQL source        (rds-sg)
internet ─5432─────▶ PostgreSQL target   (rds-sg)
dms-sg   ─outbound─▶ 3306 and 5432 inside rds-vpc
```

`http-sg` and `rds-sg` allow `0.0.0.0/0`, and both databases are publicly
accessible, so a local client can connect too. The replication instance has
no public IP and no inbound rules: it only opens connections to the two
databases.

## Prerequisites

* [An AWS Account](https://aws.amazon.com/console/)
* [Install AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
* [Install Terraform](https://developer.hashicorp.com/terraform/install)
* [Install jq](https://jqlang.github.io/jq/download/)

If this is your first time watching our content, we recommend starting with
this video: [AWS + Terraform: Easy Setup](https://youtu.be/BCMQo0CB9wk).

The account must not already have `dms-vpc-role` or
`dms-cloudwatch-logs-role` (for example from using DMS in the console). If it
does, delete them or import them into `02-dms/` before applying.

## Deploy

```bash
git clone https://github.com/mamonaco1973/aws-dms.git
cd aws-dms
./apply.sh       # phase 1, wait for both databases, phase 2, run the task, validate
```

Everything deploys to `us-east-2`; the scripts set both `AWS_REGION` and
`AWS_DEFAULT_REGION`. A full build takes about 30 minutes, most of it the two
RDS instances and the replication instance. `apply.sh` ends with
`validate.sh`, which exits non-zero unless all 16 tables loaded and
validated:

```
=========================================================================
BUILD VALIDATION RESULTS
=========================================================================

SOURCE: MySQL (phpMyAdmin)
NOTE: phpMyAdmin URL:    http://ec2-203-0-113-10.us-east-2.compute.amazonaws.com/phpmyadmin/
NOTE: Host:              mysql-rds-instance.xxxxxxxxxxxx.us-east-2.rds.amazonaws.com
NOTE: Database:          sakila
NOTE: Username:          admin
NOTE: Password:          <from mysql-credentials>

TARGET: PostgreSQL (pgweb)
NOTE: pgweb URL:         http://ec2-203-0-113-20.us-east-2.compute.amazonaws.com/
NOTE: Host:              postgres-rds-instance.xxxxxxxxxxxx.us-east-2.rds.amazonaws.com
NOTE: Port:              5432
NOTE: Database:          sakila
NOTE: Username:          postgres
NOTE: Password:          <from postgres-credentials>
NOTE: SSL mode:          require

NOTE: DMS task:          sakila-full-load: stopped Stop Reason FULL_LOAD_ONLY_FINISHED

  TABLE                  ROWS  LOAD             VALIDATION
  actor                   200  Table completed  Validated
  address                 603  Table completed  Validated
  category                 16  Table completed  Validated
  city                    600  Table completed  Validated
  country                 109  Table completed  Validated
  customer                599  Table completed  Validated
  film                   1000  Table completed  Validated
  film_actor             5462  Table completed  Validated
  film_category          1000  Table completed  Validated
  film_text              1000  Table completed  Validated
  inventory              4581  Table completed  Validated
  language                  6  Table completed  Validated
  payment               16044  Table completed  Validated
  rental                16044  Table completed  Validated
  staff                     2  Table completed  Validated
  store                     2  Table completed  Validated

NOTE: All 16 tables loaded and validated.
```

The real output prints both passwords in place of the `<from ...>` text.

## Try it

1. Open the phpMyAdmin URL and sign in as `admin`. `sakila` is in the tree
   on the left, with its tables, views, procedures and functions.
2. Open the pgweb URL and fill in its sign-in form with the target fields
   from the output: database **`sakila`**, not `postgres`, and **SSL mode
   `require`**. The tables are in the `public` schema.
3. Run the same query on both sides: in phpMyAdmin with `sakila` selected,
   and in pgweb's **Query** tab. It works on both because it uses only
   joins:

   ```sql
   SELECT f.title, a.first_name, a.last_name
   FROM film f
   JOIN film_actor fa ON f.film_id = fa.film_id
   JOIN actor a ON fa.actor_id = a.actor_id
   ORDER BY f.title, a.last_name
   LIMIT 20;
   ```

4. Compare a converted table. In phpMyAdmin, open `film` → **Structure** and
   look at `rating` (ENUM) and `special_features` (SET). In pgweb, open
   `film` → **Structure**: both are now `character varying`.
5. Re-run the migration. Change a row in phpMyAdmin, then:

   ```bash
   TASK=$(aws dms describe-replication-tasks --region us-east-2 \
     --filters Name=replication-task-id,Values=sakila-full-load \
     --query 'ReplicationTasks[0].ReplicationTaskArn' --output text)
   aws dms start-replication-task --region us-east-2 \
     --replication-task-arn "$TASK" --start-replication-task-type reload-target
   ```

   When it stops, the change is on PostgreSQL. `./apply.sh` does the same and
   prints the validation table again.

## Demo: fixing a type DMS can't convert

Every table reports **Validated**, but one column arrives unusable.
`address.location` is a MySQL `GEOMETRY`. PostgreSQL has no spatial type
without the PostGIS extension, so DMS copies the raw bytes into a `bytea`
column. Validation compares those bytes, so it passes, but nothing on
PostgreSQL can read them. A green task doesn't mean a finished migration:
someone has to fix this by hand.

1. **See the source.** In phpMyAdmin, run this against `sakila`. MySQL
   knows the column is a point:

   ```sql
   SELECT address_id, address, ST_AsText(location) AS location
   FROM address ORDER BY address_id LIMIT 5;
   ```

   ```text
   1  47 MySakila Drive  POINT(-112.8185647 49.6999986)
   ```

2. **See the target.** In pgweb, open `address`. `location` shows as
   unreadable bytes, and the **Structure** tab shows the type is `bytea`.
   The value is MySQL's internal format: a 4-byte SRID, then standard
   WKB (well-known binary).

   ```text
   \x000000000101000000 3e0a325d63345cc0 761fdb8d99d94840
     └─ SRID 0 ┘└ Point ┘└──── X ────────┘└──── Y ────────┘
   ```

3. **Fix it.** In pgweb's **Query** tab, add PostGIS (the RDS master user
   can create it) and convert the column in place. `substring(... FROM 5)`
   drops MySQL's SRID prefix, leaving WKB that PostGIS can read:

   ```sql
   CREATE EXTENSION IF NOT EXISTS postgis;

   ALTER TABLE address
     ALTER COLUMN location TYPE geometry(Point, 0)
     USING ST_SetSRID(ST_GeomFromWKB(substring(location FROM 5)), 0);
   ```

   The `ALTER` runs as one transaction: if any row fails to convert,
   nothing changes.

4. **Check it.** Select the column without a function and PostgreSQL prints
   hex WKB, `01010000003E0A325D63345CC0761FDB8D99D94840`, which is the same
   point without the SRID prefix. Wrap it in `ST_AsText` to compare with
   step 1:

   ```sql
   SELECT address_id, address, ST_AsText(location) AS location
   FROM address ORDER BY address_id LIMIT 5;
   ```

The fix doesn't survive a reload. `DROP_AND_CREATE` rebuilds the table on
every run, so `./apply.sh` or a `reload-target` puts the column back to
`bytea`. In a real migration you'd create the target table with a
`geometry` column first and keep it with `TargetTablePrepMode =
DO_NOTHING`. See [What DMS changes on the way](#what-dms-changes-on-the-way).

## Troubleshooting

| Symptom | Fix |
|---|---|
| `apply.sh` reports the Sakila load failed | `aws ssm start-session --target <phpmyadmin instance id>`, then `sudo cat /root/userdata.log` and `sudo tail /var/log/cloud-init-output.log`. |
| `phpmyadmin-rds instance not found`, or other AWS CLI calls hit the wrong region | Something set `AWS_REGION` to another region after the scripts ran. The scripts export both region variables, so check any wrapper you run them from. |
| Subnet group create fails with `dms-vpc-role is not configured properly` | IAM hadn't propagated yet. Run `./apply.sh` again. |
| Endpoint test fails | The message names the cause. For the target, PostgreSQL 18 on RDS forces SSL, so the endpoint must keep `ssl_mode = require`. |
| A table shows `Mismatched records` | The source changed during the load. Run `./apply.sh` again to reload. |
| pgweb sign-in fails | Set SSL mode to `require` and database to `sakila`. The password is the one from `postgres-credentials`. |
| `apply.sh` reports the sakila database step failed, or the target endpoint test says database `sakila` does not exist | `aws ssm start-session --target <pgweb instance id>`, then `sudo cat /root/pgweb.log` and `sudo tail /var/log/cloud-init-output.log`. |

## Teardown

```bash
./destroy.sh     # stops the task if running, destroys 02-dms, then 01-rds
```

There are no final snapshots, and both secrets are deleted immediately.
`destroy.sh` also deletes the two DMS service roles and the task's
CloudWatch log group, which DMS creates outside Terraform.

## Notes

- **Lab only.** Both databases and both admin UIs are open to the internet
  over plain HTTP, the MySQL password is in the phpMyAdmin host's user
  data, and the hosts' IAM role has `AmazonSSMFullAccess`. Use private
  subnets and tight security groups for anything real.
- **Single-AZ throughout.** The databases and the replication instance have
  no standbys. A standby would add build time and cost without changing
  what the migration shows.
