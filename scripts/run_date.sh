#!/usr/bin/env bash
# Start one pipeline run on ECS (Fargate) for a date, optionally for a named AOI.
#
# Usage: scripts/run_date.sh YYYY-MM-DD [--aoi NAME] [--wait] [--force]
#
#   (no --aoi)   The main AOI: data/svr_quads.geojson -> data/planet_daily/<YYYYMMDD>/,
#                processed dates in data/ps_daily.txt; snow cover in data/asu_snow/<YYYYMMDD>/,
#                dates in data/asu_snow_dates.txt.
#   --aoi NAME   data/aoi/NAME.geojson -> data/planet_daily/NAME/<YYYYMMDD>/,
#                processed dates in data/planet_daily/NAME/ps_daily.txt; snow cover in
#                data/asu_snow/NAME/<YYYYMMDD>/, dates in data/asu_snow/NAME/asu_snow_dates.txt.
#                If aoi/NAME.geojson exists in this repository it is uploaded first, so adding
#                an AOI is: put the GeoJSON in aoi/, then run. NAME: lowercase letters, digits, _ and -.
#   --wait       Wait for the task to finish, print its log, and exit non-zero if it failed
#                (used by .github/workflows/run_tiles.yml). Without it, follow the log live;
#                Ctrl-C stops following but the task keeps running in AWS.
#   --force      Run the date even if it is already in the processed-dates list: orders the imagery
#                again and overwrites that date's basemap and snow cover tiles in place.
#
# Without --force, dates already in the AOI's processed-dates list are skipped, so re-running a
# date is safe.
# Settings come from `terraform output` in infra/, or from these environment variables when set
# (as in GitHub Actions, where there is no Terraform state):
#   TILE_BUCKET ECS_CLUSTER TASK_SUBNETS (comma-separated) TASK_SECURITY_GROUP
#   ASSIGN_PUBLIC_IP (ENABLED|DISABLED) LOG_GROUP AWS_REGION AOI_PREFIX
set -euo pipefail

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1; }

RUN_DATE="" AOI="" WAIT=false FORCE=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --aoi) [[ $# -ge 2 ]] || usage; AOI="$2"; shift 2 ;;
    --aoi=*) AOI="${1#--aoi=}"; shift ;;
    --wait) WAIT=true; shift ;;
    --force) FORCE=true; shift ;;
    -h|--help) usage ;;
    *) [[ -z "$RUN_DATE" ]] && RUN_DATE="$1" || usage; shift ;;
  esac
