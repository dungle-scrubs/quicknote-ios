"""Command line: `quicknote-receiver preflight` or `quicknote-receiver serve`.

Both commands print only typed status codes, never paths or content.
`preflight` changes nothing. `serve` creates the private state and data
directories if missing and runs one foreground process bound to 127.0.0.1.
"""

from __future__ import annotations

import argparse
import logging
import os
import sys
from collections.abc import Mapping, Sequence

from . import config
from .engine import EngineUnavailable, WhisperEngine

HOST = "127.0.0.1"


class _ExceptionTypeOnly(logging.Filter):
    """aiohttp's server logger attaches parser and handler exceptions whose
    text and traceback can quote raw request bytes. Each record becomes a
    fixed message naming only the exception type."""

    def filter(self, record: logging.LogRecord) -> bool:
        error = record.exc_info[1] if record.exc_info else None
        record.msg = "http error: %s"
        record.args = (type(error).__name__ if error is not None else "none",)
        record.exc_info = None
        record.exc_text = None
        record.stack_info = None
        return True


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="quicknote-receiver")
    parser.add_argument("command", choices=["preflight", "serve"])
    command = parser.parse_args(argv).command
    serving = command == "serve"
    try:
        loaded = config.load(os.environ if env is None else env)
        config.check_directories(loaded.settings, create=serving)
        engine = WhisperEngine(loaded.tools)
        engine.check()
    except config.ConfigError as error:
        print(f"{command} failed: {error.code}")
        return 2
    except EngineUnavailable:
        print(f"{command} failed: engine_unavailable")
        return 2
    if not serving:
        print("preflight ok")
        return 0

    from aiohttp import web

    from .app import create_app

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    logging.getLogger("aiohttp.server").addFilter(_ExceptionTypeOnly())
    # aiohttp's access log records the request line, Referer and User-Agent,
    # all caller-controlled. It is off; the handler logs typed outcomes only.
    web.run_app(
        create_app(loaded.settings, engine),
        host=HOST,
        port=loaded.port,
        keepalive_timeout=75.0,
        access_log=None,
        print=None,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:], os.environ))
