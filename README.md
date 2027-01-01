# Howl

Howl is a small native terminal **module family**. It is not a tmux identity and it
is not inherently a Server. The smallest useful embedding is `howl-vt` by itself;
a local shell composes PTY + VT directly and may borrow VT-owned Text output
without importing or knowing about Session or Server machinery.

## Repository layout and release snapshot

The three maintained packages are direct children of this repository:
`howl-vt`, `howl-pty`, and `howl-app`.
Each owns its own build, version, proofs and release boundary.
Core is an ownership/capability designation, not a directory name.

The Server, Protocol, Client and their Codec, CLI, Web and Odin products now
live in the independently versioned sibling howl-sessions repository. This
repository exports terminal primitives and the direct-local `howl-app`.

Each package owns its build.zig.zon version. [snapshot.json](snapshot.json) records
the exact tested package versions and Zig pin; VERSION names that combination.
The Git revision fixes all source bytes in this one-repository snapshot. Packages
may advance independently; update the changed package and its snapshot entry.
The audit also checks host-advertised versions against their owning packages.

The root and app select the same Wattle Text child. Development uses sibling
`wattle`, `cli-mod` and `process-mod` checkouts; the release manifests pin immutable package
sources without depending on those checkouts. VT uses its independently pinned
Unicode package for grapheme boundaries and owns terminal width and presentation
policy. Neither VT nor PTY acquires Text or UI.

[`tools/package-release`](tools/package-release) archives `howl-pty`, `howl-vt`
or `howl-workspace` from an exact Git commit. The workspace archive installs
the root and app `build.release.zon` as their `build.zig.zon` files in the staging
tree only. The shipped VT and PTY roots remain inside the workspace archive.
Build releases from the archive, not the raw Git tag.

## Ownership model

The terminal layers are deliberately narrow:

| Package | Owns |
| --- | --- |
| `howl-vt` | terminal parsing, semantic state, history, images, input encoding, replies, consequences |
| `howl-pty` | platform process-terminal transport and child lifecycle: Linux PTY or Windows ConPTY |
| `wattle-text` (external) | font metrics, fallback, shaping, source clusters, glyph lookup, bounded alpha rasterization |
| `howl-app` | local Wattle terminal, one PTY/VT per pane, direct VT/Text output, host scheduling and presentation |

A host owns its terminal's PTY lifetime, mutable VT, geometry and consequences.
VT owns canonical semantic state and an optional direct-output factory that borrows
Text only when the caller selects it. The host owns GPU resources, UI, window and
platform lifecycle. Observers cannot pace canonical progress or silently resize VT.

## Product boundary and maintained hosts

Howl's VT and PTY, and Wattle Text, can be embedded without a Session, Server, socket or
observation serialization. Optional Server/Session orchestration is a separate
product in howl-sessions and never changes this local composition.

Local howl-app uses Wattle Window and Render with app-owned PTY, canonical VT and
Text, borrowing VT's direct output for checked immutable drawing cuts.

Server-facing native clients, CLI, browser and Odin ownership now live in
howl-sessions, including the extracted terminal observation codec. That
codec consumes VT's pure OSC 52 grammar rather than living inside VT.

The optional [standalone VT native contract](howl-vt/native.md) remains
independently qualified for C embedders. It introduces no Server, socket,
GUI scheduling or client ownership into the core.

## Terminal protocols

`protocol_specs.yml` is the single evolving VT specification. It preserves
originating definitions, identifies their relationships and conflicts, records
scoped Howl decisions, and links narrow implementation evidence. Source census,
semantic selection, implementation disposition, and conformance remain separate.

Schema 2 uses a stable source-qualified clause ID (`source.clause`). The
required clause fields are `id`, `section`, `level`, `wire`, and `rule`.
Optional `dispatch` keys are search hints: e.g. `CSI $ r`, `CSI ? 80 h`,
`OSC 60`. A fixed first selector narrows a key; an unqualified key groups
the header. Neither matching keys nor missing keys determine equivalence,
admission, coverage, or implementation requirements. Preserve the source's
wire notation and exact parameter and mode constraints.

