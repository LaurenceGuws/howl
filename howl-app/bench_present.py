#!/usr/bin/env python3
"""Measure visible terminal updates on one explicitly pinned private compositor."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time

PRODUCER = r"""
import os, sys, time
from pathlib import Path
command = Path(sys.argv[1])
previous = -1
os.write(1, b"\x1b[?25l")
while True:
    try:
        value = int(command.read_text())
    except (FileNotFoundError, ValueError):
        time.sleep(.001)
        continue
    if value < 0:
        break
    if value != previous:
        previous = value
        size = os.get_terminal_size(1)
        command.with_suffix(".grid").write_text(f"{size.columns} {size.lines}")
        color = (32 + value % 160, 32 + value // 160 % 160, 144)
        text = f"\x1b[48;2;{color[0]};{color[1]};{color[2]}m\x1b[2J\x1b[H"
        os.write(1, text.encode())
    time.sleep(.001)
"""


def color(index):
    return 32 + index % 160, 32 + index // 160 % 160, 144


def p95(samples):
    return sorted(samples)[(95 * len(samples) + 99) // 100 - 1]


def cpu_seconds(pid):
    clock_id = ctypes.c_int()
    error = ctypes.CDLL(None).clock_getcpuclockid(pid, ctypes.byref(clock_id))
    if error:
        raise OSError(error, os.strerror(error))
    return time.clock_gettime_ns(clock_id.value) / 1e9


def run_one(fixture, stop, binary, label, samples, render_node, out, scale, validate, auto_node):
    numerator = round(scale * 4)
    outputs = [{"name": "HEADLESS-1", "mode": {"width": 1536, "height": 960, "refresh_mhz": 60000},
                "scale": {"numerator": numerator, "denominator": 4}, "at": {"x": 0, "y": 0}}] if scale != 1 else None
    f = fixture(out, single_output=outputs is None, output_specs=outputs, gpu_render_node=render_node)
    child = None
    try:
        producer = f.root / "producer.py"
        producer.write_text(PRODUCER)
        request = f.root / "update"
        request.write_text("0")
        env = dict(f.env)
        if not auto_node:
            env["HOWL_RENDER_NODE"] = str(render_node)
        if validate:
            env.update(VK_INSTANCE_LAYERS="VK_LAYER_KHRONOS_validation",
                       VK_LAYER_VALIDATE_SYNC="1", LD_DEBUG="files",
                       LD_DEBUG_OUTPUT=str(out.resolve() / "loader"))
        with (out / "howl.log").open("wb") as log:
            child = subprocess.Popen(
                [str(binary), "--", sys.executable, str(producer), str(request)],
                env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True,
            )

        def await_color(index):
            observed = None
            end = time.monotonic() + 5
            while time.monotonic() < end:
                if child.poll() is not None:
                    raise RuntimeError(f"{label} exited {child.returncode}: {(out / 'howl.log').read_text()[-2000:]}")
                ppm = subprocess.check_output(["grim", "-s", str(scale), "-t", "ppm", "-"], env=f.env, timeout=4)
                _, dimensions, _, pixels = ppm.split(b"\n", 3)
                w, h = map(int, dimensions.split())
                # All three points must change, not only one stray pixel.
                positions = [(w // 4, h // 4), (w // 4 + 16, h // 4), (w // 4, h // 4 + 24)]
                observed = [tuple(pixels[(y*w+x)*3:(y*w+x)*3+3]) for x, y in positions]
                if all(pixel == color(index) for pixel in observed):
                    return time.monotonic_ns()
            from collections import Counter
            counts = Counter(zip(pixels[::3], pixels[1::3], pixels[2::3]))
            print("pixel census", (w, h), counts[color(index)], counts.most_common(6), flush=True)
            print("view inventory", f.call("window", "list"), flush=True)
            raise RuntimeError(f"{label}: visible RGB update {index} not observed; expected {color(index)}, last read {observed}")

        await_color(0)
        latency = []
        for index in range(1, samples + 13):
            if index == 13:
                start_cpu = cpu_seconds(child.pid)
                start = time.monotonic_ns()
            update = request.with_suffix(".new")
            update.write_text(str(index))
            submitted = time.monotonic_ns()
            update.replace(request)
            visible = await_color(index)
            if index >= 13:
                latency.append((visible - submitted) / 1e6)
        cpu = cpu_seconds(child.pid) - start_cpu
        elapsed = (visible - start) / 1e9
        ppm = subprocess.check_output(["grim", "-s", str(scale), "-t", "ppm", "-"], env=f.env, timeout=4)
        _, dimensions, _, pixels = ppm.split(b"\n", 3)
        width, height = map(int, dimensions.split())
        matches = [i for i, p in enumerate(zip(pixels[::3], pixels[1::3], pixels[2::3])) if p == color(samples + 12)]
        print("visible extent", label, len(matches),
              (min(i % width for i in matches), min(i // width for i in matches),
               max(i % width for i in matches), max(i // width for i in matches)), flush=True)
        grid = list(map(int, request.with_suffix(".grid").read_text().split()))
        libwayland = "libwayland-client.so" in Path(f"/proc/{child.pid}/maps").read_text()
        request.write_text("-1")
        child.wait(timeout=5)
        if child.returncode != 0:
            raise RuntimeError(f"{label}: unclean exit {child.returncode}")
        if validate:
            log = (out / "howl.log").read_text()
            if any(marker in log for marker in ("Validation Error", "SYNC-HAZARD", "VUID-", "failed to open the dynamic library")):
                raise RuntimeError(f"{label}: Vulkan validation failed; inspect {out / 'howl.log'}")
            if f.call("window", "list", "--mapped"):
                raise RuntimeError(f"{label}: mapped window remained after clean exit")
            loader = (out / f"loader.{child.pid}").read_text()
            for line in loader.splitlines():
                if "libwayland-client.so" in line and ("needed by" in line or "dynamically loaded by" in line):
                    print(line.strip(), flush=True)
        return dict(lane=label, scale=scale, visible_updates=samples, cpu_ms_per_update=cpu * 1000 / samples,
                    grid=grid, libwayland_mapped=libwayland, median_visible_ms=statistics.median(latency), p95_visible_ms=p95(latency),
                    elapsed_s=elapsed)
    finally:
        if child:
            stop(child)
        f.close()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--control", type=Path, required=True)
    p.add_argument("--candidate", type=Path)
    p.add_argument("--wattle", type=Path, required=True)
    p.add_argument("--render-node", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--samples", type=int, default=120)
    p.add_argument("--scale", type=float, choices=(1.0, 1.5, 1.75, 2.0), default=1.0)
    p.add_argument("--order", help="Explicit process order, e.g. ABBA")
    p.add_argument("--auto-node", action="store_true", help="Exercise the application’s automatic render-node selection")
    p.add_argument("--validate", action="store_true", help="Validate GPU synchronization and trace library ownership; not timing data")
    args = p.parse_args()
    paths = {name: path.resolve(strict=True) for name, path in
             (("A", args.control), ("B", args.candidate)) if path is not None}
    if not 1 <= args.samples <= 480:
        p.error("samples must be between 1 and 480")
    sys.path.insert(0, str(args.wattle.resolve(strict=True) / "wattle-window/simulation/controller"))
    from fixture import Fixture
    from support import stop

    args.out.mkdir(mode=0o700)
    order = args.order or ("AAABBA" if args.candidate else "A")
    if any(lane not in paths for lane in order):
        p.error("every order lane must have a matching executable")
    for index, lane in enumerate(order):
        out = args.out / f"{index}-{lane}"
        out.mkdir(mode=0o700)
        print(json.dumps(run_one(Fixture, stop, paths[lane], lane, args.samples, args.render_node, out, args.scale, args.validate, args.auto_node)), flush=True)


if __name__ == "__main__":
    main()
