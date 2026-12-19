"""B2: request input must not reach the production receiver's output.

Runs the real CLI bootstrap (`python -m quicknote_receiver serve`) with an
invented config and fake tool files in tmp, on a free 127.0.0.1 port. The test
owns the server process and stops it by its handle. Requests carry invented
sentinels only; none is authorized, so nothing is transcribed.
"""

from __future__ import annotations

import os
import signal
import socket
import subprocess
import sys
import time
from collections.abc import Iterator
from pathlib import Path

import pytest

SENTINEL = "QNSENTINEL"


def free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port: int = probe.getsockname()[1]
        return port


@pytest.fixture
def server(tmp_path: Path) -> Iterator[tuple[int, subprocess.Popen[bytes]]]:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for tool in ("ffmpeg", "whisper-cli"):
        (bin_dir / tool).write_text("#!/bin/sh\nexit 99\n")
        (bin_dir / tool).chmod(0o700)
    model = tmp_path / "models" / "ggml-test.bin"
    model.parent.mkdir()
    model.write_bytes(b"not a model")
    (tmp_path / "Quicknote-iOS" / "Inbox").mkdir(parents=True, mode=0o700)
    port = free_port()
    config = tmp_path / "cfg" / "quicknote-ios" / "receiver.toml"
    config.parent.mkdir(parents=True)
    config.write_text(
        'owner_login = "owner@example.com"\n'
        f"port = {port}\n"
        f'ffmpeg = "{bin_dir}/ffmpeg"\n'
        f'whisper_cli = "{bin_dir}/whisper-cli"\n'
        f'model = "{model}"\n'
    )
    config.chmod(0o600)
    env = {"HOME": str(tmp_path), "XDG_CONFIG_HOME": str(tmp_path / "cfg"), "PYTHONUNBUFFERED": "1"}
    process = subprocess.Popen(
        [sys.executable, "-m", "quicknote_receiver", "serve"],
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    try:
        end = time.monotonic() + 20
        while True:
            try:
                socket.create_connection(("127.0.0.1", port), timeout=1).close()
                break
            except OSError:
                if process.poll() is not None or time.monotonic() > end:
                    raise AssertionError("receiver did not start") from None
                time.sleep(0.05)
        yield port, process
    finally:
        if process.poll() is None:
            process.kill()  # only this test's own server process
            process.wait(timeout=10)


def exchange(port: int, raw: bytes) -> bytes:
    with socket.create_connection(("127.0.0.1", port), timeout=5) as connection:
        connection.sendall(raw)
        connection.shutdown(socket.SHUT_WR)
        chunks = []
        while chunk := connection.recv(65536):
            chunks.append(chunk)
    return b"".join(chunks)


REQUESTS = [
    # Routed requests: path, query, Referer and User-Agent are untrusted.
    (f"GET /{SENTINEL}-path?{SENTINEL}-query HTTP/1.1\r\nHost: x\r\n"
     f"Referer: http://{SENTINEL}-referer/\r\nUser-Agent: {SENTINEL}-agent\r\nConnection: close\r\n\r\n"),
    (f"PUT /v1/captures/3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13?{SENTINEL}-q HTTP/1.1\r\nHost: x\r\n"
     f"Referer: {SENTINEL}-referer\r\nUser-Agent: {SENTINEL}-agent\r\nContent-Type: audio/mp4\r\n"
     "Content-Length: 3\r\nConnection: close\r\n\r\nabc"),
    # Parser-level errors with the sentinel in the offending bytes.
    f"{SENTINEL}\x01METHOD / HTTP/1.1\r\nHost: x\r\n\r\n",
    f"GET / HTTP/1.1\r\nHost: x\r\n{SENTINEL}-header-without-colon\r\n\r\n",
    f"GET / HTTP/1.1\r\nHost: x\r\nX-{SENTINEL}\x01: v\r\n\r\n",
    f"GET /{SENTINEL}{'a' * 9000} HTTP/1.1\r\nHost: x\r\n\r\n",
]


def test_request_input_never_reaches_receiver_output(server: tuple[int, subprocess.Popen[bytes]]) -> None:
    port, process = server
    for raw in REQUESTS:
        exchange(port, raw.encode("latin-1"))

    process.send_signal(signal.SIGINT)
    stdout, stderr = process.communicate(timeout=30)

    output = stdout.decode(errors="replace") + stderr.decode(errors="replace")
    assert SENTINEL not in output
    # The typed application outcome stays visible.
    assert "rejected: unauthenticated" in output
    assert os.environ.get("HOME", "") == "" or os.environ["HOME"] not in output
