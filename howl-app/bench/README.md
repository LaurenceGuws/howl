# Terminal racing

The development-only Zig runtime uses cli-mod for command admission and
process-mod for exact child ownership and bounded command receipts. Snowman
owns each private headless display; TUI Zoo owns deterministic terminal input.

From the workspace root:

```sh
zig build benchmark:app -- doctor
zig build benchmark:app -- calibrate /absolute/new-calibration howl foot kitty
zig build benchmark:app -- plan --dose 1 --dose 128 --repeats 2 howl kitty
zig build benchmark:app -- run howl /absolute/new-trial /absolute/tui-zoo
zig build benchmark:app -- race --repeats 2 --cols 384 --rows 83 --exact-grid \
  --fps 240 --frames 1920 --dose 128 /absolute/new-race /absolute/tui-zoo \
  howl foot kitty alacritty wezterm
zig build benchmark:app -- sweep --dose 1 --dose 128 howl /absolute/new-sweep /absolute/tui-zoo
```

The app package exposes the same executable at `zig build benchmark`.
The doctor inventories horses, their version receipts and calibrated
configuration hashes. Supply `doctor --tui-zoo /absolute/tui-zoo` for
producer build identity. Probe one mapped terminal's complete PTY geometry
with `probe HORSE EVIDENCE`. Calibration retains each probe and the common
grid in `calibration.json`.

Plan and race use the same deterministic matrix. Repeat `--dose` to admit
several doses. Each successive repetition reverses both the horse and dose
order. Sweep defaults to the historical 1, 4, 16, 64, 256, 1024, 4096,
8192, 16384, 32768 and 65536 doses. The plan lists all trials, and a race
or sweep retains its plan before launching.

A single trial can select an executable with `--binary`. Supply
`--howl-bin` to evaluate a Howl candidate alongside other horses.
Default selection resolves the installed horse from PATH. Every trial
creates a fresh private display, D-Bus and XDG application state.
Use an existing absolute evidence parent and a fresh trial directory.
The calibrated configuration pack lives here; `--config-root` can select
an alternate pack. Other horses use their private defaults. The inventory
also identifies st and XTerm for a future X11 track.

## Workloads

The default 1920×1080 scale-one track runs 120 cells frames at 60 Hz,
128 writes per frame, using a fixed 60×16 subgrid. The workload geometry,
output width/height/refresh, render node, cadence, dose, seed, sample
interval and settling time have explicit options. `--exact-grid` requires
the complete measured PTY grid to equal the requested lattice.

- `--workload cells` accepts `--glyph-set printable|alnum|unicode` and
  optional `--background`.
- `--workload cursor --dose 1` primes the viewport and emits cursor motion.
- `--workload rain` selects deterministic diffed rain, with its own
  changed-cells receipt.
- `--workload unicode --unicode-case world-scripts` selects the dedicated
  two-cell-slot text pressure producer. Choose its corpus and pattern,
  and optional foreground/background changes.
- `--synchronized-output` brackets producer updates.
- Choose finite `--frames` or `--duration-ms` up to a nominal minute.
  Fixed-frame ASCII cells/cursor trials can retain a cell oracle; fixed-frame
  dedicated Unicode trials retain position and text digests. Duration,
  background-cell and other modes retain their exact producer receipts.

Use `run --help`, `race --help` and `sweep --help` for admission details.

## Evidence

Each completed trial retains:

- A verified single mapped window rectangle, initial PTY readiness time,
  and the PTY grid immediately before the workload.
- Actual executable and producer SHA-256 identities, producer build and
  horse version, selected configuration and track parameters. Host
  metadata includes the kernel, CPU topology, governors and load;
  NVIDIA GPU state is observed after the measured workload.
- Settled startup, active and loaded root and descendant-tree samples
  with process identities, RSS/PSS/swap and available anonymous/private
  memory, threads and lifetime context-switch counters.
- Root CPU and complete-tree CPU over stable active intervals. An interval
  with a changed process set, reused identity or decreasing counter does
  not contribute to the tree CPU result. Weighted mean, peak, valid
  interval count, measured duration and machine/core percentages are
  retained alongside observed memory high-water figures.
- The TUI Zoo receipt, including achieved cadence and skipped producer
  slots, with an oracle/digest where supported by that workload.
- NVIDIA framebuffer memory for the exact PID when pmon supplies it.
  Missing GPU and incomplete tree observations are represented explicitly.

Each race emits JSONL results to stdout and retains each trial's JSON and
logs in its own directory. A failed trial preserves its available receipts
and returns a failure status for the cohort. Startup measures terminal launch
to PTY readiness, independently of compositor startup. Fresh application
state does not establish cold OS or driver caches. Tree RSS sums shared
pages per process; PSS apportions them. The producer cadence and digests
describe emitted work; actual presentation cadence and rendering correctness
require their own witness. Use common geometry, configuration, workload and
repetitions for a qualified ranking.

The [historical track](../../tools/performance/README.md) documents physical
placement and the earlier measurements. The shell runner was retired with
its old WMIO interface. Physical and X11 tracks await native qualification
through the relevant compositor owner.
