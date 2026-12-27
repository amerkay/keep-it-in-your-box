"""Ctrl+Z must never strand a session: kib/guest/unsuspend.py, run as bin/kib runs it."""

import os
import pty
import sys
from pathlib import Path

import pytest

SOURCE = (Path(__file__).resolve().parents[2] / "kib" / "guest" / "unsuspend.py").read_text()


@pytest.mark.parametrize(
    ("script", "expected"),
    [
        ("exit 7", 7),
        ("kill -STOP $$; kill -TSTP $$; kill -STOP $$; exit 7", 7),
        ("kill -STOP 0; exit 7", 7),  # the whole group, as Claude does it
        ("kill -TERM $$", 143),
        ("kill -TERM $PPID; sleep 30", 143),  # a signal to the wrapper reaches the child
        ("read line </dev/tty; [ $line = typed ]", 0),  # the child owns the terminal
    ],
)
def test_session_survives_suspend_and_keeps_its_exit_code(script: str, expected: int) -> None:
    pid, terminal = pty.fork()
    if pid == 0:
        os.execv(sys.executable, [sys.executable, "-I", "-S", "-c", SOURCE, "sh", "-c", script])
    os.write(terminal, b"typed\n")
    _, status = os.waitpid(pid, 0)
    os.close(terminal)
    assert os.waitstatus_to_exitcode(status) == expected
