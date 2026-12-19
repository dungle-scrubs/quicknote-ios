"""The receiver agrees with protocol/PROTOCOL.md and protocol/fixtures.json,
the same files the Swift client tests read."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import pytest

from conftest import FIXTURES
from quicknote_receiver import protocol

PROTOCOL_DOC = (Path(__file__).parent.parent / "protocol" / "PROTOCOL.md").read_text()


def documented_failures() -> set[tuple[str, int, bool]]:
    rows = re.findall(r"^\| (\d{3}) \| `([a-z_]+)` \| (true|false) \|", PROTOCOL_DOC, re.MULTILINE)
    return {(code, int(status), retryable == "true") for status, code, retryable in rows}


def test_documented_error_table_is_exactly_the_receivers_failures() -> None:
    implemented = {(f.code, f.status, f.retryable) for f in protocol.Failure}
    assert documented_failures() == implemented
    assert len(implemented) == 14


@pytest.mark.parametrize("fixture", FIXTURES["failures"], ids=lambda f: f["body"]["error"])
def test_fixture_failure_bodies_are_what_the_receiver_sends(fixture: dict[str, Any]) -> None:
    body = fixture["body"]
    failure = next(f for f in protocol.Failure if f.code == body["error"])
    rejected = protocol.Rejected(failure, body["captureId"])

    assert failure.status == fixture["status"]
    assert rejected.body() == body


def test_fixture_limits_match_the_receiver() -> None:
    assert FIXTURES["protocol"] == protocol.PROTOCOL
    assert FIXTURES["maxBodyBytes"] == protocol.MAX_BODY_BYTES
    assert FIXTURES["request"]["headers"]["Content-Type"] == protocol.MEDIA_TYPE
