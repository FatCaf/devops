from collections.abc import Awaitable, Callable
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Path, Query, Request, Response, status
from fastapi.responses import JSONResponse

from tasks_api.cache import CacheLookup, CacheService, CacheUnavailableError
from tasks_api.models import HealthStatus, Task, TaskCreate
from tasks_api.queue import RabbitMQPublisher
from tasks_api.repository import ReadinessProbe, ReadSource, TaskRepository

POSTGRES_BIGINT_MAX = 2**63 - 1

TaskId = Annotated[int, Path(ge=1, le=POSTGRES_BIGINT_MAX)]
ReadFromPrimary = Annotated[
    bool, Query(description="Read from the primary for read-your-writes consistency")
]

router = APIRouter()


def get_repository(request: Request) -> TaskRepository:
    return request.app.state.repository


def get_readiness_probe(request: Request) -> ReadinessProbe:
    return request.app.state.readiness


def get_cache(request: Request) -> CacheService | None:
    return getattr(request.app.state, "cache", None)


def get_publisher(request: Request) -> RabbitMQPublisher | None:
    return getattr(request.app.state, "publisher", None)


Repository = Annotated[TaskRepository, Depends(get_repository)]
Readiness = Annotated[ReadinessProbe, Depends(get_readiness_probe)]
Cache = Annotated[CacheService | None, Depends(get_cache)]
Publisher = Annotated[RabbitMQPublisher | None, Depends(get_publisher)]


def read_source(primary: bool) -> ReadSource:
    return ReadSource.PRIMARY if primary else ReadSource.REPLICA


@router.get("/healthz", response_model=HealthStatus, tags=["probes"])
async def liveness() -> HealthStatus:
    return HealthStatus(status="ok")


@router.get("/health", response_model=HealthStatus, tags=["probes"])
async def health() -> HealthStatus:
    return HealthStatus(status="ok")


@router.get("/readyz", response_model=HealthStatus, tags=["probes"])
async def readiness(probe: Readiness) -> HealthStatus | JSONResponse:
    if await probe.is_ready():
        return HealthStatus(status="ready")
    return JSONResponse(
        status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
        content=HealthStatus(status="unavailable").model_dump(),
    )


async def lookup_cache[T](
    cache: CacheService | None,
    primary: bool,
    read: Callable[[CacheService], Awaitable[CacheLookup[T]]],
) -> CacheLookup[T] | None:
    if primary or cache is None or not cache.is_enabled:
        return None
    try:
        return await read(cache)
    except CacheUnavailableError:
        return None


def ensure_found(task: Task | None) -> Task:
    if task is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="task not found")
    return task


@router.get("/tasks", response_model=list[Task], tags=["tasks"])
async def list_tasks(
    repository: Repository,
    response: Response,
    cache: Cache,
    limit: Annotated[int, Query(ge=1, le=100)] = 50,
    offset: Annotated[int, Query(ge=0, le=100_000)] = 0,
    primary: ReadFromPrimary = False,
) -> list[Task]:
    lookup = await lookup_cache(
        cache, primary, lambda service: service.get_tasks_list(limit=limit, offset=offset)
    )
    if cache is None or lookup is None:
        response.headers["X-Cache"] = "BYPASS"
        return await repository.list_tasks(limit=limit, offset=offset, source=read_source(primary))
    if lookup.value is not None:
        response.headers["X-Cache"] = "HIT"
        return lookup.value
    response.headers["X-Cache"] = "MISS"
    tasks = await repository.list_tasks(limit=limit, offset=offset, source=ReadSource.PRIMARY)
    await cache.set_tasks_list(
        limit=limit, offset=offset, tasks=tasks, generation=lookup.generation
    )
    return tasks


@router.get("/tasks/{task_id}", response_model=Task, tags=["tasks"])
async def get_task(
    task_id: TaskId,
    repository: Repository,
    response: Response,
    cache: Cache,
    primary: ReadFromPrimary = False,
) -> Task:
    lookup = await lookup_cache(cache, primary, lambda service: service.get_task(task_id))
    if cache is None or lookup is None:
        response.headers["X-Cache"] = "BYPASS"
        return ensure_found(await repository.get_task(task_id, source=read_source(primary)))
    if lookup.value is not None:
        response.headers["X-Cache"] = "HIT"
        return lookup.value
    task = ensure_found(await repository.get_task(task_id, source=ReadSource.PRIMARY))
    response.headers["X-Cache"] = "MISS"
    await cache.set_task(task, lookup.generation)
    return task


@router.post("/tasks", response_model=Task, status_code=status.HTTP_201_CREATED, tags=["tasks"])
async def create_task(
    payload: TaskCreate,
    repository: Repository,
    response: Response,
    cache: Cache,
    publisher: Publisher,
) -> Task:
    task = await repository.create_task(payload.title)
    response.headers["Location"] = f"/tasks/{task.id}"
    if publisher is not None and publisher.is_enabled:
        await publisher.publish_task(task.id)
    if cache is not None and cache.is_enabled:
        await cache.invalidate()
    return task


@router.delete("/tasks/{task_id}", status_code=status.HTTP_204_NO_CONTENT, tags=["tasks"])
async def delete_task(task_id: TaskId, repository: Repository, cache: Cache) -> Response:
    if not await repository.delete_task(task_id):
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="task not found")
    if cache is not None and cache.is_enabled:
        await cache.invalidate(task_id=task_id)
    return Response(status_code=status.HTTP_204_NO_CONTENT)
