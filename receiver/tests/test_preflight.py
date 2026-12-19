"""Configuration and preflight through the command line, with a real config
file and XDG directories in tmp. Tools are empty fake executables that the
preflight never runs."""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import pytest

from quicknote_receiver.__main__ import main


@dataclass
class Machine:
    home: Path

    @property
    def env(self) -> dict[str, str]:
        return {"HOME": str(self.home), "XDG_CONFIG_HOME": str(self.home / "cfg")}

    @property
    def config(self) -> Path:
        return self.home / "cfg" / "quicknote-ios" / "receiver.toml"

    @property
    def inbox(self) -> Path:
        return self.home / "Quicknote-iOS" / "Inbox"

    def write_config(self, text: str) -> None:
        self.config.parent.mkdir(parents=True, exist_ok=True)
        self.config.write_text(text)
        self.config.chmod(0o600)


@pytest.fixture
def machine(tmp_path: Path) -> Machine:
    m = Machine(tmp_path)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for tool in ("ffmpeg", "whisper-cli"):
        (bin_dir / tool).write_text("#!/bin/sh\nexit 99\n")
        (bin_dir / tool).chmod(0o700)
    (tmp_path / "models").mkdir()
    (tmp_path / "models" / "ggml-large-v3-turbo.bin").write_bytes(b"not a model")
    m.inbox.mkdir(parents=True, mode=0o700)
    m.write_config(valid_config(tmp_path))
    return m


def valid_config(root: Path) -> str:
    return (
        'owner_login = "owner@example.com"\n'
        "port = 48123\n"
        f'ffmpeg = "{root}/bin/ffmpeg"\n'
        f'whisper_cli = "{root}/bin/whisper-cli"\n'
        f'model = "{root}/models/ggml-large-v3-turbo.bin"\n'
    )


def test_complete_configuration_passes_preflight_and_creates_nothing(
    machine: Machine, capsys: pytest.CaptureFixture[str]
) -> None:
    before = sorted(machine.home.rglob("*"))

    code = main(["preflight"], machine.env)

    assert code == 0
    assert capsys.readouterr().out == "preflight ok\n"
    assert sorted(machine.home.rglob("*")) == before


Change = Callable[[Machine], object]


def test_inbox_beneath_a_regular_file_is_a_typed_detail_free_failure(
    machine: Machine, capsys: pytest.CaptureFixture[str]
) -> None:
    blocker = machine.home / "QNPATHSENTINEL"
    blocker.write_text("a regular file where a directory is expected\n")
    machine.write_config(valid_config(machine.home) + f'inbox = "{blocker}/Inbox"\n')
    before = sorted(machine.home.rglob("*"))

    exit_code = main(["preflight"], machine.env)

    captured = capsys.readouterr()
    assert exit_code == 2
    assert captured.out == "preflight failed: inbox_unsafe\n"
    assert captured.err == ""
    assert "QNPATHSENTINEL" not in captured.out + captured.err
    assert sorted(machine.home.rglob("*")) == before


def _drop(key: str) -> Change:
    def change(m: Machine) -> None:
        m.write_config("\n".join(l for l in valid_config(m.home).splitlines() if not l.startswith(key)))
    return change


def _add(line: str) -> Change:
    def change(m: Machine) -> None:
        m.write_config(valid_config(m.home) + line + "\n")
    return change


def _replace(old: str, new: str) -> Change:
    def change(m: Machine) -> None:
        m.write_config(valid_config(m.home).replace(old, new))
    return change


def _inbox_symlink(m: Machine) -> None:
    m.inbox.rmdir()
    (m.home / "elsewhere").mkdir()
    m.inbox.symlink_to(m.home / "elsewhere")


def _state_shared(m: Machine) -> None:
    state = m.home / ".local" / "state" / "quicknote-ios"
    state.mkdir(parents=True)
    state.chmod(0o755)


@pytest.mark.parametrize(
    ("change", "code"),
    [
        (lambda m: m.config.unlink(), "config_missing"),
        (lambda m: m.config.chmod(0o666), "config_unsafe"),
        (_replace("port = 48123", "port = ["), "config_invalid"),
        (_drop("owner_login"), "config_invalid"),
        (_drop("model"), "config_invalid"),
        (_add('download_model = true'), "config_invalid"),
        (_replace("port = 48123", "port = 80"), "config_invalid"),
        (_replace('owner_login = "owner@example.com"', 'owner_login = ""'), "config_invalid"),
        (_replace('ffmpeg = "', 'ffmpeg = "relative'), "config_invalid"),
        (lambda m: (m.home / "models" / "ggml-large-v3-turbo.bin").unlink(), "engine_unavailable"),
        (lambda m: (m.home / "bin" / "whisper-cli").chmod(0o600), "engine_unavailable"),
        (lambda m: m.inbox.rmdir(), "inbox_missing"),
        (_inbox_symlink, "inbox_unsafe"),
        (lambda m: m.inbox.chmod(0o777), "inbox_unsafe"),
        (_state_shared, "state_unsafe"),
    ],
    ids=[
        "no-config", "shared-config", "bad-toml", "no-owner", "no-model", "unknown-key", "privileged-port",
        "empty-owner", "relative-tool", "model-absent", "tool-not-executable", "no-inbox", "inbox-symlink",
        "inbox-world-writable", "state-not-private",
    ],
)
def test_incomplete_or_unsafe_setup_fails_closed_with_a_typed_code(
    machine: Machine, capsys: pytest.CaptureFixture[str], change: Change, code: str
) -> None:
    change(machine)

    exit_code = main(["preflight"], machine.env)

    assert exit_code == 2
    assert capsys.readouterr().out == f"preflight failed: {code}\n"
