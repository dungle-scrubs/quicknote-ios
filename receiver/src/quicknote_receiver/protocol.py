"""Parsed wire types for protocol version 1 (see protocol/PROTOCOL.md)."""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import UTC, datetime
from enum import Enum
from typing import Any

PROTOCOL = 1
MAX_BODY_BYTES = 16 * 1024 * 1024
MEDIA_TYPE = "audio/mp4"
IDENTITY_HEADER = "Tailscale-User-Login"

_CAPTURE_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
_DIGEST = re.compile(r"[0-9a-f]{64}")
_TIME = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z")


@dataclass(frozen=True)
class Capture:
    """A capture identity as declared by the client, already validated."""

    capture_id: str
    captured_at: str
    sha256: str

    @property
    def note_name(self) -> str:
        return f"{self.capture_id}.md"

    @property
    def upload_name(self) -> str:
        return f"{self.capture_id}.m4a"


class Failure(Enum):
    """Typed failure replies: (wire code, HTTP status, retryable). Table in PROTOCOL.md.

    The wire code leads each value so no two members can alias each other.
    """

    INVALID_REQUEST = ("invalid_request", 400, False)
    UNAUTHENTICATED = ("unauthenticated", 401, False)
    FORBIDDEN = ("forbidden", 403, False)
    CONFLICT = ("conflict", 409, False)
    NOTE_COLLISION = ("note_collision", 409, False)
    LENGTH_REQUIRED = ("length_required", 411, False)
    TOO_LARGE = ("too_large", 413, False)
    UNSUPPORTED_MEDIA_TYPE = ("unsupported_media_type", 415, False)
    DIGEST_MISMATCH = ("digest_mismatch", 422, True)
    INTERNAL_ERROR = ("internal_error", 500, True)
    STATE_CORRUPT = ("state_corrupt", 500, False)
    PROCESSING_FAILED = ("processing_failed", 502, True)
    BUSY = ("busy", 503, True)
    ENGINE_UNAVAILABLE = ("engine_unavailable", 503, True)

    @property
    def code(self) -> str:
        return self.value[0]

    @property
    def status(self) -> int:
        return self.value[1]

    @property
    def retryable(self) -> bool:
        return self.value[2]


class Rejected(Exception):
    def __init__(self, failure: Failure, capture_id: str | None = None) -> None:
        super().__init__(failure.code)
        self.failure = failure
        self.capture_id = capture_id

    def body(self) -> dict[str, Any]:
        return {
            "protocol": PROTOCOL,
            "status": "failed",
            "captureId": self.capture_id,
            "error": self.failure.code,
            "retryable": self.failure.retryable,
        }


def parse_capture_id(raw: str) -> str:
    if not _CAPTURE_ID.fullmatch(raw):
        raise Rejected(Failure.INVALID_REQUEST)
    return raw


def parse_capture(capture_id: str, captured_at: str | None, sha256: str | None) -> Capture:
    capture_id = parse_capture_id(capture_id)
    if captured_at is None or not _TIME.fullmatch(captured_at):
        raise Rejected(Failure.INVALID_REQUEST, capture_id)
    try:
        datetime.strptime(captured_at, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)
    except ValueError as error:
        raise Rejected(Failure.INVALID_REQUEST, capture_id) from error
    if sha256 is None or not _DIGEST.fullmatch(sha256):
        raise Rejected(Failure.INVALID_REQUEST, capture_id)
    return Capture(capture_id, captured_at, sha256)


def completed(capture: Capture) -> dict[str, Any]:
    return {
        "protocol": PROTOCOL,
        "status": "completed",
        "captureId": capture.capture_id,
        "contentSHA256": capture.sha256,
        "note": capture.note_name,
    }
