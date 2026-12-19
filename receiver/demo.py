"""Send synthesized speech to a temporary loopback receiver on macOS."""

import argparse
import asyncio
import hashlib
import shutil
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

from aiohttp.test_utils import TestClient, TestServer

from quicknote_receiver.app import Settings, create_app
from quicknote_receiver.engine import Tools, WhisperEngine


def binary(name: str) -> Path:
    path = shutil.which(name)
    if not path:
        raise SystemExit(f"Install {name} and put it on PATH.")
    return Path(path)


async def demo(root: Path, model: Path) -> None:
    engine = WhisperEngine(Tools(binary("ffmpeg"), binary("whisper-cli"), model))
    engine.check()
    inbox = root / "Inbox"
    inbox.mkdir(mode=0o700)
    settings = Settings("example@example.com", inbox, root / "state", root / "data")
    raw = root / "speech.aiff"
    audio = root / "demo.m4a"
    phrase = "Remember to bring the blue notebook to the meeting tomorrow."
    subprocess.run([binary("say"), "-v", "Samantha", "-o", raw, phrase], check=True)
    subprocess.run(
        [binary("ffmpeg"), "-loglevel", "error", "-i", raw, "-c:a", "aac", audio],
        check=True,
    )
    body = audio.read_bytes()
    capture = str(uuid4())
    headers = {
        "Content-Type": "audio/mp4",
        "Quicknote-Protocol": "1",
        "Quicknote-Capture-Time": "2026-01-01T12:00:00Z",
        "Quicknote-Content-SHA256": hashlib.sha256(body).hexdigest(),
        "Tailscale-User-Login": settings.owner_login,
    }
    server = TestServer(create_app(settings, engine), host="127.0.0.1")
    async with TestClient(server) as client:
        response = await client.put(f"/v1/captures/{capture}", data=body, headers=headers)
        response.raise_for_status()
        note = inbox / f"{capture}.md"
        print(f"Inbox/{note.name}")
        print(note.read_text().strip())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory() as temp:
        asyncio.run(demo(Path(temp), args.model.resolve()))
