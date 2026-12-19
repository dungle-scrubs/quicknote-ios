"""B1: cancelling a transcription (as receiver shutdown does) must not leave
the owned tool running. Fake executables only; no audio, no real tools."""

from __future__ import annotations

import asyncio
import contextlib
import os
import signal
import time
from pathlib import Path

import pytest

from test_engine import FakeTools, fake, make_engine, make_upload  # noqa: F401  (fixture)

# The fake whisper-cli starts a grandchild in its own process group, records
# both PIDs, then waits long enough to still be running when cancelled.
LONG_RUNNING_WHISPER = """
import subprocess, sys, time
from pathlib import Path
grandchild = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
pids = Path(__file__).with_suffix(".pids")
pids.with_suffix(".tmp").write_text(f"{__import__('os').getpid()} {grandchild.pid}")
pids.with_suffix(".tmp").rename(pids)
time.sleep(120)
"""


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


async def wait_for_file(path: Path, deadline_s: float = 20) -> str:
    end = time.monotonic() + deadline_s
    while not path.exists():
        if time.monotonic() > end:
            raise AssertionError("fake tool never started")
        await asyncio.sleep(0.01)
    return path.read_text()


async def test_cancelled_transcription_stops_and_reaps_its_tool_before_returning(fake: FakeTools) -> None:
    engine = make_engine(fake, whisper=LONG_RUNNING_WHISPER)
    source, work = make_upload(fake)
    task = asyncio.create_task(engine.transcribe(source, work))
    child = grandchild = None
    try:
        child, grandchild = map(int, (await wait_for_file(fake.root / "bin" / "whisper-cli.pids")).split())

        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

        # The owned child is gone, reaped, not a zombie: the receiver
        # waited for it before letting cancellation continue.
        assert not alive(child)
        # The grandchild shared the child's process group and was killed with
        # it; init reaps it, so allow it a moment to disappear.
        end = time.monotonic() + 5
        while alive(grandchild) and time.monotonic() < end:
            await asyncio.sleep(0.02)
        assert not alive(grandchild)
    finally:
        # Clean up only this test's own processes, by exact PID.
        for pid in (child, grandchild):
            if pid is not None and alive(pid):
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
        if not task.done():
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task
