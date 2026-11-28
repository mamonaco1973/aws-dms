#!/bin/bash
# ==============================================================================
# FILE: validate.sh
# ==============================================================================
# Waits for phpMyAdmin and pgweb to answer, then prints:
#   - both URLs and the sign-in fields for each (passwords read back from
#     Secrets Manager, which stays the source of truth)
#   - the DMS task status and, per table, the rows loaded and the result
#     of DMS data validation
#
# Exits non-zero if any Sakila table is missing or failed validation.
# ==============================================================================

set -euo pipefail

# AWS_REGION outranks AWS_DEFAULT_REGION in the AWS CLI, so set both; an
# inherited AWS_REGION would otherwise send the CLI calls to another region.
export AWS_REGION="us-east-2"
export AWS_DEFAULT_REGION="us-east-2"

# ==============================================================================
# CONFIGURATION
# ==============================================================================
TASK_ID="sakila-full-load"
EXPECTED_TABLES=16
MAX_ATTEMPTS=30
SLEEP_SECONDS=20

# ==============================================================================
# HELPERS
# ==============================================================================

# public_dns NAME: public DNS name of the running instance tagged NAME.
public_dns() {
  aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$1" "Name=instance-state-name,Values=running" \
    --query "Reservations[0].Instances[0].PublicDnsName" --output text
}

# wait_for_url NAME URL: retry until the URL answers over HTTP.
wait_for_url() {
  local attempt=1
  until curl -sSf -o /dev/null "$2" 2>/dev/null; do
    if [ "${attempt}" -ge "${MAX_ATTEMPTS}" ]; then
      echo "ERROR: $1 did not answer at $2."
      exit 1
    fi
    echo "NOTE: $1 not reachable yet. Retry ${attempt}/${MAX_ATTEMPTS}."
    sleep "${SLEEP_SECONDS}"
    attempt=$((attempt + 1))
  done
}

# secret NAME: prints "<user> <password> <endpoint>" from a credentials secret.
secret() {
  aws secretsmanager get-secret-value --secret-id "$1" \
    --query SecretString --output text \
    | jq -r '"\(.user) \(.password) \(.endpoint)"'
}

# ==============================================================================
# RESOLVE AND WAIT FOR THE ADMIN UIS
# ==============================================================================
PMA_DNS="$(public_dns phpmyadmin-rds)"
PGWEB_DNS="$(public_dns pgweb-deployment)"

if [ -z "${PMA_DNS}" ] || [ "${PMA_DNS}" = "None" ] ||
   [ -z "${PGWEB_DNS}" ] || [ "${PGWEB_DNS}" = "None" ]; then
  echo "ERROR: Could not resolve the phpMyAdmin or pgweb host."
  exit 1
fi

PMA_URL="http://${PMA_DNS}/phpmyadmin/"
PGWEB_URL="http://${PGWEB_DNS}/"

wait_for_url "phpMyAdmin" "${PMA_URL}"
wait_for_url "pgweb" "${PGWEB_URL}"

read -r MY_USER MY_PASSWORD MY_HOST <<<"$(secret mysql-credentials)"
read -r PG_USER PG_PASSWORD PG_HOST <<<"$(secret postgres-credentials)"

# ==============================================================================
# DMS TASK AND TABLE STATISTICS
# ==============================================================================
TASK_ARN="$(aws dms describe-replication-tasks \
  --filters "Name=replication-task-id,Values=${TASK_ID}" \
  --query "ReplicationTasks[0].ReplicationTaskArn" --output text)"

TASK_STATUS="$(aws dms describe-replication-tasks \
  --filters "Name=replication-task-arn,Values=${TASK_ARN}" \
  --query "ReplicationTasks[0].[Status,StopReason]" --output text \
  | tr '\t' ' ')"

STATS="$(aws dms describe-table-statistics \
  --replication-task-arn "${TASK_ARN}" --output json)"

# ==============================================================================
# OUTPUT SUMMARY
# ==============================================================================
echo ""
echo "========================================================================="
echo "BUILD VALIDATION RESULTS"
echo "========================================================================="
echo ""
echo "SOURCE: MySQL (phpMyAdmin)"
printf "%-24s %s\n" "NOTE: phpMyAdmin URL:" "${PMA_URL}"
printf "%-24s %s\n" "NOTE: Host:"           "${MY_HOST}"
printf "%-24s %s\n" "NOTE: Database:"       "sakila"
printf "%-24s %s\n" "NOTE: Username:"       "${MY_USER}"
printf "%-24s %s\n" "NOTE: Password:"       "${MY_PASSWORD}"
echo ""
echo "TARGET: PostgreSQL (pgweb)"
printf "%-24s %s\n" "NOTE: pgweb URL:"      "${PGWEB_URL}"
printf "%-24s %s\n" "NOTE: Host:"           "${PG_HOST}"
printf "%-24s %s\n" "NOTE: Port:"           "5432"
printf "%-24s %s\n" "NOTE: Database:"       "postgres (schema sakila)"
printf "%-24s %s\n" "NOTE: Username:"       "${PG_USER}"
printf "%-24s %s\n" "NOTE: Password:"       "${PG_PASSWORD}"
printf "%-24s %s\n" "NOTE: SSL mode:"       "require"
echo ""
printf "%-24s %s\n" "NOTE: DMS task:"       "${TASK_ID}: ${TASK_STATUS}"
echo ""
printf "  %-16s %10s  %-16s %s\n" "TABLE" "ROWS" "LOAD" "VALIDATION"
echo "${STATS}" | jq -r '.TableStatistics | sort_by(.TableName)[]
  | [.TableName, (.FullLoadRows|tostring), .TableState, .ValidationState]
  | @tsv' \
  | while IFS=$'\t' read -r t rows state val; do
      printf "  %-16s %10s  %-16s %s\n" "$t" "$rows" "$state" "$val"
    done
echo ""

# ==============================================================================
# PASS / FAIL
# ==============================================================================
LOADED="$(echo "${STATS}" | jq '[.TableStatistics[]
  | select(.TableState == "Table completed")] | length')"
BAD="$(echo "${STATS}" | jq -r '[.TableStatistics[]
  | select(.ValidationState != "Validated") | .TableName] | join(", ")')"

if [ "${LOADED}" -ne "${EXPECTED_TABLES}" ]; then
  echo "ERROR: ${LOADED} of ${EXPECTED_TABLES} Sakila tables loaded."
  exit 1
fi

if [ -n "${BAD}" ]; then
  echo "WARNING: Not validated: ${BAD}"
  exit 1
fi

echo "NOTE: All ${EXPECTED_TABLES} tables loaded and validated."
