#!/usr/bin/env bash
# Start one pipeline run on ECS for a given date, then follow its logs.
# Dates already listed in data/ps_daily.txt are skipped, so re-running a date is safe.
# Usage: scripts/run_date.sh YYYY-MM-DD
set -euo pipefail

if [[ ! "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
  echo "Usage: $0 YYYY-MM-DD" >&2
  exit 1
fi
RUN_DATE="$1"

cd "$(dirname "$0")/.."
tf() { terraform -chdir=infra output -raw "$1"; }
tf_json() { terraform -chdir=infra output -json "$1"; }

CLUSTER="$(tf cluster)"
LOG_GROUP="$(tf log_group)"
REGION="$(tf ecr_repository_url | cut -d. -f4)"
SUBNETS="$(tf_json task_subnets | tr -d '[]" ')"
SG="$(tf task_security_group)"
PUBLIC_IP="$( [ "$(tf_json assign_public_ip)" = "true" ] && echo ENABLED || echo DISABLED )"

TASK_ARN="$(aws ecs run-task --region "$REGION" --cluster "$CLUSTER" \
  --task-definition "$CLUSTER" --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=$PUBLIC_IP}" \
  --overrides "{\"containerOverrides\":[{\"name\":\"tile-service\",\"environment\":[{\"name\":\"RUN_DATE\",\"value\":\"$RUN_DATE\"}]}]}" \
  --query 'tasks[0].taskArn' --output text)"

echo "Started $TASK_ARN for $RUN_DATE"
echo "Following logs (Ctrl-C stops following; the task keeps running)..."
aws logs tail "$LOG_GROUP" --region "$REGION" --since 1m --follow
