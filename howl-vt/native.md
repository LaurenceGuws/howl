# Standalone native VT

The optional `howl_vt_native` static artifact and owned
`include/howl_vt_native.h` header let a C/C++ caller own a bare canonical VT.
Downstream builds link `dependency.artifact("howl_vt_native")` and receive the
installed header. The root forwards the exact child artifact and native module.

The native module's `owner` namespace contains one stable opaque Terminal and
uses an injected allocator. Only the C export root chooses libc. Ordinary
`howl_vt` stays independent of this optional root, libc, native records,
PTY, Server, presentation and the optional observation codec. The caller owns transport,
process lifetime, time, scheduling, request policy and UI.

## Operations and lifetime

| Group | Entry points |
| --- | --- |
| Source capability | `hvt_observation_open`, `hvt_observation_release` |
| Owner / observation | `hvt_abi_version`, `hvt_create`, `hvt_release`, `hvt_observe` |
| Progress | `hvt_feed`, `hvt_resize`, `hvt_reset`, `hvt_service_animations` |
| Input | `hvt_encode_named_key`, `hvt_encode_unicode_key`, `hvt_encode_mouse`, `hvt_encode_focus`, `hvt_encode_paste` |
| Replies | `hvt_copy_replies`, `hvt_consume_replies` |
| Queries | `hvt_copy_cell`, `hvt_search`, `hvt_expand_selection`, `hvt_copy_selection`, `hvt_copy_hyperlink`, `hvt_copy_row_shapes`, `hvt_get_interaction` |
| Logical output | `hvt_output_open`, `hvt_output_read`, `hvt_output_release` |
| Graphics | `hvt_copy_graphics`, `hvt_copy_image_pixels` |
| Requests | `hvt_request_head`, `hvt_copy_request_payload`, `hvt_consume_request`, `hvt_set_program_status_consumer` |
| Typed MIME clipboard | `hvt_kitty_*`, `hvt_set_paste_event_consumer`, `hvt_paste_event_generation`, `hvt_reset_generation`, `hvt_encode_kitty_paste` |
| Named responses | `hvt_reply_clipboard`, `hvt_reply_pointer_shape`, `hvt_reply_color_preference`, `hvt_reply_container_state`, `hvt_reply_container_position`, `hvt_reply_container_screen_cells`, `hvt_reply_container_icon_title`, `hvt_decline_container` |

One serialized caller owns each handle. Copying its pointer creates no owner.
Creation requires a null publication slot and publishes only complete state.
Failures preserve the slot. Release clears it and accepts both a null slot pointer
and a null contained handle as no-ops, after all calls end.

Ordinary query records and byte ranges are caller-owned copies that survive
mutation and destruction. The separate `hvt_observation` capability has no
C-readable terminal storage and grants no mutation authority.

`hvt_observation_open` lazily creates one capability for this source occurrence
and returns a Reader reference. Later opens share its identity. The source
Controller, every successful open and every downstream retain count toward the
1,024-reference ceiling. Source allocation/reference-limit failure changes no
terminal state or revision and preserves the output slot.

Destroying the VT retires its capability without waiting for readers or retaining
terminal state. Existing Reader references remain safe to release; consumers
report source closure before touching VT. Allocator reuse by a new terminal cannot
revive an old capability. Source open/mutation/destruction and synchronous module
reads serialize externally. Independent retained references may release
concurrently. Copying a Reader pointer creates no reference.

The native `observation` namespace separates opaque Controller retirement
authority from Reader retain/read/release. A consumer retains only the small
lifetime capability; it borrows const VT data during its serialized read and
keeps no canonical slice afterward. Source retirement invalidates further reads
without preventing reference release.

Composed native artifacts must come from the same qualified Howl build and remain
loaded while their handles live. The C version is not a promise that private
opaque capabilities from unrelated build combinations may be mixed.

Fixed outputs/counts initialize before later validation. Data buffers remain
untouched on failed admission, shortage, stale/context rejection or canonical
operation failure. Excess tails remain untouched. Callers supply valid aligned
storage and keep fixed outputs/counts and owner slots disjoint from other argument
storage. Paste data aliasing is checked explicitly.

