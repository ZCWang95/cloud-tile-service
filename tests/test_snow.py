import os
from pathlib import Path

import numpy as np
import pytest
import rasterio
from rasterio.transform import from_origin

from tile_service import snow


def write_composite(path, image):
    with rasterio.open(path, "w", driver="GTiff", width=image.shape[2], height=image.shape[1], count=image.shape[0],
                       dtype=image.dtype, crs="EPSG:32612", transform=from_origin(500000, 3750000, 3, 3),
                       nodata=0) as dst:
        dst.write(image)


class BrightIsSnow:
    """Stands in for the UNet: logits that call a pixel snow when its red value (channel 0) > 5000."""

    def __call__(self, batch):
        import torch

        red = batch[:, 0]
        return torch.stack([5000 - red, red - 5000], dim=1)


def test_patch_windows_cover_raster_without_overlap():
    windows = list(snow.patch_windows(1100, 600))
    assert len(windows) == 3 * 2
    assert sum(w.width * w.height for w in windows) == 1100 * 600
    assert (windows[-1].col_off, windows[-1].row_off, windows[-1].width, windows[-1].height) == (1024, 512, 76, 88)


def test_predict_raster_reads_rgb_and_marks_nodata(tmp_path):
    pytest.importorskip("torch")
    image = np.full((4, 600, 700), 1000, dtype=np.uint16)
    image[2, :, 350:] = 8000          # band 3 (red) bright on the right half -> snow
    image[0, :50, :] = 0              # band 1 (blue) empty on the top rows -> no data
    src, dst = tmp_path / "c.tif", tmp_path / "m.tif"
    write_composite(src, image)

    snow_px, valid = snow.predict_raster(BrightIsSnow(), src, dst, batch_size=3)

    with rasterio.open(dst) as f:
        mask = f.read(1)
        assert f.crs.to_epsg() == 32612 and f.nodata == snow.NODATA
    assert (mask[:50] == snow.NODATA).all()
    assert (mask[50:, :350] == snow.NO_SNOW).all()
    assert (mask[50:, 350:] == snow.SNOW).all()
    assert (snow_px, valid) == (550 * 350, 550 * 700)


def test_colorize_uses_legend_colors(tmp_path):
    mask = np.array([[snow.SNOW, snow.NO_SNOW, snow.NODATA]], dtype=np.uint8)
    src, dst = tmp_path / "m.tif", tmp_path / "rgba.tif"
    with rasterio.open(src, "w", driver="GTiff", width=3, height=1, count=1, dtype="uint8", nodata=snow.NODATA,
                       crs="EPSG:32612", transform=from_origin(0, 3, 3, 3)) as f:
        f.write(mask, 1)
    snow.colorize(src, dst)
    with rasterio.open(dst) as f:
        rgba = f.read()
    assert tuple(rgba[:, 0, 0]) == snow.SNOW_RGBA
    assert tuple(rgba[:, 0, 1]) == snow.NO_SNOW_RGBA
    assert rgba[3, 0, 2] == 0


def test_build_snow_tiles_runs_gdal2tiles_nearest(tmp_path, monkeypatch):
    commands = []
    monkeypatch.setattr(snow, "run", commands.append)
    monkeypatch.setattr(snow, "predict_raster", lambda model, src, dst, batch_size, udm2: (Path(dst).write_bytes(b"") or (2, 5)))
    monkeypatch.setattr(snow, "colorize", lambda src, dst: Path(dst).write_bytes(b""))
    totals = snow.build_snow_tiles("m", [Path("a.tif"), Path("b.tif")], str(tmp_path / "out"), str(tmp_path / "s"),
                                   zoom="8-15", processes=4, gdal2tiles_cmd="python -m g2t")
    assert totals == (4, 10)
    assert commands[0][0] == "gdalbuildvrt" and len(commands[0]) == 4
    assert commands[1][:3] == ["python", "-m", "g2t"]
    assert ["-r", "near"] == commands[1][5:7] and "--exclude" in commands[1]


def test_unet_loads_released_weights():
    """Set SNOW_WEIGHTS to the downloaded unet_model_weights_harmonized.pt to run this."""
    weights = Path(os.environ.get("SNOW_WEIGHTS", "/opt/snowseg/unet_model_weights_harmonized.pt"))
    if not weights.exists():
        pytest.skip("SnowSeg weights not available")
    model = snow.load_model(str(weights))
    out = snow.predict_patches(model, np.zeros((1, 3, snow.PATCH, snow.PATCH), dtype=np.float32))
    assert out.shape == (1, snow.PATCH, snow.PATCH)


def test_predict_raster_masks_udm2_cloud_and_shadow(tmp_path):
    pytest.importorskip("torch")
    image = np.full((4, 600, 700), 8000, dtype=np.uint16)   # all bright -> all snow
    src, udm2, dst = tmp_path / "c.tif", tmp_path / "c_udm2.tif", tmp_path / "m.tif"
    write_composite(src, image)
    flags = np.zeros((8, 600, 700), dtype=np.uint8)
    flags[5, :100, :] = 1        # band 6 cloud on the top rows
    flags[2, :, :50] = 1         # band 3 shadow on the left columns
    flags[1, 300:, :] = 1        # band 2 snow is not masked
    write_composite(udm2, flags)

    snow_px, valid = snow.predict_raster(BrightIsSnow(), src, dst, udm2=udm2)

    with rasterio.open(dst) as f:
        mask = f.read(1)
    assert (mask[:100] == snow.NODATA).all() and (mask[:, :50] == snow.NODATA).all()
    assert (mask[100:, 50:] == snow.SNOW).all()
    assert snow_px == valid == 500 * 650


def test_predict_raster_without_udm2_masks_nothing(tmp_path):
    pytest.importorskip("torch")
    src, dst = tmp_path / "c.tif", tmp_path / "m.tif"
    write_composite(src, np.full((4, 100, 100), 8000, dtype=np.uint16))
    assert snow.predict_raster(BrightIsSnow(), src, dst, udm2=tmp_path / "missing.tif") == (10000, 10000)
