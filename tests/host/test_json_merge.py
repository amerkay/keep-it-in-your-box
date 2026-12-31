"""The settings.json fold: neither side's edit may vanish without a word."""

import json
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest

from kib.host import json_merge
from kib.shared import cli

BASE = {"model": "x", "theme": "dark", "permissions": {"allow": ["a"]}}


@pytest.mark.parametrize(
    ("host", "box", "want"),
    [
        # The case a text merge gets wrong: one key, added by both, far apart.
        ({"env": {"A": "1"}, **BASE}, {**BASE, "env": {"B": "2"}}, {"env": {"A": "1", "B": "2"}}),
        ({**BASE, "model": "y"}, {**BASE, "theme": "light"}, {"model": "y", "theme": "light"}),
        ({**BASE, "model": "y"}, {**BASE, "model": "y"}, {"model": "y"}),
        ({**BASE, "a": 1}, {**BASE, "b": 2}, {"a": 1, "b": 2}),
    ],
)
def test_edits_on_both_sides_survive(
    host: dict[str, Any], box: dict[str, Any], want: dict[str, Any]
) -> None:
    assert json_merge.merged(BASE, host, box) == {**BASE, **want}


def test_a_key_one_side_removed_stays_removed() -> None:
    without = {k: v for k, v in BASE.items() if k != "theme"}
    assert json_merge.merged(BASE, without, {**BASE, "model": "y"}) == {**without, "model": "y"}
    assert json_merge.merged(BASE, {**BASE, "model": "y"}, without) == {**without, "model": "y"}


@pytest.mark.parametrize(
    ("host", "box"),
    [
        ({**BASE, "model": "y"}, {**BASE, "model": "z"}),
        ({**BASE, "permissions": {"allow": ["b"]}}, {**BASE, "permissions": {"allow": ["c"]}}),
        ({k: v for k, v in BASE.items() if k != "model"}, {**BASE, "model": "z"}),
    ],
)
def test_one_value_changed_twice_is_a_clash(host: dict[str, Any], box: dict[str, Any]) -> None:
    with pytest.raises(json_merge.ClashError):
        json_merge.merged(BASE, host, box)


def test_the_command_prints_json_or_says_why_not(
    write_file: Callable[[str, str], Path], capsys: pytest.CaptureFixture[str]
) -> None:
    base = str(write_file("base", "{}"))
    host = str(write_file("host", '{"name": "\\u00e9"}'))
    box = str(write_file("box", '{"b": 1}'))
    assert json_merge.merge(host, base, box) == cli.OK
    assert json.loads(capsys.readouterr().out) == {"name": "\u00e9", "b": 1}
    assert json_merge.merge(host, base, str(write_file("bad", "{no"))) == cli.MALFORMED
    assert json_merge.merge(host, base, str(write_file("clash", '{"name": "e"}'))) == cli.FAIL
