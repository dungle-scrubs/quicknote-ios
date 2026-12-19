from __future__ import annotations

import pytest
from pytest_aiohttp import AiohttpClient

from conftest import BODY, REQUEST, Dirs, StubEngine, owner_headers
from quicknote_receiver.app import create_app


@pytest.mark.parametrize(
    ("login", "status", "error"),
    [(None, 401, "unauthenticated"), ("someone-else@example.com", 403, "forbidden")],
)
async def test_request_without_the_owner_identity_creates_nothing(
    aiohttp_client: AiohttpClient, dirs: Dirs, login: str | None, status: int, error: str
) -> None:
    headers = owner_headers()
    del headers["Tailscale-User-Login"]
    if login is not None:
        headers["Tailscale-User-Login"] = login
    client = await aiohttp_client(create_app(dirs.settings(), StubEngine()))

    response = await client.put(REQUEST["path"], data=BODY, headers=headers)

    assert response.status == status
    assert await response.json() == {
        "protocol": 1, "status": "failed", "captureId": None, "error": error, "retryable": False,
    }
    assert list(dirs.inbox.iterdir()) == []
    assert not (dirs.root / "state").exists()
    assert not (dirs.root / "data").exists()
