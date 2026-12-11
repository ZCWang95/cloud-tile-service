variable "region" {
  description = "AWS region for every resource in this stack."
  type        = string
  default     = "us-west-2"
}

variable "name" {
  description = "Prefix for resource names."
  type        = string
  default     = "cloud-tile-service"
}

variable "bucket_name" {
  description = "Globally unique S3 bucket holding the AOI, the processed-dates log, and the tiles."
  type        = string
}

variable "aoi_key" {
  description = "S3 key of the AOI GeoJSON passed to planetcoveragefinder."
  type        = string
  default     = "data/svr_quads.geojson"
}

variable "state_key" {
  description = "S3 key of the newline-separated list of dates already processed."
  type        = string
  default     = "data/ps_daily.txt"
}

variable "tiles_prefix" {
  description = "S3 prefix tiles are written under (<prefix>/<YYYYMMDD>/<z>/<x>/<y>.png). Only this prefix is served by CloudFront."
  type        = string
  default     = "data/planet_daily"
}

variable "snow_prefix" {
  description = "S3 prefix SnowSeg snow cover tiles are written under (<prefix>/<YYYYMMDD>/, named AOIs in <prefix>/<name>/<YYYYMMDD>/). Must sit under public_data_prefix to be served."
  type        = string
  default     = "data/asu_snow"
}

variable "snow_dates_key" {
  description = "S3 key of the main AOI's snow cover dates (YYYY-MM-DD per line), read by SnowViz."
  type        = string
  default     = "data/asu_snow_dates.txt"
}

variable "public_data_prefix" {
  description = "S3 prefix readable through CloudFront for the web app (date lists, tiles, other map layers)."
  type        = string
  default     = "data"
}

variable "site_prefix" {
  description = "S3 prefix the SnowViz web app is deployed to; served at https://<cloudfront>/ and /<site_prefix>/."
  type        = string
  default     = "app"
}

variable "frontend_repo" {
  description = "GitHub repository (owner/name, exact case) whose Actions may deploy the web app."
  type        = string
  default     = "ZCWang95/SnowViz"
}

variable "frontend_branch" {
  description = "Branch of frontend_repo allowed to deploy."
  type        = string
  default     = "main"
}

variable "create_github_oidc_provider" {
  description = "Create the account's GitHub Actions OIDC provider. Set to false if the account already has one."
  type        = bool
  default     = true
}

variable "planet_mosaic_prefixes" {
  description = "Planet basemap mosaic name prefixes the /planet-tiles/ proxy will serve."
  type        = list(string)
  default     = ["ps_biweekly_visual_subscription_", "global_monthly_"]
}

variable "image_tag" {
  description = "Tag of the image in ECR that the task runs."
  type        = string
  default     = "latest"
}

variable "order_task_cpu" {
  description = "CPU units of the order task, which places the Planet orders and waits for them (512 = 0.5 vCPU)."
  type        = number
  default     = 512
}

variable "order_task_memory" {
  description = "Memory (MiB) of the order task."
  type        = number
  default     = 2048
}

variable "task_cpu" {
  description = "CPU units of the processing task (1024 = 1 vCPU)."
  type        = number
  default     = 4096
}

variable "task_memory" {
  description = "Memory (MiB) of the processing task."
  type        = number
  default     = 16384
}

variable "ephemeral_storage_gib" {
  description = "Fargate scratch disk for downloads and tiles (21-200 GiB)."
  type        = number
  default     = 100
}

variable "schedule_expression" {
  description = "EventBridge Scheduler expression for the daily run."
  type        = string
  default     = "cron(0 12 * * ? *)"
}

variable "schedule_timezone" {
  description = "Time zone the schedule expression is evaluated in."
  type        = string
  default     = "UTC"
}

variable "schedule_enabled" {
  description = "Run the pipeline automatically every day. Off by default: runs are started by hand with scripts/run_date.sh."
  type        = bool
  default     = false
}

variable "extra_environment" {
  description = "Extra environment variables for the container (e.g. MIN_COVER, ZOOM_LEVELS, ORDER_TIMEOUT_SECONDS)."
  type        = map(string)
  default     = {}
}

variable "planet_api_key_secret_arn" {
  description = "Existing Secrets Manager secret holding the Planet API key. Leave empty to create one (you then set its value)."
  type        = string
  default     = ""
}

variable "vpc_id" {
  description = "VPC to run the task in. Empty uses the default VPC."
  type        = string
  default     = ""
}

variable "subnet_ids" {
  description = "Subnets for the task. They need internet access (public subnet, or private with NAT). Empty uses the default VPC's subnets."
  type        = list(string)
  default     = []
}

variable "assign_public_ip" {
  description = "Give the task a public IP. Required in public subnets without NAT."
  type        = bool
  default     = true
}

variable "cors_allowed_origins" {
  description = "Origins allowed to fetch tiles cross-origin through CloudFront."
  type        = list(string)
  default     = ["*"]
}

variable "alert_email" {
  description = "Email notified when a run fails. Empty disables the subscription (the SNS topic is still created)."
  type        = string
  default     = ""
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for task logs."
  type        = number
  default     = 30
}

variable "public_site_bucket" {
  description = "Bucket for a public copy of the SnowViz web app at https://<bucket>.s3.<region>.amazonaws.com/<site_prefix>/index.html. Empty to skip."
  type        = string
  default     = "asu-chi-snowviz"
}

variable "aoi_prefix" {
  description = "S3 prefix for named AOIs: <aoi_prefix>/<name>.geojson, run with scripts/run_date.sh --aoi <name>."
  type        = string
  default     = "data/aoi"
}

variable "pipeline_repo" {
  description = "GitHub repository (owner/name, exact case) whose Actions may start pipeline runs (.github/workflows/run_tiles.yml). Empty to skip."
  type        = string
  default     = "ZCWang95/cloud-tile-service"
}

variable "pipeline_branch" {
  description = "Branch of pipeline_repo allowed to start runs."
  type        = string
  default     = "main"
}