## Copied graphics

`hvt_copy_graphics` returns one coherent serialized cut of all retained images
and only visible placements. Images are dense canonical inventory, including
unplaced resources and those used by the inactive bank. Image IDs are canonical
internal identities from the manifest, not application-selected Kitty IDs. Placements densely filter
the canonical sparse physical/Unicode-placeholder projection at the actual
clamped history offset. Crop, cell offsets, destination pixels and signed layer
remain canonical. Zero cell dimensions mean unknown, not an ABI failure.
The graphics content revision is image-content identity, distinct from VT-wide
content revision.

Both caller arrays are admitted before either is written. On shortage the fixed
manifest reports both required counts; other failures zero it. Arrays and their
unused tails remain untouched on failure. Fixed output and both arrays must be
valid, aligned and disjoint. Numeric ceilings mirror canonical graphics limits.

`hvt_copy_image_pixels` copies exact tightly packed RGBA8 for the manifest's
terminal revision, image ID and content generation. It rejects every intervening
terminal mutation with `HVT_CONTEXT_CHANGED`, including unrelated text; callers
may serialize across calls or retry a fresh manifest. The same live owner is
required. It returns required bytes on shortage only, and zeros that count on
other failures. Its separate 16 MiB ceiling admits one canonical image, unlike
the smaller text-copy limit. Caller records and pixels survive mutation and
destruction. No allocation, snapshot cache, lock, renderer or codec is introduced.

Existing native v1 layouts and signatures are unchanged; consumers of the new
symbols must use the matching updated headers and artifacts.

## Immutable logical-output results

`hvt_output_open` saves one read of canonical primary logical output. It includes
finalized text after the supplied cursor, the current primary open line, ordered
loss evidence, cursor bounds and semantic revision. Primary output remains the
source while alternate screen is active. The result owns copied storage and no
terminal or Reader reference. It survives source mutation/destruction.

All five canonical outcomes are successful immutable query results:

| Kind | Meaning |
| --- | --- |
| `HVT_OUTPUT_DATA` | Copied text/open line/losses and exact canonical metadata. |
| `HVT_OUTPUT_CURSOR_STALE` | `reported_id` is the oldest retained line. |
| `HVT_OUTPUT_CURSOR_AHEAD` | `reported_id` is the newest finalized line. |
| `HVT_OUTPUT_LINE_TOO_LONG` | `reported_id` identifies the first retained line that cannot fit. |
| `HVT_OUTPUT_OPEN_LINE_TOO_LONG` | The open line alone cannot fit; `reported_id` is zero. |

Non-DATA outcomes zero every other field and span. DATA `reported_id` is zero.
No cursor is clamped or automatically recovered. `max_entries` counts both text
and loss entries; `line_count` counts finalized text entries only. `more` means
further finalized entries remain. `open_line_omitted` independently reports a
current open line that did not fit after accepted finalized evidence.
`max_bytes` bounds text plus open bytes (1..1 MiB), not the loss array.
At most 65,535 loss records fit the entry bound. Loss reasons are projected
explicitly; current `HVT_OUTPUT_LOSS_LINE_TOO_LONG` retains the omitted line's
exact byte count. The native byte budget is compile-time checked against VT's
public canonical limit.

Creation requires a null output slot and publishes only complete storage.
Invalid limits/version/slot or OOM preserve the slot. Source service, destruction
and creation serialize externally. `hvt_output_read` allocates nothing and returns
immutable result-owned spans; empty spans are null and text has no terminator
promise. No read or span use may race release. `hvt_output_release` ends these
borrows, clears the slot, and accepts both null forms. Keep matching originating
libraries loaded through release. The helper stores its originating allocator,
transfers canonical text/open storage, converts loss records once and frees every
partial allocation on failure.

Ordinary local Zig APIs and canonical retention, output, scheduling and process
lifetime are unchanged.

## Geometry and reset

