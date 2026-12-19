from __future__ import annotations

import logging

import pytest
from pytest_aiohttp import AiohttpClient

from conftest import BODY, CAPTURE_ID, REQUEST, Dirs, StubEngine, owner_headers
from quicknote_receiver.app import create_app


async def test_unreadable_capture_state_fails_closed_and_is_left_for_the_owner(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    settings = dirs.settings()
    record = settings.state_dir / "captures" / f"{CAPTURE_ID}.json"
    record.parent.mkdir(parents=True)
    record.write_bytes(b"{not json")
    client = await aiohttp_client(create_app(settings, StubEngine()))

    response = await client.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 500
    assert await response.json() == {
        "protocol": 1, "status": "failed", "captureId": CAPTURE_ID, "error": "state_corrupt", "retryable": False,
    }
    assert record.read_bytes() == b"{not json"
    assert list(dirs.inbox.iterdir()) == []


async def test_unexpected_error_is_typed_and_reveals_no_paths(
    aiohttp_client: AiohttpClient, dirs: Dirs, caplog: pytest.LogCaptureFixture
) -> None:
    dirs.inbox.rmdir()
    client = await aiohttp_client(create_app(dirs.settings(), StubEngine()))

    with caplog.at_level(logging.DEBUG):
        response = await client.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 500
    text = await response.text()
    assert await response.json() == {
        "protocol": 1, "status": "failed", "captureId": CAPTURE_ID, "error": "internal_error", "retryable": True,
    }
    assert str(dirs.root) not in text
    assert str(dirs.root) not in caplog.text
    assert "Traceback" not in caplog.text
