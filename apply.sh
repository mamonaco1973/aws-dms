#!/bin/bash
# ==============================================================================
# FILE: apply.sh
# ==============================================================================
# ORCHESTRATION SCRIPT: BUILD THE LAB AND RUN THE MIGRATION
# ==============================================================================
# High-level flow:
#   1) Validate local prerequisites.
#   2) Phase 1 (01-rds): VPC, MySQL and PostgreSQL RDS, secrets, and the
#      phpMyAdmin and pgweb hosts.
#   3) Wait for the phpMyAdmin host to finish loading Sakila into MySQL.
#   4) Phase 2 (02-dms): replication instance, endpoints and the task.
#   5) Test both endpoints, run the full-load task and wait for it to end.
#   6) Run validate.sh.
#
# Re-running is safe: Terraform converges, and a task that has already run
# is restarted with reload-target, which drops and reloads every table.
# ==============================================================================

set -euo pipefail

# ==============================================================================
# STEP 0: ENVIRONMENT VALIDATION
# ==============================================================================
./check_env.sh

# AWS_REGION outranks AWS_DEFAULT_REGION in the AWS CLI, so set both; an
# inherited AWS_REGION would otherwise send the CLI calls to another region.
export AWS_REGION="us-east-2"
export AWS_DEFAULT_REGION="us-east-2"

# ==============================================================================
# STEP 1: PHASE 1 - DATABASES AND ADMIN HOSTS
# ==============================================================================
echo "NOTE: Building the RDS instances and admin hosts."

cd 01-rds
terraform init
terraform apply -auto-approve
cd ..

# ==============================================================================
# STEP 2: WAIT FOR THE SAKILA LOAD ON THE SOURCE
# ==============================================================================
# The phpMyAdmin host loads Sakila from its user data and writes
# /root/sakila.status when done. The task must not start before that, or
# DMS would copy a half-loaded database. The file is read over SSM Run
# Command, since nothing else on the host is reachable from here.
# ==============================================================================
echo "NOTE: Waiting for the Sakila load on the MySQL source."

# Tag filters on describe-instances can miss an instance for a short while
# after launch, so the lookup retries.
PMA_ID="None"
for i in $(seq 1 12); do
  PMA_ID="$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=phpmyadmin-rds" \
              "Name=instance-state-name,Values=pending,running" \
    --query "Reservations[0].Instances[0].InstanceId" --output text)"
  [ -n "${PMA_ID}" ] && [ "${PMA_ID}" != "None" ] && break
  sleep 10
done

if [ -z "${PMA_ID}" ] || [ "${PMA_ID}" = "None" ]; then
  echo "ERROR: phpmyadmin-rds instance not found."
  exit 1
fi

# ------------------------------------------------------------------------------
# The SSM agent must register before Run Command can reach the host.
# ------------------------------------------------------------------------------
for i in $(seq 1 40); do
  PING="$(aws ssm describe-instance-information \
    --filters "Key=InstanceIds,Values=${PMA_ID}" \
    --query "InstanceInformationList[0].PingStatus" --output text)"
  [ "${PING}" = "Online" ] && break
  echo "NOTE: SSM agent on ${PMA_ID} not online yet (${i}/40)."
  sleep 15
done

if [ "${PING}" != "Online" ]; then
  echo "ERROR: SSM agent on ${PMA_ID} never came online."
  exit 1
fi

# ------------------------------------------------------------------------------
# Poll the status file: "done", "failed", or missing while still loading.
# ------------------------------------------------------------------------------
read_status() {
  local cmd_id
  cmd_id="$(aws ssm send-command \
    --instance-ids "${PMA_ID}" \
    --document-name "AWS-RunShellScript" \
    --parameters 'commands=["cat /root/sakila.status 2>/dev/null || echo pending"]' \
    --query "Command.CommandId" --output text)"
  sleep 5
  aws ssm get-command-invocation \
    --command-id "${cmd_id}" --instance-id "${PMA_ID}" \
    --query "StandardOutputContent" --output text 2>/dev/null \
    | tr -d '[:space:]' || true
}