Use `relations` for typed source links (`extends`, `reaffirms`,
`equivalent`, `alias`, `conflicts`, `related`); use `clause` for a
known target or `note` for an unresolved descriptive relation. Keep
protocol-specific data in `details` and provenance in `evidence`.
Decision `applies_to` records the affected clause IDs and the limited
semantic scope. When decisions overlap, `selects` names stable semantic
facets and references fields of `accepted_interpretation`; forward
`supersedes.selection_keys` edges identify precisely which statements
are replaced. Historical annotations do not select current behavior.
Unresolved decisions belong to the top-level `pending_reconciliation`.

Run the read-only development check after editing the index (Python with
PyYAML):

```sh
python tools/check_protocol_specs.py
```

This checks structure, references, declared facet precedence and test
declarations. It is not a wire parser, a completeness oracle, an
implementation score, or a runtime/build dependency.

## Build

Howl uses the exact Zig version in `.zigversion`, supplied by Fleet on `PATH`. The root check gate also requires `zig-audit` with stable ruleset 3 or newer:

```sh
test "$(zig version)" = "$(cat .zigversion)"
zig build check
zig build test
zig build audit
```

Do not create a project-local Zig symlink or toolchain alias. Fleet owns the installed
compiler; the repository owns only the version pin.

VERSION names the current tested workspace snapshot. Individual package/client
versions are checked against their own manifests and snapshot.json, rather than
being forced to match VERSION. Historical embedding examples remain frozen at
their named contracts.

`.zig-audit.json` uses schema 2 and ruleset 3 over the accepted core source, its build
glue, and the VT unit-proof root. Intentional sharp constructs are acknowledged beside
the exact source with a reason. Every active child has its own required audit;
the retired Flutter copybook has no active source or audit exception.

Each maintained Zig package owns complete checks, tests, audits and its public
consumer graph. The root forwards those child gates and the independent
VT embedding example and howl-app. The root does not compile or
install historical Flutter, and does not build any moved Server product.

The VT simulation runner defaults to its deterministic smoke workload. To
replay one workload with an exact seed and event limit, use the owning
package:

```sh
cd howl-vt
zig build sim -- protocol 42 --events-max 64
zig build sim -- scrollback 42 --events-max 64
```

Replace the positional seed and event limit with those from the failed
trial. The seed accepts an unsigned decimal 64-bit integer or a full
40-digit hexadecimal Git hash (its low 64 bits). The smoke workload uses
fixed seeds and rejects seed and event-limit overrides; select protocol or
scrollback for a parameterized replay.

Both `--events-max N` and `--events-max=N` reject out-of-range counts before
running. Protocol accepts 1–4096 operations **per case** (32 cases, default
64). Scrollback accepts 1–512 churn steps after warmup (default 400).
These are replay budgets, not guarantees of success. Protocol compares parser
events, terminal screen/history/cursor state, and the exact ordered host-effect
transcript across whole, bytewise and randomly chunked input. Each input slice
uses the VT service-boundary contract, with deterministic query replies and no
external host actions. Independent VT unit tests verify unserviced consequence
queue pressure; service or comparison failures remain nonzero replay failures.

The development-only app benchmark is available through `zig build benchmark:app -- doctor`.
See [the racing track](howl-app/bench/README.md) for workloads and receipts.

The root distribution exports exact child-owned Zig module identities,
including VT's pure OSC 52 grammar and standalone VT native artifact.
It forwards the selected `wattle_text` module and its owned test font
identities rather than rebuilding them.
It does not re-create the optional VT/Text output owner as a public root
module or export Server client, protocol, terminal codec, CLI or remote host
artifacts. Consumers should pin immutable module releases.

The test/consumer package imports the root as a separate distribution
consumer, verifies VT/PTY/Text identity and exercises the real VT native C
header and artifact. Independent VT/Text direct-output owner, shared-store
and glyph-cache proofs run in the root check/test graph.
For the detailed current ownership rules, read `project_design.yml`,
`project_rules.yml`, and `project_source_map.yml`.
