# ===============================================================================
# DMS SERVICE ROLES
# ===============================================================================
# DMS looks these two roles up by their fixed names; they can't be renamed.
#   - dms-vpc-role: lets DMS create the replication instance's network
#     interfaces in the VPC. The subnet group can't be created without it.
#   - dms-cloudwatch-logs-role: lets the task write its log to CloudWatch.
#
# Both are account-wide. If another stack in this account already created
# them, import them or delete this file before applying.
# ===============================================================================

data "aws_iam_policy_document" "dms_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["dms.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "dms_vpc_role" {
  name               = "dms-vpc-role"
  assume_role_policy = data.aws_iam_policy_document.dms_assume_role.json
}

resource "aws_iam_role_policy_attachment" "dms_vpc_role" {
  role       = aws_iam_role.dms_vpc_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonDMSVPCManagementRole"
}

resource "aws_iam_role" "dms_cloudwatch_logs_role" {
  name               = "dms-cloudwatch-logs-role"
  assume_role_policy = data.aws_iam_policy_document.dms_assume_role.json
}

resource "aws_iam_role_policy_attachment" "dms_cloudwatch_logs_role" {
  role       = aws_iam_role.dms_cloudwatch_logs_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonDMSCloudWatchLogsRole"
}

# ------------------------------------------------------------------------------
# IAM PROPAGATION WAIT
# ------------------------------------------------------------------------------
# New roles take a few seconds to become visible to DMS. Without this pause
# the subnet group create can fail with "dms-vpc-role is not configured
# properly".
# ------------------------------------------------------------------------------

resource "time_sleep" "wait_for_iam" {
  create_duration = "30s"

  depends_on = [
    aws_iam_role_policy_attachment.dms_vpc_role,
    aws_iam_role_policy_attachment.dms_cloudwatch_logs_role,
  ]
}
