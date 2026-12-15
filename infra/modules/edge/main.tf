# The front door (ADR-0004): one CloudFront distribution on its default domain, a VPC origin reaching the private
# legacy server, and a viewer-request function that picks the origin per request from weights in a KeyValueStore.
# Every route starts at legacy; scripts change weights at runtime and Terraform ignores those changes. After make
# decommission the same distribution, URL and store remain, with API Gateway as the only origin.

locals {
  # Whether requests can reach the legacy origin: it exists and is attached (make decommission detaches it first).
  legacy_routed = var.legacy_origin_enabled && var.legacy_origin_attached

  # The legacy API's routes, as the router keys them (router.js.tftpl).
  routes = [
    "GET:/api/suppliers",
    "GET:/api/suppliers/{id}",
    "GET:/api/purchase-orders",
    "GET:/api/purchase-orders/{id}",
    "POST:/api/purchase-orders",
    "POST:/api/purchase-orders/{id}/approve",
    "POST:/api/purchase-orders/{id}/reject",
  ]
}

# ---------------------------------------------------------------- weights: runtime state, outside Terraform's control

resource "aws_cloudfront_key_value_store" "weights" {
  name    = "${var.name}-weights"
  comment = "PurchaseDesk front door: per-route weights and the write freeze"
}

# Starting values only. Scripts change them during a migration; Terraform never resets them.
resource "aws_cloudfrontkeyvaluestore_key" "weight" {
  for_each = toset(local.routes)

  key_value_store_arn = aws_cloudfront_key_value_store.weights.arn
  key                 = "weight:${each.key}"
  value               = "0"

  lifecycle {
    ignore_changes = [value]
  }
}

resource "aws_cloudfrontkeyvaluestore_key" "writes_frozen" {
  key_value_store_arn = aws_cloudfront_key_value_store.weights.arn
  key                 = "writes-frozen"
  value               = "false"

  lifecycle {
    ignore_changes = [value]
  }
}

# ---------------------------------------------------------------- the router

resource "aws_cloudfront_function" "router" {
  name    = "${var.name}-router"
  comment = "PurchaseDesk front door router (unit tests: infra/modules/edge/tests)"
  runtime = "cloudfront-js-2.0"
  publish = true
  code = templatefile("${path.module}/router.js.tftpl", {
    kvs_id                = element(split("/", aws_cloudfront_key_value_store.weights.arn), 1)
    new_origin_enabled    = var.new_origin_enabled
    legacy_origin_enabled = local.legacy_routed
  })
  key_value_store_associations = [aws_cloudfront_key_value_store.weights.arn]
}

# ---------------------------------------------------------------- the legacy origin, inside the VPC

resource "aws_cloudfront_vpc_origin" "legacy" {
  count = var.legacy_origin_enabled ? 1 : 0

  vpc_origin_endpoint_config {
    name                   = "${var.name}-legacy"
    arn                    = var.legacy_instance_arn
    http_port              = 80
    https_port             = 443
    origin_protocol_policy = "http-only" # inside the VPC; production would put a certificate on IIS (security.md)

    origin_ssl_protocols {
      items    = ["TLSv1.2"]
      quantity = 1
    }
  }

  tags = { Name = "${var.name}-legacy" }

  # Measured in Phase 0.5: about 8 minutes to create and 7 to delete.
  timeouts {
    create = "20m"
    update = "20m"
    delete = "20m"
  }
}

# ---------------------------------------------------------------- the distribution

data "aws_cloudfront_cache_policy" "disabled" {
  name = "Managed-CachingDisabled"
}

# Every viewer header except Host: API Gateway answers 403 to a foreign Host (ADR-0004). Side effect: the legacy
# server sees its own private name as the host, so its Location headers carry that name.
data "aws_cloudfront_origin_request_policy" "all_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

data "aws_cloudfront_response_headers_policy" "security_headers" {
  name = "Managed-SecurityHeadersPolicy"
}

resource "aws_cloudfront_distribution" "this" {
  #checkov:skip=CKV_AWS_86:No access logs in a single-user demo; production would turn on standard logging (security.md)
  #checkov:skip=CKV_AWS_68:No WAF (about $5 a month); production would add one (security.md)
  #checkov:skip=CKV2_AWS_47:No WAF, so no WAF rule set (security.md)
  #checkov:skip=CKV_AWS_310:One legacy server, nothing to fail over to; the new origin arrives in Phase 6
  #checkov:skip=CKV_AWS_174:The default cloudfront.net certificate cannot enforce TLS 1.2; a custom domain would (security.md)
  #checkov:skip=CKV2_AWS_42:Default cloudfront.net certificate on purpose: no custom domain in this project
  #checkov:skip=CKV_AWS_305:An API, not a website: there is no default root object
  #checkov:skip=CKV_AWS_374:No geographic requirement for a demo; the API key and, later, Cognito control access
  enabled             = true
  comment             = "${var.name} front door"
  price_class         = "PriceClass_100"
  http_version        = "http2and3"
  is_ipv6_enabled     = true
  wait_for_deployment = true # apply ends when the edge serves it

  dynamic "origin" {
    for_each = local.legacy_routed ? aws_cloudfront_vpc_origin.legacy : []
    content {
      origin_id   = "legacy"
      domain_name = var.legacy_private_dns

      vpc_origin_config {
        vpc_origin_id = origin.value.id
      }
    }
  }

  # The new side (Phase 6): API Gateway over HTTPS. The router picks it per request; Host is not forwarded
  # (AllViewerExceptHostHeader), so API Gateway sees its own name. Its 30-second limit matches the read timeout.
  dynamic "origin" {
    for_each = var.new_origin_enabled ? [var.new_origin_domain] : []
    content {
      origin_id   = "new"
      domain_name = origin.value
      custom_origin_config {
        http_port              = 80
        https_port             = 443
        origin_protocol_policy = "https-only"
        origin_ssl_protocols   = ["TLSv1.2"]
        origin_read_timeout    = 30
      }
    }
  }

  default_cache_behavior {
    target_origin_id           = local.legacy_routed ? "legacy" : "new" # the router may switch it per request
    viewer_protocol_policy     = "https-only"
    allowed_methods            = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods             = ["GET", "HEAD"]
    cache_policy_id            = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id   = data.aws_cloudfront_origin_request_policy.all_except_host.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security_headers.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.router.arn
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }

  tags = { Name = "${var.name}-front-door" }
}
