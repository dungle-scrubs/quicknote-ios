from __future__ import annotations

import dataclasses
import gzip
import hashlib
from collections.abc import AsyncIterator
from typing import Any

import pytest
from pytest_aiohttp import AiohttpClient

from conftest import BODY, CAPTURE_ID, REQUEST, Dirs, StubEngine, owner_headers
from quicknote_receiver.app import create_app


DECODED = b"QN synthetic protocol text, not audio. " * 200
COMPRESSED = gzip.compress(DECODED)
PREFIX_DIGEST = hashlib.sha256(DECODED[: len(COMPRESSED)]).hexdigest()


@pytest.mark.parametrize(
    ("body", "digest"),
    [
        (COMPRESSED, PREFIX_DIGEST),  # decoded prefix the old reader would hash
        (b"not gzip at all", hashlib.sha256(b"not gzip at all").hexdigest()),  # malformed
    ],
    ids=["gzip-prefix", "malformed-gzip"],
)
async def test_content_encoded_upload_is_rejected_before_any_work(
    aiohttp_client: AiohttpClient, dirs: Dirs, body: bytes, digest: str
) -> None:
    assert len(DECODED) > len(COMPRESSED)
    engine = StubEngine()
    client = await aiohttp_client(create_app(dirs.settings(), engine))

    response = await client.put(
        REQUEST["path"], data=body,
        headers=owner_headers(**{"Content-Encoding": "gzip", "Quicknote-Content-SHA256": digest}),
    )

    assert response.status == 415
    assert await response.json() == failed(CAPTURE_ID, "unsupported_media_type")
    assert [p for p in dirs.root.rglob("*") if p.is_file()] == []
    assert engine.sources == []


async def chunked_body() -> AsyncIterator[bytes]:
    yield BODY


def failed(capture_id: str | None, error: str) -> dict[str, Any]:
    return {"protocol": 1, "status": "failed", "captureId": capture_id, "error": error, "retryable": False}


@pytest.mark.parametrize(
    ("path", "data", "headers", "max_body", "status", "error", "capture_id"),
    [
        (REQUEST["path"], BODY, {}, 2, 413, "too_large", CAPTURE_ID),
        (REQUEST["path"], "chunked", {}, None, 411, "length_required", CAPTURE_ID),
        (REQUEST["path"], BODY, {"Content-Type": "text/plain"}, None, 415, "unsupported_media_type", CAPTURE_ID),
        (REQUEST["path"], BODY, {"Quicknote-Protocol": "2"}, None, 400, "invalid_request", CAPTURE_ID),
        (REQUEST["path"], BODY, {"Quicknote-Capture-Time": "2026-02-30T09:41:07Z"}, None, 400, "invalid_request", CAPTURE_ID),
        (REQUEST["path"].upper().replace("/V1/CAPTURES/", "/v1/captures/"), BODY, {}, None, 400, "invalid_request", None),
        ("/v1/captures/..%2F..%2Fescape", BODY, {}, None, 400, "invalid_request", None),
    ],
    ids=["too-large", "chunked", "media-type", "protocol", "impossible-date", "uppercase-id", "path-escape"],
)
async def test_out_of_bounds_request_is_rejected_and_stores_nothing(
    aiohttp_client: AiohttpClient, dirs: Dirs, path: str, data: Any, headers: dict[str, str],
    max_body: int | None, status: int, error: str, capture_id: str | None,
) -> None:
    settings = dirs.settings()
    if max_body is not None:
        settings = dataclasses.replace(settings, max_body_bytes=max_body)
    engine = StubEngine()
    client = await aiohttp_client(create_app(settings, engine))

    response = await client.put(
        path, data=chunked_body() if data == "chunked" else data, headers=owner_headers(**headers)
    )

    assert response.status == status
    assert await response.json() == failed(capture_id, error)
    assert [p for p in dirs.root.rglob("*") if p.is_file()] == []
    assert engine.sources == []
