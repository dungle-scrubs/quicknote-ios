"""Transcription engine boundary."""

from __future__ import annotations

import asyncio
import contextlib
import os
import secrets
import signal
from dataclasses import dataclass
from pathlib import Path
from typing import Protocol


class ProcessingFailed(Exception):
    """Conversion or transcription failed for this capture; a retry may succeed."""


class EngineUnavailable(Exception):
    """A configured tool or model is missing; nothing was attempted."""


class Engine(Protocol):
    """Turns a stored upload into transcript text. Implementations run local tools."""

    @property
    def model_name(self) -> str: ...

    async def transcribe(self, source: Path, work_dir: Path) -> str: ...


@dataclass(frozen=True)
class Tools:
    ffmpeg: Path
    whisper_cli: Path
    model: Path
    convert_timeout_s: float = 120.0
    transcribe_timeout_s: float = 900.0


class WhisperEngine:
    """ffmpeg converts the upload to 16 kHz mono WAV; whisper-cli transcribes it."""

    def __init__(self, tools: Tools) -> None:
        self.tools = tools

    @property
    def model_name(self) -> str:
        return self.tools.model.name

    def check(self) -> None:
        """Raise EngineUnavailable unless the configured tools and model exist.

        Nothing is run and nothing is downloaded: a missing model stays missing
        until the owner installs it.
        """
        for tool in (self.tools.ffmpeg, self.tools.whisper_cli):
            if not (tool.is_file() and os.access(tool, os.X_OK)):
                raise EngineUnavailable
        model = self.tools.model
        if not (model.is_file() and os.access(model, os.R_OK) and model.stat().st_size > 0):
            raise EngineUnavailable

    async def transcribe(self, source: Path, work_dir: Path) -> str:
        self.check()
        # Each attempt uses fresh names, so a failed attempt's files are kept
        # for local diagnosis and never overwritten (ffmpeg also runs with -n).
        attempt = work_dir / f"attempt-{secrets.token_hex(4)}"
        wav = attempt.with_suffix(".wav")
        await _run(
            [str(self.tools.ffmpeg), "-nostdin", "-hide_banner", "-loglevel", "error", "-n",
             "-i", str(source), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(wav)],
            stderr=attempt.with_suffix(".ffmpeg.stderr"),
            timeout_s=self.tools.convert_timeout_s,
        )
        # whisper-cli prints the transcript on stdout even with -np, so stdout
        # is discarded and the text is read from its -otxt file instead.
        await _run(
            [str(self.tools.whisper_cli), "-m", str(self.tools.model), "-f", str(wav),
             "-l", "auto", "-np", "-nt", "-otxt", "-of", str(attempt)],
            stderr=attempt.with_suffix(".whisper.stderr"),
            timeout_s=self.tools.transcribe_timeout_s,
        )
        try:
            with open(attempt.with_suffix(".txt"), "rb") as handle:
                raw = handle.read(_MAX_TRANSCRIPT_BYTES + 1)
        except OSError:
            raise ProcessingFailed from None
        if len(raw) > _MAX_TRANSCRIPT_BYTES:
            raise ProcessingFailed
        return raw.decode("utf-8", errors="replace").strip()


_MAX_TRANSCRIPT_BYTES = 1024 * 1024
_ENVIRONMENT = {"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"}


async def _run(argv: list[str], *, stderr: Path, timeout_s: float) -> None:
    """Run one tool with an argument list (no shell), discarding stdout.

    stderr goes to a private file in the capture's work directory and never
    into responses or logs.
    """
    fd = os.open(stderr, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        try:
            process = await asyncio.create_subprocess_exec(
                *argv,
                stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.DEVNULL,
                stderr=fd,
                env=_ENVIRONMENT,
                start_new_session=True,
            )
        except OSError:
            raise EngineUnavailable from None
    finally:
        os.close(fd)
    try:
        async with asyncio.timeout(timeout_s):
            code = await process.wait()
    except TimeoutError:
        await _stop(process)
        raise ProcessingFailed from None
    except BaseException:
        # Cancellation (receiver shutdown) or any other exit: the tool must not
        # outlive its request. Stop and reap it before the exception continues.
        await _stop(process)
        raise
    if code != 0:
        raise ProcessingFailed


async def _stop(process: asyncio.subprocess.Process) -> None:
    """Kill the tool's process group and wait until the tool is reaped.

    The tool leads its own session, so its group id is its pid. The group is
    signalled only while the tool is unreaped, so the id cannot have been
    reused. A further cancellation while waiting is held until the reap is
    done, then re-raised.
    """
    if process.returncode is None:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGKILL)
    waiter = asyncio.ensure_future(process.wait())
    cancelled = False
    while not waiter.done():
        try:
            await asyncio.shield(waiter)
        except asyncio.CancelledError:
            cancelled = True
    if cancelled:
        raise asyncio.CancelledError
