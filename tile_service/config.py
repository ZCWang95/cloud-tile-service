import os
from dataclasses import dataclass
from datetime import date
from typing import Mapping, Optional, Tuple


class ConfigError(Exception):
    pass


@dataclass(frozen=True)
class Settings:
    bucket: str
    planet_api_key: str
    aoi_key: str = "data/svr_quads.geojson"
    state_key: str = "data/ps_daily.txt"
    tiles_prefix: str = "data/planet_daily"
    # YYYY-MM-DD; defaults to today's UTC date when unset.
    run_date: Optional[str] = None
    # Coverage percentage pcf requires before it places an order (pcf -t).
    min_cover: int = 75
    # Skip the run when fewer than this fraction of AOI features got an order.
    min_order_fraction: float = 0.5
    zoom: str = "8-15"
    processes: int = os.cpu_count() or 1
    order_timeout_seconds: int = 4 * 60 * 60
    order_poll_seconds: int = 30
    work_dir: str = "/tmp/tile-service"
    gdal2tiles_cmd: str = "gdal2tiles"
    upload_workers: int = 32
    # Planet harmonize tool target for orders ("" for none). SnowSeg was trained on Sentinel-2 harmonized
    # surface reflectance, so keep this when snow cover is on.
    harmonize: str = "Sentinel-2"
    # Skip a date for an AOI when UDM2 cloud_mask_types cover more than this percent of it (100: off).
    max_clouds: int = 50
    cloud_mask_types: Tuple[str, ...] = ("cloud", "shadow")
    # Restrict orders to these PlanetScope generations (pcf -s), e.g. ("PS2.SD", "PSB.SD") to skip
    # Dove Classic (PS2), which saturates over bright snow. Empty: every generation.
    satellites: Tuple[str, ...] = ()
    # SnowSeg UNet state dict; snow cover is skipped when empty. The image sets it.
    snow_weights: str = ""
    snow_prefix: str = "data/asu_snow"
    snow_dates_key: str = "data/asu_snow_dates.txt"
    snow_batch_size: int = 4
    # Re-run a date even if it is already in the processed-dates list (FORCE=1). Its tiles are
    # overwritten in place and the date is not listed twice.
    force: bool = False
    # Split runs (set by Terraform on the small order task): once its orders are ready, the order task
    # starts this task definition (the 4 vCPU processing task) instead of processing itself, so no
    # big task sits idle while Planet prepares the orders. Empty: one task does everything.
    process_task_definition: str = ""
    ecs_cluster: str = ""
    task_subnets: Tuple[str, ...] = ()
    task_security_groups: Tuple[str, ...] = ()
    assign_public_ip: str = "DISABLED"
    # How long the order task keeps retrying to start the processing task (e.g. vCPU quota full).
    process_start_timeout_seconds: int = 4 * 60 * 60
    # Set on the processing task: the finished orders to process (skips pcf).
    order_ids: Tuple[str, ...] = ()

    @classmethod
    def from_env(cls, env: Mapping[str, str] = os.environ) -> "Settings":
        def require(name):
            value = env.get(name, "").strip()
            if not value:
                raise ConfigError(f"Environment variable {name} is required")
            return value

        overrides = {}
        string_vars = {
            "AOI_KEY": "aoi_key",
            "STATE_KEY": "state_key",
            "TILES_PREFIX": "tiles_prefix",
            "RUN_DATE": "run_date",
            "ZOOM_LEVELS": "zoom",
            "WORK_DIR": "work_dir",
            "GDAL2TILES_CMD": "gdal2tiles_cmd",
            "SNOW_WEIGHTS": "snow_weights",
            "SNOW_PREFIX": "snow_prefix",
            "SNOW_DATES_KEY": "snow_dates_key",
            "PROCESS_TASK_DEFINITION": "process_task_definition",
            "ECS_CLUSTER": "ecs_cluster",
            "ASSIGN_PUBLIC_IP": "assign_public_ip",
        }
        int_vars = {
            "MIN_COVER": "min_cover",
            "TILE_PROCESSES": "processes",
            "ORDER_TIMEOUT_SECONDS": "order_timeout_seconds",
            "ORDER_POLL_SECONDS": "order_poll_seconds",
            "UPLOAD_WORKERS": "upload_workers",
            "SNOW_BATCH_SIZE": "snow_batch_size",
            "MAX_CLOUDS": "max_clouds",
            "PROCESS_START_TIMEOUT_SECONDS": "process_start_timeout_seconds",
        }
        for name, field in string_vars.items():
            if env.get(name):
                overrides[field] = env[name].strip()
        for name, field in int_vars.items():
            if env.get(name):
                try:
                    overrides[field] = int(env[name])
                except ValueError:
                    raise ConfigError(f"{name} must be an integer, got {env[name]!r}")
        if env.get("FORCE", "").strip().lower() in ("1", "true", "yes"):
            overrides["force"] = True
        if env.get("MIN_ORDER_FRACTION"):
            overrides["min_order_fraction"] = float(env["MIN_ORDER_FRACTION"])
        if "CLOUD_MASK_TYPES" in env:
            overrides["cloud_mask_types"] = tuple(t.strip() for t in env["CLOUD_MASK_TYPES"].split(",") if t.strip())
        for name, field in (("ORDER_IDS", "order_ids"), ("TASK_SUBNETS", "task_subnets"),
                            ("TASK_SECURITY_GROUPS", "task_security_groups")):
            if env.get(name):
                overrides[field] = tuple(t.strip() for t in env[name].split(",") if t.strip())
        if "SATELLITES" in env:
            overrides["satellites"] = tuple(t.strip() for t in env["SATELLITES"].split(",") if t.strip())
        if "HARMONIZE" in env:
            value = env["HARMONIZE"].strip()
            overrides["harmonize"] = "" if value.lower() in ("", "none", "off") else value
        # "none" turns snow cover off for a run (an empty value can't be passed reliably).
        if overrides.get("snow_weights", "").lower() in ("none", "off"):
            overrides["snow_weights"] = ""
        for field in ("tiles_prefix", "snow_prefix"):
            if field in overrides:
                overrides[field] = overrides[field].strip("/")
        if "run_date" in overrides:
            try:
                date.fromisoformat(overrides["run_date"])
            except ValueError:
                raise ConfigError(f"RUN_DATE must be YYYY-MM-DD, got {overrides['run_date']!r}")

        return cls(
            bucket=require("TILE_BUCKET"),
            planet_api_key=require("PL_API_KEY"),
            **overrides,
        )
