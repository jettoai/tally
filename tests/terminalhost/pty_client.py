"""A terminal window for the smoke run: forks `cmd` onto a fresh pty (sized, as expect-style drivers must
be: a 0x0 pty drops input), appends everything it draws to <log>, and when it gets SIGTERM closes the
pty master, which is what closing a terminal window does (the command's session gets SIGHUP).
Exits with the command's status when the command ends first.

usage: pty_client.py <log> -- <cmd> [args...]"""
import fcntl, os, pty, select, signal, struct, sys, termios

log = sys.argv[1]
cmd = sys.argv[sys.argv.index('--') + 1:]
pid, master = pty.fork()
if pid == 0:
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 120, 0, 0))
    os.execvp(cmd[0], cmd)


def close_window(*_):
    os.close(master)
    os._exit(0)


signal.signal(signal.SIGTERM, close_window)
with open(log, 'ab') as out:
    while True:
        try:
            ready, _, _ = select.select([master], [], [], 0.2)
            if ready:
                data = os.read(master, 65536)
                if not data:
                    break
                out.write(data)
                out.flush()
        except OSError:
            break
_, status = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(status))
