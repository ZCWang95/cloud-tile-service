resource "aws_ecr_repository" "app" {
  name                 = var.name
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 10 most recent images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}

resource "aws_secretsmanager_secret" "planet_api_key" {
  count       = var.planet_api_key_secret_arn == "" ? 1 : 0
  name        = "${var.name}/planet-api-key"
  description = "Planet API key used by the tile pipeline. Set the value with: aws secretsmanager put-secret-value"
}

locals {
  planet_secret_arn = var.planet_api_key_secret_arn != "" ? var.planet_api_key_secret_arn : aws_secretsmanager_secret.planet_api_key[0].arn

  container_environment = merge(
    {
      TILE_BUCKET    = aws_s3_bucket.tiles.bucket
      AOI_KEY        = var.aoi_key
      STATE_KEY      = var.state_key
      TILES_PREFIX   = var.tiles_prefix
      SNOW_PREFIX    = var.snow_prefix
      SNOW_DATES_KEY = var.snow_dates_key
      # gdal2tiles parallelism follows the task's vCPU count.
      TILE_PROCESSES = tostring(floor(var.task_cpu / 1024))
    },
    var.extra_environment,
  )
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/${var.name}"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_cluster" "main" {
  name = var.name

  setting {
    name  = "containerInsights"
    value = "disabled"
  }
}

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

# Used by ECS itself: pull the image, write logs, read the secret into the container env.
resource "aws_iam_role" "execution" {
  name               = "${var.name}-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "execution_managed" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secret" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [local.planet_secret_arn]
  }
}

resource "aws_iam_role_policy" "execution_secret" {
  name   = "read-planet-secret"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secret.json
}

# Used by the application code.
resource "aws_iam_role" "task" {
  name               = "${var.name}-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "task" {
  statement {
    sid     = "ReadInputs"
    actions = ["s3:GetObject"]
    resources = [
      "${aws_s3_bucket.tiles.arn}/${var.aoi_key}",
      "${aws_s3_bucket.tiles.arn}/${var.state_key}",
      # Named AOIs (scripts/run_date.sh --aoi <name>) and their own processed-dates lists,
      # which sit next to their tiles in <tiles_prefix>/<name>/ (already writable below).
      "${aws_s3_bucket.tiles.arn}/${var.aoi_prefix}/*",
      "${aws_s3_bucket.tiles.arn}/${var.tiles_prefix}/*/ps_daily.txt",
      # Snow cover date lists (main AOI and <snow_prefix>/<name>/asu_snow_dates.txt).
      "${aws_s3_bucket.tiles.arn}/${var.snow_dates_key}",
      "${aws_s3_bucket.tiles.arn}/${var.snow_prefix}/*",
    ]
  }

  statement {
    sid       = "WriteState"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.tiles.arn}/${var.state_key}", "${aws_s3_bucket.tiles.arn}/${var.snow_dates_key}"]
  }

  statement {
    sid       = "WriteTiles"
    actions   = ["s3:PutObject", "s3:AbortMultipartUpload"]
    resources = ["${aws_s3_bucket.tiles.arn}/${var.tiles_prefix}/*", "${aws_s3_bucket.tiles.arn}/${var.snow_prefix}/*"]
  }

  # The order task starts the processing task once its orders are ready.
  statement {
    sid       = "StartProcessingTask"
    actions   = ["ecs:RunTask"]
    resources = ["arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:task-definition/${var.name}-process:*"]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [aws_ecs_cluster.main.arn]
    }
  }

  statement {
    sid       = "PassTaskRoles"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.execution.arn, aws_iam_role.task.arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # Lets a missing state file come back as 404 rather than 403.
  statement {
    sid       = "ListBucket"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.tiles.arn]
  }
}

resource "aws_iam_role_policy" "task" {
  name   = "tile-bucket-access"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task.json
}

locals {
  # One image, two task definitions:
  #  - "app" (family var.name, small): checks the date, places the Planet orders, waits for them
  #    and then starts the processing task. The schedule, the GitHub workflow and run_date.sh all
  #    start this one, so nothing that starts runs had to change.
  #  - "process" (family <name>-process, var.task_cpu/var.task_memory): downloads the finished
  #    orders and builds the basemap and snow cover tiles. It only runs once the orders are ready,
  #    so no 4 vCPU task sits idle (and holds Fargate vCPU quota) while Planet prepares them.
  container_base = {
    name      = "tile-service"
    image     = "${aws_ecr_repository.app.repository_url}:${var.image_tag}"
    essential = true
    secrets = [{
      name      = "PL_API_KEY"
      valueFrom = local.planet_secret_arn
    }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.app.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "run"
      }
    }
  }

  order_environment = merge(local.container_environment, {
    TILE_PROCESSES          = "1"
    PROCESS_TASK_DEFINITION = aws_ecs_task_definition.process.family
    ECS_CLUSTER             = aws_ecs_cluster.main.name
    TASK_SUBNETS            = join(",", local.subnet_ids)
    TASK_SECURITY_GROUPS    = aws_security_group.task.id
    ASSIGN_PUBLIC_IP        = var.assign_public_ip ? "ENABLED" : "DISABLED"
  })
}

resource "aws_ecs_task_definition" "process" {
  family                   = "${var.name}-process"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  ephemeral_storage {
    size_in_gib = var.ephemeral_storage_gib
  }

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([merge(local.container_base, {
    environment = [for k, v in local.container_environment : { name = k, value = v }]
  })])
}

resource "aws_ecs_task_definition" "app" {
  family                   = var.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.order_task_cpu
  memory                   = var.order_task_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([merge(local.container_base, {
    environment = [for k, v in local.order_environment : { name = k, value = v }]
  })])
}

# Networking: outbound only (Planet API, S3, ECR). No inbound ports.
data "aws_vpc" "default" {
  count   = var.vpc_id == "" ? 1 : 0
  default = true
}

locals {
  vpc_id = var.vpc_id != "" ? var.vpc_id : data.aws_vpc.default[0].id
}

data "aws_subnets" "default" {
  count = length(var.subnet_ids) == 0 ? 1 : 0
  filter {
    name   = "vpc-id"
    values = [local.vpc_id]
  }
}

locals {
  subnet_ids = length(var.subnet_ids) > 0 ? var.subnet_ids : data.aws_subnets.default[0].ids
}

resource "aws_security_group" "task" {
  name        = "${var.name}-task"
  description = "Outbound-only access for the tile pipeline task"
  vpc_id      = local.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}
