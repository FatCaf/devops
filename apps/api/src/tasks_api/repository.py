from enum import StrEnum
from typing import Protocol

from tasks_api.models import Task


class DatabaseUnavailableError(RuntimeError):
    pass


class ReadSource(StrEnum):
    REPLICA = "replica"
    PRIMARY = "primary"


class TaskRepository(Protocol):
    async def list_tasks(self, limit: int, offset: int, source: ReadSource) -> list[Task]: ...

    async def get_task(self, task_id: int, source: ReadSource) -> Task | None: ...

    async def create_task(self, title: str) -> Task: ...

    async def delete_task(self, task_id: int) -> bool: ...


class ReadinessProbe(Protocol):
    async def is_ready(self) -> bool: ...