SAKILA_STATUS="pending"
for i in $(seq 1 60); do
  SAKILA_STATUS="$(read_status)"
  case "${SAKILA_STATUS}" in
    done)   echo "NOTE: Sakila is loaded on the source."; break ;;
    failed) echo "ERROR: Sakila load failed. See /root/userdata.log on" \
                 "${PMA_ID} (aws ssm start-session --target ${PMA_ID})."
            exit 1 ;;
  esac
  echo "NOTE: Sakila load still running (${i}/60)."
  sleep 25
done

if [ "${SAKILA_STATUS}" != "done" ]; then
  echo "ERROR: Timed out waiting for the Sakila load."
  exit 1
fi

# ==============================================================================
# STEP 3: PHASE 2 - DMS
# ==============================================================================
echo "NOTE: Building the DMS replication instance, endpoints and task."

cd 02-dms
terraform init
terraform apply -auto-approve

INSTANCE_ARN="$(terraform output -raw replication_instance_arn)"
SOURCE_ARN="$(terraform output -raw source_endpoint_arn)"
TARGET_ARN="$(terraform output -raw target_endpoint_arn)"
TASK_ARN="$(terraform output -raw replication_task_arn)"
cd ..

# ==============================================================================
# STEP 4: TEST BOTH ENDPOINTS FROM THE REPLICATION INSTANCE
# ==============================================================================
# A failed test names the real problem (network, credentials, SSL) up
# front, instead of a task that fails with a generic error later.
# ==============================================================================
for ep in "${SOURCE_ARN}" "${TARGET_ARN}"; do
  echo "NOTE: Testing endpoint ${ep##*:}."
  aws dms test-connection \
    --replication-instance-arn "${INSTANCE_ARN}" \
    --endpoint-arn "${ep}" >/dev/null

  for i in $(seq 1 40); do
    CONN="$(aws dms describe-connections \
      --filters "Name=endpoint-arn,Values=${ep}" \
                "Name=replication-instance-arn,Values=${INSTANCE_ARN}" \
      --query "Connections[0].[Status,LastFailureMessage]" --output text)"
    case "${CONN%%$'\t'*}" in
      successful) echo "NOTE: Connection successful."; break ;;
      failed)     echo "ERROR: Connection test failed: ${CONN#*$'\t'}"
                  exit 1 ;;
    esac
    sleep 10
  done

  if [ "${CONN%%$'\t'*}" != "successful" ]; then
    echo "ERROR: Connection test did not finish."
    exit 1
  fi
done

# ==============================================================================
# STEP 5: RUN THE FULL-LOAD TASK
# ==============================================================================
# A new task is "ready" and gets start-replication. A task that already ran
# is "stopped" or "failed" and gets reload-target, which redoes the whole
# load.
# ==============================================================================
task_field() {
  aws dms describe-replication-tasks \
    --filters "Name=replication-task-arn,Values=${TASK_ARN}" \
    --query "ReplicationTasks[0].$1" --output text
}

TASK_STATUS="$(task_field Status)"
case "${TASK_STATUS}" in
  ready)          START_TYPE="start-replication" ;;
  stopped|failed) START_TYPE="reload-target" ;;
  *)              START_TYPE="" ;;
esac

if [ -n "${START_TYPE}" ]; then
  echo "NOTE: Starting the task (${START_TYPE})."
  aws dms start-replication-task \
    --replication-task-arn "${TASK_ARN}" \
    --start-replication-task-type "${START_TYPE}" >/dev/null
else
  echo "NOTE: Task is already ${TASK_STATUS}; waiting for it."
fi

# ------------------------------------------------------------------------------
# A full-load task with validation stops by itself once every table is
# loaded and validated.
# ------------------------------------------------------------------------------
sleep 15
for i in $(seq 1 80); do
  TASK_STATUS="$(task_field Status)"
  PCT="$(task_field ReplicationTaskStats.FullLoadProgressPercent)"
  case "${TASK_STATUS}" in
    stopped) break ;;
    failed)  echo "ERROR: Task failed: $(task_field LastFailureMessage)"
             exit 1 ;;
  esac
  echo "NOTE: Task ${TASK_STATUS}, full load ${PCT}% (${i}/80)."
  sleep 30
done

if [ "${TASK_STATUS}" != "stopped" ]; then
  echo "ERROR: Task did not finish in time (status: ${TASK_STATUS})."
  exit 1
fi

echo "NOTE: Task stopped: $(task_field StopReason)"

# ==============================================================================
# STEP 6: POST-DEPLOYMENT VALIDATION
# ==============================================================================
./validate.sh
