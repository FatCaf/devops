import json
import logging

import httpx
import pytest

from tasks_api.logging_setup import JsonFormatter
from tasks_api.main import REQUEST_ID_HEADER


def access_records(caplog: pytest.LogCaptureFixture) -> list[logging.LogRecord]:
    return [record for record in caplog.records if record.name == "tasks_api.access"]


async def test_metrics_exposes_request_counters_by_route_template(
    client: httpx.AsyncClient,
) -> None:
    await client.get("/tasks/42")

    body = (await client.get("/metrics")).text

    assert 'http_requests_total{method="GET",route="/tasks/{task_id}",status="404"} 1.0' in body
    assert "http_request_duration_seconds_bucket" in body
    assert "db_pool_pool_size" in body


async def test_unknown_path_is_not_a_metric_label(client: httpx.AsyncClient) -> None:
    await client.get("/does-not-exist/123")

    body = (await client.get("/metrics")).text

    assert 'route="unmatched",status="404"' in body
    assert "does-not-exist" not in body


async def test_non_standard_method_is_bucketed_as_other(client: httpx.AsyncClient) -> None:
    await client.request("PURGE-ME-1234", "/tasks")

    body = (await client.get("/metrics")).text

    assert 'method="OTHER"' in body
    assert "PURGE-ME-1234" not in body


async def test_access_log_has_request_fields(
    client: httpx.AsyncClient, caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.INFO, logger="tasks_api.access")

    response = await client.post(
        "/tasks", json={"title": "patient note"}, headers={REQUEST_ID_HEADER: "abc-123"}
    )

    [record] = access_records(caplog)
    assert record.method == "POST"
    assert record.path == "/tasks"
    assert record.status == 201
    assert record.duration_ms >= 0
    assert record.request_id == "abc-123"
    assert response.headers[REQUEST_ID_HEADER] == "abc-123"
    assert "patient note" not in JsonFormatter().format(record)


async def test_invalid_request_id_is_replaced(
    client: httpx.AsyncClient, caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.INFO, logger="tasks_api.access")

    response = await client.get("/healthz", headers={REQUEST_ID_HEADER: "bad id\n{}"})

    generated = response.headers[REQUEST_ID_HEADER]
    assert generated != "bad id\n{}"
    assert len(generated) == 32


def test_json_formatter_emits_single_line_json_with_extras() -> None:
    record = logging.LogRecord("tasks_api", logging.INFO, __file__, 1, "hello", None, None)
    record.status = 200

    line = JsonFormatter().format(record)

    assert "\n" not in line
    payload = json.loads(line)
    assert payload["message"] == "hello"
    assert payload["level"] == "info"
    assert payload["status"] == 200
