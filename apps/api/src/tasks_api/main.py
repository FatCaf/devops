import logging
import os
import re
import time
import uuid
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request, Response, status
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, CollectorRegistry, generate_latest
from psycopg_pool import AsyncConnectionPool

from tasks_api.cache import CacheService
from tasks_api.config import (
    load_database_settings,
    load_log_level,
    load_rabbitmq_settings,
    load_redis_settings,
)
from tasks_api.database import Database, PostgresTaskRepository
from tasks_api.logging_setup import configure_logging
from tasks_api.metrics import CacheMetrics, HttpMetrics, PoolStatsCollector
from tasks_api.queue import RabbitMQPublisher
from tasks_api.repository import DatabaseUnavailableError
from tasks_api.routes import router

REQUEST_ID_HEADER = "X-Request-ID"
REQUEST_ID_PATTERN = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
UNMATCHED_ROUTE = "unmatched"
RETRY_AFTER_SECONDS = "1"

access_logger = logging.getLogger("tasks_api.access")
logger = logging.getLogger("tasks_api")


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    database = Database(load_database_settings(os.environ))
    await database.open()
    cache_metrics = getattr(app.state, "cache_metrics", None)
    cache = CacheService(load_redis_settings(os.environ), cache_metrics)
    await cache.open()
    publisher = RabbitMQPublisher(load_rabbitmq_settings(os.environ))
    await publisher.open()

    app.state.database = database
    app.state.repository = PostgresTaskRepository(database)
    app.state.readiness = database
    app.state.cache = cache
    app.state.publisher = publisher
    try:
        yield
    finally:
        logger.info("shutting down")
        await publisher.close()
        await cache.close()
        await database.close()


def request_id_from(request: Request) -> str:
    incoming = request.headers.get(REQUEST_ID_HEADER, "")
    if REQUEST_ID_PATTERN.fullmatch(incoming):
        return incoming
    return uuid.uuid4().hex


def route_template(request: Request) -> str:
    route = request.scope.get("route")
    return getattr(route, "path", UNMATCHED_ROUTE)


def log_request(request: Request, status_code: int, duration: float, request_id: str) -> None:
    access_logger.info(
        "request",
        extra={
            "method": request.method,
            "path": request.url.path,
            "route": route_template(request),
            "status": status_code,
            "duration_ms": round(duration * 1000, 2),
            "request_id": request_id,
        },
    )


def install_observability(app: FastAPI, http_metrics: HttpMetrics) -> None:
    @app.middleware("http")
    async def observe_request(
        request: Request, call_next: Callable[[Request], Awaitable[Response]]
    ) -> Response:
        request_id = request_id_from(request)
        started = time.perf_counter()
        status_code = status.HTTP_500_INTERNAL_SERVER_ERROR
        try:
            response = await call_next(request)
            status_code = response.status_code
            response.headers[REQUEST_ID_HEADER] = request_id
            return response
        finally:
            duration = time.perf_counter() - started
            http_metrics.observe(request.method, route_template(request), status_code, duration)
            log_request(request, status_code, duration, request_id)


def install_error_handlers(app: FastAPI) -> None:
    @app.exception_handler(DatabaseUnavailableError)
    async def database_unavailable(_: Request, error: DatabaseUnavailableError) -> JSONResponse:
        logger.warning("database unavailable", extra={"error": str(error)})
        return JSONResponse(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            content={"detail": "database unavailable"},
            headers={"Retry-After": RETRY_AFTER_SECONDS},
        )


def install_metrics_endpoint(app: FastAPI, registry: CollectorRegistry) -> None:
    @app.get("/metrics", include_in_schema=False)
    async def metrics() -> Response:
        return Response(content=generate_latest(registry), media_type=CONTENT_TYPE_LATEST)


def database_pools(app: FastAPI) -> Callable[[], tuple[AsyncConnectionPool, ...]]:
    def pools() -> tuple[AsyncConnectionPool, ...]:
        database: Database | None = getattr(app.state, "database", None)
        return database.pools if database is not None else ()

    return pools


def create_app() -> FastAPI:
    app = FastAPI(title="tasks-api", version="0.1.0", lifespan=lifespan)
    registry = CollectorRegistry()
    registry.register(PoolStatsCollector(database_pools(app)))
    app.state.cache_metrics = CacheMetrics(registry)
    install_observability(app, HttpMetrics(registry))
    install_error_handlers(app)
    install_metrics_endpoint(app, registry)
    app.include_router(router)
    return app


configure_logging(load_log_level(os.environ))
app = create_app()
