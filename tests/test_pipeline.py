import json
from pathlib import Path

import pytest

from tile_service import pipeline
from tile_service.config import ConfigError, Settings

AOI = json.dumps({"type": "FeatureCollection", "features": [{}, {}, {}, {}]})


class FakeStorage:
    def __init__(self, objects):
        self.objects = dict(objects)
        self.uploads = []

    def read_text(self, key):
        return self.objects.get(key)

    def write_text(self, key, text):
        self.objects[key] = text

    def upload_dir(self, local_dir, prefix, workers=32):
        self.uploads.append(prefix)
        return 1


@pytest.fixture
def settings(tmp_path):
    return Settings(bucket="b", planet_api_key="k", work_dir=str(tmp_path / "work"))


def test_skips_when_date_already_processed(settings, monkeypatch):
    storage = FakeStorage({settings.state_key: "2024-01-01\n2024-01-02"})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: pytest.fail("should not order"))
    assert pipeline.run(settings, storage, None, today="2024-01-02") == pipeline.SKIPPED_EXISTS


def test_skips_when_too_few_orders(settings, monkeypatch):
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: AOI})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: ["only-one"])
    assert pipeline.run(settings, storage, None, today="2024-01-03") == pipeline.SKIPPED_COVERAGE
    assert storage.objects[settings.state_key] == ""


def test_success_uploads_then_records_date(settings, monkeypatch):
    storage = FakeStorage({settings.state_key: "2024-01-01", settings.aoi_key: AOI})
    calls = {}
    monkeypatch.setattr(pipeline, "find_orders", lambda aoi, date, cover, work, harmonize, max_clouds, mask_types, satellites: calls.setdefault("date", date) and ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: [Path("a.tif")])

    def fake_build_tiles(tifs, out_dir, scratch, **kwargs):
        Path(out_dir, "8").mkdir(parents=True)
        Path(out_dir, "8", "1.png").write_bytes(b"x")

    monkeypatch.setattr(pipeline, "build_tiles", fake_build_tiles)

    assert pipeline.run(settings, storage, None, today="2024-01-05") == pipeline.SUCCESS
    assert calls["date"] == "2024-01-05"
    assert storage.uploads == ["data/planet_daily/20240105"]
    assert storage.objects[settings.state_key] == "2024-01-01\n2024-01-05"


def test_failed_tiling_does_not_record_date(settings, monkeypatch):
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: AOI})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: [Path("a.tif")])
    monkeypatch.setattr(pipeline, "build_tiles", lambda *a, **k: None)

    with pytest.raises(RuntimeError, match="no output"):
        pipeline.run(settings, storage, None, today="2024-01-05")
    assert storage.objects[settings.state_key] == ""
    assert storage.uploads == []


def test_settings_from_env():
    s = Settings.from_env({"TILE_BUCKET": "b", "PL_API_KEY": "k", "TILES_PREFIX": "/x/y/", "TILE_PROCESSES": "4"})
    assert (s.bucket, s.tiles_prefix, s.processes) == ("b", "x/y", 4)


@pytest.mark.parametrize("env", [{"PL_API_KEY": "k"}, {"TILE_BUCKET": "b", "PL_API_KEY": "k", "RUN_DATE": "01/02/2024"}])
def test_settings_rejects_bad_env(env):
    with pytest.raises(ConfigError):
        Settings.from_env(env)


def fake_tiles(tifs, out_dir, scratch, **kwargs):
    Path(out_dir, "8").mkdir(parents=True)
    Path(out_dir, "8", "1.png").write_bytes(b"x")


