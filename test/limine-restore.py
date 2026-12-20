#!/usr/bin/env python3
"""Drive interactive limine-snapper-restore on a PTY without rebooting."""

import os
import pty
import select
import sys
import time


def handle_output(buf: bytes, step: int, choice: str) -> tuple[bytes | None, int]:
    """Return the reply bytes and next step for the latest PTY output buffer."""
    low = buf.lower()
    if step == 0 and b"choice:" in low:
        return f"{choice}\r".encode(), 1
    if step == 1 and b"description" in low:
        return b"integration-test-backup\r", 2
    if (
        step in (1, 2)
        and b"reboot" in low
        and any(tok in low for tok in (b"[y/n]", b"(y/n)", b"yes/no", b"?"))
    ):
        return b"n\r", 3
    return None, step


def main() -> int:
    if len(sys.argv) != 2 or not sys.argv[1].isdigit():
        print("Usage: limine-restore.py <choice-number>", file=sys.stderr)
        return 2

    choice = sys.argv[1]
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp("limine-snapper-restore", ["limine-snapper-restore"])

    buf = b""
    step = 0
    deadline = time.monotonic() + 120
    timed_out = True
    while time.monotonic() < deadline:
        r, _, _ = select.select([fd], [], [], 0.25)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                timed_out = False
                break
            if not chunk:
                timed_out = False
                break
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
            buf = (buf + chunk)[-8192:]
            reply, next_step = handle_output(buf, step, choice)
            if reply is not None:
                os.write(fd, reply)
                step = next_step
                buf = b""
        wpid, status = os.waitpid(pid, os.WNOHANG)
        if wpid == pid:
            os.close(fd)
            return os.waitstatus_to_exitcode(status)

    os.close(fd)
    if timed_out:
        os.kill(pid, 9)
    _, status = os.waitpid(pid, 0)
    return 1 if timed_out else os.waitstatus_to_exitcode(status)


if __name__ == "__main__":
    raise SystemExit(main())
