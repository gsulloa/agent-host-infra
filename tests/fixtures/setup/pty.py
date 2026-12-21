#!/usr/bin/env python3
"""Run mock setup with three real PTY descriptors, never AWS or real login."""
import errno
import fcntl
import os
import select
import signal
import subprocess
import sys
import termios
import time

master, slave = os.openpty()
attrs = termios.tcgetattr(slave)
attrs[3] &= ~termios.ECHO
termios.tcsetattr(slave, termios.TCSANOW, attrs)
def control_terminal():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


proc = subprocess.Popen(sys.argv[1:], stdin=slave, stdout=slave, stderr=slave,
                        preexec_fn=control_terminal)
os.close(slave)
payload = os.environ.get("SETUP_INPUT", "").encode()
if payload:
    os.write(master, payload)
output = bytearray()
deadline = time.monotonic() + 15
while time.monotonic() < deadline:
    if select.select([master], [], [], 0.1)[0]:
        try:
            data = os.read(master, 65536)
        except OSError as exc:
            if exc.errno == errno.EIO:
                break
            raise
        if not data:
            break
        output.extend(data)
    if proc.poll() is not None:
        # Drain buffered terminal data in the next iteration.
        if not select.select([master], [], [], 0.05)[0]:
            break
else:
    os.killpg(proc.pid, signal.SIGKILL)
    proc.wait()
    sys.stderr.write("Mock PTY timed out\n")
    sys.exit(125)
os.close(master)
sys.stdout.buffer.write(output)
sys.exit(proc.wait())
