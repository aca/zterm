"""Exercise an isolated X server, a real PTY, and an isolated tmux server."""
import contextlib
import os
import pathlib
import select
import shutil
import signal
import struct
import subprocess as sp
import sys
import tempfile
import time
import tty

from startup import check_startup

ROOT = pathlib.Path(__file__).resolve().parent.parent


def child(directory):
    # Run in zterm's slave PTY. Ask for a cursor position, enable application
    # cursor keys, and leave a known background color in the first cell.
    os.chdir(directory)
    tty.setraw(0)

    def report_size(*_):
        size = os.get_terminal_size()
        tmp = pathlib.Path("size.tmp")
        tmp.write_text(f"{size.columns} {size.lines}")
        tmp.replace("size")

    signal.signal(signal.SIGWINCH, report_size)
    report_size()
    os.write(1, b"\033[?25l\033[2J\033[H\033[48;2;33;66;99mhello\033[0m"
                b"\033[6n\033[?1h\033[?2004h\033[?1002h\033[?1006h")
    with open("received", "wb", buffering=0) as out:
        while True:
            data = os.read(0, 8192)
            if not data:
                break
            out.write(data)


def wait_for(test, message):
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        result = test()
        if result:
            return result
        time.sleep(0.03)
    raise AssertionError(message)


def run(*args, **kw):
    return sp.check_output(args, timeout=5, **kw)


def grid(directory):
    return tuple(map(int, (directory / "size").read_text().split()))


def font_shortcuts(directory, shortcut):
    log = directory / "received"
    before = log.read_bytes()
    original = grid(directory)
    shortcut("minus")
    wait_for(lambda: grid(directory)[0] > original[0], "Ctrl+- did not increase PTY columns")
    shortcut("equal")
    wait_for(lambda: grid(directory) == original, "Ctrl+= did not restore the grid")
    assert log.read_bytes() == before, "font shortcut reached the PTY"
    return original


def window_env(directory, **settings):
    shell = directory / "window-shell"
    shell.write_text(f'#!{shutil.which("sh")}\n'
                     'test -t 0 && test -t 1 || exit 1\n'
                     'echo "$PPID" >> "$WINDOW_LOG"\n')
    shell.chmod(0o700)
    return dict(os.environ, SHELL=str(shell), WINDOW_LOG=str(directory / "windows"), **settings)


def new_window_shortcut(directory, app, shortcut):
    log = directory / "received"
    before = log.read_bytes()
    windows = directory / "windows"
    shortcut()
    pids = wait_for(lambda: windows.exists() and windows.read_text(), "new shell did not start").splitlines()
    assert len(pids) == 1, f"Super+N opened {len(pids)} windows"
    pid = int(pids[0])
    assert pid != app.pid
    wait_for(lambda: not pathlib.Path(f"/proc/{pid}").exists(), "new window was not reaped")
    assert app.poll() is None, "closing the new window closed the original"
    assert log.read_bytes() == before, "Super+N reached the PTY"


@contextlib.contextmanager
def process(*args, **kw):
    proc = sp.Popen(args, **kw)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            proc.wait(timeout=3)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()


def window():
    def find():
        try:
            return run("xdotool", "search", "--onlyvisible", "--class", "^ZTerm$").strip()
        except sp.CalledProcessError:
            return None

    return wait_for(find, "zterm window missing").decode().splitlines()[0]


def has_color(win):
    # XWD stores its header in network order and pixels in server byte order.
    data = run("xwd", "-silent", "-id", win)
    header = struct.unpack_from(">25I", data)
    start = header[0] + header[19] * 12
    return b"\x63\x42\x21\x00" in data[start:start + 160]


