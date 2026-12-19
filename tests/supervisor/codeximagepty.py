"""B-5936 Critical 3: the Esc version proof names the codex the relay exec'd, not the tally trampoline."""
import os
import pty
import select
import signal
import sys
import time

pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], [sys.argv[1], '--codex-image-pty-fixture'])

data = b''
open_fd = True
deadline = time.monotonic() + 15
try:
    while open_fd and time.monotonic() < deadline:
        if select.select([fd], [], [], .1)[0]:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                chunk = b''
            data += chunk
            open_fd = bool(chunk)
    if open_fd:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        sys.exit('FAIL: the image fixture did not finish in 15 s: %r' % data[-300:])
    status = os.waitpid(pid, 0)[1]
    assert status == 0 and b'IMAGE OK' in data, 'fixture status %s: %r' % (status, data[-300:])
    print('PASS: the version proof names the codex the relay was told to exec (stat before the spawn), and refuses a file swapped in under the running child')
finally:
    os.close(fd)
