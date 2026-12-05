# tasks-api

Small REST API over the `tasks` table in the CloudNativePG cluster `pg` (database `tasks_db`, owner `tasks_app`).
Writes go to `pg-rw`, reads go to `pg-ro` by default. The service never runs DDL: the table is created by the
cluster bootstrap (`k8s/platform/postgres/cluster.yaml`).

Python 3.13, FastAPI, psycopg 3 with `psycopg_pool`, Prometheus metrics, JSON logs. Dependencies are pinned in
`pyproject.toml` and locked in `uv.lock`.

## Endpoints

| Method | Path | Purpose |
|---|---|---|
| GET | `/healthz` | Liveness. Never touches the database. Always `200 {"status":"ok"}` while the process serves HTTP |
| GET | `/readyz` | Readiness. Runs `SELECT 1` on the write pool within `DB_READY_TIMEOUT`; `200` or `503` |
| GET | `/tasks?limit=50&offset=0&primary=false` | List tasks, newest first. Read pool by default; `primary=true` reads from the primary (read-your-writes) |
| GET | `/tasks/{id}?primary=false` | One task or `404` |
| POST | `/tasks` | Body `{"title": "..."}` (1–200 chars after trimming). `201` with `Location` header |
| DELETE | `/tasks/{id}` | `204` or `404` |
| GET | `/metrics` | Prometheus text format |
| GET | `/docs` | OpenAPI UI |

Database unavailability (connection errors, pool timeout, write on a read-only node during failover) returns
`503 {"detail":"database unavailable"}` with `Retry-After: 1`, never `500`. Reads are retried once on a broken
connection; writes are not retried.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `DB_RW_HOST` | required | Primary service, e.g. `pg-rw.database.svc.cluster.local` |
| `DB_RO_HOST` | `DB_RW_HOST` | Replica service, e.g. `pg-ro.database.svc.cluster.local` |
| `DB_PORT` | `5432` | |
| `DB_NAME` | required | `tasks_db` |
| `DB_USER` / `DB_USER_FILE` | required | User name, or path to a file containing it. The file wins |
| `DB_PASSWORD` / `DB_PASSWORD_FILE` | required | Password, or path to a file containing it. The file wins and is re-read on every new connection, so rotated credentials are picked up without a restart |
| `DB_SSLMODE` | `prefer` | libpq `sslmode` (`verify-full` for production) |
| `DB_SSLROOTCERT` | unset | CA bundle path for `verify-ca` / `verify-full` |
| `DB_CONNECT_TIMEOUT` | `3` | Seconds, libpq `connect_timeout` |
| `DB_READY_TIMEOUT` | `2` | Seconds for the `/readyz` check |
| `DB_POOL_MIN_SIZE` | `1` | Per pool (write and read) |
| `DB_POOL_MAX_SIZE` | `5` | Per pool |
| `DB_POOL_TIMEOUT` | `3` | Seconds to wait for a free connection before `503` |
| `DB_POOL_MAX_IDLE` | `300` | Seconds before an idle connection is closed |
| `DB_POOL_MAX_LIFETIME` | `1800` | Seconds before a connection is recycled |
| `DB_POOL_RECONNECT_TIMEOUT` | `300` | Seconds the pool keeps retrying a failed connection |
| `DB_APPLICATION_NAME` | `tasks-api` | Shown in `pg_stat_activity` |
| `LOG_LEVEL` | `INFO` | |
| `HOST` / `PORT` | `0.0.0.0` / `8000` | Only for `python -m tasks_api` |
| `GRACEFUL_SHUTDOWN_SECONDS` | `20` | Only for `python -m tasks_api` |

The write pool connects with `target_session_attrs=read-write`, so a connection that lands on a standby is
rejected. Every connection is checked before it is handed out, so connections broken by a failover are
discarded instead of failing a request.

The process writes nothing to disk and runs as any non-root UID with a read-only root filesystem.

## Logs

One JSON object per line on stdout. Each request produces one `tasks_api.access` line with `method`, `path`,
`route`, `status`, `duration_ms` and `request_id` (taken from `X-Request-ID` or generated, echoed back in the
response). Request bodies, query strings and credentials are never logged.

## Metrics

- `http_requests_total{method,route,status}`
- `http_request_duration_seconds{method,route,status}` (histogram)
- `db_pool_pool_size`, `db_pool_pool_available`, `db_pool_requests_waiting`, `db_pool_pool_max` with label `pool="write|read"`

`route` is the route template (`/tasks/{task_id}`), unknown paths are `unmatched`, so label cardinality stays bounded.

## Run

```bash
uv sync
uv run python -m tasks_api
```

or, equivalently, as the container command:

```bash
uvicorn tasks_api.main:app --host 0.0.0.0 --port 8000
```

Both produce JSON logs only (uvicorn's own access log is disabled in favour of the structured one). On `SIGTERM`
uvicorn stops accepting connections, finishes in-flight requests, then the lifespan closes both pools.

### Locally against the Minikube cluster

```bash
kubectl port-forward -n database svc/pg-rw 5432:5432
```

In another terminal:

```bash
export DB_RW_HOST=127.0.0.1 DB_NAME=tasks_db
export DB_USER=$(kubectl get secret pg-app -n database -o jsonpath='{.data.username}' | base64 -d)
export DB_PASSWORD=$(kubectl get secret pg-app -n database -o jsonpath='{.data.password}' | base64 -d)
uv run python -m tasks_api
curl -s localhost:8000/readyz
curl -s -X POST localhost:8000/tasks -H 'content-type: application/json' -d '{"title":"hello"}'
```

## Tests and lint

```bash
uv sync --frozen
uv run pytest
uv run ruff check .
uv run ruff format --check .
```

Unit tests replace the database with a fake repository. `tests/test_integration.py` is marked `integration` and
runs only when the `DB_*` variables above are set (for example with the port-forward); run it alone with
`uv run pytest -m integration`.

## Not here on purpose

There is no `Dockerfile`, `.dockerignore` or Helm chart in this directory. Packaging and deploying the service
(image, chart, ArgoCD Application, NetworkPolicy, ServiceMonitor, CI) is the stage 3 exercise.
