"""Exercise an isolated X server, a real PTY, and an isolated tmux server."""
import base64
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
import zlib

from startup import check_startup

ROOT = pathlib.Path(__file__).resolve().parent.parent
LINK = b"https://example.invalid/a;b?x=$HOME&y=2#section"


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
    os.write(1, b"\033[?25l\033[2J\033[H\033[48;2;33;66;99m\033]8;id=test;" + LINK +
                b"\033\\hello\033]8;;\033\\\033[0m"
                b"\033[6n\033[?1h\033[?2004h\033[?1002h\033[?1006h"
                b"\033]8;;file:///tmp/blocked\007X\033]8;;\007"
                b"\033]8;;http://example.invalid/\007" + "한".encode() + b"\033]8;;\007")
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
    opened = directory / "opened"
    opener = directory / "xdg-open"
    opener.write_text(f'#!{shutil.which("sh")}\n'
                      'printf "%s\\n" "$@" >> "$OPEN_LOG"\n')
    opener.chmod(0o700)
    env = window_env(directory, ZTERM_SHM=shm, OPEN_LOG=str(opened),
                     PATH=str(directory) + os.pathsep + os.environ["PATH"])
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
        cw = 560 // cols
        before = log.read_bytes()
        run("xdotool", "keydown", "Control_L", "mousemove", "--window", win, "1", "1",
            "mousedown", "1", "mousemove", "--window", win, str(2 * cw), "1", "mouseup", "1",
            "click", "1", "mousemove", "--window", win, str(7 * cw + 1), "1", "click", "1",
            "keyup", "Control_L")
        urls = [LINK, b"http://example.invalid/"]
        wait_for(lambda: opened.exists() and opened.read_bytes().splitlines() == urls, "OSC 8 open failed")
        assert log.read_bytes() == before, "link click reached the PTY"
        run("xdotool", "keydown", "Control_L", "mousemove", "--window", win, str(5 * cw + 1), "1",
            "click", "1", "keyup", "Control_L")
        wait_for(lambda: b"\033[<16;6;1M\033[<16;6;1m" in log.read_bytes(), "blocked URI stole click")
        assert opened.read_bytes().splitlines() == urls
        # Shift bypasses application mouse reporting for local X selections.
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


def image_paste_child(root):
    # User-initiated paste in mode 5522 sends an event and a one-use
    # password. Simulate a TUI choosing PNG without using the OS clipboard.
    tty.setraw(0)
    st = b"\033\\"
    osc = b"\033]5522;type=read"

    def reply():
        data = bytearray()
        while not data.endswith(st) or b"status=DONE" not in data[-128:]:
            chunk = os.read(0, 65536)
            assert chunk
            data.extend(chunk)
        return data.split(st)[:-1]

    os.write(1, b"\033[?5522h")
    (root / "ready").touch()
    event = reply()
    password = event[0].split(b":pw=")[1]
    assert b"image/png" in base64.b64decode(event[1].split(b";")[-1])
    os.write(1, osc + b":name=dGVzdA==:pw=" + password + b";aW1hZ2UvcG5n" + st)
    packets = reply()
    image = b"".join(base64.b64decode(p.split(b";")[-1], validate=True) for p in packets[1:-1])
    (root / "pasted.png").write_bytes(image)


def clipboard_images(binary, wayland=False):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    # A real PNG larger than a pipe and an X11 selection chunk.
    rows = b"".join(b"\0" + os.urandom(1024 * 3) for _ in range(384))
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1024, 384, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
    if wayland:
        put = ["wl-copy", "--foreground", "--type", "image/png"]
        get = ["wl-paste", "--no-newline", "--type", "image/png"]
    else:
        put = ["xclip", "-quiet", "-selection", "clipboard", "-target", "image/png", "-in"]
        get = ["xclip", "-selection", "clipboard", "-target", "image/png", "-out"]
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        src = root / "source.png"
        dst = root / "received.png"
        src.write_bytes(png)
        env = dict(os.environ, ZTERM_OSC5522_READ="1")
        with src.open("rb") as f, process(*put, stdin=f, stderr=sp.DEVNULL):
            wait_for(lambda: sp.run(get, timeout=5, capture_output=True).stdout == png, "external PNG unavailable")
            with process(binary, sys.executable, __file__, "--paste-image", tmp,
                         env=dict(env, ZTERM_OSC5522_READ="0")) as app:
                wait_for(lambda: (root / "ready").exists(), "paste client did not start")
                if wayland:
                    run("wtype", "-s", "150", "-M", "ctrl", "-M", "shift", "-k", "v",
                        "-m", "shift", "-m", "ctrl")
                else:
                    window()
                    run("xdotool", "key", "ctrl+shift+v")
                assert app.wait(timeout=8) == 0
                assert (root / "pasted.png").read_bytes() == png
                print("OSC 5522 user-initiated PNG paste passed")
            if not shutil.which("kitten"):
                return
            sp.run([binary, "kitten", "clipboard", "-g", str(dst)], env=env, timeout=10, check=True)
            assert dst.read_bytes() == png, "OSC 5522 read changed the PNG"
        # Keep the window alive while a separate native client reads its selection.
        with process(binary, "sh", "-c", 'kitten clipboard "$1" && touch "$2"; sleep 10',
                     "sh", str(src), str(root / "written"), env=env):
            wait_for(lambda: (root / "written").exists(), "kitten clipboard write failed")
            assert run(*get) == png, "OSC 5522 write changed the PNG"
        print("OSC 5522 kitten and native PNG clipboard round trip passed")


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
        clipboard_images("./zterm")
        for shm in ["0", "1"]:
            with tempfile.TemporaryDirectory() as directory:
                exercise(pathlib.Path(directory), shm)
        if shutil.which("tmux"):
            with tempfile.TemporaryDirectory() as directory:
                tmux_test(pathlib.Path(directory))


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--child":
        child(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "--paste-image":
        image_paste_child(pathlib.Path(sys.argv[2]))
    else:
        main()
