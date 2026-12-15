# The legacy server (ADR-0012): one Windows instance from the Packer image (ADR-0008), configured by a Systems Manager
# association that runs boot.ps1. Terraform waits for that script to succeed, so `terraform apply` finishing means the
# server answers on port 80. No public address, no RDP or WinRM: administration is through Systems Manager.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

# The newest image this project built (`make image` keeps only one).
data "aws_ami" "legacy" {
  owners      = ["self"]
  most_recent = true

  filter {
    name   = "tag:Project"
    values = [var.name]
  }

  filter {
    name   = "tag:Layer"
    values = ["image"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}

# CloudFront's origin-facing addresses: the only source the VPC origin (4.3) uses.
data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

locals {
  parameter_arn_prefix = "arn:${data.aws_partition.current.partition}:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter"
  # The only parameters the server may read: the API key, and the dms login's password (Phase 5.2).
  secret_parameter_arns = [
    "${local.parameter_arn_prefix}${var.api_key_parameter}",
    "${local.parameter_arn_prefix}${var.dms_password_parameter}",
  ]

  boot_script = templatefile("${path.module}/boot.ps1.tftpl", {
    region                 = var.region
    bucket                 = var.artifact_bucket
    commit                 = var.release_commit
    files_json             = jsonencode(var.release_files)
    api_key_parameter      = var.api_key_parameter
    dms_password_parameter = var.dms_password_parameter
    sql_max_memory_mb      = var.sql_max_memory_mb
  })
}

# ---------------------------------------------------------------- network access

resource "aws_security_group" "legacy" {
  name        = "${var.name}-legacy"
  description = "Legacy server: HTTP from CloudFront only; HTTPS out to the VPC endpoints"
  vpc_id      = var.vpc_id

  tags = { Name = "${var.name}-legacy" }
}

resource "aws_vpc_security_group_ingress_rule" "http_from_cloudfront" {
  #checkov:skip=CKV_AWS_260:The source is CloudFront's managed prefix list, not 0.0.0.0/0; the check cannot see prefix lists
  security_group_id = aws_security_group.legacy.id
  description       = "HTTP from CloudFront origin-facing servers (the VPC origin)" # EC2 rejects apostrophes here
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront.id
}

resource "aws_vpc_security_group_egress_rule" "https_to_endpoints" {
  security_group_id = aws_security_group.legacy.id
  description       = "HTTPS to the interface endpoints (Systems Manager)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = var.vpc_cidr
}

resource "aws_vpc_security_group_egress_rule" "https_to_s3" {
  security_group_id = aws_security_group.legacy.id
  description       = "HTTPS to S3 through the gateway endpoint (the release)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = var.s3_prefix_list_id
}

# ---------------------------------------------------------------- identity

data "aws_iam_policy_document" "assume_ec2" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "legacy" {
  name                 = "${var.name}-legacy"
  description          = "Legacy server: Systems Manager, its release, and the API key parameter"
  assume_role_policy   = data.aws_iam_policy_document.assume_ec2.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.legacy.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "legacy" {
  statement {
    sid       = "ReadThisRelease"
    actions   = ["s3:GetObject"]
    resources = ["arn:${data.aws_partition.current.partition}:s3:::${var.artifact_bucket}/releases/${var.release_commit}/*"]
  }

  statement {
    sid       = "ReadItsSecrets"
    actions   = ["ssm:GetParameter"]
    resources = local.secret_parameter_arns
  }

  # AmazonSSMManagedInstanceCore allows ssm:GetParameter(s) on every parameter, which would include the other
  # project's secrets in this account. An explicit deny overrides it for everything but the two above.
  statement {
    sid    = "NoOtherParameters"
    effect = "Deny"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:GetParameterHistory",
    ]
    not_resources = local.secret_parameter_arns
  }
}

resource "aws_iam_role_policy" "legacy" {
  name   = "release-and-api-key"
  role   = aws_iam_role.legacy.id
  policy = data.aws_iam_policy_document.legacy.json
}

resource "aws_iam_instance_profile" "legacy" {
  name = "${var.name}-legacy"
  role = aws_iam_role.legacy.name
}

# ---------------------------------------------------------------- the server

resource "aws_instance" "legacy" {
  #checkov:skip=CKV_AWS_126:Detailed monitoring costs extra; five-minute metrics are enough for a demo
  ami                         = data.aws_ami.legacy.id
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = [aws_security_group.legacy.id]
  iam_instance_profile        = aws_iam_instance_profile.legacy.name
  associate_public_ip_address = false
  ebs_optimized               = true
  monitoring                  = false

  # A new T3 in standard mode starts with no CPU credits and would boot at baseline speed. Unlimited bursts the boot
  # and repays it from credits earned while idle; any surplus costs cents (ADR-0008, correction in Phase 4.2).
  credit_specification {
    cpu_credits = "unlimited"
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  root_block_device {
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
    tags                  = { Name = "${var.name}-legacy-c" }
  }

  # D:, where the legacy configs put logs and exports. boot.ps1 formats it.
  ebs_block_device {
    device_name           = "xvdf"
    volume_size           = var.data_volume_gb
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
    tags                  = { Name = "${var.name}-legacy-d" }
  }

  tags = { Name = "${var.name}-legacy" }

  # Systems Manager must be able to reach the instance before the association can run.
  depends_on = [aws_iam_role_policy_attachment.ssm_core, aws_iam_role_policy.legacy]
}

# ---------------------------------------------------------------- configuration: boot.ps1 through Systems Manager

resource "aws_ssm_document" "boot" {
  name            = "${var.name}-legacy-boot"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Configure the PurchaseDesk legacy server from release ${var.release_commit}"
    mainSteps = [{
      action = "aws:runPowerShellScript"
      name   = "boot"
      inputs = {
        timeoutSeconds = tostring(var.boot_timeout_seconds)
        runCommand     = [local.boot_script]
      }
    }]
  })
}

# Runs boot.ps1 once the instance is online, and again whenever the document changes (a new release). Systems
# Manager keeps the script's output.
#
# No wait_for_success_timeout_seconds: it reported Success 8 seconds after creation, before the instance had even
# registered with Systems Manager (Phase 4.2). The wait below is the ready signal instead.
resource "aws_ssm_association" "boot" {
  name             = aws_ssm_document.boot.name
  document_version = aws_ssm_document.boot.latest_version
  association_name = "${var.name}-legacy-boot"

  targets {
    key    = "InstanceIds"
    values = [aws_instance.legacy.id]
  }
}

# Holds the apply until this association's current version has run on this instance, prints the boot script's
# RESULT lines, and fails the apply if the script failed. Runs again for a new instance or a new document version.
resource "terraform_data" "boot_wait" {
  triggers_replace = [aws_instance.legacy.id, aws_ssm_association.boot.association_id, aws_ssm_document.boot.latest_version]

  provisioner "local-exec" {
    command = "${path.root}/../../scripts/wait-for-legacy-boot.sh ${aws_instance.legacy.id} ${aws_ssm_association.boot.association_id} ${var.boot_timeout_seconds}"
  }
}

# ---------------------------------------------------------------- alarm (ADR-0017)

# The server failing its EC2 status checks for two minutes running. Status checks report every minute even with basic
# monitoring; none yet (booting) is not a failure. Deleted with the server at decommission.
resource "aws_cloudwatch_metric_alarm" "status_check" {
  alarm_name          = "${var.name}-legacy-status-check"
  alarm_description   = "Legacy server: EC2 status checks failed for 2 minutes (ADR-0017)"
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    InstanceId = aws_instance.legacy.id
  }
  alarm_actions = [var.alerts_topic_arn]
}
