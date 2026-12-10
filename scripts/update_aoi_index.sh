#!/usr/bin/env bash
# Rebuild s3://<bucket>/<aoi_prefix>/index.json, the list of named AOIs the SnowViz web app reads
# to find per-AOI tiles: [{"name": ..., "bbox": [west, south, east, north]}, ...], sorted by name.
# scripts/run_date.sh --aoi calls this after uploading an AOI.
# Usage: scripts/update_aoi_index.sh   (TILE_BUCKET / AOI_PREFIX from the environment or terraform output)
set -euo pipefail

cd "$(dirname "$0")/.."
TILE_BUCKET="${TILE_BUCKET:-$(terraform -chdir=infra output -raw bucket)}"
AOI_PREFIX="${AOI_PREFIX:-$(terraform -chdir=infra output -raw aoi_prefix 2>/dev/null || echo data/aoi)}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
aws s3 cp "s3://$TILE_BUCKET/$AOI_PREFIX/" "$WORK/" --recursive --exclude "*" --include "*.geojson" --only-show-errors

python3 - "$WORK" > "$WORK/index.json" <<'EOF'
import json, pathlib, sys

def coords(geometry):
    if geometry["type"] == "GeometryCollection":
        for g in geometry["geometries"]:
            yield from coords(g)
        return
    stack = [geometry["coordinates"]]
    while stack:
        c = stack.pop()
        if isinstance(c[0], (int, float)):
            yield c
        else:
            stack.extend(c)

index = []
for path in sorted(pathlib.Path(sys.argv[1]).glob("*.geojson")):
    points = [p for f in json.loads(path.read_text())["features"] if f.get("geometry") for p in coords(f["geometry"])]
    if not points:
        continue
    xs, ys = [p[0] for p in points], [p[1] for p in points]
    index.append({"name": path.stem, "bbox": [round(min(xs), 6), round(min(ys), 6), round(max(xs), 6), round(max(ys), 6)]})
json.dump(index, sys.stdout, indent=1)
EOF

# Short cache so a new AOI shows up in the web app within a minute.
aws s3 cp "$WORK/index.json" "s3://$TILE_BUCKET/$AOI_PREFIX/index.json" \
  --content-type application/json --cache-control "public, max-age=60" --only-show-errors
echo "Updated s3://$TILE_BUCKET/$AOI_PREFIX/index.json: $(python3 -c 'import json,sys; print(", ".join(a["name"] for a in json.load(open(sys.argv[1]))))' "$WORK/index.json")"
