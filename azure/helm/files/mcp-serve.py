"""Entry script for the Flyte MCP server pod.

flyte-mcp builds ``uvicorn.Config(app, port=port)`` and has no ``--host`` flag, so uvicorn would bind
127.0.0.1 and the pod would never be reachable. This defaults the host to all interfaces, then runs
the CLI unchanged.

uvicorn and flyte are imported by name at run time: they exist only in the pod, where
``uv run --with 'flyte[mcp]'`` installs them.
"""

import importlib
import sys
from typing import Any


def default_host_to_all_interfaces(config_cls: Any) -> None:
    """Make ``config_cls(...)`` bind 0.0.0.0 unless the caller passes ``host``."""
    original_init = config_cls.__init__

    def init_all_interfaces(self: Any, *args: Any, **kwargs: Any) -> None:
        kwargs.setdefault("host", "0.0.0.0")
        original_init(self, *args, **kwargs)

    config_cls.__init__ = init_all_interfaces


def main() -> Any:
    """Patch uvicorn, then run the flyte-mcp CLI and return its exit status."""
    default_host_to_all_interfaces(importlib.import_module("uvicorn").Config)
    return importlib.import_module("flyte._bin.mcp").main()


if __name__ == "__main__":
    sys.exit(main())
