# Lets the "Run tiles" GitHub Actions workflow in this repository start pipeline runs without
# stored AWS keys: it can upload named AOIs, start the ECS task, watch it and read its logs.

locals {
  github_run = var.pipeline_repo != "" ? 1 : 0
}

data "aws_iam_policy_document" "github_run_assume" {
  count = local.github_run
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
      values   = ["repo:${var.pipeline_repo}:ref:refs/heads/${var.pipeline_branch}"]
    }
  }
}

resource "aws_iam_role" "github_run" {
  count              = local.github_run
  name               = "${var.name}-github-run"
  assume_role_policy = data.aws_iam_policy_document.github_run_assume[0].json
}

data "aws_iam_policy_document" "github_run" {
  count = local.github_run

  statement {
    sid       = "RunTask"
    actions   = ["ecs:RunTask"]
    resources = ["arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task-definition/${aws_ecs_task_definition.app.family}:*"]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [aws_ecs_cluster.main.arn]
    }
  }

  statement {
    sid       = "WatchTask"
    actions   = ["ecs:DescribeTasks"]
    resources = ["arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task/${aws_ecs_cluster.main.name}/*"]
  }

  statement {
    sid       = "PassTaskRoles"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.task.arn, aws_iam_role.execution.arn]
  }

  statement {
    sid       = "ReadLogs"
    actions   = ["logs:GetLogEvents", "logs:FilterLogEvents", "logs:DescribeLogStreams"]
    resources = ["${aws_cloudwatch_log_group.app.arn}:*"]
  }

  statement {
    sid       = "UploadAois"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${aws_s3_bucket.tiles.arn}/${var.aoi_prefix}/*"]
  }

  # Lets a missing AOI come back as 404 rather than 403.
  statement {
    sid       = "ListAois"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.tiles.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${var.aoi_prefix}/*"]
    }
  }
}

resource "aws_iam_role_policy" "github_run" {
  count  = local.github_run
  name   = "run-pipeline"
  role   = aws_iam_role.github_run[0].id
  policy = data.aws_iam_policy_document.github_run[0].json
}
