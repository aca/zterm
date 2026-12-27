"""Run from ZTerm root after make mac. Opens dedicated ZTerm and Alacritty windows."""
import argparse
import ctypes
import json
import math
import os
from pathlib import Path
import select
import shutil
import statistics
import subprocess as sp
import sys
import tempfile
import time
import traceback
import tty

HERE = Path(__file__).resolve()
ZTERM = HERE.parents[1] / "dist/ZTerm.app/Contents/MacOS/ZTerm"
CONFIG = """\
window.dimensions = { columns = 96, lines = 28 }
window.decorations = "Buttonless"
window.padding = { x = 5, y = 5 }
font.normal = { family = "Menlo", style = "Regular" }
font.size = 14.0
font.offset = { x = 1, y = 4 }
scrolling.history = 0
cursor.style.blinking = "Never"
general.live_config_reload = false
"""
WARM = 8
SAMPLES = 60
ROUNDS = 4


def send(data):
    tail = memoryview(data)
    while tail:
        tail = tail[os.write(1, tail):]


def query(rows):
    send(b"\033[6n")
    reply = b""
    while not reply.endswith(b"R"):
        if len(reply) > 24 or not select.select([0], [], [], 4)[0]:
            raise RuntimeError("no cursor position response")
        reply += os.read(0, 64)
    if reply != f"\033[{rows};1R".encode():
        raise RuntimeError("unexpected cursor position or external input")


def workload(colored, korean):
    label = "\033[32mINFO\033[0m" if colored else "INFO"
    # Both prefixes occupy 23 columns. Every line fits without wrapping.
    prefix = "한글 터미널 출력 테스트" if korean else "terminal log entry test"
    text = f"{label} {prefix} - build and test completed"
    return "".join(f"{i:06d}  {text}\r\n" for i in range(65536)).encode()


def app_cpu(root):
    # Count only the terminal process, excluding this PTY client.
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    info = (ctypes.c_uint64 * 12)()
    timebase = (ctypes.c_uint32 * 2)()
    ctypes.CDLL(None).mach_timebase_info(timebase)
    pid = int((root / "output").read_text())

    def sample():
        # PROC_PIDTASKINFO, pti_total_user and pti_total_system in mach ticks.
        if lib.proc_pidinfo(pid, 4, 0, info, ctypes.sizeof(info)) != ctypes.sizeof(info):
            raise RuntimeError("cannot read terminal CPU time")
        return (info[2] + info[3]) * timebase[0] / timebase[1] / 1e6

    return sample


def echo_keys(count, markers, rows, load):
    # Scroll only above the marker so output cannot erase the echo. Alternate
    # payloads to exercise the renderer as well as the parser on every burst.
    if load:
        bottom = rows // 2 - 1
        send(f"\033[1;{bottom}r".encode())
        bursts = [f"\033[{bottom};1H".encode() + (bytes([ch]) * 62 + b"\r\n") * 128
                  for ch in range(65, 91)]
    clock = ctypes.CDLL(None).mach_absolute_time
    clock.restype = ctypes.c_uint64
    next_write = time.monotonic()
    arrivals = []
    burst = 0
    for i in range(count):
        deadline = time.monotonic() + 6
        while True:
            now = time.monotonic()
            if now >= deadline:
                raise RuntimeError("synthetic key timed out")
            if load and now >= next_write:
                send(bursts[burst % len(bursts)])
                burst += 1
                next_write = max(next_write + .004, now)
            timeout = max(0, next_write - time.monotonic()) if load else deadline - now
            if select.select([0], [], [], timeout)[0]:
                break
        if os.read(0, 1) != b" ":
            raise RuntimeError("expected a synthetic space key")
        arrived = clock()
        os.write(1, markers[(i + 1) % 2])
        arrivals.append(arrived)
    return arrivals


