# A second, public copy of the SnowViz web app at a readable, free address:
#   https://<public_site_bucket>.s3.<region>.amazonaws.com/<site_prefix>/index.html
# The bucket holds only the app's static files. Map data and Planet basemaps are still loaded
# from the CloudFront distribution (CORS allows any origin), so the tiles bucket stays private
# and the Planet key stays at the edge. Set public_site_bucket = "" to leave it out.

locals {
  public_site = var.public_site_bucket != "" ? 1 : 0
}

resource "aws_s3_bucket" "public_site" {
  count  = local.public_site
  bucket = var.public_site_bucket
}

resource "aws_s3_bucket_ownership_controls" "public_site" {
  count  = local.public_site
  bucket = aws_s3_bucket.public_site[0].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# ACLs stay blocked; only the bucket policy below makes objects readable.
resource "aws_s3_bucket_public_access_block" "public_site" {
  count                   = local.public_site
  bucket                  = aws_s3_bucket.public_site[0].id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = false
  restrict_public_buckets = false
}

data "aws_iam_policy_document" "public_site" {
  count = local.public_site
  statement {
    sid       = "PublicReadSite"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.public_site[0].arn}/${var.site_prefix}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
  }
}

resource "aws_s3_bucket_policy" "public_site" {
  count  = local.public_site
  bucket = aws_s3_bucket.public_site[0].id
  policy = data.aws_iam_policy_document.public_site[0].json
  # The policy is public, so the access block has to allow public policies first.
  depends_on = [aws_s3_bucket_public_access_block.public_site]
}

data "aws_iam_policy_document" "frontend_deploy_public_site" {
  count = local.public_site
  statement {
    sid       = "ListPublicSite"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.public_site[0].arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${var.site_prefix}/*", "${var.site_prefix}"]
    }
  }
  statement {
    sid       = "WritePublicSite"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.public_site[0].arn}/${var.site_prefix}/*"]
  }
}

resource "aws_iam_role_policy" "frontend_deploy_public_site" {
  count  = local.public_site
  name   = "deploy-public-site"
  role   = aws_iam_role.frontend_deploy.id
  policy = data.aws_iam_policy_document.frontend_deploy_public_site[0].json
}
