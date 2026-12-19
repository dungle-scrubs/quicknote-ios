"""Markdown note rendering and no-overwrite publication into the Inbox."""

from __future__ import annotations

import os
import secrets
import stat
from enum import Enum

from .protocol import Capture

ENGINE_LABEL = "whisper.cpp whisper-cli"


class Existing(Enum):
    ABSENT = "absent"
    OURS = "ours"
    FOREIGN = "foreign"


def _identity(capture: Capture) -> str:
    return (
        "---\n"
        f"quicknote_capture_id: {capture.capture_id}\n"
        f"captured_at: {capture.captured_at}\n"
        f"audio_sha256: {capture.sha256}\n"
    )


def render(capture: Capture, model_name: str, transcript: str) -> str:
    return (
        _identity(capture)
        + f"transcription_engine: {ENGINE_LABEL}\n"
        f"transcription_model: {model_name}\n"
        "transcription_language: auto\n"
        "---\n\n"
        f"{transcript.strip()}\n"
    )


def existing(inbox_fd: int, capture: Capture) -> Existing:
    """Classify whatever holds the capture's note name.

    Only a regular file opening with this capture's identity block counts as the
    receiver's own note. A symlink or any other file is foreign and is left as is.
    """
    try:
        fd = os.open(capture.note_name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=inbox_fd)
    except FileNotFoundError:
        return Existing.ABSENT
    except OSError:  # ELOOP for a symlink, dangling or not

        return Existing.FOREIGN
    with os.fdopen(fd, "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            return Existing.FOREIGN
        expected = _identity(capture).encode()
        head = handle.read(len(expected))
    return Existing.OURS if head == expected else Existing.FOREIGN


def publish(inbox_fd: int, name: str, content: str) -> None:
    """Stage a temporary file in the Inbox, then link it to `name`.

    link(2) fails with EEXIST instead of replacing, so an existing note is never
    overwritten. All operations are relative to an already-opened Inbox
    descriptor, so the Inbox path is resolved once.
    """
    temp = f".{name}.{secrets.token_hex(8)}.partial"
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=inbox_fd)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.link(temp, name, src_dir_fd=inbox_fd, dst_dir_fd=inbox_fd, follow_symlinks=False)
    finally:
        # The staged name is this request's own temporary file; the note stays
        # under its final name.
        os.unlink(temp, dir_fd=inbox_fd)
    os.fsync(inbox_fd)
