"""Three-way merge of one JSON settings file, key by key.

Not `git merge-file`: both sides adding the same key in different places merges clean as text,
and a parser then keeps only the last one, so the other side's edit is gone with no warning.

`merge <host> <base> <box>` prints the merged file.
Exit: 0 merged, 1 both sides changed one value, 3 one of them is not a JSON object.
"""

from __future__ import annotations

import json
from typing import Any

from kib.shared import cli, jsonio

ABSENT = object()


class ClashError(Exception):
    """Both sides changed the same value, differently."""


def merged(base: Any, host: Any, box: Any) -> Any:
    if host == box or box == base:
        return host
    if host == base:
        return box
    if not (isinstance(host, dict) and isinstance(box, dict)):
        raise ClashError
    before = base if isinstance(base, dict) else {}
    out = {}
    for key in [*host, *(k for k in box if k not in host)]:
        value = merged(before.get(key, ABSENT), host.get(key, ABSENT), box.get(key, ABSENT))
        if value is not ABSENT:
            out[key] = value
    return out


def merge(host_path: str, base_path: str, box_path: str) -> int:
    sides = [jsonio.load(path) for path in (base_path, host_path, box_path)]
    if any(status != "ok" or not isinstance(value, dict) for value, status in sides):
        return cli.MALFORMED
    try:
        result = merged(*(value for value, _ in sides))
    except ClashError:
        return cli.FAIL
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return cli.OK


def main(argv: list[str]) -> int:
    return cli.dispatch("kib.host.json_merge", {"merge": (merge, 3)}, argv)


if __name__ == "__main__":
    cli.run(main)