Rows and columns are nonzero u16 values with checked product at most 1,048,576.
Primary history has caller-selected fixed u16 row capacity and canonical lazy
bounded backing. Large requested history can still return out-of-memory.

At creation, zero cell width and height mean initially unknown. On resize the
zero pair preserves current known-or-unknown pixels. Mixed zero/nonzero is invalid.
A nonzero pair replaces pixel geometry atomically with topology, generated replies
and revisions through prepared resize, including pixel-only changes. Failure
preserves old topology, pixels, revisions and retained work.

`hvt_observe` copies actual clamped history offset, stable history base/count,
cursor, geometry, bank and semantic/content revisions. It is a synchronous cut.

`hvt_reset` applies canonical RIS and advances semantic/content identity once.
It resets visible banks, modes, properties, graphics, locator and related RIS
state while preserving dimensions, history/identity, pixels, allocations, queued
reply bytes and retained requests. Reply framing and pointer-reset identity retain
their canonical reset semantics. Preserved work still needs explicit service.
Reset does not restore constructor state or restart a byte stream; destruction
and construction start a fresh terminal lifetime. Parsed RIS shares one private
raw transition and advances once through feed completion.

## Byte progress, time and failures

One feed accepts at most 65,536 bytes and invokes canonical service-boundary feed
once. A new reply, retained request, synchronized-output release or input-storage
pressure may end the exact consumed prefix. A nonzero `input_block` means decoded
work remains retained: a scalar, remaining REP repetitions, remaining OSC 66
clusters, an explicit LF/NEL, or an ordinary graphic wrap awaiting history
admission. This also covers a completed Kitty graphics APC waiting for
reply room and an OSC 5522 body byte or completed packet waiting for memory.
Advance only by `consumed`. Drain replies for `HVT_INPUT_REPLY_LIMIT` and
back off on `HVT_INPUT_OUT_OF_MEMORY`. Retry the unread suffix, using an
empty feed if the blocked operation ended the input. A retry can consume
zero bytes while blocked or when it produces a reply or clipboard request.
Service that output before continuing with the same suffix.
`HVT_INPUT_SCALAR_CAPACITY` and
`HVT_INPUT_HISTORY_CAPACITY` report bounds, not transient allocation failure.
Resize returns `HVT_BUSY` while blocked; explicit reset discards pending input.
The caller owns retry scheduling and backoff. Retry covers a non-joining
graphic or REP that starts at the bottom margin and must scroll, including
escaping a nonsemantic multicell cluster. Presentation widening that scrolls at
the bottom margin also retries. One chained graphic case beginning above the
margin and single-row OSC 66 horizontal wraps retry too. Primary top-anchored full-width
CSI scroll-up retries remaining rows after a partially completed admission,
including a partial-height region. Multi-row OSC 66 text retries under the
same primary top-anchored, full-width history conditions. Other chained paths
are not yet fully qualified for history-admission retry.

Other canonical feed errors may follow an already-applied prefix. For those,
failed C progress remains zero and invalid and the caller must not blindly replay
input. Observation, reply/request service, explicit reset and destruction remain
available. There is no implicit whole-buffer rollback or application recovery.

Feed and animation service take caller-monotonic nanoseconds. VT owns image frame
selection and next-delay facts; the caller owns its clock and next wake.

## Input, queries and retained requests

Named-key, Unicode-key, mouse and focus calls require at least 512 writable bytes.
Paste requires input length+12 even when bracketed mode is off. These are minimum
admission bounds, not exact-size query calls. Success writes only actual bytes.

Metadata/capacity checks precede canonical encoding. Mouse input can queue locator
replies, so output shortage must precede those effects. Canonical locator
allocation/reply failure can still retain latest pointer facts. Button bits 0/1/2 are
left/middle/right; higher bits are invalid. All eight modifier bits are valid; absent
pixel coordinates ignore x/y. Plain committed bytes need no encoding wrapper.

