from collections.abc import Sequence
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

    async def transition_task_status(
        self, task_id: int, from_statuses: Sequence[str], to_status: str
    ) -> Task | None: ...

    async def list_stale_pending_task_ids(
        self, older_than_seconds: float, limit: int
    ) -> list[int]: ...

    async def delete_task(self, task_id: int) -> bool: ...


class ReadinessProbe(Protocol):
    async def is_ready(self) -> bool: ...
