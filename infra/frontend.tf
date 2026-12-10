# The SnowViz web app is served from s3://<bucket>/<site_prefix>/ through the same
# CloudFront distribution as the tiles, so it can load data/ without CORS.

# "/" and "/<site_prefix>" redirect to "/<site_prefix>/", so the page's relative asset URLs
# (layers.js, css/...) resolve under the site prefix. Any ".../" under the site is then served
# its index.html (S3 has no directory indexes).
resource "aws_cloudfront_function" "site_index" {
  name    = "${var.name}-site-index"
  runtime = "cloudfront-js-2.0"
  comment = "Redirect / to the SnowViz app and serve index.html for directory URLs"
  publish = true
  code    = <<-EOF
    function handler(event) {
      var request = event.request;
      var uri = request.uri;
      if (uri === "/" || uri === "/${var.site_prefix}") {
        return {
          statusCode: 301,
          statusDescription: "Moved Permanently",
          headers: { location: { value: "/${var.site_prefix}/" } }
        };
      }
      if (uri.startsWith("/${var.site_prefix}/") && uri.endsWith("/")) {
        request.uri = uri + "index.html";
      }
      return request;
    }
  EOF
}

# Lets the frontend repo's GitHub Actions deploy without stored AWS keys.
resource "aws_iam_openid_connect_provider" "github" {
  count           = var.create_github_oidc_provider ? 1 : 0
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1", "1c58a3a8518e8759bf075b76b750d4f2df264fcd"]
}

locals {
  github_oidc_provider_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com"
}

data "aws_iam_policy_document" "frontend_deploy_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.frontend_repo}:ref:refs/heads/${var.frontend_branch}"]
    }
  }
}

resource "aws_iam_role" "frontend_deploy" {
  name               = "${var.name}-frontend-deploy"
  assume_role_policy = data.aws_iam_policy_document.frontend_deploy_assume.json
}

data "aws_iam_policy_document" "frontend_deploy" {
  statement {
    sid       = "ListSite"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.tiles.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${var.site_prefix}/*", "${var.site_prefix}"]
    }
  }

  statement {
    sid       = "WriteSite"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.tiles.arn}/${var.site_prefix}/*"]
  }

  statement {
    sid       = "InvalidateCache"
    actions   = ["cloudfront:CreateInvalidation"]
    resources = [aws_cloudfront_distribution.tiles.arn]
  }
}

resource "aws_iam_role_policy" "frontend_deploy" {
  name   = "deploy-site"
  role   = aws_iam_role.frontend_deploy.id
  policy = data.aws_iam_policy_document.frontend_deploy.json
}
