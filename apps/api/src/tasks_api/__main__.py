import os

import uvicorn

from tasks_api.config import load_log_level
from tasks_api.logging_setup import configure_logging

DEFAULT_PORT = 8000
DEFAULT_GRACEFUL_SHUTDOWN_SECONDS = 20


def main() -> None:
    configure_logging(load_log_level(os.environ))
    uvicorn.run(
        "tasks_api.main:app",
        host=os.environ.get("HOST", "0.0.0.0"),  # noqa: S104
        port=int(os.environ.get("PORT", DEFAULT_PORT)),
        log_config=None,
        access_log=False,
        timeout_graceful_shutdown=int(
            os.environ.get("GRACEFUL_SHUTDOWN_SECONDS", DEFAULT_GRACEFUL_SHUTDOWN_SECONDS)
        ),
    )


if __name__ == "__main__":
    main()
