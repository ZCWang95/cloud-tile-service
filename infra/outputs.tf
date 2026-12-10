output "bucket" {
  value = aws_s3_bucket.tiles.bucket
}

output "tiles_url_template" {
  description = "Tile URL for the front end; replace {date} with YYYYMMDD. gdal2tiles writes TMS (y-flipped) tiles, so set tms: true in Leaflet."
  value       = "https://${aws_cloudfront_distribution.tiles.domain_name}/${var.tiles_prefix}/{date}/{z}/{x}/{y}.png"
}

output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "planet_api_key_secret_arn" {
  value = local.planet_secret_arn
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "run_task_command" {
  description = "Start a run immediately, outside the schedule."
  value = join(" ", [
    "aws ecs run-task --region ${var.region}",
    "--cluster ${aws_ecs_cluster.main.name}",
    "--task-definition ${aws_ecs_task_definition.app.family}",
    "--launch-type FARGATE",
    "--network-configuration 'awsvpcConfiguration={subnets=[${join(",", local.subnet_ids)}],securityGroups=[${aws_security_group.task.id}],assignPublicIp=${var.assign_public_ip ? "ENABLED" : "DISABLED"}}'",
  ])
}

output "site_url" {
  description = "SnowViz web app."
  value       = "https://${aws_cloudfront_distribution.tiles.domain_name}/"
}

output "cloudfront_distribution_id" {
  value = aws_cloudfront_distribution.tiles.id
}

output "frontend_deploy_role_arn" {
  description = "Role the SnowViz GitHub Actions workflow assumes to deploy (set as the AWS_ROLE_ARN repository variable)."
  value       = aws_iam_role.frontend_deploy.arn
}

output "planet_kvs_arn" {
  description = "KeyValueStore holding the Planet key for the basemap proxy (set with scripts/set_planet_key.sh)."
  value       = aws_cloudfront_key_value_store.planet.arn
}

output "cluster" {
  value = aws_ecs_cluster.main.name
}

output "task_subnets" {
  value = local.subnet_ids
}

output "task_security_group" {
  value = aws_security_group.task.id
}

output "assign_public_ip" {
  value = var.assign_public_ip
}

output "public_site_bucket" {
  description = "Bucket the SnowViz workflow also deploys to (the PUBLIC_SITE_BUCKET repository variable)."
  value       = var.public_site_bucket
}

output "public_site_url" {
  description = "Public S3 address of the SnowViz web app."
  value       = var.public_site_bucket != "" ? "https://${var.public_site_bucket}.s3.${var.region}.amazonaws.com/${var.site_prefix}/index.html" : null
}

output "aoi_prefix" {
  value = var.aoi_prefix
}

output "github_run_role_arn" {
  description = "Role the Run tiles workflow assumes (the AWS_ROLE_ARN variable of the pipeline repository)."
  value       = var.pipeline_repo != "" ? aws_iam_role.github_run[0].arn : null
}
