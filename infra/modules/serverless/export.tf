# The nightly export (Phase 7.4): EventBridge Scheduler runs the export function at 01:30 UTC, and the function writes
# yesterday's approved orders to S3 as the legacy CSV. Replaces the Windows Scheduled Task and the D: drive, so
# nothing depends on one server's clock or disk (assessment, F8).
#
#   s3://<project>-exports-<account>-<region>/approved-orders/approved-orders-yyyyMMdd.csv
#
# The function itself is in main.tf with the others: its role, database user (export_read), log group and live alias.

# ---------------------------------------------------------------- the bucket

resource "aws_s3_bucket" "exports" {
  #checkov:skip=CKV_AWS_145:SSE-S3 at no cost instead of a customer-managed KMS key
  #checkov:skip=CKV_AWS_18:Access logs need a second bucket; CloudTrail records configuration changes
  #checkov:skip=CKV_AWS_144:Versioning covers overwrites and deletion; the project runs in one region
  #checkov:skip=CKV2_AWS_62:Nothing consumes the files yet; the consumer would subscribe to new objects
  # Globally unique: the account ID and region, worked out at apply time (never written in the repo).
  bucket = "${var.name}-exports-${local.account_id}-${var.region}"

  # Part of the platform layer: make down deletes it with every export in it, as it deletes the database.
  force_destroy = true
}

# A rerun overwrites the day's file, as the legacy program did; the previous version stays recoverable for 30 days.
resource "aws_s3_bucket_versioning" "exports" {
  bucket = aws_s3_bucket.exports.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "exports" {
  bucket = aws_s3_bucket.exports.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "exports" {
  bucket                  = aws_s3_bucket.exports.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "exports" {
  bucket = aws_s3_bucket.exports.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "exports" {
  bucket = aws_s3_bucket.exports.id

  rule {
    id     = "expire-overwritten-exports"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }

  rule {
    id     = "abort-incomplete-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.exports]
}

data "aws_iam_policy_document" "exports_tls_only" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.exports.arn,
      "${aws_s3_bucket.exports.arn}/*",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "exports" {
  bucket = aws_s3_bucket.exports.id
  policy = data.aws_iam_policy_document.exports_tls_only.json

  depends_on = [aws_s3_bucket_public_access_block.exports]
}

# The export function may write the day's file, and nothing else: no reads, no deletes, no other prefix.
data "aws_iam_policy_document" "export_write" {
  statement {
    sid       = "WriteTheDaysFile"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.exports.arn}/approved-orders/*"]
  }
}

resource "aws_iam_role_policy" "export_write" {
  name   = "export-write"
  role   = aws_iam_role.function["export"].id
  policy = data.aws_iam_policy_document.export_write.json
}

# ---------------------------------------------------------------- the schedule

data "aws_iam_policy_document" "scheduler_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "export_schedule" {
  name               = "${var.name}-export-schedule"
  description        = "EventBridge Scheduler: invoke the export function's live alias, and nothing else"
  assume_role_policy = data.aws_iam_policy_document.scheduler_trust.json
}

data "aws_iam_policy_document" "export_schedule" {
  statement {
    sid       = "InvokeTheExport"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_alias.live["export"].arn]
  }
}

resource "aws_iam_role_policy" "export_schedule" {
  name   = "invoke-export"
  role   = aws_iam_role.export_schedule.id
  policy = data.aws_iam_policy_document.export_schedule.json
}

# 01:30 UTC every day, as the legacy task ran at 01:30 on a UTC server. The time zone is written out, so the schedule
# never follows a local clock. {} means "yesterday" to the function. Scheduler invokes it asynchronously: it retries
# a failed delivery twice, Lambda retries a failed export twice, and a rerun overwrites the same file.
resource "aws_scheduler_schedule" "export" {
  #checkov:skip=CKV_AWS_297:The schedule holds no secrets ({} as input); the AWS owned key encrypts it
  name        = "${var.name}-nightly-export"
  description = "Yesterday's approved orders to S3 (replaces the legacy Scheduled Task)"

  schedule_expression          = "cron(30 1 * * ? *)"
  schedule_expression_timezone = "UTC"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_alias.live["export"].arn
    role_arn = aws_iam_role.export_schedule.arn
    input    = "{}"

    retry_policy {
      maximum_retry_attempts       = 2
      maximum_event_age_in_seconds = 3600
    }
  }
}
