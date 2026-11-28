# ===============================================================================
# DMS REPLICATION SUBNET GROUP
# ===============================================================================
# The subnets DMS may place the replication instance in. A subnet group
# must cover at least two AZs, so it takes both rds-vpc subnets.
# ===============================================================================

resource "aws_dms_replication_subnet_group" "dms_subnet_group" {
  replication_subnet_group_id          = "dms-subnet-group"
  replication_subnet_group_description = "rds-vpc subnets for the DMS instance"

  subnet_ids = [
    data.aws_subnet.rds_subnet_1.id,
    data.aws_subnet.rds_subnet_2.id,
  ]

  # DMS creates the instance's network interfaces as dms-vpc-role.
  depends_on = [time_sleep.wait_for_iam]
}

# ===============================================================================
# DMS REPLICATION INSTANCE
# ===============================================================================
# The managed host that runs the migration task: it reads from MySQL and
# writes to PostgreSQL. It is private (no public IP) because both
# databases are reachable inside rds-vpc; only the task's traffic flows
# through it.
# ===============================================================================

resource "aws_dms_replication_instance" "dms_instance" {
  replication_instance_id    = "dms-replication-instance"
  replication_instance_class = "dms.t3.medium"
  engine_version             = "3.6.1"

  # Working storage for task logs and cached changes, in GB
  allocated_storage = 50

  replication_subnet_group_id = aws_dms_replication_subnet_group.dms_subnet_group.id
  vpc_security_group_ids      = [aws_security_group.dms_sg.id]
  publicly_accessible         = false

  # Single-AZ: the lab runs one migration and is torn down afterwards
  multi_az = false

  apply_immediately          = true
  auto_minor_version_upgrade = false

  tags = {
    Name = "dms-replication-instance"
  }
}

# ===============================================================================
# SOURCE ENDPOINT: MYSQL (SAKILA)
# ===============================================================================
# Connection details for the MySQL RDS instance, read from the secret
# 01-rds wrote. Full load needs only read access, so the admin user is
# enough; binary logging would matter only for ongoing replication (CDC).
# ===============================================================================

resource "aws_dms_endpoint" "mysql_source" {
  endpoint_id   = "mysql-source"
  endpoint_type = "source"
  engine_name   = "mysql"

  server_name   = local.mysql.endpoint
  port          = 3306
  database_name = "sakila"
  username      = local.mysql.user
  password      = local.mysql.password

  ssl_mode = "none"

  tags = {
    Name = "mysql-source"
  }
}

# ===============================================================================
# TARGET ENDPOINT: POSTGRESQL
# ===============================================================================
# The sakila database on the PostgreSQL RDS instance, kept apart from the
# default postgres database. DMS can't create databases, so the pgweb host
# creates it empty at boot. RDS for PostgreSQL 15 and later forces SSL
# (rds.force_ssl = 1), so the endpoint requires it.
# ===============================================================================

resource "aws_dms_endpoint" "postgres_target" {
  endpoint_id   = "postgres-target"
  endpoint_type = "target"
  engine_name   = "postgres"

  server_name   = local.postgres.endpoint
  port          = 5432
  database_name = "sakila"
  username      = local.postgres.user
  password      = local.postgres.password

  ssl_mode = "require"

  tags = {
    Name = "postgres-target"
  }
}

# ===============================================================================
# REPLICATION TASK: FULL LOAD OF SAKILA
# ===============================================================================
# Copies every Sakila table once, then stops. Key settings:
#   - DROP_AND_CREATE: DMS builds each target table from the source
#     definition, so the target needs no schema up front, and a re-run
#     starts clean.
#   - Validation: after loading each table, DMS compares source and target
#     row by row and records the result in the table statistics, which
#     validate.sh reads.
#   - Limited LOB mode at 64 KB covers staff.picture (BLOB) and
#     address.location (GEOMETRY); both land as bytea.
#
# Created stopped; apply.sh starts it once the Sakila load on the source has
# finished.
# ===============================================================================

resource "aws_dms_replication_task" "sakila_full_load" {
  replication_task_id      = "sakila-full-load"
  migration_type           = "full-load"
  replication_instance_arn = aws_dms_replication_instance.dms_instance.replication_instance_arn
  source_endpoint_arn      = aws_dms_endpoint.mysql_source.endpoint_arn
  target_endpoint_arn      = aws_dms_endpoint.postgres_target.endpoint_arn

  start_replication_task = false

  # ------------------------------------------------------------------------------
  # TABLE MAPPINGS
  # ------------------------------------------------------------------------------
  # Selects every table in the sakila database. Views, triggers, stored
  # procedures and functions are not tables, so DMS leaves them behind.
  #
  # DMS names the target schema after the source database, which would give
  # sakila.sakila.<table>. The rename puts the tables in the target
  # database's public schema instead, as in a native PostgreSQL database.
  # ------------------------------------------------------------------------------
  table_mappings = jsonencode({
    rules = [
      {
        "rule-type" = "selection"
        "rule-id"   = "1"
        "rule-name" = "include-sakila"
        "object-locator" = {
          "schema-name" = "sakila"
          "table-name"  = "%"
        }
        "rule-action" = "include"
      },
      {
        "rule-type"   = "transformation"
        "rule-id"     = "2"
        "rule-name"   = "sakila-to-public"
        "rule-target" = "schema"
        "object-locator" = {
          "schema-name" = "sakila"
        }
        "rule-action" = "rename"
        "value"       = "public"
      }
    ]
  })

  replication_task_settings = jsonencode({
    TargetMetadata = {
      SupportLobs        = true
      FullLobMode        = false
      LimitedSizeLobMode = true
      LobMaxSize         = 64
    }
    FullLoadSettings = {
      TargetTablePrepMode = "DROP_AND_CREATE"
    }
    ValidationSettings = {
      EnableValidation = true
      ValidationMode   = "ROW_LEVEL"
      ThreadCount      = 5
    }
    Logging = {
      EnableLogging = true
    }
  })

  tags = {
    Name = "sakila-full-load"
  }
}
