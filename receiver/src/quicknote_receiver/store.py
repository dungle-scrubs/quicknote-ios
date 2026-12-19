"""Persisted per-capture state under the XDG state directory."""

from __future__ import annotations

import json
import os
import secrets
from dataclasses import dataclass
from enum import Enum
from pathlib import Path

from .protocol import Capture, parse_capture

_VERSION = 1


class Phase(Enum):
    RECEIVED = "received"
    FAILED = "failed"
    COMPLETED = "completed"


@dataclass(frozen=True)
class Record:
    capture: Capture
    phase: Phase


class CorruptState(Exception):
    pass


class Store:
    def __init__(self, directory: Path) -> None:
        self.directory = directory

    def _path(self, capture_id: str) -> Path:
        return self.directory / f"{capture_id}.json"

    def load(self, capture_id: str) -> Record | None:
        path = self._path(capture_id)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        except FileNotFoundError:
            return None
        except OSError as error:
            raise CorruptState from error
        with os.fdopen(fd, "rb") as handle:
            raw = handle.read(4097)
        try:
            if len(raw) > 4096:
                raise ValueError("record too large")
            data = json.loads(raw)
            if data["version"] != _VERSION or data["captureId"] != capture_id:
                raise ValueError("record identity")
            capture = parse_capture(data["captureId"], data["capturedAt"], data["contentSHA256"])
            return Record(capture, Phase(data["phase"]))
        except Exception as error:
            raise CorruptState from error

    def save(self, record: Record) -> None:
        data = json.dumps({
            "version": _VERSION,
            "captureId": record.capture.capture_id,
            "capturedAt": record.capture.captured_at,
            "contentSHA256": record.capture.sha256,
            "phase": record.phase.value,
        }).encode()
        write_atomically(self.directory, self._path(record.capture.capture_id).name, data)


def write_atomically(directory: Path, name: str, data: bytes) -> Path:
    """Replace `directory/name` with `data` via a private temp file and rename.

    Used only for the receiver's own state and upload copies, never for notes.
    """
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    final = directory / name
    temp = directory / f".{name}.{secrets.token_hex(8)}.partial"
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    with os.fdopen(fd, "wb") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temp, final)
    return final
