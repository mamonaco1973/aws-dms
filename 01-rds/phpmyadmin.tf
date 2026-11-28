# ================================================================================
# RESOURCE: aws_instance.phpmyadmin-rds-instance
# ================================================================================
# Purpose:
#   Launches an Ubuntu 26.04 EC2 instance that hosts phpMyAdmin for the
#   MySQL RDS instance (the DMS source) and loads Sakila into it at boot.
#
# Architecture:
#   - phpMyAdmin is served over HTTP on TCP/80 from a public subnet
#   - IAM instance profile grants Systems Manager permissions; apply.sh
#     uses SSM Run Command to wait for the Sakila load to finish
# ================================================================================

resource "aws_instance" "phpmyadmin-rds-instance" {
  # ------------------------------------------------------------------------------
  # AMI AND INSTANCE TYPE
  # ------------------------------------------------------------------------------
  # Uses the latest Ubuntu 26.04 AMI resolved through a data source.
  # The t3.medium instance type provides sufficient resources for
  # phpMyAdmin and lightweight administrative workloads.
  # ------------------------------------------------------------------------------
  ami           = data.aws_ami.ubuntu_ami.id
  instance_type = "t3.medium"

  # ------------------------------------------------------------------------------
  # NETWORKING
  # ------------------------------------------------------------------------------
  # Places the instance in a public subnet with a public IP.
  # Inbound access is controlled by the associated security group.
  # ------------------------------------------------------------------------------
  subnet_id                   = aws_subnet.rds-subnet-1.id
  vpc_security_group_ids      = [aws_security_group.http_sg.id]
  associate_public_ip_address = true

  # ------------------------------------------------------------------------------
  # IAM / SSM ACCESS
  # ------------------------------------------------------------------------------
  # Attaches an IAM instance profile that allows the EC2 instance to
  # register with AWS Systems Manager for secure, agent-based access.
  # ------------------------------------------------------------------------------
  iam_instance_profile = aws_iam_instance_profile.ec2_ssm_profile.name

  # ------------------------------------------------------------------------------
  # USER DATA
  # ------------------------------------------------------------------------------
  # Renders the cloud-init script that installs phpMyAdmin, points it at the
  # MySQL endpoint, and loads the Sakila schema and data. It writes
  # /root/sakila.status ("done" or "failed") when the load ends.
  # ------------------------------------------------------------------------------
  user_data = templatefile("${path.module}/scripts/install-phpmyadmin.sh", {
    DB_ENDPOINT = split(":", aws_db_instance.mysql_rds.endpoint)[0]
    DB_USER     = "admin"
    DB_PASSWORD = random_password.mysql_password.result
    DB_PORT     = 3306
  })

  # ------------------------------------------------------------------------------
  # TAGS
  # ------------------------------------------------------------------------------
  # Identifies the instance for operational visibility and cost tracking.
  # ------------------------------------------------------------------------------
  tags = {
    Name = "phpmyadmin-rds"
  }
}
