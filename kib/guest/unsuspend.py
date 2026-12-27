"""Run Claude and wake it whenever Ctrl+Z suspends it: the box has no shell to type `fg` in.

bin/kib passes this file's text to `python3 -c`, so it must stay stdlib-only and self-contained.
"""

import contextlib
import os
import signal
import subprocess
import sys


def run(argv: list[str]) -> int:
    # Its own group, because Claude stops its whole group and would stop this process too.
    child = subprocess.Popen(argv, process_group=0)
    for number in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(number, lambda received, _frame: os.kill(child.pid, received))

    signal.signal(signal.SIGTTOU, signal.SIG_IGN)  # else handing over the terminal stops us
    with contextlib.suppress(OSError):  # no terminal, or the child already exited
        os.tcsetpgrp(0, child.pid)

    while True:
        _, status = os.waitpid(child.pid, os.WUNTRACED)
        if not os.WIFSTOPPED(status):
            break
        os.killpg(child.pid, signal.SIGCONT)

    code = os.waitstatus_to_exitcode(status)
    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    sys.exit(run(sys.argv[1:]))
