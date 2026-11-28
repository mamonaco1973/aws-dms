# ==============================================================================
# FETCH UBUNTU 26.04 AMI (PGWEB AND PHPMYADMIN HOSTS)
# ==============================================================================
# Retrieves the Canonical-published Ubuntu 26.04 AMI ID from AWS Systems
# Manager Parameter Store. Both admin hosts (pgweb and phpMyAdmin) use it.
# ==============================================================================

data "aws_ssm_parameter" "ubuntu_26_04" {
  name = "/aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

# ==============================================================================
# RESOLVE UBUNTU AMI METADATA
# ==============================================================================
# Resolves the full AMI object using the ID returned from SSM.
#
# Notes:
# - Owner is restricted to Canonical to prevent spoofed AMIs.
# - most_recent is enabled as a safety guard if duplicates exist.
# ==============================================================================

data "aws_ami" "ubuntu_ami" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "image-id"
    values = [data.aws_ssm_parameter.ubuntu_26_04.value]
  }
}

# ==============================================================================
# RESOURCE: PGWEB EC2 INSTANCE
# ==============================================================================
# Purpose:
#   Hosts pgweb, a lightweight web UI for interacting with PostgreSQL.
#
# Architecture:
#   - Connects to the PostgreSQL RDS instance, the DMS migration target.
#   - Creates the sakila database there at boot, so it waits for RDS.
#   - Intended for administrative and demo use only.
#   - Access may be restricted via security groups or SSM.
# ==============================================================================

resource "aws_instance" "pgweb-instance" {

  # ----------------------------------------------------------------------------
  # AMI AND INSTANCE TYPE
  # ----------------------------------------------------------------------------
  # Uses the latest Ubuntu 26.04 AMI resolved via SSM.
  # Instance size is suitable for pgweb and light admin workloads.
  # ----------------------------------------------------------------------------
  ami           = data.aws_ami.ubuntu_ami.id
  instance_type = "t3.medium"

  # ----------------------------------------------------------------------------
  # NETWORKING
  # ----------------------------------------------------------------------------
  # Places the instance in the RDS VPC subnet.
  # Inbound access is governed by the attached security group.
  # ----------------------------------------------------------------------------
  subnet_id                   = aws_subnet.rds-subnet-1.id
  vpc_security_group_ids      = [aws_security_group.http_sg.id]
  associate_public_ip_address = true

  # ----------------------------------------------------------------------------
  # IAM / SSM ACCESS
  # ----------------------------------------------------------------------------
  # Attaches an IAM role that allows registration with AWS Systems Manager
  # for secure, agent-based access if required.
  # ----------------------------------------------------------------------------
  iam_instance_profile = aws_iam_instance_profile.ec2_ssm_profile.name

  # ----------------------------------------------------------------------------
  # USER DATA
  # ----------------------------------------------------------------------------
  # Cloud-init script that installs pgweb as a systemd service and creates
  # the empty sakila database that DMS loads into. pgweb starts
  # unconnected; you sign in to the PostgreSQL target from its login form.
  # ----------------------------------------------------------------------------
  user_data = templatefile("${path.module}/scripts/install_pgweb.sh", {
    DB_ENDPOINT = aws_db_instance.postgres_rds.address
    DB_USER     = "postgres"
    DB_PASSWORD = random_password.postgres_password.result
  })

  # ----------------------------------------------------------------------------
  # TAGS
  # ----------------------------------------------------------------------------
  # Identifies the pgweb instance for operations and cost tracking.
  # ----------------------------------------------------------------------------
  tags = {
    Name = "pgweb-deployment"
  }
}
