"""Snow cover from the SnowSeg UNet (https://github.com/ASUCenterForHydrologicInnovations/snow-seg).

The model was trained on harmonized PlanetScope surface reflectance (Salt-Verde, lidar labels). It
takes raw reflectance in R, G, B order as 512 x 512 patches and returns two classes (no snow, snow).
Each composite is predicted patch by patch into a mask GeoTIFF, the masks are colored like the
SnowViz "ASU Snow Product" legend (snow dark blue, no snow translucent white, no data transparent) and tiled.
"""
import contextlib
import logging
import shlex
from pathlib import Path
from typing import Iterator, List, Optional, Sequence, Tuple

import numpy as np
import rasterio
from rasterio.windows import Window

from tile_service.planet import udm2_path
from tile_service.tiles import run

logger = logging.getLogger(__name__)

PATCH = 512
NO_SNOW, SNOW, NODATA = 0, 1, 255
# Composite bands are B, G, R, NIR; the model reads R, G, B.
RGB_BANDS = (3, 2, 1)
SNOW_RGBA = (5, 23, 93, 255)
# No snow is a light white veil so the imagery shows through; snow stays opaque.
NO_SNOW_RGBA = (255, 255, 255, 90)
# UDM2 bands (1-based) whose flagged pixels become no data: shadow, heavy haze, cloud. The model
# only sees R, G, B and would call cloud snow. UDM2's own snow band (2) is left alone.
UDM2_CLOUD_BANDS = (3, 5, 6)


def load_model(weights_path: str, threads: int = 0):
    import torch

    from tile_service.snowseg.unet import Unet

    if threads:
        torch.set_num_threads(threads)
    model = Unet(backbone_name="resnet50", pretrained=False, encoder_freeze=True, classes=2)
    # weights_only: the file is a plain state dict, so nothing in it gets executed.
    model.load_state_dict(torch.load(weights_path, map_location="cpu", weights_only=True))
    model.eval()
    return model


def patch_windows(width: int, height: int, size: int = PATCH) -> Iterator[Window]:
    """Non-overlapping size x size windows covering the raster; edge windows are clipped."""
    for row in range(0, height, size):
        for col in range(0, width, size):
            yield Window(col, row, min(size, width - col), min(size, height - row))


def predict_patches(model, patches: np.ndarray) -> np.ndarray:
    """(N, 3, PATCH, PATCH) float32 -> (N, PATCH, PATCH) uint8 class ids."""
    import torch

    with torch.inference_mode():
        logits = model(torch.from_numpy(patches))
    return logits.argmax(1).numpy().astype(np.uint8)


def open_udm2(path: Optional[Path], src) -> Optional[rasterio.DatasetReader]:
    """The composite's UDM2 if it exists and is on the same grid, else None (logged)."""
    if path is None or not Path(path).exists():
        logger.warning("%s: no UDM2, clouds are not masked", Path(src.name).name)
        return None
    udm = rasterio.open(path)
    if (udm.width, udm.height, udm.transform) != (src.width, src.height, src.transform) or udm.count < max(UDM2_CLOUD_BANDS):
        logger.warning("%s: UDM2 is not on the composite's grid, clouds are not masked", Path(src.name).name)
        udm.close()
        return None
    return udm


