# syntax=docker/dockerfile:1.7
FROM ghcr.io/osgeo/gdal:ubuntu-small-3.9.0

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3-venv \
    && rm -rf /var/lib/apt/lists/*

# App dependencies live in their own venv so they can't clash with the system
# Python packages GDAL's own scripts (gdal2tiles) rely on.
RUN python3 -m venv /opt/venv
ENV PATH="/opt/venv/bin:${PATH}"

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# CPU-only PyTorch for the SnowSeg UNet (snow cover); the CUDA wheels would add ~4 GB.
RUN pip install --no-cache-dir --index-url https://download.pytorch.org/whl/cpu \
    torch==2.5.1 torchvision==0.20.1

# SnowSeg UNet weights (MIT), pinned by checksum.
ADD --checksum=sha256:68ec82315fc00261263bb92f72777ead23241ca09b17b5799916abe2c40293d5 \
    https://github.com/maneeshsistla8/snow-seg/releases/download/v1.0/unet_model_weights_harmonized.pt \
    /opt/snowseg/unet_model_weights_harmonized.pt
RUN chmod 644 /opt/snowseg/unet_model_weights_harmonized.pt

COPY planetcoveragefinder-main/ /tmp/planetcoveragefinder/
RUN pip install --no-cache-dir /tmp/planetcoveragefinder && rm -rf /tmp/planetcoveragefinder

COPY tile_service/ tile_service/

# gdal2tiles needs the system Python that has the GDAL bindings, not the venv.
# PL_API_KEY and TILE_BUCKET are injected by the ECS task definition at runtime.
ENV GDAL2TILES_CMD="/usr/bin/python3 -m osgeo_utils.gdal2tiles" \
    WORK_DIR=/tmp/tile-service \
    SNOW_WEIGHTS=/opt/snowseg/unet_model_weights_harmonized.pt \
    PYTHONUNBUFFERED=1

RUN useradd --create-home tiles
USER tiles

CMD ["python", "-m", "tile_service"]
