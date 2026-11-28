# ===============================================================================
# SECURITY GROUP FOR THE DATABASES (PORTS 3306 AND 5432)
# ===============================================================================
# Shared by both RDS instances. MySQL listens on 3306 and PostgreSQL on 5432;
# the DMS replication instance reaches each from inside the VPC.
# ===============================================================================

resource "aws_security_group" "rds_sg" {

  # Name of the security group
  name = "rds-sg"

  # Description of allowed traffic
  description = "Allow MySQL and PostgreSQL inbound access and all outbound traffic"

  # Associate the security group with the RDS VPC
  vpc_id = aws_vpc.rds-vpc.id

  # -----------------------------------------------------------------------------
  # INBOUND RULES
  # -----------------------------------------------------------------------------

  # Allow MySQL traffic on TCP port 3306.
  ingress {
    from_port = 3306
    to_port   = 3306
    protocol  = "tcp"

    # Open to all IPv4 addresses (unsafe for production).
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Allow PostgreSQL traffic from any IPv4 address
  ingress {
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # -----------------------------------------------------------------------------
  # OUTBOUND RULES
  # -----------------------------------------------------------------------------

  # Allow all outbound traffic
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "rds-sg"
  }
}

# --------------------------------------------------------------------------------
# RESOURCE: aws_security_group.http_sg
# --------------------------------------------------------------------------------
# Description:
#   Security group for a web-facing component that serves HTTP traffic
#   on TCP port 80 (e.g., EC2, ALB, or containerized web service).
#
# Security:
#   Public HTTP access is acceptable only when paired with proper
#   hardening, authentication, and patching.
# --------------------------------------------------------------------------------
resource "aws_security_group" "http_sg" {
  name        = "http-sg"
  description = "Allow HTTP (80) inbound traffic and unrestricted egress."
  vpc_id      = aws_vpc.rds-vpc.id

  # ------------------------------------------------------------------------------
  # INGRESS: HTTP (TCP/80)
  # ------------------------------------------------------------------------------
  # Allows inbound HTTP traffic from any IPv4 address.
  # ------------------------------------------------------------------------------
  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # ------------------------------------------------------------------------------
  # EGRESS: All traffic
  # ------------------------------------------------------------------------------
  # Allows outbound access to backend services such as RDS or external APIs.
  # ------------------------------------------------------------------------------
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "http-sg"
  }
}