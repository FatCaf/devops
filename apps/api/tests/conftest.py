from collections.abc import AsyncIterator
from dataclasses import dataclass, field
from datetime import UTC, datetime

import httpx
import pytest
from fastapi import FastAPI

from tasks_api.main import create_app
from tasks_api.models import Task
from tasks_api.repository import DatabaseUnavailableError, ReadSource
from tasks_api.routes import get_readiness_probe, get_repository

FIXED_TIME = datetime(2026, 1, 1, tzinfo=UTC)


@dataclass
class FakeRepository:
    tasks: dict[int, Task] = field(default_factory=dict)
    next_id: int = 1
    unavailable: bool = False
    read_sources: list[ReadSource] = field(default_factory=list)

    def _ensure_available(self) -> None:
        if self.unavailable:
            raise DatabaseUnavailableError("OperationalError")

    async def list_tasks(self, limit: int, offset: int, source: ReadSource) -> list[Task]:
        self._ensure_available()
        self.read_sources.append(source)
        ordered = sorted(self.tasks.values(), key=lambda task: task.id, reverse=True)
        return ordered[offset : offset + limit]

    async def get_task(self, task_id: int, source: ReadSource) -> Task | None:
        self._ensure_available()
        self.read_sources.append(source)
        return self.tasks.get(task_id)

    async def create_task(self, title: str) -> Task:
        self._ensure_available()
        task = Task(id=self.next_id, title=title, status="pending", created_at=FIXED_TIME)
        self.tasks[task.id] = task
        self.next_id += 1
        return task

    async def update_task_status(self, task_id: int, status: str) -> Task | None:
        self._ensure_available()
        task = self.tasks.get(task_id)
        if task is None:
            return None
        updated = Task(id=task.id, title=task.title, status=status, created_at=task.created_at)
        self.tasks[task_id] = updated
        return updated

    async def delete_task(self, task_id: int) -> bool:
        self._ensure_available()
        return self.tasks.pop(task_id, None) is not None


@dataclass
class FakeReadiness:
    ready: bool = True

    async def is_ready(self) -> bool:
        return self.ready


@pytest.fixture
def repository() -> FakeRepository:
    return FakeRepository()


@pytest.fixture
def readiness() -> FakeReadiness:
    return FakeReadiness()


@pytest.fixture
def app(repository: FakeRepository, readiness: FakeReadiness) -> FastAPI:
    instance = create_app()
    instance.dependency_overrides[get_repository] = lambda: repository
    instance.dependency_overrides[get_readiness_probe] = lambda: readiness
    return instance


@pytest.fixture
async def client(app: FastAPI) -> AsyncIterator[httpx.AsyncClient]:
    transport = httpx.ASGITransport(app=app)
    async with httpx.AsyncClient(transport=transport, base_url="http://test") as instance:
        yield instance
