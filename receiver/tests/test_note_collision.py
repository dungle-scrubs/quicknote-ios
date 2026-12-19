from __future__ import annotations

from pytest_aiohttp import AiohttpClient

from conftest import BODY, CAPTURE_ID, REQUEST, Dirs, StubEngine, owner_headers
from quicknote_receiver.app import create_app

COLLISION = {
    "protocol": 1, "status": "failed", "captureId": CAPTURE_ID, "error": "note_collision", "retryable": False,
}


async def test_foreign_file_under_the_note_name_is_left_untouched(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    foreign = dirs.inbox / f"{CAPTURE_ID}.md"
    foreign.write_text("the owner's unrelated note\n")
    client = await aiohttp_client(create_app(dirs.settings(), StubEngine()))

    response = await client.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 409
    assert await response.json() == COLLISION
    assert foreign.read_text() == "the owner's unrelated note\n"
    assert [p.name for p in dirs.inbox.iterdir()] == [foreign.name]


async def test_symlink_under_the_note_name_is_not_followed(
    aiohttp_client: AiohttpClient, dirs: Dirs
) -> None:
    outside = dirs.root / "outside.md"
    outside.write_text("outside the Inbox\n")
    (dirs.inbox / f"{CAPTURE_ID}.md").symlink_to(outside)
    client = await aiohttp_client(create_app(dirs.settings(), StubEngine()))

    response = await client.put(REQUEST["path"], data=BODY, headers=owner_headers())

    assert response.status == 409
    assert await response.json() == COLLISION
    assert outside.read_text() == "outside the Inbox\n"
    assert (dirs.inbox / f"{CAPTURE_ID}.md").is_symlink()