def predict_raster(model, src_path: Path, dst_path: Path, batch_size: int = 4,
                   udm2: Optional[Path] = None) -> Tuple[int, int]:
    """Write a uint8 mask (0 no snow, 1 snow, 255 no data) for one composite. Returns (snow, valid) pixel counts.

    Pixels the UDM2 flags as cloud, heavy haze or shadow are no data."""
    with rasterio.open(src_path) as src, contextlib.ExitStack() as stack:
        udm = open_udm2(udm2, src)
        if udm is not None:
            stack.callback(udm.close)
        clouded = 0
        profile = src.profile.copy()
        profile.update(driver="GTiff", count=1, dtype="uint8", nodata=NODATA, compress="deflate",
                       tiled=True, blockxsize=256, blockysize=256, photometric="minisblack")
        profile.pop("interleave", None)
        windows = list(patch_windows(src.width, src.height))
        snow = valid = 0
        with rasterio.open(dst_path, "w", **profile) as dst:
            for start in range(0, len(windows), batch_size):
                batch = windows[start:start + batch_size]
                patches = np.zeros((len(batch), 3, PATCH, PATCH), dtype=np.float32)
                for i, window in enumerate(batch):
                    # Edge patches are zero-padded, as torchgeo's GridGeoSampler did in training.
                    patches[i, :, :window.height, :window.width] = src.read(RGB_BANDS, window=window)
                classes = predict_patches(model, patches)
                for i, window in enumerate(batch):
                    image = patches[i, :, :window.height, :window.width]
                    mask = classes[i, :window.height, :window.width].copy()
                    empty = (image <= 0).any(axis=0)
                    mask[empty] = NODATA
                    if udm is not None:
                        cloud = (udm.read(UDM2_CLOUD_BANDS, window=window) == 1).any(axis=0) & ~empty
                        clouded += int(np.count_nonzero(cloud))
                        mask[cloud] = NODATA
                    snow += int(np.count_nonzero(mask == SNOW))
                    valid += int(np.count_nonzero(mask != NODATA))
                    dst.write(mask, 1, window=window)
    logger.info("%s: %d windows, snow on %.1f%% of %d valid pixels, %d cloud/haze/shadow pixels masked",
                src_path.name, len(windows), 100.0 * snow / valid if valid else 0.0, valid, clouded)
    return snow, valid


def colorize(mask_path: Path, dst_path: Path) -> None:
    """Mask -> RGBA GeoTIFF in the SnowViz legend colors, no data fully transparent."""
    with rasterio.open(mask_path) as src:
        mask = src.read(1)
        profile = src.profile.copy()
    rgba = np.zeros((4,) + mask.shape, dtype=np.uint8)
    for value, color in ((SNOW, SNOW_RGBA), (NO_SNOW, NO_SNOW_RGBA)):
        rgba[:, mask == value] = np.array(color, dtype=np.uint8)[:, None]
    profile.update(count=4, nodata=None, photometric="rgb", alpha="yes")
    with rasterio.open(dst_path, "w", **profile) as dst:
        dst.write(rgba)


def build_snow_tiles(
    model,
    composites: Sequence[Path],
    out_dir: str,
    scratch_dir: str,
    zoom: str = "8-15",
    processes: int = 1,
    gdal2tiles_cmd: str = "gdal2tiles",
    batch_size: int = 4,
) -> Tuple[int, int]:
    """Predict, color and tile every composite. Returns total (snow, valid) pixel counts."""
    scratch = Path(scratch_dir)
    scratch.mkdir(parents=True, exist_ok=True)
    colored: List[Path] = []
    snow_total = valid_total = 0
    for tif in composites:
        mask = scratch / f"{tif.stem}_snowmask.tif"
        snow, valid = predict_raster(model, tif, mask, batch_size=batch_size, udm2=udm2_path(tif))
        if not valid:
            logger.warning("Skipping %s: no valid pixels", tif.name)
            continue
        snow_total += snow
        valid_total += valid
        rgba = scratch / f"{tif.stem}_snow_rgba.tif"
        colorize(mask, rgba)
        mask.unlink()
        colored.append(rgba)
    if not colored:
        raise RuntimeError("No usable composites for snow cover")

    vrt = scratch / "snow_merged.vrt"
    run(["gdalbuildvrt", str(vrt)] + [str(p) for p in colored])
    # Nearest neighbour keeps the two classes crisp at every zoom level.
    run(shlex.split(gdal2tiles_cmd) + ["-z", zoom, "-r", "near", "--exclude", f"--processes={processes}",
                                       str(vrt), out_dir])
    return snow_total, valid_total