def test_snow_cover_after_basemap(tmp_path, monkeypatch):
    settings = Settings(bucket="b", planet_api_key="k", work_dir=str(tmp_path / "work"), snow_weights="w.pt",
                        snow_prefix="data/asu_snow/aoi1", snow_dates_key="data/asu_snow/aoi1/asu_snow_dates.txt")
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: AOI, settings.snow_dates_key: "2024-01-01\n"})
    harmonize = {}
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: harmonize.setdefault("v", a[4]) and ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: [Path("a.tif")])
    monkeypatch.setattr(pipeline, "build_tiles", fake_tiles)
    monkeypatch.setattr(pipeline.snow, "load_model", lambda path, threads=0: "model")
    monkeypatch.setattr(pipeline.snow, "build_snow_tiles",
                        lambda model, tifs, out_dir, scratch, **k: fake_tiles(tifs, out_dir, scratch) or (3, 10))

    assert pipeline.run(settings, storage, None, today="2024-01-05") == pipeline.SUCCESS
    assert harmonize["v"] == "Sentinel-2"
    assert storage.uploads == ["data/planet_daily/20240105", "data/asu_snow/aoi1/20240105"]
    assert storage.objects[settings.snow_dates_key] == "2024-01-01\n2024-01-05"


def test_snow_failure_keeps_basemap_date(tmp_path, monkeypatch):
    settings = Settings(bucket="b", planet_api_key="k", work_dir=str(tmp_path / "work"), snow_weights="w.pt")
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: AOI})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: [Path("a.tif")])
    monkeypatch.setattr(pipeline, "build_tiles", fake_tiles)
    monkeypatch.setattr(pipeline.snow, "load_model", lambda path, threads=0: "model")
    monkeypatch.setattr(pipeline.snow, "build_snow_tiles", lambda *a, **k: (0, 1))

    with pytest.raises(RuntimeError, match="snow cover"):
        pipeline.run(settings, storage, None, today="2024-01-05")
    assert storage.objects[settings.state_key] == "2024-01-05"
    assert settings.snow_dates_key not in storage.objects


def test_snow_off_by_default(settings, monkeypatch):
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: AOI})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: [Path("a.tif")])
    monkeypatch.setattr(pipeline, "build_tiles", fake_tiles)
    monkeypatch.setattr(pipeline.snow, "load_model", lambda *a, **k: pytest.fail("snow should be off"))
    assert pipeline.run(settings, storage, None, today="2024-01-05") == pipeline.SUCCESS


def test_settings_snow_and_harmonize_env():
    base = {"TILE_BUCKET": "b", "PL_API_KEY": "k"}
    s = Settings.from_env({**base, "SNOW_WEIGHTS": "/w.pt", "SNOW_PREFIX": "/data/asu_snow/x/", "SNOW_BATCH_SIZE": "2"})
    assert (s.snow_weights, s.snow_prefix, s.snow_batch_size, s.harmonize) == ("/w.pt", "data/asu_snow/x", 2, "Sentinel-2")
    s = Settings.from_env({**base, "SNOW_WEIGHTS": "none", "HARMONIZE": "none"})
    assert (s.snow_weights, s.harmonize) == ("", "")
    s = Settings.from_env({**base, "MAX_CLOUDS": "30", "CLOUD_MASK_TYPES": "cloud, haze"})
    assert (s.max_clouds, s.cloud_mask_types) == (30, ("cloud", "haze"))
    assert Settings.from_env(base).cloud_mask_types == ("cloud", "shadow")


def test_skips_single_feature_aoi_without_orders(settings, monkeypatch):
    one = json.dumps({"type": "FeatureCollection", "features": [{}]})
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: one})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: [])
    assert pipeline.run(settings, storage, None, today="2024-01-03") == pipeline.SKIPPED_COVERAGE


def _fake_tiles(tifs, out_dir, scratch, **kwargs):
    Path(out_dir, "8").mkdir(parents=True)
    Path(out_dir, "8", "1.png").write_bytes(b"x")


def test_force_reruns_processed_date_without_listing_it_twice(settings, monkeypatch):
    settings = Settings(bucket="b", planet_api_key="k", work_dir=settings.work_dir, force=True)
    storage = FakeStorage({settings.state_key: "2024-01-01\n2024-01-05\n", settings.aoi_key: AOI})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: [Path("a.tif")])
    monkeypatch.setattr(pipeline, "build_tiles", _fake_tiles)

    assert pipeline.run(settings, storage, None, today="2024-01-05") == pipeline.SUCCESS
    assert storage.uploads == ["data/planet_daily/20240105"]
    assert storage.objects[settings.state_key] == "2024-01-01\n2024-01-05\n"


