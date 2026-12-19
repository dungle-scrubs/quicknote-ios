"""Fail-closed configuration from the XDG config file, plus directory checks.

Config:  $XDG_CONFIG_HOME/quicknote-ios/receiver.toml  (default ~/.config)
State:   $XDG_STATE_HOME/quicknote-ios                 (default ~/.local/state)
Data:    $XDG_DATA_HOME/quicknote-ios                  (default ~/.local/share)
Notes:   `inbox` key, default ~/Quicknote-iOS/Inbox
"""

from __future__ import annotations

import os
import stat
import tomllib
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .app import Settings
from .engine import Tools

_REQUIRED = {"owner_login", "port", "ffmpeg", "whisper_cli", "model"}
_OPTIONAL = {"inbox"}
_MAX_CONFIG_BYTES = 16 * 1024


class ConfigError(Exception):
    """A typed, content-free reason the receiver must not start."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


@dataclass(frozen=True)
class ReceiverConfig:
    settings: Settings
    tools: Tools
    port: int


def _home(env: Mapping[str, str]) -> Path:
    home = env.get("HOME", "")
    if not os.path.isabs(home):
        raise ConfigError("home_missing")
    return Path(home)


def _xdg(env: Mapping[str, str], variable: str, default: str) -> Path:
    # The XDG spec treats relative values as invalid; fall back to the default.
    value = env.get(variable, "")
    return Path(value) if os.path.isabs(value) else _home(env) / default


def _absolute(data: Mapping[str, Any], key: str) -> Path:
    value = data[key]
    if not isinstance(value, str) or not os.path.isabs(value):
        raise ConfigError("config_invalid")
    return Path(value)


def load(env: Mapping[str, str]) -> ReceiverConfig:
    path = _xdg(env, "XDG_CONFIG_HOME", ".config") / "quicknote-ios" / "receiver.toml"
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except FileNotFoundError:
        raise ConfigError("config_missing") from None
    except OSError:
        raise ConfigError("config_unsafe") from None
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
            raise ConfigError("config_unsafe")
        raw = handle.read(_MAX_CONFIG_BYTES + 1)
    try:
        if len(raw) > _MAX_CONFIG_BYTES:
            raise ValueError
        data = tomllib.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        raise ConfigError("config_invalid") from None
    if not _REQUIRED <= data.keys() or not data.keys() <= _REQUIRED | _OPTIONAL:
        raise ConfigError("config_invalid")
    login = data["owner_login"]
    if not isinstance(login, str) or not login or not login.isprintable() or any(c.isspace() for c in login):
        raise ConfigError("config_invalid")
    port = data["port"]
    if type(port) is not int or not 1024 <= port <= 65535:
        raise ConfigError("config_invalid")
    inbox = _absolute(data, "inbox") if "inbox" in data else _home(env) / "Quicknote-iOS" / "Inbox"
    return ReceiverConfig(
        settings=Settings(
            owner_login=login,
            inbox=inbox,
            state_dir=_xdg(env, "XDG_STATE_HOME", ".local/state") / "quicknote-ios",
            data_dir=_xdg(env, "XDG_DATA_HOME", ".local/share") / "quicknote-ios",
        ),
        tools=Tools(
            ffmpeg=_absolute(data, "ffmpeg"),
            whisper_cli=_absolute(data, "whisper_cli"),
            model=_absolute(data, "model"),
        ),
        port=port,
    )


def check_directories(settings: Settings, *, create: bool) -> None:
    """Inbox must already exist; private state and data dirs may be created."""
    # Filesystem errors carry the path in their text; each becomes its typed
    # code here (ENOTDIR, EACCES, ELOOP: the location cannot be trusted).
    try:
        info = os.lstat(settings.inbox)
    except FileNotFoundError:
        raise ConfigError("inbox_missing") from None
    except OSError:
        raise ConfigError("inbox_unsafe") from None
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
        raise ConfigError("inbox_unsafe")
    for directory, code in ((settings.state_dir, "state_unsafe"), (settings.data_dir, "data_unsafe")):
        try:
            try:
                info = os.lstat(directory)
            except FileNotFoundError:
                if not create:
                    continue
                os.makedirs(directory, mode=0o700)
                info = os.lstat(directory)
        except OSError:
            raise ConfigError(code) from None
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ConfigError(code)
