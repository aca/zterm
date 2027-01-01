"""Exercise ZTerm on an isolated headless Wayland compositor with no XWayland."""
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import time

from integration import (ROOT, clipboard_images, font_shortcuts, grid, new_window_shortcut, process, run,
                         tmux_test, wait_for, window_env)
from startup import check_startup

APP = "./zterm-wayland"


def window():
    def find():
        tree = json.loads(run("swaymsg", "-rt", "get_tree"))
        todo = [tree]
        while todo:
            node = todo.pop()
            if node.get("app_id") == "zterm" and node.get("visible"):
                assert node["shell"] == "xdg_shell", node["shell"]
                return node
            todo.extend(node["nodes"] + node["floating_nodes"])

    return wait_for(find, "native Wayland window missing")


def prefix(key):
    run("wtype", "-s", "100", "-M", "ctrl", "-k", "b", "-m", "ctrl", "-k", key)


def color_visible():
    # Read only the private HEADLESS-1 output, encoded as binary PPM.
    ppm = run("grim", "-t", "ppm", "-o", "HEADLESS-1", "-")
    return b"\x21\x42\x63" * 6 in ppm


def exercise(directory):
    log = directory / "received"
    child = ROOT / "tests" / "integration.py"
    with process(APP, sys.executable, str(child), "--child", str(directory), env=window_env(directory)) as app:
        window()
        wait_for(lambda: log.exists() and b"\033[1;6R" in log.read_bytes(), "missing DSR reply")
        wait_for(color_visible, "incorrect wl_shm pixels")
        original = font_shortcuts(directory, lambda key: run(
            "wtype", "-s", "100", "-M", "ctrl", "-k", key, "-m", "ctrl"))
        new_window_shortcut(directory, app, lambda: run(
            "wtype", "-s", "100", "-M", "logo", "-k", "n", "-m", "logo"))
        run("wtype", "-s", "100", "-k", "n", "-M", "ctrl", "-k", "n", "-k", "b", "-m", "ctrl", "a", "-k", "Up",
            "-k", "Return", "-k", "BackSpace", "-M", "alt", "-k", "x", "-m", "alt",
            "-M", "ctrl", "-k", "space", "-m", "ctrl", "한글")
        time.sleep(0.1)
        data = log.read_bytes()
        assert b"n\x0e\x02a\033OA\r\x7f\033x\x00" + "한글".encode() in data, data
        run("swaymsg", "output HEADLESS-1 mode 560x330")
        wait_for(lambda: window()["rect"]["width"] == 560, "resize missing")
        wait_for(lambda: grid(directory)[0] < original[0], "PTY resize missing")
        cols, rows = grid(directory)
        assert 5 < cols < 70 and 2 < rows < 25, (cols, rows)
        wait_for(color_visible, "window failed to redraw after resize")
        with process("wl-copy", "--foreground", "--type", "text/plain;charset=utf-8", "한글 paste") as clip:
            time.sleep(0.15)
            assert clip.poll() is None
            before = log.read_bytes()
            run("wtype", "-s", "150", "-M", "ctrl", "-M", "shift", "-k", "v",
                "-m", "shift", "-m", "ctrl")
            paste = "\033[200~한글 paste\033[201~".encode()
            wait_for(lambda: log.read_bytes() == before + paste, "Ctrl+Shift+V failed")
            run("wtype", "-s", "100", "-M", "logo", "-k", "v", "-m", "logo")
            wait_for(lambda: log.read_bytes() == before + paste * 2, "Super+V failed")
            run("wtype", "-s", "100", "-M", "ctrl", "-k", "v", "-m", "ctrl", "v")
            wait_for(lambda: log.read_bytes() == before + paste * 2 + b"\x16v", "Ctrl+V or v failed")
        assert app.poll() is None
        print(f"Wayland keyboard, Hangul, PTY, clipboard and resize passed ({cols}×{rows})")


def main():
    os.chdir(ROOT)
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "SWAYSOCK", "TMUX", "TMUX_PANE"):
        os.environ.pop(key, None)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        os.environ.update(XDG_RUNTIME_DIR=tmp, WLR_BACKENDS="headless", WLR_RENDERER="pixman",
                          WLR_LIBINPUT_NO_DEVICES="1", ZTERM_FONT="DejaVu Sans Mono", ZTERM_PX="18")
        config = root / "config"
        config.write_text("xwayland disable\ndefault_border none\n"
                          "output HEADLESS-1 mode 1024x768\nseat seat0 fallback true\n")
        with process("sway", "-c", str(config)):
            sock = wait_for(lambda: next(root.glob("sway-ipc*.sock"), None), "no sway IPC")
            display = wait_for(lambda: next((p for p in root.glob("wayland-*") if p.is_socket()), None),
                               "no private Wayland socket")
            os.environ.update(SWAYSOCK=str(sock), WAYLAND_DISPLAY=display.name)
            check_startup(APP)
            clipboard_images(APP, wayland=True)
            exercise(root)
            if shutil.which("tmux"):
                tmux_test(root, APP, window, prefix)


if __name__ == "__main__":
    main()
