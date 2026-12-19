from __future__ import annotations

import asyncio

from pytest_aiohttp import AiohttpClient

from conftest import BODY, CAPTURE_ID, FIXTURES, REQUEST, Dirs, StubEngine, owner_headers
from quicknote_receiver.app import create_app


async def test_request_during_processing_is_told_busy_and_one_note_results(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    engine = StubEngine(gate=asyncio.Event())
    client = await aiohttp_client(create_app(dirs.settings(), engine))
    first = asyncio.create_task(client.put(REQUEST["path"], data=BODY, headers=owner_headers()))
    await asyncio.wait_for(engine.entered.wait(), 5)

    second = await asyncio.wait_for(client.put(REQUEST["path"], data=BODY, headers=owner_headers()), 5)

    assert second.status == 503
    assert await second.json() == {
        "protocol": 1, "status": "failed", "captureId": CAPTURE_ID, "error": "busy", "retryable": True,
    }
    assert engine.gate is not None
    engine.gate.set()
    completed = await first
    assert completed.status == 200
    assert await completed.json() == FIXTURES["completed"]["body"]
    assert [p.name for p in dirs.inbox.iterdir()] == [f"{CAPTURE_ID}.md"]
