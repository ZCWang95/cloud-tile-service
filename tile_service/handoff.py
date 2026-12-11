"""Start the processing task from the order task once the Planet orders are ready."""
import logging
import os
import re
import time
from typing import Callable, List, Mapping, Optional

from tile_service.config import Settings

logger = logging.getLogger(__name__)

CONTAINER_NAME = "tile-service"
# Per-run settings the processing task must see exactly as the order task did. Everything else
# (bucket, secret, weights...) comes from the processing task definition itself.
FORWARD_ENV = (
    "AOI_KEY", "STATE_KEY", "TILES_PREFIX", "SNOW_PREFIX", "SNOW_DATES_KEY", "FORCE",
    "HARMONIZE", "MAX_CLOUDS", "CLOUD_MASK_TYPES", "SATELLITES", "MIN_COVER", "ZOOM_LEVELS",
    "SNOW_WEIGHTS", "SNOW_BATCH_SIZE",
)
# RunTask failures worth waiting out: the account's Fargate vCPU limit or no capacity right now.
RETRYABLE = re.compile(r"limit|capacity|throttl", re.IGNORECASE)
RETRY_SECONDS = 60


class HandoffError(Exception):
    pass


def process_environment(run_date: str, order_ids: List[str], env: Mapping[str, str]) -> List[dict]:
    values = {name: env[name] for name in FORWARD_ENV if env.get(name)}
    # The order task may have resolved "today" itself; pin the date it ordered for.
    values["RUN_DATE"] = run_date
    values["ORDER_IDS"] = ",".join(order_ids)
    return [{"name": k, "value": v} for k, v in values.items()]


def start_processing(
    settings: Settings,
    run_date: str,
    order_ids: List[str],
    ecs=None,
    env: Mapping[str, str] = os.environ,
    sleep: Callable[[float], None] = time.sleep,
    clock: Callable[[], float] = time.monotonic,
) -> str:
    if ecs is None:
        import boto3
        ecs = boto3.client("ecs")
    request = dict(
        cluster=settings.ecs_cluster,
        taskDefinition=settings.process_task_definition,
        launchType="FARGATE",
        startedBy="tile-order-task",
        networkConfiguration={"awsvpcConfiguration": {
            "subnets": list(settings.task_subnets),
            "securityGroups": list(settings.task_security_groups),
            "assignPublicIp": settings.assign_public_ip,
        }},
        overrides={"containerOverrides": [{
            "name": CONTAINER_NAME,
            "environment": process_environment(run_date, order_ids, env),
        }]},
    )
    deadline = clock() + settings.process_start_timeout_seconds
    while True:
        reason = _run_task(ecs, request)
        if reason.startswith("arn:"):
            task_id = reason.rsplit("/", 1)[-1]
            logger.info("Started processing task %s", task_id)
            return task_id
        if not RETRYABLE.search(reason):
            raise HandoffError(f"ECS did not start the processing task: {reason}")
        if clock() >= deadline:
            raise HandoffError(f"Gave up starting the processing task after "
                               f"{settings.process_start_timeout_seconds}s: {reason}")
        logger.info("Processing task not started yet (%s); retrying in %ss", reason, RETRY_SECONDS)
        sleep(RETRY_SECONDS)


def _run_task(ecs, request) -> str:
    """The new task's ARN, or the reason ECS gave for not starting it."""
    try:
        response = ecs.run_task(**request)
    except Exception as e:  # botocore ClientError (throttling, limits) and friends
        return str(e)
    tasks = response.get("tasks") or []
    if tasks:
        return tasks[0]["taskArn"]
    failures = response.get("failures") or [{}]
    return failures[0].get("reason") or "no task and no failure reason"
