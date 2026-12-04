# Howl Agent Contract

Howl is a native Zig terminal family with no downstream compatibility obligation. Build it Foot-direct and TigerBeetle-defensive. Every tracked character is debt unless it buys capability, correctness, clarity, or deterministic evidence.

## Authority

Read only what the task needs:

- `project_design.yml`: current architecture and ownership.
- `project_rules.yml`: non-negotiable engineering rules.
- `project_source_map.yml`: accepted and experimental source boundaries.
- `project_version_scope.yml`: current capability cut and gates.
- `protocol_specs.yml`: single evolving source-backed VT specification, including source relations, scoped decisions, unresolved conflicts, and narrow test evidence; no aggregate implementation score or runtime CLI. Validate edits with `python tools/check_protocol_specs.py` (PyYAML, development only).

Official docs and maintained references are local development inputs:

- `/home/home/personal/official_docs`
- `/home/home/personal/dev_references`

Use Fleet's installed `zig` from `PATH` and require `zig version` to match the tracked `.zigversion`; never create a project-local Zig symlink or substitute a mismatched compiler.

## Core bars

1. Prefer direct singular code lanes and deletion. Foot is the simplicity reference.
2. Bounds, ownership, cleanup, exact errors, invariants, and hostile proofs are mandatory. TigerBeetle is the Zig-quality reference.
3. VT owns terminal semantics only. It must never wait for or publish to a renderer or observer.
4. A local host composes PTY and VT directly and optionally borrows VT-owned Text output for its GPU backend. The host owns PTY service, geometry, consequence policy, UI, GPU, window and platform lifecycle; VT and PTY remain independently usable. Observers may disappear or stall without affecting canonical progress.
5. PTY owns process and descriptor mechanics. Platform policy never leaks downward. Session/Server orchestration belongs to howl-sessions and never leaks into VT, PTY, Text, or local composition.
6. The independently owned `wattle-text` package owns font metrics, shaping, source clusters, glyph lookup, and bounded natural rasterization. Renderer, window, terminal-cell, session, and client policy never leaks downward.
7. Public authority boundaries must be mechanically enforceable, not comments pretending fields are private.
8. Tests prove positive and negative space, failure cleanup, bounds, and ownership.

When a foundation is structurally wrong, replace it beside the old implementation and prove the better architecture. Do not preserve sunk cost. When a narrow later experiment polluted a sound foundation, delete the experiment instead of rewriting the foundation.

## Evidence

Runtime claims require bounded reproducible evidence. Temporary probes, captures, A/B embedders, and instrumentation stay outside accepted source and are deleted after the question is answered. Git keeps only the implementation and conclusions that remain useful.

Do not turn profiling, logging, test scaffolding, or one host's presentation needs into product architecture. References inform behavior and quality, not source structure.

## Git

`main` is accepted integration. `release/$VERSION` is historical. Work directly on `main`; do not create worktrees or task branches unless Captain explicitly asks for one. Keep unrelated dirty work untouched, commit only coherent green checkpoints, and push important state so it does not live only in an agent session.

Before a checkpoint: run the affected package proofs, root check/test graph, protocol validation when relevant, the required zig-audit plus Howl project audit, formatting, and `git diff --check`.

## Workspace

The independently versioned `howl-vt`, `howl-pty`, and `howl-app` packages are direct children of the repository root. The Server, Protocol, Client, CLI, Web, Odin and new Flutter products belong to the independently versioned sibling howl-sessions repository. Neither their package roots nor their observation codec belong to this active graph. The old Flutter bring-up tree was retired. Do not create build or audit exceptions for discarded source. Module boundaries define semantic ownership; they do not require separate repositories. Package manifests own their versions; snapshot.json records only the active tested combination and compiler, while VERSION names that workspace snapshot. Text and checked editing are owned in Wattle; root and app consume the same immutable Wattle pin. The app selects one UI distribution, forwarding its exact Text, Editor and Render identities to the shared proofs. The Wattle executable selects CPU or opt-in Vulkan compute at build time; the CPU proofs stay independent and no fractional WSI or full GPU envelope is implied. The opt-in Wattle host composes a 5120-scalar bounded visual painter over these exact identities and VT's exact already-selected Unicode module; the incumbent imports only low-level Text and pure editing. Grapheme editing and composition share the same VT Unicode identity. The incumbent SDL executable does not import the Window or Wattle renderer. workspace.zig, workspace_pointer.zig, field_policy.zig, picker.zig and header_paint.zig own common application policy; main.zig and wattle_main.zig select the host. SDL remains the installed/default host pending complete replacement qualification. Plain VT acquires only the standalone pure Zig Wattle Unicode release; terminal width and presentation flags remain VT-owned. Its generated combined property table uses the exact version-bound shared property IDs, avoiding a second scalar lookup. Never edit its package cache or resurrect a local implementation copy. Cairn carries substantial work context.

Every maintained Zig build root participates in the repository check/test graph, including `howl-app` and the versioned VT embedding example. Each root owns a schema-2 ruleset-3 zig-audit config covering its Git-owned Zig source except nested package roots, plus named audit and check gates. The root audit composes every active package; the project audit rejects missing or overlapping source coverage without retired-source exceptions. Child builds own their complete proofs and public modules/artifacts; parent builds forward those exact graph objects. The separate external-consumer proof resolves the distribution root without importing private source paths. Build coverage does not promote experimental packages to core ownership. QAgent and other embedders may pressure the core but never own its policy.

## Decision rationale

Read [decisionlog.md](decisionlog.md) for Captain's repository and product-boundary
decisions before proposing structural changes.
