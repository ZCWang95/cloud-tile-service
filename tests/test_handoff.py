import pytest

from tile_service import handoff
from tile_service.config import Settings


def settings(**kw):
    base = dict(bucket="b", planet_api_key="k", process_task_definition="tile-process", ecs_cluster="c",
                task_subnets=("s1", "s2"), task_security_groups=("sg",), assign_public_ip="ENABLED",
                process_start_timeout_seconds=300)
    base.update(kw)
    return Settings(**base)


class FakeEcs:
    def __init__(self, responses):
        self.responses = list(responses)
        self.requests = []

    def run_task(self, **request):
        self.requests.append(request)
        r = self.responses.pop(0)
        if isinstance(r, Exception):
            raise r
        return r


OK = {"tasks": [{"taskArn": "arn:aws:ecs:us-west-2:1:task/c/abc123"}], "failures": []}
LIMIT = {"tasks": [], "failures": [{"reason": "You've reached the limit on the number of vCPUs you can run concurrently"}]}


def test_starts_processing_task_with_run_settings():
    ecs = FakeEcs([OK])
    env = {"AOI_KEY": "data/aoi/x.geojson", "FORCE": "1", "PL_API_KEY": "secret", "TILE_BUCKET": "b"}
    assert handoff.start_processing(settings(), "2026-12-09", ["o1", "o2"], ecs=ecs, env=env) == "abc123"
    req = ecs.requests[0]
    assert req["taskDefinition"] == "tile-process" and req["cluster"] == "c"
    assert req["networkConfiguration"]["awsvpcConfiguration"] == {
        "subnets": ["s1", "s2"], "securityGroups": ["sg"], "assignPublicIp": "ENABLED"}
    sent = {e["name"]: e["value"] for e in req["overrides"]["containerOverrides"][0]["environment"]}
    assert sent == {"AOI_KEY": "data/aoi/x.geojson", "FORCE": "1", "RUN_DATE": "2026-12-09", "ORDER_IDS": "o1,o2"}


def test_waits_out_vcpu_limit():
    ecs, sleeps = FakeEcs([LIMIT, LIMIT, OK]), []
    assert handoff.start_processing(settings(), "2026-12-09", ["o"], ecs=ecs, env={}, sleep=sleeps.append) == "abc123"
    assert sleeps == [handoff.RETRY_SECONDS] * 2


def test_gives_up_after_timeout():
    now = [0]
    def clock():
        return now[0]
    def sleep(s):
        now[0] += s
    ecs = FakeEcs([LIMIT] * 10)
    with pytest.raises(handoff.HandoffError, match="Gave up"):
        handoff.start_processing(settings(process_start_timeout_seconds=120), "d", ["o"], ecs=ecs, env={},
                                 sleep=sleep, clock=clock)


def test_other_failures_are_not_retried():
    ecs = FakeEcs([{"tasks": [], "failures": [{"reason": "MISSING"}]}])
    with pytest.raises(handoff.HandoffError, match="MISSING"):
        handoff.start_processing(settings(), "d", ["o"], ecs=ecs, env={}, sleep=lambda s: pytest.fail("no retry"))
