import json
import logging
import math
import shutil
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

from tile_service.config import ConfigError, Settings
from tile_service.planet import OrdersClient, fetch_composites, find_orders
from tile_service.storage import S3Storage, file_count
from tile_service.tiles import build_tiles
from tile_service import handoff, snow

logger = logging.getLogger(__name__)

SKIPPED_EXISTS = "Skipped - date already exists"
SKIPPED_COVERAGE = "Skipped - less coverage"
SUCCESS = "Tiles generated successfully"
HANDED_OFF = "Orders ready - processing task started"


def processed_dates(state: str) -> set:
    return {line.strip() for line in state.splitlines() if line.strip()}


def append_date(text: str, run_date: str) -> str:
    # rstrip: a list saved with a trailing newline must not gain a blank line.
    return f"{text.rstrip()}\n{run_date}" if text.strip() else run_date


def run(settings: Settings, storage: S3Storage, orders: OrdersClient, today: Optional[str] = None) -> str:
    run_date = settings.run_date or today or datetime.now(timezone.utc).strftime("%Y-%m-%d")
    logger.info("Starting tile run for %s", run_date)

    state = storage.read_text(settings.state_key) or ""
    already_done = run_date in processed_dates(state)
    if already_done and not settings.force:
        logger.info("The date %s exists already.", run_date)
        return SKIPPED_EXISTS
    if already_done:
        logger.info("The date %s exists already; FORCE is set, so running it again.", run_date)

    if settings.order_ids:
        # Processing task: the order task already placed these orders and waited for them.
        order_ids = list(settings.order_ids)
        logger.info("Processing orders %s", order_ids)
    else:
        aoi = storage.read_text(settings.aoi_key)
        if aoi is None:
            raise RuntimeError(f"AOI s3://{settings.bucket}/{settings.aoi_key} not found")
        work = Path(settings.work_dir)
        work.mkdir(parents=True, exist_ok=True)
        aoi_path = work / "aoi.geojson"
        aoi_path.write_text(aoi, encoding="utf-8")
        feature_count = len(json.loads(aoi).get("features", []))

        order_ids = find_orders(str(aoi_path), run_date, settings.min_cover, str(work), settings.harmonize,
                                settings.max_clouds, settings.cloud_mask_types, settings.satellites)
        logger.info("Orders placed: %s", order_ids)
        # max(1, ...): with one AOI feature, floor(0.5) would let a run with no orders through.
        if len(order_ids) < max(1, math.floor(feature_count * settings.min_order_fraction)):
            logger.info("Skipping: %d orders for %d AOI features.", len(order_ids), feature_count)
            return SKIPPED_COVERAGE

        if settings.process_task_definition:
            # Order task: wait here (0.5 vCPU) rather than in the 4 vCPU processing task.
            for order_id in order_ids:
                orders.wait(order_id)
            handoff.start_processing(settings, run_date, order_ids)
            return HANDED_OFF

    work = Path(settings.work_dir)
    work.mkdir(parents=True, exist_ok=True)
    composites = fetch_composites(orders, order_ids, str(work / "downloads"), str(work / "basemaps"))
    if not composites:
        raise RuntimeError("Orders completed but produced no composite.tif files")

    date_folder = run_date.replace("-", "")
    out_dir = work / date_folder
    build_tiles(
        composites,
        str(out_dir),
        str(work / "scratch"),
        zoom=settings.zoom,
        processes=settings.processes,
        gdal2tiles_cmd=settings.gdal2tiles_cmd,
    )
    if not out_dir.exists() or file_count(str(out_dir)) == 0:
        raise RuntimeError("gdal2tiles produced no output")

    storage.upload_dir(str(out_dir), f"{settings.tiles_prefix}/{date_folder}", workers=settings.upload_workers)
    # Only record the date once every tile is uploaded, so a failed run is retried next time.
    if not already_done:
        storage.write_text(settings.state_key, append_date(state, run_date))

    if settings.snow_weights:
        # The basemap date is already recorded, so a failure here (which still fails the task and
        # sends the alert) doesn't make the next run order the same imagery again.
        add_snow_cover(settings, storage, composites, run_date, work)
    return SUCCESS


def add_snow_cover(settings: Settings, storage, composites, run_date: str, work: Path) -> None:
    date_folder = run_date.replace("-", "")
    out_dir = work / f"snow_{date_folder}"
    model = snow.load_model(settings.snow_weights, threads=settings.processes)
    snow_pixels, valid_pixels = snow.build_snow_tiles(
        model,
        composites,
        str(out_dir),
        str(work / "snow_scratch"),
        zoom=settings.zoom,
        processes=settings.processes,
        gdal2tiles_cmd=settings.gdal2tiles_cmd,
        batch_size=settings.snow_batch_size,
    )
    if not out_dir.exists() or file_count(str(out_dir)) == 0:
        raise RuntimeError("gdal2tiles produced no snow cover tiles")
    logger.info("Snow cover %s: %.1f%% of %d valid pixels", run_date,
                100.0 * snow_pixels / valid_pixels, valid_pixels)
    storage.upload_dir(str(out_dir), f"{settings.snow_prefix}/{date_folder}", workers=settings.upload_workers)
    # SnowViz lists dates as YYYY-MM-DD and loads <snow_prefix>/<YYYYMMDD>/.
    dates = storage.read_text(settings.snow_dates_key) or ""
    if run_date not in processed_dates(dates):
        storage.write_text(settings.snow_dates_key, append_date(dates, run_date))


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    try:
        settings = Settings.from_env()
    except ConfigError as e:
        logger.error("%s", e)
        return 2

    storage = S3Storage(settings.bucket)
    orders = OrdersClient(
        settings.planet_api_key,
        poll_seconds=settings.order_poll_seconds,
        timeout_seconds=settings.order_timeout_seconds,
    )
    try:
        message = run(settings, storage, orders)
    except Exception:
        logger.exception("Tile run failed")
        return 1
    finally:
        shutil.rmtree(settings.work_dir, ignore_errors=True)
    logger.info(message)
    return 0