Paste input is at most 65,536 bytes. Its exact input range and required output
prefix must be disjoint; adjacent ranges and unused output tail are valid.
Address arithmetic is checked before slices. Canonical plain-paste borrowing or
bracketed allocation ends after synchronous output copy/deinit; nothing is retained.

Reply copy reports exact queued bytes and is complete-or-untouched. Consume only
the prefix delivered by the caller's transport. Invalid over-consumption preserves
the queue; zero consumption is a true no-op preserving revisions.

Queries forward existing VT helpers. Search is exact case-sensitive UTF-8 within
rows, excludes concealed text and scans bounded retained history using canonical
cut/completion/scanned-snapshot semantics. It never joins soft wraps. This differs
from the Server client's immutable-viewport search contract. Selection/link lookup
requires matching columns/bank. Selection shortage writes nothing, returns
`HVT_BUFFER_TOO_SMALL` and written zero, without an exact required-size promise.
URI/request/reply copies report exact required bytes. Row shapes report exact rows
and write no partial array. Byte capacities are at most 1 MiB; search queries 4 KiB.

Request IDs name the exact FIFO head in one terminal lifetime. Clipboard,
container and color queries require typed replies; container also permits decline.
Pointer query-requested is distinct from reply-required, so policy may reply or
consume it. Other families are consumable. Stale/wrong-kind, required-reply,
allocation and queue-limit failures preserve the head. Native descriptors reuse
VT schemas; no Server packet vocabulary enters this contract.

### Opt-in native OSC 7501 program status

The native owner's hvt_set_program_status_consumer(owner, enabled) accepts
only 0 or 1. By default it is 0: VT ignores OSC 7501 reports and
does not answer status capability queries. Enabling it registers the
real native host consumer before input, and the source-pinned five-state,
three-kind capability reply becomes truthful. Disabling affects only
future input and preserves pending exact-head events.

The additive HVT_REQUEST_PROGRAM_STATUS=13 uses the existing 32-byte
hvt_request_data union arm hvt_request_program_status. Its copied fields
contain reset generation, typed REPORT/CLEAR/PROCESS_EXITED action, state,
blocked kind, optional 0..100 progress and checked offsets/lengths for the
validated program ID, application name, title and message. Offsets refer
to the same complete original OSC body returned by hvt_copy_request_payload
for the exact occurrence ID. Title/message remain base64 encoded: native
callers own decoding and host policy. No raw Zig pointer or status database
crosses this ABI.

The normal request-head, payload-copy and exact consume semantics apply.
Stale IDs or short caller buffers cannot change the request or scribble
into output. The typed reset generation distinguishes retained events
from before a terminal hard reset. Queries are answered directly and
never become status requests.

This adds one symbol and an opt-in request kind without changing
HVT_NATIVE_VERSION=2, earlier tag values or binary layouts:
sizeof(hvt_request)==56, data offset 24, request union 32, status arm 32.
Existing native consumers are unaffected until they opt in. The parser
continues to bound status bodies to 2043 bytes, IDs to 128 bytes and
pending events to eight. Full per-window storage, decoded message
presentation, native client policy and expanded protocol limits remain
caller-owned or deferred. The local app has its own 32-record per-pane index,
not an alternative VT status store.

## Typed MIME clipboard

OSC 5522 still arrives as `HVT_CLIPBOARD_PACKET` with protocol
`HVT_CLIPBOARD_KITTY_5522`. The raw body remains available through the
exact-head copy API; `hvt_reply_clipboard` still handles OSC 52 queries
only. With no consuming host registered, mode 5522 reports unsupported.
The following typed extensions are additive to ABI v2. Existing records,
tag values and signatures are unchanged. Use matching updated artifacts
and headers to resolve the new symbols.

**Read.** Inspect the exact head using `hvt_kitty_read_inspect`: copy the
validated decoded MIME list, location, routing extent, atomic-snapshot fit
and optional named-password digest. Short output reports required bytes
without modifying the caller buffer. The digest is not permission; the
caller chooses policy. `hvt_kitty_decline` preserves canonical fallback
refusal. `hvt_kitty_read_begin`, `hvt_kitty_read_data`,
`hvt_kitty_read_list` and `hvt_kitty_read_status` serialize the exact
ordered response through the canonical bounded reply buffer. The caller
may instead admit a complete inventory or small snapshot atomically.
The started head cannot be consumed or declined; reply pressure preserves
its cursor. Caller-owned data and scheduling stay outside VT.

