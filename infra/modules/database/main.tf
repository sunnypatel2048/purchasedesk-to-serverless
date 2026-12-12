# The target database (ADR-0005): Aurora PostgreSQL Serverless v2, one writer, 0 to 2 capacity units, in the database
# subnets, which have no route to the internet. It pauses when idle and resumes in about 15 seconds.
#
# Only what later phases admit can reach it: the DMS module adds PostgreSQL from the replication instance, and the
# functions (Phase 6) add their own. The schema is applied by scripts/db-migrate.sh through the RDS Data API, which needs no
# network path (ADR-0013). The master password is created and kept by RDS in Secrets Manager, so it is never in
# Terraform state; the functions will sign in with IAM database authentication.

resource "aws_db_subnet_group" "this" {
  name        = var.name
  description = "Aurora: the database subnets (no route to the internet)"
  subnet_ids  = var.subnet_ids

  tags = { Name = var.name }
}

# No rules here on purpose (Terraform also removes the default allow-all egress). The DMS module adds ingress from
# the replication instance; Phase 6 adds the functions.
resource "aws_security_group" "database" {
  name        = "${var.name}-database"
  description = "Aurora: PostgreSQL from DMS and the functions only (rules added by later phases)"
  vpc_id      = var.vpc_id

  tags = { Name = "${var.name}-database" }
}

resource "aws_rds_cluster" "this" {
  #checkov:skip=CKV_AWS_139:Each session destroys the cluster (make down); its data is a copy of the legacy database
  #checkov:skip=CKV_AWS_327:The AWS managed key is enough for a demo; production would use a customer managed KMS key
  #checkov:skip=CKV_AWS_324:No log exports: each creates a log group that outlives make down; production would export them
  #checkov:skip=CKV2_AWS_27:No query logging in a demo (see CKV_AWS_324)
  #checkov:skip=CKV2_AWS_8:No AWS Backup plan: the data is re-copied from SQL Server each session; production would have one
  cluster_identifier = var.name
  engine             = "aurora-postgresql"
  engine_mode        = "provisioned" # Serverless v2 is the provisioned mode with db.serverless instances
  engine_version     = var.engine_version
  database_name      = var.database_name

  master_username                     = var.master_username
  manage_master_user_password         = true # RDS creates the password in Secrets Manager and rotates it
  iam_database_authentication_enabled = true # how the functions sign in (Phase 6)
  enable_http_endpoint                = true # the RDS Data API, for schema migrations and checks (ADR-0013)

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.database.id]
  storage_encrypted      = true

  serverlessv2_scaling_configuration {
    min_capacity             = 0 # pause when idle
    max_capacity             = var.max_capacity
    seconds_until_auto_pause = var.seconds_until_auto_pause
  }

  # Made and destroyed every session: no final snapshot, one day of backups (the least Aurora keeps), and they go
  # with the cluster.
  backup_retention_period  = 1
  skip_final_snapshot      = true
  delete_automated_backups = true
  deletion_protection      = false
  copy_tags_to_snapshot    = true
  apply_immediately        = true
}

resource "aws_rds_cluster_instance" "writer" {
  #checkov:skip=CKV_AWS_226:Minor versions are pinned in Terraform and upgraded on purpose, not automatically
  #checkov:skip=CKV_AWS_353:No Performance Insights in a demo
  #checkov:skip=CKV_AWS_354:No Performance Insights, so nothing to encrypt
  #checkov:skip=CKV_AWS_118:No enhanced monitoring in a demo; the CloudWatch metrics are enough
  identifier         = "${var.name}-writer"
  cluster_identifier = aws_rds_cluster.this.id
  instance_class     = "db.serverless"
  engine             = aws_rds_cluster.this.engine
  engine_version     = aws_rds_cluster.this.engine_version

  publicly_accessible        = false
  auto_minor_version_upgrade = false
  apply_immediately          = true
}
