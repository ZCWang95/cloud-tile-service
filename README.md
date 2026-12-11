# cloud-tile-service

Daily pipeline that turns Planet basemaps into web map tiles, running on AWS.

Each run:

1. Reads the list of processed dates (`data/ps_daily.txt`) from S3 and stops if today is already there.
2. Downloads the AOI GeoJSON (`data/svr_quads.geojson`, the 23 quads from the SnowViz repo's `data/svr_quads.geojson`) from S3.
3. Runs `pcf` (planetcoveragefinder, vendored in `planetcoveragefinder-main/`) to find full-coverage
   PlanetScope imagery for the date and place orders. The run stops if fewer than half the AOI
   features got an order.
4. Waits for each order through the Planet Orders API, downloads it, and extracts `composite.tif`.
5. Converts each composite to 8-bit RGB with a square-root stretch, mosaics them into a VRT, and runs
   `gdal2tiles` for zoom levels 8–15.
6. Uploads the tiles to `s3://<bucket>/data/planet_daily/<YYYYMMDD>/`, then adds the date to
   `ps_daily.txt`. A failed run doesn't record the date, so the next run tries again.
7. Snow cover: runs the [SnowSeg](https://github.com/ASUCenterForHydrologicInnovations/snow-seg) UNet
   on each composite (CPU, 512 x 512 patches, R/G/B reflectance), colors the mask like the SnowViz
   "ASU Snow Product" legend (snow dark blue, no snow translucent white, no data transparent), tiles it to
   `data/asu_snow/<YYYYMMDD>/` and adds the date to `data/asu_snow_dates.txt`. The basemap date is
   recorded first, so a snow cover failure fails the task (and alerts) without re-ordering imagery.

Clouds are filtered twice. When ordering, `pcf` downloads each candidate scene's UDM2 and skips the
date for an AOI if cloud and cloud shadow cover more than `MAX_CLOUDS` percent of it (default 50). In
the snow cover step, pixels the order's composite UDM2 flags as cloud, heavy haze or shadow become no
data, because the model only sees R, G, B and would call cloud snow. (Bright snow is sometimes
flagged as cloud by UDM2; the masked pixel count is logged per composite.) The default was 20 until
the per-pixel mask was in place; at 50 a partly cloudy day still gives snow cover for its clear
part. Back-test on black_river_maverick: on 64–65% cloud days the mask removed the cloud bank but
left some cloud edges and a blocky UDM2 patch classified as snow, so higher values trade more days
for more cloud leakage.

Orders use Planet's harmonize tool (`HARMONIZE`, default `Sentinel-2`), because SnowSeg was trained on
Sentinel-2 harmonized PlanetScope surface reflectance. The UNet weights (release v1.0 of
snow-seg, MIT) are baked into the image, pinned by checksum.

## AWS architecture

```
scripts/run_date.sh YYYY-MM-DD ──► order task (0.5 vCPU): pcf screens clouds, places the orders, waits
(optional daily schedule)            │  orders ready ──► ecs:RunTask
                                     ▼
                                   processing task (4 vCPU): download, basemap tiles, snow cover tiles
                                     │  (both: this image from ECR, PL_API_KEY from Secrets Manager
                                     │   logs to CloudWatch /ecs/cloud-tile-service)
                                     ▼
                                   S3 bucket ──► CloudFront ──► SnowViz web app (app/*) + map data (data/*)
                                  tiles.planet.com ──► CloudFront /planet-tiles/* (Planet key added at the edge)
ECS task stopped with error ──► EventBridge rule ──► SNS ──► email
SnowViz repo push to main ──► GitHub Actions (OIDC role) ──► s3://<bucket>/app/ + CloudFront invalidation
```

A run is split in two tasks because most of its time is Planet preparing the orders (13–22 minutes
measured), which needs no compute: the small order task waits, then starts the processing task. If
the Fargate vCPU limit is reached at that point, the order task keeps retrying (every minute, up to
4 hours) instead of failing. `run_date.sh --wait` follows both. Without `PROCESS_TASK_DEFINITION`
(local runs, tests) one process does everything.

Everything is defined in Terraform under `infra/`. Fargate fits this workload: one long batch job a
day, with no 15-minute limit (unlike Lambda), up to 200 GiB of scratch disk, and no cost between runs.

## Code layout

| Path | Purpose |
|---|---|
| `tile_service/pipeline.py` | Orchestrates a run; `python -m tile_service` is the container entry point |
| `tile_service/config.py` | Settings from environment variables |
| `tile_service/storage.py` | S3 reads/writes and parallel tile upload |
| `tile_service/handoff.py` | Order task: starts the processing task once the orders are ready |
| `tile_service/planet.py` | Runs `pcf`, waits for and downloads Planet orders |
| `tile_service/tiles.py` | GDAL processing and `gdal2tiles` |
| `tile_service/snow.py` | SnowSeg inference, mask coloring and snow cover tiles |
| `tile_service/snowseg/unet.py` | SnowSeg UNet (vendored from snow-seg, MIT) |
| `infra/` | Terraform: S3, CloudFront (web app, data, Planet basemap proxy), ECR, ECS, Scheduler, IAM, Secrets Manager, alerts, SnowViz deploy role |
| `scripts/push_image.sh` | Build and push the image to ECR |
| `scripts/set_planet_key.sh` | Store the Planet API key in Secrets Manager and the CloudFront KeyValueStore |
| `scripts/run_date.sh` | Process one date (and optionally a named AOI) on ECS |
| `scripts/update_aoi_index.sh` | Rebuild `data/aoi/index.json` (named AOIs and extents) for SnowViz |
| `aoi/` | Named AOIs (`<name>.geojson`), uploaded to `data/aoi/` when a run uses them |
| `.github/workflows/run_tiles.yml` | "Run tiles": start a run from GitHub with a date and AOI |

## Configuration

Set on the ECS task by Terraform; override or add values with `extra_environment` in `terraform.tfvars`.

| Variable | Default | Meaning |
|---|---|---|
| `TILE_BUCKET` | (required) | S3 bucket |
| `PL_API_KEY` | (required) | Planet API key; injected from Secrets Manager |
| `AOI_KEY` | `data/svr_quads.geojson` | AOI GeoJSON key |
| `STATE_KEY` | `data/ps_daily.txt` | Processed-dates log key |
| `TILES_PREFIX` | `data/planet_daily` | Where tiles are written |
| `RUN_DATE` | today (UTC) | Process a specific `YYYY-MM-DD` instead |
| `MIN_COVER` | `75` | Coverage percentage `pcf` requires (`pcf -t`) |
| `MIN_ORDER_FRACTION` | `0.5` | Skip when fewer AOI features than this got an order |
| `ZOOM_LEVELS` | `8-15` | `gdal2tiles -z` |
| `TILE_PROCESSES` | vCPU count | `gdal2tiles --processes` |
| `ORDER_TIMEOUT_SECONDS` | `14400` | Give up waiting for a Planet order after this long |
| `ORDER_POLL_SECONDS` | `30` | Order status polling interval |
| `UPLOAD_WORKERS` | `32` | Parallel S3 uploads |
| `MAX_CLOUDS` | `50` | Skip a date for an AOI above this UDM2 cloud percentage (`100`: no screening) |
| `CLOUD_MASK_TYPES` | `cloud,shadow` | UDM2 classes counted as cloud for `MAX_CLOUDS` (`pcf -m`) |
| `PROCESS_TASK_DEFINITION`, `ECS_CLUSTER`, `TASK_SUBNETS`, `TASK_SECURITY_GROUPS`, `ASSIGN_PUBLIC_IP` | set by Terraform on the order task | Where to start the processing task; unset: one task does everything |
| `ORDER_IDS` | set by the order task | Finished orders for the processing task to process |
| `FORCE` | unset | `1` re-runs a date already in the processed-dates list (`run_date.sh --force`) |
| `HARMONIZE` | `Sentinel-2` | Planet harmonize target for orders; `none` for none |
| `SATELLITES` | (all) | Comma-separated PlanetScope generations to order (`pcf -s`), e.g. `PS2.SD,PSB.SD` to skip Dove Classic (PS2), which saturates over bright snow. `scripts/run_date.sh` passes it through when set |
| `SNOW_WEIGHTS` | set in the image | SnowSeg UNet state dict; `none` skips snow cover |
| `SNOW_PREFIX` | `data/asu_snow` | Where snow cover tiles are written |
| `SNOW_DATES_KEY` | `data/asu_snow_dates.txt` | Snow cover dates list (YYYY-MM-DD) |
| `SNOW_BATCH_SIZE` | `4` | Patches per UNet forward pass |

## Deploying

Prerequisites: AWS CLI with credentials, Terraform >= 1.5, Docker.

```bash
# 1. Infrastructure
cd infra
cp terraform.tfvars.example terraform.tfvars   # set bucket_name, alert_email...
terraform init
terraform apply
cd ..

# 2. Planet API key (prompts; stored for both the pipeline and the web app's basemap proxy)
scripts/set_planet_key.sh

# 3. Image
scripts/push_image.sh

# 4. AOI (the 23 quads from SnowViz)
curl -sSLo /tmp/svr_quads.geojson https://raw.githubusercontent.com/ZCWang95/SnowViz/main/data/svr_quads.geojson
aws s3 cp /tmp/svr_quads.geojson "s3://$(terraform -chdir=infra output -raw bucket)/data/svr_quads.geojson"

# 5. Process a date
scripts/run_date.sh 2026-12-05
```

Runs are started by hand: `scripts/run_date.sh YYYY-MM-DD` processes one date and follows the logs.
Nothing is backfilled, and a date already in `ps_daily.txt` is skipped; add `--force` to run it
again (it orders the imagery again, overwrites that date's basemap and snow cover tiles, and keeps
the date listed once). To run every day
automatically instead, set `schedule_enabled = true` in `terraform.tfvars` and apply.

### Running a date for any AOI

All processing runs in AWS (ECS Fargate); starting a run only needs a few API calls, from this
computer or from GitHub.

| AOI | AOI file | Tiles | Processed dates |
|---|---|---|---|
| main (no `--aoi`) | `data/svr_quads.geojson` | `data/planet_daily/<YYYYMMDD>/` | `data/ps_daily.txt` |
| `--aoi <name>` | `data/aoi/<name>.geojson` | `data/planet_daily/<name>/<YYYYMMDD>/` | `data/planet_daily/<name>/ps_daily.txt` |

Snow cover follows the same layout: `data/asu_snow/<YYYYMMDD>/` with dates in
`data/asu_snow_dates.txt` for the main AOI, `data/asu_snow/<name>/<YYYYMMDD>/` with dates in
`data/asu_snow/<name>/asu_snow_dates.txt` for a named AOI.

To add an AOI, commit a GeoJSON FeatureCollection (WGS84) as `aoi/<name>.geojson`; `<name>` is
lowercase letters, digits, `_` and `-`. Each run uploads it to `data/aoi/` first, so edits take
effect on the next run. Example: `aoi/black_river_maverick.geojson`, a 4.4 km box around the
Maverick Fork SNOTEL station in the upper Black River, Arizona.

From this computer:

```bash
scripts/run_date.sh 2026-12-06 --aoi black_river_maverick          # follow the log
scripts/run_date.sh 2026-12-06 --aoi black_river_maverick --wait   # wait, then exit 0/1
```

From GitHub (website or mobile app), with no local setup: **Actions → Run tiles → Run workflow**,
then enter the date (empty: yesterday, UTC) and AOI name (empty: main AOI). The job waits for the
run, prints the task's log, and fails if the run fails. It uses the `cloud-tile-service-github-run`
role through GitHub OIDC (no stored AWS keys), which may only run from `main`. It needs these
repository variables, from `terraform output`:

| Variable | Value |
|---|---|
| `AWS_ROLE_ARN` | `github_run_role_arn` |
| `TILE_BUCKET` | `bucket` |
| `ECS_CLUSTER` | `cluster` |
| `TASK_SUBNETS` | `task_subnets`, comma-separated |
| `TASK_SECURITY_GROUP` | `task_security_group` |
| `ASSIGN_PUBLIC_IP` | `ENABLED` if `assign_public_ip` is true, else `DISABLED` |
| `LOG_GROUP` | `log_group` |

Tiles for a named AOI are served at
`https://<cloudfront-domain>/data/planet_daily/<name>/<YYYYMMDD>/{z}/{x}/{y}.png`
(TMS, so `tms: true` in Leaflet). Each `--aoi` run also rebuilds `data/aoi/index.json`
(`scripts/update_aoi_index.sh`): every named AOI with its bounding box. SnowViz reads it, then each
AOI's `ps_daily.txt`, so a new AOI's dates appear in its PS Daily calendar without a SnowViz change.

To deploy a code change, run `scripts/push_image.sh` again. The task uses `:latest`, so the next run
picks up the new image. Use `image_tag` to pin a specific version.

### Web app (SnowViz)

The [SnowViz](https://github.com/ZCWang95/SnowViz) front end is served from the same CloudFront
distribution, so it reads `data/` without CORS:

| URL | S3 object |
|---|---|
| `https://<cloudfront-domain>/` | `app/index.html` |
| `https://<cloudfront-domain>/app/...` | `app/...` (the SnowViz repo contents) |
| `https://<cloudfront-domain>/data/...` | `data/...` (tiles, `ps_daily.txt`, other map layers) |

`.txt` files are never cached, so a new date in `ps_daily.txt` shows up immediately. Only `app/` and
`data/` are readable through CloudFront.

SnowViz deploys itself: on every push to its `main` branch, its GitHub Actions workflow assumes the
`frontend_deploy_role_arn` role (GitHub OIDC, no stored AWS keys), syncs the repo to `s3://<bucket>/app/`,
and invalidates the CloudFront cache. Set these on the SnowViz repo (Settings → Secrets and variables →
Actions):

| Name | Kind | Value |
|---|---|---|
| `AWS_ROLE_ARN` | variable | `terraform output -raw frontend_deploy_role_arn` |
| `S3_BUCKET` | variable | `terraform output -raw bucket` |
| `CLOUDFRONT_DISTRIBUTION_ID` | variable | `terraform output -raw cloudfront_distribution_id` |

Planet basemaps go through the same distribution: the app requests
`/planet-tiles/<mosaic>/gmap/{z}/{x}/{y}.png`, and a CloudFront function adds the Planet API key
(from a CloudFront KeyValueStore, set by `scripts/set_planet_key.sh`) before forwarding to
`tiles.planet.com`. The key never reaches the browser, and only mosaics named in
`planet_mosaic_prefixes` are proxied.

`gdal2tiles` writes TMS (y-flipped) tiles, so Leaflet layers use `tms: true`.

## Development

```bash
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements-dev.txt ./planetcoveragefinder-main
pytest
```

The tests mock S3 (moto), the Planet API, and the GDAL commands, so they need neither AWS nor Planet
credentials. CI (`.github/workflows/ci.yml`) also validates the Terraform and builds the image.

## Notes

- `pcf --order` places orders before the coverage check, so a skipped run can still use Planet quota.
  This is how the previous version behaved too.
- Costs at the defaults (order task 0.5 vCPU / 2 GB while Planet prepares the orders, processing task
  4 vCPU / 16 GB for about 10–15 minutes): a few dollars a month for Fargate, plus S3 storage
  ($0.023/GB-month), S3 PUT requests ($0.005 per 1,000 tiles), and CloudFront transfer.