done
[[ "$RUN_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage
if [[ -n "$AOI" && ! "$AOI" =~ ^[a-z0-9][a-z0-9_-]{0,62}$ ]]; then
  echo "AOI name must be lowercase letters, digits, _ or - (got '$AOI')" >&2
  exit 1
fi

cd "$(dirname "$0")/.."
tf() { terraform -chdir=infra output -raw "$1"; }

TILE_BUCKET="${TILE_BUCKET:-$(tf bucket)}"
ECS_CLUSTER="${ECS_CLUSTER:-$(tf cluster)}"
LOG_GROUP="${LOG_GROUP:-$(tf log_group)}"
AWS_REGION="${AWS_REGION:-$(tf ecr_repository_url | cut -d. -f4)}"
TASK_SUBNETS="${TASK_SUBNETS:-$(terraform -chdir=infra output -json task_subnets | tr -d '[]" \n')}"
TASK_SECURITY_GROUP="${TASK_SECURITY_GROUP:-$(tf task_security_group)}"
if [[ -z "${ASSIGN_PUBLIC_IP:-}" ]]; then
  [[ "$(terraform -chdir=infra output -json assign_public_ip)" == "true" ]] && ASSIGN_PUBLIC_IP=ENABLED || ASSIGN_PUBLIC_IP=DISABLED
fi
AOI_PREFIX="${AOI_PREFIX:-$(tf aoi_prefix 2>/dev/null || echo data/aoi)}"
export AWS_REGION

ENV_JSON="{\"name\":\"RUN_DATE\",\"value\":\"$RUN_DATE\"}"
if $FORCE; then
  ENV_JSON+=",{\"name\":\"FORCE\",\"value\":\"1\"}"
fi
# Optional per-run overrides: SATELLITES=PS2.SD,PSB.SD (only these PlanetScope generations),
# MAX_CLOUDS=N (UDM2 cloud screen for this run). See README.
for var in SATELLITES MAX_CLOUDS; do
  if [[ -n "${!var:-}" ]]; then
    ENV_JSON+=",{\"name\":\"$var\",\"value\":\"${!var}\"}"
  fi
done
if [[ -n "$AOI" ]]; then
  AOI_KEY="$AOI_PREFIX/$AOI.geojson"
  if [[ -f "aoi/$AOI.geojson" ]]; then
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d.get("features"), "no features"' "aoi/$AOI.geojson" \
      || { echo "aoi/$AOI.geojson is not a GeoJSON FeatureCollection with features" >&2; exit 1; }
    aws s3 cp "aoi/$AOI.geojson" "s3://$TILE_BUCKET/$AOI_KEY" --content-type application/geo+json --only-show-errors
    echo "Uploaded aoi/$AOI.geojson to s3://$TILE_BUCKET/$AOI_KEY"
    # The web app finds named AOIs (and their extents) through this index.
    TILE_BUCKET="$TILE_BUCKET" AOI_PREFIX="$AOI_PREFIX" scripts/update_aoi_index.sh
  elif ! aws s3api head-object --bucket "$TILE_BUCKET" --key "$AOI_KEY" >/dev/null 2>&1; then
    echo "No AOI named '$AOI': neither aoi/$AOI.geojson here nor s3://$TILE_BUCKET/$AOI_KEY exists" >&2
    exit 1
  fi
  ENV_JSON+=",{\"name\":\"AOI_KEY\",\"value\":\"$AOI_KEY\"}"
  ENV_JSON+=",{\"name\":\"TILES_PREFIX\",\"value\":\"data/planet_daily/$AOI\"}"
  ENV_JSON+=",{\"name\":\"STATE_KEY\",\"value\":\"data/planet_daily/$AOI/ps_daily.txt\"}"
  ENV_JSON+=",{\"name\":\"SNOW_PREFIX\",\"value\":\"data/asu_snow/$AOI\"}"
  ENV_JSON+=",{\"name\":\"SNOW_DATES_KEY\",\"value\":\"data/asu_snow/$AOI/asu_snow_dates.txt\"}"
fi

TASK_ARN="$(aws ecs run-task --cluster "$ECS_CLUSTER" \
  --task-definition "$ECS_CLUSTER" --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$TASK_SUBNETS],securityGroups=[$TASK_SECURITY_GROUP],assignPublicIp=$ASSIGN_PUBLIC_IP}" \
  --overrides "{\"containerOverrides\":[{\"name\":\"tile-service\",\"environment\":[$ENV_JSON]}]}" \
  --query 'tasks[0].taskArn || failures[0].reason' --output text)"
if [[ "$TASK_ARN" != arn:* ]]; then
  echo "ECS did not start the task: $TASK_ARN" >&2
  exit 1
fi
TASK_ID="${TASK_ARN##*/}"
STREAM="run/tile-service/$TASK_ID"

echo "Started task $TASK_ID for $RUN_DATE, AOI: ${AOI:-main (svr_quads)}$($FORCE && echo ' (--force)')"
echo "Tiles: s3://$TILE_BUCKET/data/planet_daily/${AOI:+$AOI/}${RUN_DATE//-/}/"
echo "Snow cover: s3://$TILE_BUCKET/data/asu_snow/${AOI:+$AOI/}${RUN_DATE//-/}/"

if ! $WAIT; then
  echo "Following its log (Ctrl-C stops following; the task keeps running)."
  echo "Once the orders are ready it starts a processing task and logs its id ('Started processing task')."
  exec aws logs tail "$LOG_GROUP" --log-stream-names "$STREAM" --since 5m --follow
fi

# --wait: poll a task until it stops (Planet orders can take hours), print its log, and leave its
# exit code in EXIT_CODE.
wait_task() {
  local arn="$1" stream="run/tile-service/${1##*/}" status reason
  while true; do
    status="$(aws ecs describe-tasks --cluster "$ECS_CLUSTER" --tasks "$arn" --query 'tasks[0].lastStatus' --output text)"
    [[ "$status" == "STOPPED" ]] && break
    echo "$(date -u +%H:%M:%S) task ${arn##*/} is $status"
    sleep 30
  done
  EXIT_CODE="$(aws ecs describe-tasks --cluster "$ECS_CLUSTER" --tasks "$arn" --query 'tasks[0].containers[0].exitCode' --output text)"
  reason="$(aws ecs describe-tasks --cluster "$ECS_CLUSTER" --tasks "$arn" --query 'tasks[0].stoppedReason' --output text)"
  echo "----- task log ${arn##*/} -----"
  TASK_LOG="$(aws logs tail "$LOG_GROUP" --log-stream-names "$stream" --since 12h --format short || true)"
  echo "$TASK_LOG"
  echo "--------------------"
  echo "Task stopped: $reason (exit code $EXIT_CODE)"
}

wait_task "$TASK_ARN"
[[ "$EXIT_CODE" == "0" ]] || exit 1
# The order task hands the run to a processing task once the orders are ready.
PROCESS_ID="$({ grep -o 'Started processing task [0-9a-f]*' <<<"$TASK_LOG" || true; } | awk '{print $4}' | tail -1)"
if [[ -n "$PROCESS_ID" ]]; then
  echo "Processing task: $PROCESS_ID"
  wait_task "${TASK_ARN%/*}/$PROCESS_ID"
fi
[[ "$EXIT_CODE" == "0" ]]
