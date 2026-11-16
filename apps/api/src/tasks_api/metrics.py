from collections.abc import Callable, Iterator

from prometheus_client import CollectorRegistry, Counter, Histogram
from prometheus_client.core import GaugeMetricFamily, Metric
from prometheus_client.registry import Collector
from psycopg_pool import AsyncConnectionPool

LATENCY_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0)

STANDARD_HTTP_METHODS = frozenset(
    {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "CONNECT", "TRACE"}
)
OTHER_METHOD = "OTHER"

POOL_GAUGES = {
    "pool_size": "Connections currently managed by the pool",
    "pool_available": "Idle connections ready to be handed out",
    "requests_waiting": "Clients waiting for a connection",
    "pool_max": "Configured maximum pool size",
}


def bounded_method(method: str) -> str:
    normalized = method.upper()
    return normalized if normalized in STANDARD_HTTP_METHODS else OTHER_METHOD


class HttpMetrics:
    def __init__(self, registry: CollectorRegistry) -> None:
        self.requests = Counter(
            "http_requests_total",
            "HTTP requests by method, route template and status code",
            ["method", "route", "status"],
            registry=registry,
        )
        self.latency = Histogram(
            "http_request_duration_seconds",
            "HTTP request latency by method, route template and status code",
            ["method", "route", "status"],
            buckets=LATENCY_BUCKETS,
            registry=registry,
        )

    def observe(self, method: str, route: str, status: int, duration_seconds: float) -> None:
        labels = {"method": bounded_method(method), "route": route, "status": str(status)}
        self.requests.labels(**labels).inc()
        self.latency.labels(**labels).observe(duration_seconds)


class CacheMetrics:
    def __init__(self, registry: CollectorRegistry) -> None:
        self.hits = Counter(
            "redis_cache_hits_total",
            "Total Redis cache hits",
            ["endpoint"],
            registry=registry,
        )
        self.misses = Counter(
            "redis_cache_misses_total",
            "Total Redis cache misses",
            ["endpoint"],
            registry=registry,
        )
        self.errors = Counter(
            "redis_cache_errors_total",
            "Total Redis cache operation or connection errors",
            ["operation"],
            registry=registry,
        )

    def record_hit(self, endpoint: str) -> None:
        self.hits.labels(endpoint=endpoint).inc()

    def record_miss(self, endpoint: str) -> None:
        self.misses.labels(endpoint=endpoint).inc()

    def record_error(self, operation: str) -> None:
        self.errors.labels(operation=operation).inc()


class PoolStatsCollector(Collector):
    def __init__(self, pools_provider: Callable[[], tuple[AsyncConnectionPool, ...]]) -> None:
        self.pools_provider = pools_provider

    def collect(self) -> Iterator[Metric]:
        families = {
            key: GaugeMetricFamily(f"db_pool_{key}", description, labels=["pool"])
            for key, description in POOL_GAUGES.items()
        }
        for pool in self.pools_provider():
            stats = pool.get_stats()
            for key, family in families.items():
                family.add_metric([pool.name], stats.get(key, 0))
        yield from families.values()
