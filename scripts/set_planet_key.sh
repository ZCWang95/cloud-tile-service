#!/usr/bin/env bash
# Store the Planet API key where AWS uses it, without it touching the shell history or Git:
#   - Secrets Manager: read by the tile pipeline task to order imagery
#   - CloudFront KeyValueStore: added at the edge to the web app's basemap tile requests
# Usage: scripts/set_planet_key.sh   (prompts for the key)
set -euo pipefail

cd "$(dirname "$0")/.."
SECRET_ARN="$(terraform -chdir=infra output -raw planet_api_key_secret_arn)"
KVS_ARN="$(terraform -chdir=infra output -raw planet_kvs_arn)"
REGION="$(echo "$SECRET_ARN" | cut -d: -f4)"

read -r -s -p "Planet API key: " PL_KEY
echo
if [ -z "$PL_KEY" ]; then
  echo "No key entered." >&2
  exit 1
fi

aws secretsmanager put-secret-value --region "$REGION" --secret-id "$SECRET_ARN" \
  --secret-string "$PL_KEY" > /dev/null
echo "Saved to Secrets Manager (tile pipeline)."

ETAG="$(aws cloudfront-keyvaluestore describe-key-value-store --region us-east-1 \
  --kvs-arn "$KVS_ARN" --query ETag --output text)"
aws cloudfront-keyvaluestore put-key --region us-east-1 --kvs-arn "$KVS_ARN" \
  --if-match "$ETAG" --key planet_api_key --value "$PL_KEY" > /dev/null
echo "Saved to the CloudFront KeyValueStore (web app basemaps)."
unset PL_KEY
