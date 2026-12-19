#!/usr/bin/env python3
# Stands in for Claude Code in tests/run-keeper-tests.sh: takes the shared terminal into raw mode,
# switches on the modes Claude Code does (bracketed paste, kitty keyboard protocol), keeps drawing
# and ignores EIO the way an agent whose terminal went away does. FAKE_CHILD_MODE picks how it
# answers the stop ladder: obey (exit on SIGHUP), ignore-hup (exit on SIGTERM), ignore-hup-term
# (only SIGKILL ends it).
import errno, os, select, signal, sys, time, tty

mode = os.environ.get("FAKE_CHILD_MODE", "obey")
if mode in ("ignore-hup", "ignore-hup-term"):
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
if mode == "ignore-hup-term":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
for sig in (signal.SIGHUP, signal.SIGTERM):
    if signal.getsignal(sig) is signal.SIG_DFL:
        signal.signal(sig, lambda n, f: os._exit(0))
import termios
open(os.environ['FAKE_DIR'] + '/child-start', 'w').write(hex(termios.tcgetattr(0)[3]))
tty.setraw(0)
os.write(1, b"\x1b[?2004h\x1b[>1u\x1b[?1004hCHILD_UP\r\n")
end = time.monotonic() + 60  # never outlives a test run that forgot it
while time.monotonic() < end:
    try:
        if select.select([0], [], [], 0.2)[0]:
            os.read(0, 200)
        os.write(1, b".")
    except OSError as error:
        if error.errno not in (errno.EIO, errno.EPIPE, errno.EBADF):
            raise
        time.sleep(0.2)
