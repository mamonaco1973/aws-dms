# ===============================================================================
# SECURITY GROUP FOR THE REPLICATION INSTANCE
# ===============================================================================
# The replication instance only opens outbound connections: to MySQL on
# 3306 and PostgreSQL on 5432. Nothing connects in, so there is no ingress
# rule. rds-sg (01-rds) already admits both ports.
# ===============================================================================

resource "aws_security_group" "dms_sg" {
  name        = "dms-sg"
  description = "DMS replication instance: outbound to the databases only"
  vpc_id      = data.aws_vpc.rds_vpc.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "dms-sg"
  }
}
