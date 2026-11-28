# ===============================================================================
# PHASE 1 LOOKUPS
# ===============================================================================
# Finds the resources 01-rds created by name, so the two phases share no
# Terraform state: the VPC and subnets the replication instance joins, and
# the two credential secrets the endpoints read.
# ===============================================================================

data "aws_vpc" "rds_vpc" {
  filter {
    name   = "tag:Name"
    values = ["rds-vpc"]
  }
}

data "aws_subnet" "rds_subnet_1" {
  filter {
    name   = "tag:Name"
    values = ["rds-subnet-1"]
  }
  vpc_id = data.aws_vpc.rds_vpc.id
}

data "aws_subnet" "rds_subnet_2" {
  filter {
    name   = "tag:Name"
    values = ["rds-subnet-2"]
  }
  vpc_id = data.aws_vpc.rds_vpc.id
}

# ------------------------------------------------------------------------------
# DATABASE CREDENTIALS
# ------------------------------------------------------------------------------
# Each secret is JSON {user, password, endpoint}, written by 01-rds.
# ------------------------------------------------------------------------------

data "aws_secretsmanager_secret_version" "mysql" {
  secret_id = "mysql-credentials"
}

data "aws_secretsmanager_secret_version" "postgres" {
  secret_id = "postgres-credentials"
}

locals {
  mysql    = jsondecode(data.aws_secretsmanager_secret_version.mysql.secret_string)
  postgres = jsondecode(data.aws_secretsmanager_secret_version.postgres.secret_string)
}
