"""HTTP interface for capture delivery. The wire contract is protocol/PROTOCOL.md."""

from __future__ import annotations

import asyncio
import hashlib
import logging
import os
from dataclasses import dataclass
from pathlib import Path

from aiohttp import web

from . import note, protocol
from .engine import Engine, EngineUnavailable, ProcessingFailed
from .store import CorruptState, Phase, Record, Store, write_atomically

log = logging.getLogger("quicknote_receiver")


@dataclass(frozen=True)
class Settings:
    owner_login: str
    inbox: Path
    state_dir: Path
    data_dir: Path
    max_body_bytes: int = protocol.MAX_BODY_BYTES
    body_timeout_s: float = 120.0


class Receiver:
    def __init__(self, settings: Settings, engine: Engine, store: Store | None) -> None:
        self.settings = settings
        self.engine = engine
        self.uploads = settings.data_dir / "captures"
        self.work = settings.state_dir / "work"
        self.store = store or Store(settings.state_dir / "captures")
        self.lock = asyncio.Lock()

    async def put_capture(self, request: web.Request) -> web.Response:
        try:
            return await self._put_capture(request)
        except protocol.Rejected as rejected:
            failure = rejected
        except CorruptState:
            failure = protocol.Rejected(protocol.Failure.STATE_CORRUPT, _path_id(request))
        except Exception as error:
            # Exception text and tracebacks can carry paths; log the type only.
            log.error("internal error: %s", type(error).__name__)
            failure = protocol.Rejected(protocol.Failure.INTERNAL_ERROR, _path_id(request))
        log.info("rejected: %s", failure.failure.code)
        return web.json_response(failure.body(), status=failure.failure.status)

    def _require_owner(self, request: web.Request) -> None:
        login = request.headers.get(protocol.IDENTITY_HEADER)
        if login is None:
            raise protocol.Rejected(protocol.Failure.UNAUTHENTICATED)
        if login != self.settings.owner_login:
            raise protocol.Rejected(protocol.Failure.FORBIDDEN)

    async def _put_capture(self, request: web.Request) -> web.Response:
        self._require_owner(request)
        capture = protocol.parse_capture(
            request.match_info["capture_id"],
            request.headers.get("Quicknote-Capture-Time"),
            request.headers.get("Quicknote-Content-SHA256"),
        )
        declared = self._check_headers(request, capture)
        # aiohttp runs handlers concurrently. One lock serializes every state
        # transition, publication and transcription; a second request is told
        # busy before its body is read rather than queued with it in memory.
        # No await separates the check from the acquisition.
        if self.lock.locked():
            raise protocol.Rejected(protocol.Failure.BUSY, capture.capture_id)
        async with self.lock:
            body = await self._read_body(request, capture, declared)
            return await self._deliver(capture, body)

    async def _deliver(self, capture: protocol.Capture, body: bytes) -> web.Response:
        if hashlib.sha256(body).hexdigest() != capture.sha256:
            raise protocol.Rejected(protocol.Failure.DIGEST_MISMATCH, capture.capture_id)
        record = self.store.load(capture.capture_id)
        if record is not None and record.capture != capture:
            raise protocol.Rejected(protocol.Failure.CONFLICT, capture.capture_id)
        if record is not None and record.phase is Phase.COMPLETED:
            return web.json_response(protocol.completed(capture))
        # The record fixes the capture's identity before any bytes are kept, so
        # a later request with other bytes is a conflict, never a replacement.
        self.store.save(Record(capture, Phase.RECEIVED))
        inbox_fd = os.open(self.settings.inbox, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            # A note already published for this capture (a crash before its
            # completion was recorded) is the result; nothing is redone.
            if self._check_note(inbox_fd, capture) is not note.Existing.OURS:
                upload = write_atomically(self.uploads, capture.upload_name, body)
                transcript = await self._transcribe(capture, upload)
                try:
                    note.publish(inbox_fd, capture.note_name, note.render(capture, self.engine.model_name, transcript))
                except FileExistsError:
                    # Something took the name after the check. Completion is
                    # claimed only if it is this capture's own note.
                    if self._check_note(inbox_fd, capture) is not note.Existing.OURS:
                        raise protocol.Rejected(protocol.Failure.INTERNAL_ERROR, capture.capture_id) from None
        finally:
            os.close(inbox_fd)
        self.store.save(Record(capture, Phase.COMPLETED))
        return web.json_response(protocol.completed(capture))

    def _check_headers(self, request: web.Request, capture: protocol.Capture) -> int:
        def reject(failure: protocol.Failure) -> protocol.Rejected:
            return protocol.Rejected(failure, capture.capture_id)

        if request.headers.get("Quicknote-Protocol") != str(protocol.PROTOCOL):
            raise reject(protocol.Failure.INVALID_REQUEST)
        # The digest and Content-Length describe the raw body; a content
        # coding would make them describe something else (RFC 9110: 415).
        if request.headers.get("Content-Type") != protocol.MEDIA_TYPE or "Content-Encoding" in request.headers:
            raise reject(protocol.Failure.UNSUPPORTED_MEDIA_TYPE)
        declared = request.content_length
        if declared is None:
            raise reject(protocol.Failure.LENGTH_REQUIRED)
        if declared > self.settings.max_body_bytes:
            raise reject(protocol.Failure.TOO_LARGE)
        if declared < 1:
            raise reject(protocol.Failure.INVALID_REQUEST)
        return declared

    async def _read_body(self, request: web.Request, capture: protocol.Capture, declared: int) -> bytes:
        try:
            async with asyncio.timeout(self.settings.body_timeout_s):
                return await request.content.readexactly(declared)
        except (asyncio.IncompleteReadError, TimeoutError):
            raise protocol.Rejected(protocol.Failure.INVALID_REQUEST, capture.capture_id) from None

    def _check_note(self, inbox_fd: int, capture: protocol.Capture) -> note.Existing:
        found = note.existing(inbox_fd, capture)
        if found is note.Existing.FOREIGN:
            self.store.save(Record(capture, Phase.FAILED))
            raise protocol.Rejected(protocol.Failure.NOTE_COLLISION, capture.capture_id)
        return found

    async def _transcribe(self, capture: protocol.Capture, upload: Path) -> str:
        work_dir = self.work / capture.capture_id
        work_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        try:
            return await self.engine.transcribe(upload, work_dir)
        except ProcessingFailed:
            failure = protocol.Failure.PROCESSING_FAILED
        except EngineUnavailable:
            failure = protocol.Failure.ENGINE_UNAVAILABLE
        self.store.save(Record(capture, Phase.FAILED))
        raise protocol.Rejected(failure, capture.capture_id)


def _path_id(request: web.Request) -> str | None:
    try:
        return protocol.parse_capture_id(request.match_info["capture_id"])
    except protocol.Rejected:
        return None


def create_app(settings: Settings, engine: Engine, *, store: Store | None = None) -> web.Application:
    """`store` lets a test stop the process at the persistence boundary."""
    receiver = Receiver(settings, engine, store)
    # Header lines and fields keep aiohttp's finite 8190-byte defaults; the
    # header count is tightened. The body is read by length in the handler,
    # as raw bytes: the parser never decompresses it.
    app = web.Application(
        client_max_size=settings.max_body_bytes,
        handler_args={"max_headers": 64, "auto_decompress": False},
    )
    app.router.add_put("/v1/captures/{capture_id}", receiver.put_capture)
    return app