def redraw_cpu(cpu, cols, rows, rounds, chars, width):
    """Measure terminal CPU per update sent, including any coalescing."""
    screens = [b"\033[?2026h\033[H" + b"\r\n".join(
        [(ch * ((cols - 1) // width)).encode()] * rows) + b"\033[?2026l" for ch in chars]
    samples = []
    for _ in range(rounds):
        start = time.monotonic()
        for i in range(60):
            time.sleep(max(0, start + i * .01 - time.monotonic()))
            if i == 10:
                before = cpu()
            send(screens[i % 2])
        time.sleep(.05)
        samples.append((cpu() - before) / 50)
    return samples


def child(root, count, rounds, load, redraw):
    tty.setraw(0)
    time.sleep(.45)
    cols, rows = os.get_terminal_size()
    if cols < 63 or rows < (6 if load else 4):
        raise RuntimeError("benchmark window too small")
    (root / "size").write_text(f"{cols} {rows}")
    markers = [f"\033[{rows//2+1};{cols//2-5}H\033[48;2;".encode() + color + b"m            \033[0m"
               for color in [b"16;48;240", b"240;48;16"]]
    send(b"\033[?25l\033[2J\033[HBenchmark running" + markers[0])
    (root / "ready").touch()
    arrivals = echo_keys(count, markers, rows, load)
    # Let the parent stop the capture before measuring output.
    for _ in range(500):
        if (root / "output").exists():
            break
        time.sleep(.01)
    else:
        raise RuntimeError("capture did not finish")
    if redraw or load or not rounds:
        # tmux can answer cursor queries before the outer terminal catches up.
        results = {"arrivals": arrivals}
        if redraw:
            cpu = app_cpu(root)
            results["ascii_redraw_cpu_ms"] = redraw_cpu(cpu, cols, rows, rounds, "AB", 1)
            results["ko_redraw_cpu_ms"] = redraw_cpu(cpu, cols, rows, rounds, "한글", 2)
        if (cols, rows) != os.get_terminal_size():
            raise RuntimeError("window resized during benchmark")
        (root / "result").write_text(json.dumps(results))
        return
    results = {"arrivals": arrivals, "query_ms": []}
    send(f"\033[{rows};1H".encode())
    for i in range(110):
        time.sleep(.003)
        start = time.perf_counter_ns()
        query(rows)
        if i >= 10:
            results["query_ms"].append((time.perf_counter_ns() - start) / 1e6)
    cpu = app_cpu(root)
    for name in ["ascii", "ansi", "ko", "ansi_ko"]:
        block = workload("ansi" in name, "ko" in name)
        send(b"\033[2J\033[H" + block[:block.index(b"\n", 32000) + 1])
        query(rows)
        elapsed, cpu_times = [], []
        for _ in range(rounds):
            time.sleep(.04)
            before = cpu()
            start = time.perf_counter_ns()
            send(block)
            query(rows)
            elapsed.append((time.perf_counter_ns() - start) / 1e6)
            time.sleep(.05)  # Include pending render work in CPU time.
            cpu_times.append(cpu() - before)
        results[name] = {"bytes": len(block), "ms": elapsed, "cpu_ms": cpu_times}
    if (cols, rows) != os.get_terminal_size():
        raise RuntimeError("window resized during benchmark")
    (root / "result").write_text(json.dumps(results))


def run(root, app, cmd, count, rounds, load=False, redraw=False):
    root.mkdir()
    env = dict(os.environ, ZTERM_FONT="Menlo", ZTERM_PX="14", ZTERM_FPS="240" if redraw else "60")
    for key in ["TMUX", "TMUX_PANE", "COLUMNS", "LINES"]:
        env.pop(key, None)
    client = [sys.executable, str(HERE), "--child", str(root), str(count), str(rounds),
              str(int(load)), str(int(redraw))]
    if not rounds:
        client = [shutil.which("tmux"), "-S", str(root / "bench.sock"), "-f", "/dev/null",
                  "-T", "RGB", "new-session", *client]
    command = [*cmd, *client]
    with sp.Popen(command, env=env, stdout=sys.stderr) as proc:
        try:
            for _ in range(500):
                if (root / "ready").exists() or proc.poll() is not None:
                    break
                time.sleep(.01)
            if not (root / "ready").exists():
                raise RuntimeError("window failed to start")
            print("size", (root / "size").read_text(), file=sys.stderr, flush=True)
            time.sleep(.15)
            if count:
                probe = sp.check_output([root.parent / "probe", str(proc.pid), str(count)],
                                        text=True, timeout=10 + count * .2)
            (root / "pid").write_text(str(proc.pid))
            (root / "pid").rename(root / "output")
            if proc.wait(timeout=30):
                raise RuntimeError("benchmark child failed")
        finally:
            if proc.poll() is None:
                proc.terminate()
            if not rounds and (root / "bench.sock").exists():
                sp.run([*client[:3], "kill-server"], stderr=sp.DEVNULL, timeout=3)
    result = json.loads((root / "result").read_text())
    arrivals = result.pop("arrivals")
    if count:
        scale, *events = [[int(x) for x in row.split()] for row in probe.splitlines()]
        factor = scale[0] / scale[1] / 1e6
        if len(events) != count or len(arrivals) != count or any(
            not start <= arrival <= end for (start, end), arrival in zip(events, arrivals)
        ):
            raise RuntimeError("inconsistent event ordering")
        result["pty_ms"] = [(arrival - start) * factor for (start, _), arrival in zip(events, arrivals)][WARM:]
        result["frame_ms"] = [(end - start) * factor for start, end in events][WARM:]
    result["app"] = app
    medians = {k: round(statistics.median(v if isinstance(v, list) else v["ms"]), 3)
               for k, v in result.items() if k != "app"}
    print(app, medians, file=sys.stderr, flush=True)
    result["grid"] = (root / "size").read_text()
    return result


def summarize(runs):
    summary = {}
    for app in dict.fromkeys(r["app"] for r in runs):
        samples = {}
        for run in runs:
            if run["app"] != app:
                continue
            for key, value in run.items():
                if isinstance(value, list):
                    samples.setdefault(key, []).extend(value)
                elif isinstance(value, dict):
                    for field in ["ms", "cpu_ms"]:
                        samples.setdefault(f"{key}_{field}", []).extend(value[field])
        summary[app] = {
            key: {"n": len(values), "median": round(statistics.median(values), 4),
                  "p95": round(sorted(values)[math.ceil(.95 * len(values)) - 1], 4)}
            for key, values in samples.items()
        }
    return summary


def main(root):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--pty", action="store_true", help="output only, no screen or keyboard access")
    mode.add_argument("--redraw", action="store_true", help="measure CPU per full-screen update at 100 Hz")
    mode.add_argument("--tmux", action="store_true", help="input only, via a temporary tmux server")
    parser.add_argument("--quick", action="store_true", help="smoke test with fewer samples")
    parser.add_argument("--load", action="store_true", help="measure key echo during continuous output")
    parser.add_argument("--baseline", type=Path, help="compare to a second ZTerm binary instead of Alacritty")
    args = parser.parse_args()
    output_only = args.pty or args.redraw
    if args.load and output_only:
        parser.error("--load needs the keyboard probe")
    if not ZTERM.is_file():
        parser.error("need dist/ZTerm.app (make mac)")
    if args.tmux and not shutil.which("tmux"):
        parser.error("need tmux on PATH")
    if args.baseline:
        if not args.baseline.is_file() or not os.access(args.baseline, os.X_OK):
            parser.error("--baseline must point to the ZTerm executable")
        apps = {"Baseline": [args.baseline.resolve(), "--"], "ZTerm": [ZTERM, "--"]}
    else:
        alacritty = shutil.which("alacritty")
        if not alacritty:
            parser.error("need alacritty on PATH, or specify --baseline")
        config = root / "alacritty.toml"
        config.write_text(CONFIG)
        apps = {"ZTerm": [ZTERM, "--"], "Alacritty": [alacritty, "--config-file", config, "-e"]}
    if not output_only:
        sp.run(["/usr/bin/swiftc", "-parse-as-library", "-O", HERE.with_name("FrameProbe.swift"),
                "-o", root / "probe"], check=True)
    order = list(apps)
    samples, rounds = (3, 1) if args.quick else (SAMPLES, ROUNDS)
    if not args.quick:
        order += order[::-1]
    count = 0 if output_only else WARM + samples
    if args.tmux:
        rounds = 0
    data = [run(root / str(i), app, apps[app], count, rounds, args.load, args.redraw)
            for i, app in enumerate(order)]
    if len({r["grid"] for r in data}) != 1:
        raise RuntimeError("unequal grid sizes")
    print(json.dumps({"tmux": args.tmux, "load": args.load, "redraw": args.redraw,
                      "summary": summarize(data), "runs": data}, indent=2))


if __name__ == "__main__":
    if sys.argv[1:2] == ["--child"]:
        folder = Path(sys.argv[2])
        try:
            child(folder, *map(int, sys.argv[3:]))
        except Exception:
            (folder / "error").write_text(traceback.format_exc())
            raise
    else:
        with tempfile.TemporaryDirectory() as temp:
            try:
                main(Path(temp))
            finally:
                for error in Path(temp).glob("*/error"):
                    print(error.read_text(), file=sys.stderr)