def test_date_list_with_trailing_newline_gets_no_blank_line(settings, monkeypatch):
    storage = FakeStorage({settings.state_key: "2024-01-01\n", settings.aoi_key: AOI})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: [Path("a.tif")])
    monkeypatch.setattr(pipeline, "build_tiles", _fake_tiles)

    pipeline.run(settings, storage, None, today="2024-01-05")
    assert storage.objects[settings.state_key] == "2024-01-01\n2024-01-05"


@pytest.mark.parametrize("value,expected", [("1", True), ("true", True), ("", False), ("0", False)])
def test_settings_force_env(value, expected):
    env = {"TILE_BUCKET": "b", "PL_API_KEY": "k", "FORCE": value}
    assert Settings.from_env(env).force is expected


class FakeOrders:
    def __init__(self):
        self.waited = []

    def wait(self, order_id):
        self.waited.append(order_id)
        return {}


def test_order_task_waits_then_hands_off(settings, monkeypatch):
    settings = Settings(bucket="b", planet_api_key="k", work_dir=settings.work_dir, process_task_definition="p")
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: AOI})
    orders, started = FakeOrders(), []
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: ["a", "b"])
    monkeypatch.setattr(pipeline, "fetch_composites", lambda *a: pytest.fail("order task must not download"))
    monkeypatch.setattr(pipeline.handoff, "start_processing", lambda s, d, ids: started.append((d, ids)))

    assert pipeline.run(settings, storage, orders, today="2024-01-05") == pipeline.HANDED_OFF
    assert orders.waited == ["a", "b"]
    assert started == [("2024-01-05", ["a", "b"])]
    assert storage.objects[settings.state_key] == "" and storage.uploads == []


def test_order_task_skips_without_handoff(settings, monkeypatch):
    settings = Settings(bucket="b", planet_api_key="k", work_dir=settings.work_dir, process_task_definition="p")
    storage = FakeStorage({settings.state_key: "", settings.aoi_key: AOI})
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: [])
    monkeypatch.setattr(pipeline.handoff, "start_processing", lambda *a: pytest.fail("no handoff"))
    assert pipeline.run(settings, storage, FakeOrders(), today="2024-01-05") == pipeline.SKIPPED_COVERAGE


def test_processing_task_uses_given_orders(settings, monkeypatch):
    settings = Settings(bucket="b", planet_api_key="k", work_dir=settings.work_dir, order_ids=("a", "b"))
    storage = FakeStorage({settings.state_key: "2024-01-01"})  # no AOI needed
    got = {}
    monkeypatch.setattr(pipeline, "find_orders", lambda *a: pytest.fail("must not order again"))
    monkeypatch.setattr(pipeline, "fetch_composites", lambda o, ids, *a: got.setdefault("ids", ids) and [Path("a.tif")])
    monkeypatch.setattr(pipeline, "build_tiles", _fake_tiles)

    assert pipeline.run(settings, storage, None, today="2024-01-05") == pipeline.SUCCESS
    assert got["ids"] == ["a", "b"]
    assert storage.objects[settings.state_key] == "2024-01-01\n2024-01-05"


def test_settings_split_env():
    env = {"TILE_BUCKET": "b", "PL_API_KEY": "k", "PROCESS_TASK_DEFINITION": "p", "ECS_CLUSTER": "c",
           "TASK_SUBNETS": "s1, s2", "TASK_SECURITY_GROUPS": "sg", "ASSIGN_PUBLIC_IP": "ENABLED",
           "ORDER_IDS": "o1,o2"}
    s = Settings.from_env(env)
    assert (s.process_task_definition, s.ecs_cluster, s.assign_public_ip) == ("p", "c", "ENABLED")
    assert s.task_subnets == ("s1", "s2") and s.task_security_groups == ("sg",) and s.order_ids == ("o1", "o2")
