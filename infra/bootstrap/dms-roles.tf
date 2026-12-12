# The two account-wide roles AWS DMS needs before it can create a replication instance (Phase 5.3, ADR-0014). Their
# names are fixed by AWS, so there is one of each per account; they cost nothing and live here, not in the platform
# layer, because a role created moments before the instance often fails IAM's propagation delay.
#
#   dms-vpc-role               lets DMS manage the replication instance's network interfaces in the VPC
#   dms-cloudwatch-logs-role   lets DMS write task logs to CloudWatch
#
# If another project in this account ever needs DMS, it must use these and not create its own.
data "aws_partition" "current" {}

data "aws_iam_policy_document" "dms_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["dms.amazonaws.com"]
    }

    # Confused-deputy protection: only DMS acting for this account.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "dms" {
  for_each = {
    "dms-vpc-role"             = "AmazonDMSVPCManagementRole"
    "dms-cloudwatch-logs-role" = "AmazonDMSCloudWatchLogsRole"
  }

  name               = each.key
  description        = "AWS DMS service role (fixed name required by DMS), with the AWS managed ${each.value} policy."
  assume_role_policy = data.aws_iam_policy_document.dms_trust.json
}

resource "aws_iam_role_policy_attachment" "dms" {
  for_each = {
    "dms-vpc-role"             = "AmazonDMSVPCManagementRole"
    "dms-cloudwatch-logs-role" = "AmazonDMSCloudWatchLogsRole"
  }

  role       = aws_iam_role.dms[each.key].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/${each.value}"
}