**Detached reply.** `hvt_kitty_stream_open` allocates a converted descriptor
array and owner before consuming the request, and requires prior VT replies
to drain. It does not copy payloads. The caller keeps immutable MIME and
data byte storage alive until release, even after destroying the terminal.
`hvt_kitty_stream_fill` emits whole-packet windows of at most 65536 bytes,
with exact remaining encoded length and no allocation. A short or overlapping
window does not advance progress. The caller serializes the committed stream
before later replies/input and owns any undelivered bytes on transport loss.
The detached canonical aggregate is bounded by UINT32_MAX decoded bytes;
Howl App's separate 64 MiB receive and 128 MiB mapped-storage policy is not
an ABI or VT permission limit.

**Write.** Inspect and begin the exact start, then stage each continuation
with `hvt_kitty_write_stage`. Only READY permits prepared metadata inspection
and a one-time ownership move through `hvt_kitty_write_take`. The result
owns unique bytes and alias entries; `hvt_kitty_write_entry` lends immutable
spans from that detached owner, not from live VT. Aliases share data addresses.
Release ends all borrows; the result can outlive reset or source destruction.
DONE requires the earlier move and a separate caller-recorded provider outcome.
A full reply queue must not replay publication. Reject, abort and abandon
reuse the canonical refusal and transport-loss semantics. No provider calls
or policy are implemented here.

**Paste.** A real consumer opts in with `hvt_set_paste_event_consumer` and
checks `hvt_paste_event_generation`; zero means inactive. `hvt_reset_generation`
exposes the exact canonical reset epoch for caller consent lifetime, even
when an unstarted request survives RIS. `hvt_encode_kitty_paste` checks the
active generation and encodes a complete unrouted notification with the
caller's fresh 32-byte UTF-8 password and MIME list. It does not transmit
or authorize anything. The caller owns real gesture identity, one-use
credential/selection binding, deadlines, provider reads, input ordering and
erasure of the resulting notification bytes.

All typed tags are checked before mutation. Stale occurrence IDs and wrong
families or invalid response phases remain distinct. The standalone C peer
qualifies these operations, exact output bytes, hostile capacity and retry,
retired-source lifetimes and unchanged v2 records. The native-owner tests
inject reply allocation failure and failure to allocate the moved write
result. There is no second clipboard codec or desktop broker in the ABI.

Named reply bodies are at most 65,536 bytes at this boundary, with canonical queue,
pointer and title limits potentially smaller. Platform permissions and truthful
clipboard/window values belong to the caller. No automatic headless policy is added.

## Qualification

Linux/x86_64 is the initial native target. Package proofs include a real standalone
C/C++ lifecycle, every new record field/constant/function-signature, allocation
prefixes and hostile boundaries. Distribution consumers resolve the
source-qualified exported symbol set from matching artifact/header versions.

`zig build check test:native test:terminal test:foreign -Doptimize=ReleaseSafe`
qualifies affected owners, canonical units and actual foreign callers. Default
child/root graphs additionally run codec, fuzz, simulations, maintained consumers,
protocol and audits.

The full package now passes `zig build check test -Doptimize=ReleaseSafe -j2`
on stable Zig 0.17.0: codec, encoder, native contracts, canonical units, embedding,
fuzz, simulation and foreign callers are included. The former
`NondeterministicMemoryUsage` qualifier came from allocator-dependent successful
resize/remap changing the failure campaign's numbered allocation count. That one
campaign now forces allocation/copy growth, testing all 17 allocation points while
preserving every prefix, cache-revocation, cleanup and canonical-state assertion.
Production encoder/VT behavior is unchanged.

Direct foreign image/logical-output projection and other platform deployment
remain separate.
