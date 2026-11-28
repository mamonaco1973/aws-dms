#!/bin/bash
# ==============================================================================
# FILE: destroy.sh
# ==============================================================================
# ORCHESTRATION SCRIPT: TEARDOWN
# ==============================================================================
# Destroys the lab in reverse order:
#   1) Stop the DMS task if it is running (a running task can't be deleted).
#   2) Destroy 02-dms (its lookups read 01-rds resources, so it goes first)
#      and delete the task log group DMS created outside Terraform.
#   3) Destroy 01-rds.
#
# Notes:
# - No final snapshots; both secrets are deleted immediately.
# ==============================================================================

set -euo pipefail

# AWS_REGION outranks AWS_DEFAULT_REGION in the AWS CLI, so set both; an
# inherited AWS_REGION would otherwise send the CLI calls to another region.
export AWS_REGION="us-east-2"
export AWS_DEFAULT_REGION="us-east-2"

# ==============================================================================
# STEP 1: STOP THE TASK IF IT IS STILL RUNNING
# ==============================================================================
TASK_ARN="$(aws dms describe-replication-tasks \
  --filters "Name=replication-task-id,Values=sakila-full-load" \
  --query "ReplicationTasks[0].ReplicationTaskArn" --output text \
  2>/dev/null || true)"

if [ -n "${TASK_ARN}" ] && [ "${TASK_ARN}" != "None" ]; then
  STATUS="$(aws dms describe-replication-tasks \
    --filters "Name=replication-task-arn,Values=${TASK_ARN}" \
    --query "ReplicationTasks[0].Status" --output text)"
  if [ "${STATUS}" = "running" ] || [ "${STATUS}" = "starting" ]; then
    echo "NOTE: Stopping task sakila-full-load."
    aws dms stop-replication-task --replication-task-arn "${TASK_ARN}" >/dev/null
    aws dms wait replication-task-stopped \
      --filters "Name=replication-task-arn,Values=${TASK_ARN}"
  fi
fi

# ==============================================================================
# STEP 2: DESTROY PHASE 2 (DMS)
# ==============================================================================
echo "NOTE: Destroying the DMS resources."

cd 02-dms
terraform init
terraform destroy -auto-approve
cd ..

# ------------------------------------------------------------------------------
# The task log group is created by DMS on the first run, not by Terraform,
# so destroy leaves it behind. Remove it here.
# ------------------------------------------------------------------------------
aws logs delete-log-group \
  --log-group-name "dms-tasks-dms-replication-instance" 2>/dev/null || true

# ==============================================================================
# STEP 3: DESTROY PHASE 1 (DATABASES AND ADMIN HOSTS)
# ==============================================================================
echo "NOTE: Destroying the RDS instances and admin hosts."

cd 01-rds
terraform init
terraform destroy -auto-approve
cd ..
