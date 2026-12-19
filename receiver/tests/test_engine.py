"""Subprocess adapter tests. The executables are fake Python scripts: no audio
is created, decoded or transcribed, and no real ffmpeg or whisper-cli runs."""

from __future__ import annotations

import asyncio
import dataclasses
import json
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import pytest

from quicknote_receiver.engine import EngineUnavailable, ProcessingFailed, Tools, WhisperEngine

FAKE_FFMPEG = """
import json, sys
from pathlib import Path
Path(__file__).with_suffix(".argv").write_text(json.dumps(sys.argv[1:]))
print("ffmpeg stdout that must stay private")
Path(sys.argv[-1]).write_bytes(b"synthetic, not audio")
"""

FAKE_WHISPER = """
import json, sys
from pathlib import Path
Path(__file__).with_suffix(".argv").write_text(json.dumps(sys.argv[1:]))
print("TRANSCRIPT ON STDOUT must stay private")
base = sys.argv[sys.argv.index("-of") + 1]
Path(base + ".txt").write_text(" invented transcript from fake whisper \\n")
"""


@dataclass
class FakeTools:
    root: Path

    def install(self, name: str, body: str) -> Path:
        path = self.root / "bin" / name
        path.parent.mkdir(exist_ok=True)
        path.write_text(f"#!{sys.executable}\n{body}")
        path.chmod(0o700)
        return path

    def argv(self, name: str) -> list[str]:
        result: list[str] = json.loads((self.root / "bin" / f"{name}.argv").read_text())
        return result


@pytest.fixture
def fake(tmp_path: Path) -> FakeTools:
    return FakeTools(tmp_path)


def make_engine(fake: FakeTools, whisper: str = FAKE_WHISPER) -> WhisperEngine:
    model = fake.root / "models" / "ggml-large-v3-turbo.bin"
    model.parent.mkdir()
    model.write_bytes(b"not a model")
    return WhisperEngine(Tools(
        ffmpeg=fake.install("ffmpeg", FAKE_FFMPEG),
        whisper_cli=fake.install("whisper-cli", whisper),
        model=model,
    ))


def make_upload(fake: FakeTools) -> tuple[Path, Path]:
    # A hostile-looking name proves arguments never pass through a shell.
    source = fake.root / "uploads" / "a b $(touch pwned) ;.m4a"
    source.parent.mkdir()
    source.write_bytes(b"abc")
    work = fake.root / "work"
    work.mkdir()
    return source, work


async def test_converts_then_transcribes_with_fixed_argument_lists(fake: FakeTools) -> None:
    engine = make_engine(fake)
    source, work = make_upload(fake)

    transcript = await engine.transcribe(source, work)

    assert transcript == "invented transcript from fake whisper"
    ffmpeg = fake.argv("ffmpeg")
    wav = ffmpeg[-1]
    assert ffmpeg == [
        "-nostdin", "-hide_banner", "-loglevel", "error", "-n", "-i", str(source),
        "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", wav,
    ]
    assert Path(wav).parent == work
    whisper = fake.argv("whisper-cli")
    assert whisper == [
        "-m", str(fake.root / "models" / "ggml-large-v3-turbo.bin"), "-f", wav,
        "-l", "auto", "-np", "-nt", "-otxt", "-of", whisper[-1],
    ]
    assert Path(whisper[-1]).parent == work
    assert not (fake.root / "pwned").exists()


async def test_tool_stdout_never_reaches_process_output_or_logs(
    fake: FakeTools, capfd: pytest.CaptureFixture[str], caplog: pytest.LogCaptureFixture
) -> None:
    engine = make_engine(fake)
    source, work = make_upload(fake)

    await engine.transcribe(source, work)

    captured = capfd.readouterr()
    assert "must stay private" not in captured.out + captured.err
    assert "must stay private" not in caplog.text


async def test_failing_tool_is_a_processing_failure(fake: FakeTools) -> None:
    engine = make_engine(fake, whisper="import sys\nsys.exit(3)\n")
    source, work = make_upload(fake)

    with pytest.raises(ProcessingFailed):
        await engine.transcribe(source, work)


async def test_tool_exceeding_its_time_limit_is_stopped_and_fails(fake: FakeTools) -> None:
    engine = make_engine(fake, whisper="import time\ntime.sleep(60)\n")
    engine.tools = dataclasses.replace(engine.tools, transcribe_timeout_s=0.5)
    source, work = make_upload(fake)

    with pytest.raises(ProcessingFailed):
        await asyncio.wait_for(engine.transcribe(source, work), 10)


@pytest.mark.parametrize("missing", ["ffmpeg", "whisper_cli", "model"])
def test_preflight_reports_a_missing_tool_or_model_without_running_anything(
    fake: FakeTools, missing: str
) -> None:
    engine = make_engine(fake)
    absent: dict[str, Any] = {missing: fake.root / "absent"}
    engine.tools = dataclasses.replace(engine.tools, **absent)

    with pytest.raises(EngineUnavailable):
        engine.check()
    assert not (fake.root / "bin" / "ffmpeg.argv").exists()


def test_preflight_passes_when_tools_and_model_are_present(fake: FakeTools) -> None:
    make_engine(fake).check()
