from __future__ import annotations

import hashlib

import pytest
from pytest_aiohttp import AiohttpClient

from conftest import BODY, CAPTURE_ID, FIXTURES, REQUEST, Dirs, StubEngine, owner_headers
from quicknote_receiver.app import create_app
from quicknote_receiver.engine import ProcessingFailed
from quicknote_receiver.store import Phase, Record, Store

EXPECTED_NOTE = """---
quicknote_capture_id: 3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13
captured_at: 2026-10-16T09:41:07Z
audio_sha256: ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
transcription_engine: whisper.cpp whisper-cli
transcription_model: ggml-test-model.bin
transcription_language: auto
---

invented transcript for tests
"""


async def test_owner_capture_is_published_as_one_note_and_reported_completed(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    client = await aiohttp_client(create_app(dirs.settings(), StubEngine()))

    response = await client.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 200
    assert await response.json() == FIXTURES["completed"]["body"]
    assert [p.name for p in dirs.inbox.iterdir()] == [f"{CAPTURE_ID}.md"]
    assert (dirs.inbox / f"{CAPTURE_ID}.md").read_text() == EXPECTED_NOTE


async def test_repeat_after_lost_reply_and_restart_returns_same_completion_and_one_note(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    first = await aiohttp_client(create_app(dirs.settings(), StubEngine()))
    assert (await first.put(REQUEST["path"], data=BODY, headers=owner_headers())).status == 200

    restarted = await aiohttp_client(
        create_app(dirs.settings(), StubEngine(transcript="a different invented transcript"))
    )
    response = await restarted.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 200
    assert await response.json() == FIXTURES["completed"]["body"]
    assert [p.name for p in dirs.inbox.iterdir()] == [f"{CAPTURE_ID}.md"]
    assert (dirs.inbox / f"{CAPTURE_ID}.md").read_text() == EXPECTED_NOTE


@pytest.mark.parametrize(
    ("body", "overrides"),
    [
        (b"different bytes", {"Quicknote-Content-SHA256": hashlib.sha256(b"different bytes").hexdigest()}),
        (BODY, {"Quicknote-Capture-Time": "2026-10-16T09:41:08Z"}),
    ],
    ids=["different-bytes", "different-capture-time"],
)
async def test_same_capture_id_with_different_content_is_a_conflict(
    aiohttp_client: AiohttpClient, dirs: Dirs, body: bytes, overrides: dict[str, str]
) -> None:
    client = await aiohttp_client(create_app(dirs.settings(), StubEngine()))
    assert (await client.put(REQUEST["path"], data=BODY, headers=owner_headers())).status == 200

    response = await client.put(REQUEST["path"], data=body, headers=owner_headers(**overrides))

    assert response.status == 409
    assert await response.json() == {
        "protocol": 1, "status": "failed", "captureId": CAPTURE_ID, "error": "conflict", "retryable": False,
    }
    assert (dirs.inbox / f"{CAPTURE_ID}.md").read_text() == EXPECTED_NOTE


async def test_processing_failure_is_reported_without_a_note_and_a_retry_completes(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    failing = await aiohttp_client(create_app(dirs.settings(), StubEngine(failure=ProcessingFailed())))

    response = await failing.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 502
    assert await response.json() == {
        "protocol": 1, "status": "failed", "captureId": CAPTURE_ID,
        "error": "processing_failed", "retryable": True,
    }
    assert list(dirs.inbox.iterdir()) == []

    working = await aiohttp_client(create_app(dirs.settings(), StubEngine()))
    retry = await working.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert retry.status == 200
    assert await retry.json() == FIXTURES["completed"]["body"]
    assert (dirs.inbox / f"{CAPTURE_ID}.md").read_text() == EXPECTED_NOTE


class SimulatedCrash(Exception):
    pass


class CrashBeforeCompletionStore(Store):
    """Stops the process's work right after the note is published."""

    def save(self, record: Record) -> None:
        if record.phase is Phase.COMPLETED:
            raise SimulatedCrash
        super().save(record)


async def test_crash_after_publication_is_recovered_as_the_same_single_note(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    settings = dirs.settings()
    crashing = await aiohttp_client(
        create_app(settings, StubEngine(), store=CrashBeforeCompletionStore(settings.state_dir / "captures"))
    )
    assert (await crashing.put(REQUEST["path"], data=BODY, headers=owner_headers())).status == 500

    restarted = await aiohttp_client(
        create_app(settings, StubEngine(transcript="a different invented transcript"))
    )
    response = await restarted.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 200
    assert await response.json() == FIXTURES["completed"]["body"]
    assert [p.name for p in dirs.inbox.iterdir()] == [f"{CAPTURE_ID}.md"]
    assert (dirs.inbox / f"{CAPTURE_ID}.md").read_text() == EXPECTED_NOTE


def stored_files(dirs: Dirs) -> list[str]:
    return sorted(p.name for p in dirs.root.rglob("*") if p.is_file())


async def test_body_that_does_not_match_its_digest_stores_nothing(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    engine = StubEngine()
    client = await aiohttp_client(create_app(dirs.settings(), engine))

    response = await client.put(REQUEST["path"], data=b"abd", headers=owner_headers())

    assert response.status == 422
    assert await response.json() == {
        "protocol": 1, "status": "failed", "captureId": CAPTURE_ID,
        "error": "digest_mismatch", "retryable": True,
    }
    assert stored_files(dirs) == []
    assert engine.sources == []
