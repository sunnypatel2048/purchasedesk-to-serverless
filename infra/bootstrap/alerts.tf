# Alarm notifications. Lives in the bootstrap layer because an email subscription must be confirmed by clicking a
# link: in the ephemeral platform layer it would need confirming again after every `make up`.
#
# Not KMS-encrypted: CloudWatch alarms cannot publish to a topic encrypted with the AWS-managed aws/sns key, and a
# customer-managed key costs about $1/month. Alarm messages contain nothing sensitive.
#
# No budget here: the AWS account's budget alerts already exist in another project's bootstrap layer and cover
# this project's spend too.
resource "aws_sns_topic" "alerts" {
  #checkov:skip=CKV_AWS_26:CloudWatch alarms cannot publish to an aws/sns-encrypted topic; alarm messages are not sensitive
  name = "${var.project}-alerts"
}

# AWS emails a confirmation link; the subscription stays "pending" until it is clicked.
resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alerts_email
}

# Who may publish: this project's CloudWatch alarms and EventBridge rules, in this account. EventBridge needs this to
# deliver at all; the default policy is replaced, and people in the account keep their access through IAM.
data "aws_iam_policy_document" "alerts" {
  statement {
    sid       = "ProjectAlarms"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${data.aws_partition.current.partition}:cloudwatch:${var.region}:${data.aws_caller_identity.current.account_id}:alarm:${var.project}-*"]
    }
  }

  statement {
    sid       = "ProjectEventRules"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${data.aws_partition.current.partition}:events:${var.region}:${data.aws_caller_identity.current.account_id}:rule/${var.project}-*"]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts.json
}
