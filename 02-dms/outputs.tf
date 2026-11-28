# ===============================================================================
# OUTPUTS
# ===============================================================================
# apply.sh uses these to test the endpoints and start the task.
# ===============================================================================

output "replication_instance_arn" {
  value = aws_dms_replication_instance.dms_instance.replication_instance_arn
}

output "source_endpoint_arn" {
  value = aws_dms_endpoint.mysql_source.endpoint_arn
}

output "target_endpoint_arn" {
  value = aws_dms_endpoint.postgres_target.endpoint_arn
}

output "replication_task_arn" {
  value = aws_dms_replication_task.sakila_full_load.replication_task_arn
}
