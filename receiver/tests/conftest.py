from __future__ import annotations

import asyncio
import json
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import pytest

from quicknote_receiver.app import Settings

OWNER = "owner@example.com"
FIXTURES: dict[str, Any] = json.loads(
    (Path(__file__).parent.parent / "protocol" / "fixtures.json").read_text()
)
REQUEST = FIXTURES["request"]
CAPTURE_ID: str = REQUEST["captureId"]
BODY: bytes = REQUEST["bodyUTF8"].encode()
TRANSCRIPT = "invented transcript for tests"


@dataclass
class StubEngine:
    """Transcriber double at the external-tool boundary. Never touches audio."""

    transcript: str = TRANSCRIPT
    failure: Exception | None = None
    gate: asyncio.Event | None = None
    entered: asyncio.Event = field(default_factory=asyncio.Event)
    sources: list[bytes] = field(default_factory=list)

    @property
    def model_name(self) -> str:
        return "ggml-test-model.bin"

    async def transcribe(self, source: Path, work_dir: Path) -> str:
        self.sources.append(source.read_bytes())
        self.entered.set()
        if self.gate is not None:
            await self.gate.wait()
        if self.failure is not None:
            raise self.failure
        return self.transcript


@dataclass
class Dirs:
    root: Path

    @property
    def inbox(self) -> Path:
        return self.root / "Inbox"

    def settings(self) -> Settings:
        return Settings(
            owner_login=OWNER,
            inbox=self.inbox,
            state_dir=self.root / "state" / "quicknote",
            data_dir=self.root / "data" / "quicknote",
        )


@pytest.fixture
def dirs(tmp_path: Path) -> Dirs:
    d = Dirs(tmp_path)
    d.inbox.mkdir(mode=0o700)
    return d


def owner_headers(**overrides: str) -> dict[str, str]:
    headers = dict(REQUEST["headers"])
    headers["Tailscale-User-Login"] = OWNER
    headers.update(overrides)
    return headers
