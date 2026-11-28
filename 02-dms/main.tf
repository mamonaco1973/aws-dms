# ===============================================================================
# AWS PROVIDER CONFIGURATION (PHASE 2: DMS)
# ===============================================================================
# Phase 2 builds the DMS migration on top of the network and databases from
# 01-rds. It keeps its own local state, so 01-rds must be applied first and
# destroyed last.
# ===============================================================================

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    time = {
      source = "hashicorp/time"
    }
  }
}

provider "aws" {

  # Same region as 01-rds; the lookups below fail anywhere else
  region = "us-east-2"
}
