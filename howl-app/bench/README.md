# Terminal racing

The development-only Zig runtime uses cli-mod for command admission and
process-mod for exact child ownership and bounded command receipts. Snowman
owns each private headless display; TUI Zoo owns deterministic terminal input.

From the workspace root:

```sh
zig build benchmark:app -- doctor
zig build benchmark:app -- run howl /absolute/new-trial /absolute/tui-zoo
zig build benchmark:app -- race --repeats 2 --cols 384 --rows 83 --exact-grid \
  --fps 240 --frames 1920 --dose 128 /absolute/new-race /absolute/tui-zoo \
  howl foot kitty alacritty wezterm
```

The app package exposes the same executable at `zig build benchmark`.
Use `run --help` or `race --help` for workload and output geometry options.
A single trial can select a particular built executable with `--binary`.
Without it the runtime selects the installed horse from PATH. Every trial
creates a fresh private display, D-Bus and XDG application state. The runner
admits existing absolute evidence parents and fresh trial directories;
a repeated race reverses horse order on alternate repetitions.

The default 1920×1080 scale-one track runs 120 cells frames at 60 Hz,
128 writes per frame, using a fixed 60×16 subgrid. `--exact-grid`
requires the measured full PTY size to equal the requested lattice.
The workload duration is bounded to ten seconds. The calibrated configuration
pack from the old runner lives here.
Other horses use their clean private default configuration. The inventory
distinguishes X11-only st and XTerm, which need a separately qualified track.

Each completed result retains:

- A verified single mapped window rectangle, initial PTY readiness time,
  and the PTY grid immediately before the workload.
- Actual terminal executable and producer SHA-256 identities, selected config,
  track parameters, one settled startup sample, active samples at roughly
  100 ms intervals, and a settled loaded sample.
- PSS, RSS, swap, CPU ticks, the kernel tick rate, and active CPU as a
  percentage of one core for the exact terminal root PID. Each sample also
  records bounded descendant-tree RSS/PSS/swap and per-process identities,
  including the workload helper and producer while they live. Tree RSS sums
  shared pages per process; tree PSS apportions them. A disappearing process
  or incomplete traversal yields an explicit missing tree sample.
- The TUI Zoo receipt and oracle, including skipped producer slots.
- NVIDIA framebuffer memory for the exact PID when pmon supplies it.
  Missing GPU observations are represented by null.

Each race emits JSONL results to stdout and retains each trial's JSON and logs
in its own directory. A failed trial preserves its available receipts and
returns a failure status for the cohort. Startup is measured from terminal
launch to PTY readiness, independent of private compositor startup. Fresh
application state does not establish cold OS or driver caches. Producer
cadence is distinct from displayed FPS and the oracle describes emitted
cells. A common grid, configuration, workload, and repeated trials are needed
for a qualified ranking.

The [historical track](../../tools/performance/README.md) documents physical
placement, process-tree CPU accounting and the wider rain, cursor and
Unicode workload methodology. The shell runner was retired with its old
WMIO interface. Native physical and X11 tracks and the additional workload
and CPU-accounting capabilities remain qualification work.