def exercise(directory, shm):
    env = window_env(directory, ZTERM_SHM=shm)
    log = directory / "received"
    with process("./zterm", sys.executable, __file__, "--child", str(directory), env=env) as app:
        win = window()
        wait_for(lambda: log.exists() and b"\033[1;6R" in log.read_bytes(), "DSR reply missing")
        wait_for(lambda: has_color(win), "background color missing")
        original = font_shortcuts(directory, lambda key: run("xdotool", "key", "ctrl+" + key))
        new_window_shortcut(directory, app, lambda: run(
            "xdotool", "keydown", "super+n", "sleep", "0.4", "keyup", "n", "Super_L"))
        run("xdotool", "key", "n", "ctrl+n", "ctrl+b", "a", "Up", "Return", "BackSpace", "alt+x", "ctrl+space")
        run("xdotool", "mousemove", "--window", win, "2", "2", "click", "1", "click", "4")
        run("xdotool", "windowsize", win, "560", "330")
        wait_for(lambda: grid(directory)[0] < original[0], "PTY resize missing")
        cols, rows = grid(directory)
        assert cols > 5 and rows > 2, (cols, rows)
        wait_for(lambda: has_color(win), "window failed to redraw after resize")
        # Shift bypasses application mouse reporting for local X selections.
        cw = 560 // cols
        run("xdotool", "keydown", "Shift_L", "mousemove", "--window", win, "1", "1",
            "mousedown", "1", "mousemove", "--window", win, str(4 * cw + 1), "1",
            "mouseup", "1", "keyup", "Shift_L")
        assert run("xclip", "-selection", "clipboard", "-out") == b"hello"
        # Keep PRIMARY distinct so both shortcuts must read CLIPBOARD.
        sp.run(["xclip", "-selection", "clipboard", "-in", "-loops", "2"],
               input=b"paste", check=True, timeout=5)
        expected = log.read_bytes()
        for shortcut in ("ctrl+shift+v", "super+v"):
            run("xdotool", "key", shortcut)
            expected += b"\033[200~paste\033[201~"
            wait_for(lambda: log.read_bytes() == expected, f"{shortcut} failed")
        run("xdotool", "key", "ctrl+v", "v")
        wait_for(lambda: log.read_bytes() == expected + b"\x16v", "Ctrl+V or v failed")
        run("xdotool", "type", "--delay", "25", "한글")
        time.sleep(0.15)
        data = log.read_bytes()
        assert b"n\x0e\x02a\033OA\r\x7f\033x\x00" in data, data
        assert b"\033[<0;1;1M\033[<0;1;1m" in data and b"\033[<64;1;1M" in data, data
        assert "한글".encode() in data, data
        assert app.poll() is None
        print(f"X11/PTY checks passed (ZTERM_SHM={shm}, resized grid {cols}×{rows})")


def x11_prefix(key):
    run("xdotool", "key", "ctrl+b", key)


def tmux_test(directory, binary="./zterm", find_window=window, prefix=x11_prefix):
    command = ["tmux", "-S", str(directory / "server"), "-f", "/dev/null"]
    start = [*command, "new-session", "-A", "-s", "main"]
    env = dict(os.environ, HOME=str(directory), SHELL=shutil.which("sh"))

    def panes():
        try:
            return run(*command, "list-panes", "-t", "main", "-F", "#{pane_id}", stderr=sp.DEVNULL, env=env).splitlines()
        except sp.CalledProcessError:
            return []

    try:
        with process(binary, *start, env=env) as app:
            find_window()
            wait_for(lambda: len(panes()) == 1, "tmux failed to start")
            prefix("quotedbl")
            wait_for(lambda: len(panes()) == 2, "tmux split failed")
            prefix("d")
            assert app.wait(timeout=5) == 0
            assert len(panes()) == 2
        with process(binary, *start, env=env) as app:
            find_window()
            wait_for(lambda: run(*command, "list-clients", env=env).strip(), "reattach failed")
            assert len(panes()) == 2
            prefix("d")
            assert app.wait(timeout=5) == 0
            print("explicit tmux session, split, detach and reattach passed")
    finally:
        sp.run([*command, "kill-server"], stderr=sp.DEVNULL, check=False, env=env)


def main():
    os.chdir(ROOT)
    os.environ.pop("TMUX", None)
    os.environ.pop("TMUX_PANE", None)
    os.environ["ZTERM_PX"] = "18"
    os.environ["ZTERM_FONT"] = "DejaVu Sans Mono"
    with process("Xvfb", "-displayfd", "1", "-screen", "0", "960x540x24", "-ardelay", "200",
                 "-nolisten", "tcp", "-noreset", stdout=sp.PIPE) as server:
        assert select.select([server.stdout], [], [], 8)[0], "Xvfb did not start"
        os.environ["DISPLAY"] = ":" + server.stdout.readline().strip().decode()
        check_startup("./zterm")
        for shm in ["0", "1"]:
            with tempfile.TemporaryDirectory() as directory:
                exercise(pathlib.Path(directory), shm)
        if shutil.which("tmux"):
            with tempfile.TemporaryDirectory() as directory:
                tmux_test(pathlib.Path(directory))


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
    else:
        main()
