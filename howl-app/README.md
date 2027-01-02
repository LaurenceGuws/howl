# howl-app

Howl is a local Zig terminal built on Wattle Window, Render, Text and UI.
Each pane owns one PTY and canonical VT on a dedicated worker. The window
borrows immutable drawing commands. A stalled presentation cannot stall
canonical terminal progress. The application has no
client transport, Server/Session identity, endpoint, attachment, detach operation
or internal C ABI. Application allocations use Zig's SMP allocator.

## Benchmark

Run `zig build benchmark:app -- doctor` from the workspace root to discover
installed horses. [The benchmark guide](bench/README.md) describes the private
Zig runner, comparable grids and retained measurements.

## Launch from a shell

```sh
howl-app
howl-app --help
howl-app --profile local
howl-app --cwd /path/to/project
howl-app --cwd /path/to/project -- nvim README.md
howl-app --hold -- ls
howl-app completion fish
```

Without arguments, Howl opens the saved default profile. `--profile ID`
selects an available saved or enabled discovered profile for the first pane.
`--cwd DIRECTORY` and the literal executable and arguments after `--` override
that pane's launch recipe; they do not edit saved configuration. An explicit
command closes its own pane after a successful exit and fully drained PTY;
the last pane closes the window. Nonzero and signalled exits retain the
terminal with the exit status and restart action. Use `--hold` before `--`
to retain even a successful command; saved profiles and directory-only
launches keep their existing recovery behavior. Relative
executables resolve from the selected working directory and recipe PATH.
A transient recipe remains intact for retry or tab duplication, while new
tabs and splits use the saved default. The offline help, version, schema
and shell adapter requests do not initialize fonts, Wayland or a PTY.
Launch options cannot be combined with the completion command. Supported
completion adapters are Bash, Fish, Zsh, Nushell and PowerShell; generating
one writes a script to stdout, never rewriting a shell profile. Source or
register the generated adapter according to its shell's completion setup.
The application completes available profile IDs and directory paths.
`zig build test:cli` in this package verifies the actual executable without
a desktop or real user configuration (Python 3 required).

Double-click a tab chip, or choose **Rename tab** in the command palette, to
edit its name inline. Enter saves; Escape cancels. Empty input (or **Use automatic
tab title**) restores the latest active-pane title. Overrides belong to the tab,
follow reorder, and survive program/OSC title changes or pane switches; they do
not rename a shell, profile, or future duplicated recipe. Names are bounded to
256 UTF-8 bytes, trim surrounding spaces and reject ASCII controls. Editing
supports normal text selection, clipboard shortcuts and IME without sending
those keys to the terminal. With a hidden single-tab bar, the editor floats above
the pane without resizing the terminal. Both actions can receive custom shortcuts.
Overrides last for this tab's lifetime; no session-restoration model is implied.

The shell supports eight tabs and nested panes, duplicate/new window, tab order,
divider drag, directional focus/resize/swap, pane cycling, balanced splits, zoom,
leaf collapse and restart. Hovering a pane divider highlights its grab surface and
shows its horizontal/vertical resize cursor. At an aligned four-way junction,
drag either divider half independently, or grab the junction to move both axes.
Staggered crossings keep the uninterrupted border shared; returning a half within
8 logical pixels of its neighbor snaps them together and lets either axis detach
again. Pointer and keyboard resizing use the same geometry-aware border choice.
The move cursor and highlights show all borders captured by a junction grab.
A neutral light tint serves header controls, list/category chips and scrollbars.
Tab chips use four-pixel rounding and a four-pixel outer, bottom and peer gap,
with eight-pixel title padding. New Tab, Profiles and Settings have matching
30-pixel-tall hover surfaces and four-pixel gaps, but are transparent at rest.
Hovering a tab body lifts its whole chip; its close target retains the 30-pixel
click height but shows a smaller 24-pixel rounded highlight above the active
underline. When tabs crowd together, titles clip before their independent close
targets; only chips too narrow for both a selectable body and close hit area
omit the close target. Native window controls use full-height hover paint, have
a matching four-pixel right margin and reserve a subtle rose-red hover only for
window close. The empty caption remains an unpainted native drag surface.
One bounded mapping registry supplies shortcuts; the command palette exposes
every mappable command, including directional focus/resize/swap; Ctrl+Shift+Space opens the profile menu. The compact
`>` button beside `+` opens the profile menu; `⋯` opens Settings, and
Ctrl+Shift+P opens Command Palette. Appearance → “Hide top bar with one tab”
reclaims the whole header for a single terminal (saved as `hide_single_tab`,
default `false`). Appearance → “Tab chip width” switches between Fixed (the default)
and Fit available space, persisted as tab_width="fixed" or "fit". Fit divides the
available tab area equally: two tabs each get half, three each get a third.
The header buttons keep their reserved space; paint, close,
reorder and native caption hits use the same rectangles. Ctrl+T, Ctrl+Shift+Space and Ctrl+, remain available
when the bar is hidden. Client chrome owns caption controls, native drag/resize regions and the wider
pointer-following tab chips without an idle timer. Physical key ownership fences
repeats/releases across focus changes. Programs requesting Kitty report-all get
plain-letter press/repeat/release with committed text; ordinary shell
and IME text keep their text-input path.

Pointer capture retains the original pane through a physical button
chord, including motion across pane boundaries. Captured coordinates
clamp to its accepted visible lattice, with the last admitted point
used when geometry disappears. Unclaimed releases do not enter a
terminal. Focus retirement releases held buttons. The shared wheel
owner accumulates normalized 120-unit detents (at most 16 whole steps
per admission), dropping residue when target or routing policy changes.
Wattle reports vertical axes in frames. Howl prefers
value120, then discrete, then continuous axis facts within a completed
vertical frame; continuous uses 10 logical units per detent. Source changes, vertical stop and
pointer occurrence retirement reset wheel residue. Axis dispatch occurs
at frame end using reception-time position and modifiers. Horizontal
scroll and extra mouse buttons remain outside the existing semantic
vocabulary. Arbitrary mixed gesture frames still need qualification.

The pane painter owns damage, blink repair, selection, cursor composition
and command order. CPU, Vulkan, GLES and D3D12 use the same immutable VT cuts. Run
`zig build test` in this package to check the CPU pixels and worker.
Add `-Dgpu-pane-proof=true` here or `-Dapp-gpu-pane-proof=true` at the
root to compare real Vulkan output against the CPU reference. These
tests require a working Vulkan device. The application never uses their
readback path for presentation.

Each CPU pane owns its immutable cut, exact atlas/image residency and bounded
retained XRGB content. Preparation completes before the caller starts
the window frame. Cursor and selection-only draws do not repair
retained content. Invalidated pixels can be reconstructed from the
held cut, without demanding a new terminal publication. A rejected
candidate cut releases its lease; backend resource or content-budget
failure does not terminate the canonical worker. XRGB explicitly uses
a black matte for translucent source backgrounds, not a transparent
window promise. The CPU renderer paints text, Kitty images, selection
and cursors into a Wattle Window shared-memory buffer.

Cursor shapes follow application DECSCUSR requests: block, bar and underline.
Appearance → “Cursor blink” selects Off (the conservative default), Application
(follow the program's blink intent) or Always (blink any visible cursor).
A focused live pane defaults to a 500ms on/off phase; accepted typing/paste,
canonical cursor movement, focus and presentation changes restart it visibly.
Key releases, pure modifiers, pointer motion and unrelated output do not restart it. Hidden/history/inactive panes and modal fields do not
schedule cursor blink work. The host only includes or omits the retained cursor
suffix; no text shaping, frame publication or content texture rebuild runs for a
blink tick. Off/steady presentation has no cursor timer. Terminal color overrides
include independent cursor and cursor_text colors; blank inherits the preset.
The text color recolors clipped monochrome glyph ink under a block; color glyphs
keep their colors.

Appearance → “Cursor shape” selects Block (default), Bar or Underline, persisted as
cursor_shape="block", "bar" or "underline". The baseline applies to new and existing
panes on both screen banks. Application style overrides survive a preference
change; DECSCUSR 0, DECSTR and RIS reveal the configured default according to their
normal screen/reset scope. Changing the default does not unhide a program-hidden
cursor or invalidate terminal content.

Inactive panes and unfocused terminals show a steady hollow cell in the effective
cursor color. Its stroke follows font and display size with at least one physical pixel per edge, preserves the
original glyph underneath, and stays absent when the program hides its cursor.
Focus changes compose this outline from the same immutable frame and retained
content texture. Unicode wide glyphs use one complete two-cell cursor rectangle,
including when an application positions the cursor on the continuation. Bars stay
thin at that rectangle's leading edge; underlines and hollow outlines span it.
DEC row scaling is applied afterward; OSC66 multirow and non-semantic allocations
keep the existing single-grid-cell cursor.

Unset cursor colors use the resolved cell foreground/background, including SGR
inverse and global reverse. Implicit colors remain opaque under faint text and
use black or white only to resolve exact collisions with the cell background or
unset block ink. Explicit theme,
configuration and application colors stay exact. Block replay preserves intrinsic
color-glyph ink. Selection is composed above retained content and below the cursor,
so it cannot tint the cursor or its recolored ink. Appearance also exposes bounded cursor controls:

- Cursor stroke (at 15 px): bar width/underline height at a 15-pixel font, 1–16, default 2.
- Inactive cursor stroke (at 15 px): outline width at a 15-pixel font, 1–16, default 1.
- Blink interval (ms): each on/off phase, 100–2000ms, default 500.
- Blink idle stop (ms): stop steadily visible after 0–60000ms without cursor activity; 0 (default) keeps blinking.

Strokes clamp to the cell, including tiny fonts and fractional display scales.
Stroke changes use the existing transactional presentation/save/rollback path;
timing changes and accepted-input resets only change host overlay composition.
An idle stop retires its deadline and stays stopped through unrelated redraws.
Input resets immediately even if the program produces no echo. Hidden, inactive,
Off and application-steady cursors have no blink deadline.

Appearance → “Cursor motion” enables short linear movement (Off by default).
“Cursor motion duration (ms)” accepts 20–250ms, default 80ms. New movement
retargets from the current visual position. Focus/modal/history/hidden transitions,
pane placement/size, screen bank, presentation generation, shape/cell width and
preference changes snap cleanly. Motion uses finite 16ms deadlines, ending exactly
at the target; settled or disabled motion schedules no work. Blink remains independent.
Block ink is replayed at its original destination through the moving cursor clip
using the shared painted-row lookup. Alpha glyphs recolor; intrinsic RGBA glyphs
keep their colors. The host indexes immutable content lazily without allocating
on motion ticks. Frame publication, text shaping and retained content pixels do
not change for an animation tick.

“Cursor easing” selects Linear (default) or Ease out. “Cursor effect” selects
None (default), Stretch or Trail. Stretch extends the painted body by at most one
cursor width/height, clipped to the terminal surface, then collapses at completion.
Ink stays anchored and recolors under the expanded body, including stretched bars
and underlines. Trail retains at most four translucent cursor bodies (opacity at
most 72/255); ghosts tint the content beneath them without carrying glyphs.
Their lifetime is twice the movement duration, capped at 200ms. Tails share the
same finite host wake schedule and disappear on focus/modal/hidden/history,
geometry, shape or preference changes. Effects require Cursor motion On.
The disabled/settled path keeps its original retained suffix and has no animation timer.

Canonical Canvas commands/resources, text, images, cursor, semantic keys/paste,
negotiated mouse/focus, history anchors, stable selection/word/row/copy, literal
Find and the frame-derived scrollbar use the same worker and immutable facts.
Primary-screen selection anchors drags from unused space at the end of visible text;
drags and clipboard extraction stop there while preserving interior blank rows,
soft wraps and complete wide glyphs. It uses text content rather than cursor
position. Command/profile search fields show a steady caret without an idle
blink timer. Left/Right move through the UTF-8 query; Home/End move to its ends,
typing inserts at the caret, and Backspace/Delete edit around it. Up/Down still
select results. Selecting Profile Menu from Command Palette switches overlays.
Find bounds queries to 255 UTF-8 bytes, retains 512 stable matches and scans four
rows per service turn. Reflow/eviction/bank changes remain explicit failures.

Canvas draws canonical commands in physical pixels. The centred origin splits sub-cell slack above/below and left/right
while aligning to the physical grid; generated blocks
and box rules retain their raster coverage at fractional desktop scales.

Settings is one continuous scrollable document. Its five sidebar entries jump
to Startup, Appearance, Color schemes, Shortcuts and Profiles; the active entry
follows document scrolling. Exactly one scrollbar belongs to the complete
document, outside every card. The fixed header retains Search and global
Save/Cancel/Close. Form controls are pointer navigated, while active fields
support text editing, keyboard choices and Enter to stage; Ctrl+S saves and
Escape cancels the edit or exits Search before closing Settings.
Finite profile, theme and toggle choices ignore typed text.
Interaction exposes the existing copy/paste/find/history shortcut settings.
Shortcuts groups application, window, tab, pane, pane navigation and terminal
actions into separate cards without changing shortcut IDs, bindings or capture.
Profiles groups Discovery, Saved and Scanned cards in the same document.
Editing a saved profile expands its detail fields directly beneath that profile
in the Saved card, with inline Close/Duplicate/Delete actions. The selected
profile remains independent of scrolling. Color schemes includes a terminal
preview card and RGB sliders that expand below an edited color row; neither
requires a fixed footer. Global Search retains a separate temporary results
list and reveals matching fields in the continuous document.
Settings policy remains in settings.zig; settings_pages.zig owns the document
anchors and card geometry, settings_input.zig owns routing and scroll interactions, and
settings_paint.zig owns Settings drawing. The input and paint modules use the same draft and document geometry.
Settings-specific document, interaction and pixel proofs live in settings_ui_test.zig.
The same UTF-8 caret editor also serves terminal Find; Ctrl+A selects the field,
Ctrl+V pastes, Home/End and Left/Right move the caret, and Delete/Backspace edit
either side. Shift+arrows/Home/End extends a UTF-8 selection; typing replaces it,
and Ctrl+C/X copies/cuts the exact selected range. Selected ink contrasts with the
theme accent and is clipped inside the field border. The font chooser retains explicit Preview/Save/Cancel and samples Latin letters,
ambiguous glyphs, operators, box drawing, blocks, Nerd Font icons, accented text,
Greek/Cyrillic, Arabic/Hebrew and CJK. Missing family glyphs remain visible.
Five settings sidebar sections edit Local shell/command/cwd/environment recipes, mappings,
themes and exact font paths. A bounded installed-font chooser supplies preview
and cancellation. Font updates are transactional: failed saves restore
presentation against the unchanged canonical grid/history. Child environment
overlays are owned and copied before caller retirement; parent state is unchanged.

Configuration is a strict Local schema at XDG_CONFIG_HOME/howl/app.json,
falling back to ~/.config/howl/app.json on Linux or %APPDATA%/howl/app.json
on Windows. Missing files choose Local shell (`SHELL` on Linux, `ComSpec` on
Windows). It owns one built-in
Local recipe and up to six custom recipes. Unknown fields and invalid saved data
fail explicitly. No route migration or Odin compatibility parser is retained;
odin.json stays independent.

Profiles has two independent source switches for scanning installed shells/REPLs
and SSH config hosts. **Scan now** reads only the selected sources and stages the
result under the global Settings Save/Cancel transaction. The launcher reads the
last saved cache without scanning on startup or on menu open. Each scanned
entry is read-only, can be disabled individually, and can be duplicated into an
independent editable saved profile. A rescan updates matched recipes, keeps each
disable choice, and marks missing entries stale without deleting them. Disabled
and stale entries do not appear in launch suggestions. Scan-source switches do
not hide previously cached entries. A saved profile's detail fields expand
in place within Saved profiles; they never navigate to another page.

Enabled, non-stale scanned entries can also be chosen as the startup default,
from the Startup selector. Their IDs remain stable
across rescans. Disabling the default or rescanning it as missing stages a
return to Local, with the same Save/Cancel controls; unavailable scans cannot
become defaults.

Typing in the profile menu ranks exact/prefix matches before substrings and
abbreviations. The wheel scrolls a retained viewport; arrows and
PageUp/PageDown/Home/End keep selection visible. All/Saved/Shell/REPL/Remote
chips filter profiles; Tab and Shift+Tab cycle them without clearing the query.
Saved commands stay in Saved rather than having their runtime category guessed;
the built-in Local profile is also a Shell. Discovery never starts candidates
or makes connections. Selecting a cached recipe copies it into the new tab;
new tabs use the saved default.

Shell discovery checks PATH for a curated shell/REPL list and reads /etc/shells.
SSH discovery enumerates concrete Host aliases in ~/.ssh/config and
/etc/ssh/ssh_config, including sorted Include patterns and their nested files.
Wildcard/negated Host patterns are not destinations. Match conditions and command
directives are never evaluated during discovery; aliases are candidates and
OpenSSH decides the effective configuration at launch. Includes support current
HOME, environment-variable expansion and the %d/%% tokens; target-dependent
expansions and other-user tilde paths fail explicitly. Discovery reads no keys,
writes no SSH configuration, and installs nothing remotely.

A scan and its saved cache each hold at most 512 entries. Discovery input is bounded to 64 files,
eight include levels, 256 KiB per file and 2 MiB total; Include expansion inspects
at most 8,192 directory entries and 32 path components. A failed scan reports
its error and leaves the saved cache unchanged. Cached discoveries persist in
app.json and enabled, non-stale cached entries remain selectable as startup
defaults until disabled or marked stale.
The new cache field is not understood by older strict howl-app binaries; use
an isolated XDG_CONFIG_HOME for pre-promotion canaries, and keep the prior
app.json when rehearsing a binary rollback.

Profiles may specify an explicit argument array (at most 16 arguments and 2 KiB
of argument bytes), mutually exclusive with Command. Edit it as JSON in the
profile's Arguments field; blank retains ordinary interactive-shell mode,
while [] launches the executable without extra arguments. Arguments pass literally
through the app-owned PTY program launch, without shell interpolation.

Colour schemes separates **App palette** from **Terminal palette**. App chrome
keeps the existing howl_dark/slate/high_contrast presets with nine optional role
overrides in app_colors. The terminal has independent howl_dark/howl_light
presets. Both selectors also offer Catppuccin (four flavours), Dracula, Nord,
Gruvbox Dark/Light, Solarized Dark/Light and Tokyo Night (Night, Storm, Moon and Day);
[THEMES.md](THEMES.md) lists exact ids, source pins and adaptation scope.
The terminal_colors overrides cover foreground, background, cursor, cursor text,
url_color and a 16-entry ansi array. The indexed URL color defaults to #0087bd
and supplies Kitty indexed-image slot 254 independently of foreground and ANSI
colors. Program color stacks do not restore obsolete URL color preferences;
this role does not introduce pointer-hover text rendering. Every override is exactly #RRGGBB; blank inherits the preset.
Settings shows resolved swatches and a terminal sample. Editing a role provides
RGB sliders, a live swatch, constrained hex input and Preset inheritance; the
candidate stays local until Save. Each group has its own
reset-overrides action; changing a preset retains explicit overrides.

Successful terminal palette changes apply to live panes and future launches.
They replace current terminal colours; subsequent program OSC changes still
apply, and OSC/Kitty/iTerm resets return to the configured baseline. Indexed
cells resolve through that palette; explicit RGB cells retain their colour.
Application-only changes leave terminal state untouched. Color-preference
queries/opt-in notifications follow the configured terminal background.

The worker queues bounded desktop replies. The application owns clipboard,
drop, hyperlink, attention and input-method effects as described below.

Optimized Linux desktop artifacts use LLVM code generation with the selfhost
linker. Linux tests use native Zig code generation and linking. On Zig
0.17.0-dev.1980+e78ea8f2c, matched live btop work reproduced similar
publication/presentation counts in app and Odin; switching app code generation
reduced worker CPU substantially. Standalone core package build policies remain
unchanged. ReleaseSafe retains bounds and safety checks.

For additional safety-checking qualification, use the repository's exact compiler pin:
zig build install check test -Doptimize=ReleaseSafe

This is a qualification mode, not Home's accepted interactive dogfood mode.
See the Home dogfood rule under desktop installation below.

The Windows terminal worker proof runs the actual shared worker, ConPTY shell,
host notification and borrowed Text frame lifecycle independently of a window.
Cross-build it from this package with the tracked compiler.

```sh
zig build test-build:input -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe
```

Copy the installed `bin` tree to Windows and run `howl-worker-win32.exe` from
that directory so the tracked `testdata/primary.ttf` fixture resolves. The
font-linked worker proof uses Wattle Text's scoped LLVM/LLD exception for the
native COFF linker's `NAME_EXPORTAS` limitation.

```sh
zig build test-build:desktop -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe
```

The desktop discovery proof builds native DirectWrite catalogue and local
profile tests, plus a font-linked test for the actual chooser, Text store and
fallback raster path. Windows scans use native `.exe` paths, the semicolon
PATH separator, and OpenSSH's user and ProgramData configuration locations.
Include component matching supports `*`, `?` and bracket ranges, with explicit
refusal of POSIX named character classes and collation forms on Windows.
The Windows application admits up to eight independent decorated windows
on one UI thread and selected renderer. Each has its own workspace, configuration,
font recipe, surface, worker notification and clipboard/IME occurrences.
The shared message wait includes each window's worker event and active
clipboard completion. The CPU display admits 256 MiB total DIB backing, with
128 MiB per-surface. D3D12 builds borrow each external HWND and use Wattle's
independently fenced two-buffer DXGI flip chain. The device, command scratch,
texture arena and their admission budgets belong to the process. Minimized
windows retire both swapchain targets after their exact fence. Pending work
retries at a bounded deadline while the same UI loop services sibling windows
and native input. The D3D12 scene directly replays the immutable pane cut and
chrome into the backbuffer. No CPU DIB or GPU readback is needed for presentation.
CPU is the default. Select D3D12 from the root with
`-Dapp-renderer=d3d12 -Dtarget=x86_64-windows-gnu`, or in this package with
`-Drenderer=d3d12`. Adapter index zero must admit a native hardware device.
Build the executable and its host proofs with:

```sh
zig build test-build:host -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe
```

The native end-to-end qualification has its own build entrypoint. Build the
actual candidate and controller together (also available at the workspace root):

```sh
zig build test-build:qualification -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe
```

On a dedicated interactive Windows desktop, run the selected scenario from
the installed `bin` directory. The clipboard and IME scenarios require
explicit permission to replace the clipboard contents:

```powershell
.\howl-qualify-win32.exe .\howl-app.exe --keyboard
.\howl-qualify-win32.exe .\howl-app.exe --files
.\howl-qualify-win32.exe .\howl-app.exe --fullscreen
.\howl-qualify-win32.exe .\howl-app.exe --windows
.\howl-qualify-win32.exe .\howl-app.exe --render-against .\reference.exe
.\howl-qualify-win32.exe .\howl-app.exe --clipboard-disposable
.\howl-qualify-win32.exe .\howl-app.exe --ime --clipboard-disposable
```

The controller launches the exact candidate in a kill-on-close Windows job,
with an exclusive temporary configuration and its own ConPTY console child.
It checks the foreground HWND before injecting input and compares the exact
wide console stream. The shared debug-mod evidence functions report candidate,
controller and wire SHA-256 identities. Its clipboard proof covers Unicode and
CRLF, the full paste capacity, hostile formats and busy providers, delayed rendering across
focus loss, blocked publication, editor copy/cut/paste, and terminal selection copy.
It also captures the inbox ConPTY protocol boundary independently of the app
and verifies that child clipboard requests preserve the native clipboard.
Independent Unicode markers establish input progress after refusals. The controller
retires its job, the test clipboard occurrence and the temporary directory.
Normal `test` runs do not inject input or replace the desktop clipboard.
The file-drop scenario creates two disposable files, uses the system Shell
data object and copy drag loop, verifies their exact Unicode paths in the
console, and exercises refusal over chrome and modal fields.
The fullscreen scenario uses F11, checks exact monitor coverage and painted
client pixels, restores normal and maximized placement, and verifies console
input before closing the candidate.
The independent-window scenario launches the saved-profile witness using
Ctrl+Shift+N, verifies same-process and same-thread HWND ownership, resizes
one window, minimizes and restores its sibling, checks separate console
streams across focus changes, closes
and reopens a sibling, then closes the original and verifies the last
window and its console remain usable until orderly process exit.
The render comparison launches the two exact binaries with the same synthetic
colored Unicode terminal scene, observes stable visible desktop RGB and checks
exact equality and console replies. The IME proof captures the isolated
compositor HWND image so native candidate UI cannot stand in for app preedit.
The keyboard scenario exercises negotiated enhanced and basic reporting,
legacy numeric and application keypads, modifier sides, repeat/release,
native Alt-number and system commands, dead keys, AltGr, Russian identities
and Unicode packets. It loads only the exact temporary layout handles needed
and verifies retirement against the initial layout inventory and lock states.
The IME scenario uses an already installed Japanese input method, compares
independent client RGB preedit captures, checks the exact committed console
scalar and editor title, and verifies composition retirement across tabs.
The native qualification executable uses Zig code generation and linking,
independently of the candidate's font linker requirements.

The Windows host admits native committed text, conventional named keys and
ASCII control shortcuts, printable and navigation keypad identities, pointer gestures and
direct user-authorized text copy/paste. Native clipboard transfers use one
on-demand detached helper, a one-second deadline and the existing Win32 message
wait. New input, foreground loss or a changed destination retires a pending read
without joining the provider. An immutable explicitly admitted publication can
complete across focus loss. A cut removes text only after successful publication
and revalidation of the exact editor selection; newer input revokes that cut.
Ordinary local keydowns carry the
selected layout's primary, shifted and admitted PC-101 alternate identity
with the exact associated text. Printable keypad keys retain the canonical
keycode, negotiated text, and application-keypad behavior. Alt chords use
the actual layout and modifiers; native Alt-number entry and window
commands retain system ownership. The shared keyboard owner retains the
press/repeat/release occurrence; local dead-key results and AltGr committed
text use independent text admission. Logical field retirement cancels an
outstanding local dead key before further translation. Observed sided
modifier presses retain their physical identity; a later native keyboard
snapshot retires a grouped release omitted by Win32. Managed IMM32 composition uses the shared painted terminal or
editor caret and the exact logical field occurrence. Result text is committed
once; preedit, layout retirement and field retirement remain independently
owned. The native title bar owns window movement and resizing.

Programmatic clipboard exchange remains unavailable on the selected Windows
host. On the qualified inbox ConPTY, OSC 52 writes and OSC 5522 request
packets reach the terminal, but the console consumes the OSC 52 query and
its own mode 5522 query. It reports mode 5522 unsupported and filters OSC
5522 refusal, payload and completion replies sent back to the console.
The exact console proof detects changes to that transport contract.
A host without a selected clipboard broker consumes OSC 52 writes before
allocating a host payload, and refuses MIME clipboard packets using the
existing caller policy. An authorized one-way OSC 52 publication needs
its own selected native input authority.

Native Shell file drops now route complete, materialized local drive paths
through the existing checked pane hit and canonical paste. Client extent and
DPI must match the presented geometry. The paste uses double-quoted Windows
path references with trailing argument separators. No file is opened,
created or executed by the application. ANSI, nonclient, malformed or
oversized lists, UNC paths and drops over unavailable panes or modal
fields are refused. OLE text and virtual file contents remain capability
gates. On the qualified Windows 11 inbox OLE runtime, an independent
receiver registered against the app HWND, extracted Unicode text and
allowed native window progress during a blocked provider call. Killing
that receiver left its drop registration occupied. Revoking from the HWND
owner returned RPC_E_WRONG_THREAD, and CoCancelCall returned success
without retiring the receiver before the provider was released. The
prototype also incurred about 5 MiB of idle pagefile charge per receiver.
The native WinRT IDragDropManagerInterop activation and GetForWindow
passed on the same system; its asynchronous transfer and retirement
contract still needs qualification. Materialized file drops retain their
on-demand native handle lifetime.

F11 and the fullscreen palette action use the native Wattle window placement
owner. The CPU and D3D12 executables and font-linked host proofs use the
existing scoped Windows COFF linker exception.

## Rendering

The Windows D3D12 host bounds the shared texture arena to 64 MiB and the
aggregate swapchain target allocation to 256 MiB, with 128 MiB per target.
Wattle D3D12 commits the declared texture arena on first texture admission;
its frame uploads grow with admitted work. These are explicit allocation
limits. Actual process/GPU footprint and throughput are separate race evidence.

From the repository root, stage the selected executable.
These commands write `zig-out/bin/howl-app`. Neither registers a desktop entry.

```sh
zig build install -Doptimize=ReleaseSafe
zig build install -Dapp-renderer=compute -Doptimize=ReleaseFast
```

Inside howl-app the option is `-Drenderer=compute`. CPU is the default.
With the local Wattle checkout, try `-Dapp-renderer=compute_direct`
(`-Drenderer=compute_direct` here) to write the final scene directly
into the acquired XRGB DMA-BUF. This experimental build requires a
compatible storage modifier and fails explicitly if none is available.
It keeps a 1×1 internal target and reserves tile workspace up to 4096×4096.
The shared transfer buffer starts at 1 MiB and grows on demand within
the existing command, texture and allocation limits. It keeps the larger
allocation for subsequent frames. The pinned release distribution predates
compute export.

With the local Wattle checkout, the experimental headless GLES renderer is
available through `-Dapp-renderer=gles` (`-Drenderer=gles` here).
Set `HOWL_GLES_READ=texture_barrier` or `HOWL_GLES_READ=framebuffer_fetch`
according to the selected driver's admitted extensions. Wattle owns one
surfaceless EGL context and renders directly into the acquired DMA-BUF.
Up to eight windows may each own four output images and one retained pane target.
All windows share 192 MiB of target backing and 64 MiB of retained texture
payload, with 65536 commands, 2 Mi mapping coordinates and a maximum
4096×4096 extent. Window buffer release is checked before recording.
Each GPU lane queues its exact write, publishes the acquire fence with the
Wayland commit, and grants the terminal worker its next frame credit.
The shared renderer retires the producer fence before subsequent GPU work.
To run the CPU-matched hardware pane proof, use
`-Dapp-gpu-pane-proof=true -Dapp-renderer=gles` with the explicit
`WATTLE_GLES_RENDER_NODE`, `WATTLE_GLES_MODIFIER` and `WATTLE_GLES_READ`
device settings described in Wattle Render.

The GPU builds use Wattle Render to record frames and Wattle Window
to present them as DMA-BUFs. The renderer is fixed for the process lifetime. Terminal content,
chrome, rounded controls, icons and the path-backed UI painter share
the window GPU scene. With a sole visible pane, the host may retain one
additional completed content target, repairing only the damage ranges
and sampling it directly before selection/cursor/IME/chrome composition.
Splits use direct replay; zoomed single-pane layouts may retain.
GPU replay skips glyphs outside narrow repairs before grouping up to
64 consecutive one-to-one alpha masks from one atlas. A texture change,
an ineligible command or the end of a row flushes the run in painter
order. Cropped ink, scaled glyphs and intrinsic colour images retain
their individual sampling and clipping rules.
No CPU-rasterized pane or header upload.
Wattle imports the GPU exports and publishes an explicit acquire point
with each frame. A buffer cannot be reused until the compositor releases
that exact write. The compositor must expose DMA-BUF feedback and DRM
syncobj; the selected device must support timeline sync-file import/export.
Automatic selection ignores Linux VGEM buffer-sharing nodes. If multiple
render nodes remain, set `HOWL_RENDER_NODE` to the matching device's
`/dev/dri/renderD…` path, not a `by-path` alias. Wattle validates the
selected device against compositor feedback. Deterministic pane preparation refusals stay pane-local.
The copy path reserves two target descriptors and 510 ordinary textures.
Direct compute reserves nine targets (one internal and one per window),
503 ordinary textures and up to 32 exported images (four per window).
All windows in the process share these limits and one renderer.
Both modes enforce a 4096 maximum side, 65536 commands, 2 Mi mapping coordinates,
256 MiB explicit renderer allocation budget,
4 MiB cold-upload arena, the canonical 16 MiB individual image bound
(which also covers the smaller font atlases), and 256 MiB
logical swapchain reservation (up to four images). These bounds do not
describe total VRAM or driver memory. The optional cache shares the
aggregate allocation budget. Damage predicts canonical command visits
from the same repair policy, requiring two consecutive favorable
observations before allocating (at least one-quarter of full command
visits avoided and one avoided visit per 256 content pixels). Comparison starts before allocation when the last frame had enough
total work to qualify. A resident target only needs the total-work
floor and the quarter-saving rule, which prevents allocation churn
near the initial savings threshold. Geometry/font changes, visibility and target readiness
invalidate the witness; no hidden-tab target is retained. Optional
allocation refusal keeps direct replay without retrying on every draw.
A pre-submission pane texture MemoryBudget refusal returns the
optional cache before one retry. If an output image hits MemoryBudget
before import, Howl evicts optional pane targets and background grids
across windows sharing that renderer. It retries acquisition once if
anything was evicted. Held cuts, glyph atlases and published buffers
survive eviction. A second refusal propagates to the requesting window.
ContentBudget, TextureLimit,
TextureBudget and MemoryBudget from pane preparation retire the
refused cut and its residency, display the exact failure, and leave
the canonical worker alive. A later worker publication can recover
the pane; ordinary projection credit does not republish unchanged
refused content. Hidden panes return GPU residency before visible
admission while keeping their exact immutable cuts for reconstruction
on reveal. Physical texture retirement is drained before another
admission. No implicit backend fallback; uncertain GPU work remains
terminal. A deterministic command or coordinate capacity refusal
during optional target repair returns that target and permits direct
replay. A whole-scene capacity refusal aborts the recording before
retiring the visible cuts and their residency. One diagnostic scene
uses the existing pane banners and UI; workers remain alive and later
publications can recover. Failure of that diagnostic attempt is
terminal. These refusals do not increase the admitted command or
coordinate envelope. Window extent
changes retire optional targets and explicitly resize the sole live
output and its shared execution scratch, not reserve maximum-size
scratch at launch. Window negotiates fractional density, owns the
viewport and supplies the checked physical image extent. Non-unit density without viewport support refuses. Rendering every valid
maximum-density scene within the fixed envelope and recovering from
surface or device loss are not yet qualified.

Wattle Window supplies surface and input events. Howl owns workspace
actions, saved profiles, Fontconfig discovery and the VT/PTY workers;
workers wake the window loop through eventfd. The app composes one
Text, Editor and Render identity and uses a bounded 5120-scalar visual
layout over the VT Unicode module. Labels and fields share the retained path-backed painter.
Rename and Find use the existing shared editor and worker search.
The active field has retained visual geometry, grapheme-safe hit
positions, source-preserving missing-glyph display, selection ink and
composed preedit. Editable-field text-input-v3 uses exact field
occurrences, complete ordered provider transactions, committed source
byte offsets and the painted caret anchor; the previous field retires
before a new one is enabled. Command and profile menus share the existing
picker model, ranked search, geometry, navigation, painting and exact
recipe/action dispatch. Their search
fields use the same retained Wattle editor and provider occurrence; category
selection, pointer hits, scrolling and menu retirement stay app-owned.
Terminal IME uses the same exact Window provider lifecycle but owns no
surrounding editor. Only the focused live terminal worker at the accepted
lattice admits provider commits; preedit is transient UI ink at its
canonical cursor, not VT cells. The terminal advertises terminal content
purpose and a bounded surface-local candidate rectangle, never prompt,
history or echoed text. Provider byte deletion is refused atomically.
Complete committed text takes the existing VT text-only input lane,
including negotiated Kitty keyboard encoding, without fabricated keys.
Logical owner/field retirement, history navigation, local composition
cancellation and focus transitions disable the old occurrence before
enabling another. Pending history navigation and the worker's applied
viewport both gate terminal IME, so a stale live cut cannot re-enable it.
Physical delivered keys retain the existing input
route; enabling IME does not imply a provider keyboard grab. Popup
placement across compositors, fractional density and per-pane preedit
font sizing remain separate qualification scope.
The shared configuration transaction stages the selected host painter and
worker geometry before atomic persistence, with preview and rollback
through the same owner. Wattle's transaction has actual worker/painter
proofs. Settings has one document, input,
search, controls and Save/Cancel owner. Live Wattle qualification covers
font-size staging, atomic Save, Cancel and the worker's resized lattice,
plus long-field provider editing. The chooser handles installed-font family/face
browsing, exact selected-face samples and staged Preview/Choose/Cancel.
Temporary preview changes only selected live font paths and preserves the
canonical PTY grid; global Save remains the only persistent Settings commit.
Incompatible style metrics are refused by the existing terminal font gate.
List highlights, dropdowns, menu chrome and chooser controls use the same
rounded presentation policy.
Editable-field surrounding text is a scalar-aligned window of at most
4000 UTF-8 bytes retaining the full selection. An oversized selection
omits surrounding text; stale cropped or out-of-window deletion refuses
without mutating the field. Commit and preedit remain independent.
Ordinary clipboard copy/paste uses the selected Wattle Platform owner
on the existing Window reactor. Explicit user copy publishes captured
UTF-8 under one real delivered input ticket. Ordinary text paste admits only complete
UTF-8 text within the existing 65524-byte worker limit, with exact
selection/focus and local destination identity; new edits or input-owner
retirement cancel a pending paste. Field copy/cut/paste shares checked
editor policy; terminal paste uses canonical VT framing. Non-text,
malformed UTF-8, embedded NUL and excess bytes refuse without partial
delivery. Expected paste admission, transfer, field and copy-drop refusals
use the same bounded visible notice path without synchronous stderr output,
including allocation failure.
Refusal never authorizes a partial payload or a drop finish. Unexpected
transport and invariant failures retain diagnostic reporting. The Kitty
clipboard broker owns consent requests. Howl arms a successfully submitted
prompt after its Wattle frame callback and earlier input drain. A matching
fresh press/release authorizes only that broker ticket; publication uses
the release's exact one-use selection authority, retired on newer input,
focus loss, replacement of that selection or expiry. Each prompt names
the requested selection. Approval can publish an opaque MIME bundle
or clear that selection. Aliases share a captured blob. Each direct name
and alias must fit one Wayland offer (4083 bytes per name). The complete
inventory can contain 256 names and 4096 bytes including one terminator
per name. An oversized name or byte total returns EINVAL. A 257th type
returns EFBIG. These refusals preserve the previous selection.

Each approved Kitty write can carry up to 64 MiB of unique payload. Each selection retains
up to 128 MiB across four sources so a full replacement can coexist
with the previous offer. It allocates on demand. VT staging has its own
64 MiB bound. Source or byte contention returns EBUSY. DONE acknowledges local provider acceptance, not compositor or external-client receipt.

Each selection can serve four outgoing transfers at once. An extra reader gets EOF.
Replacing or clearing an offer leaves admitted readers on their original bytes.
A reader that closes or exceeds the one-second idle or five-second total deadline
releases its own slot. A timed-out reader can still drain bytes already in its pipe.
Howl skips synchronous warnings for these outcomes so a full stderr cannot hold up
other transfers when a reader goes away.

Local terminal selection copy admits up to 64 MiB of UTF-8 on either
selection, independently of the 1 MiB queued-input budget and 65524-byte
standalone paste limit. Canonical extraction counts first and allocates
exactly the selected bytes, then Wattle captures one immutable source.
Expected extraction and source-budget refusals use the bounded notice.
Focused period-only
queries copy MIME names from the requested selection without fetching
payloads. Oversized inventories return EBUSY without granting authority.
A focused terminal can request up to 256 distinct formats from either
the clipboard or primary selection with OSC 5522. Listings and requests
share a 4096-byte budget including one separator per name. A request
can use the complete advertised name. If the offer exceeds either limit,
a paste gesture refuses with a format-limit notice and sends no partial notification.
Allow once covers the displayed format count for that exact request and
offer. With a nonempty name and password, a live offer and room for a
separate button, the user can choose **Allow same request for 30s**.
Howl displays trusted pane and selection information. A program cannot
supply the prompt text or approve itself.

With the ordinary clipboard provider and payload reads available, DEC mode
5522 reports reset (2) or set (1). Standalone VT callers default to unsupported
(0); a primary-only host also reports unsupported and retains ordinary middle
paste. When enabled,
a terminal paste gesture sends an unsolicited OSC 5522 MIME list instead
of text, even if bracketed paste is enabled. Middle-click lists the
primary selection. No content is fetched until the child requests it.
Field editing and drops keep their own rules.

The list carries a fresh password. Return it with a nonempty name such
as **Paste event** on a read from the same selection. Only the newest
password per selection works, for five seconds from the gesture, once
the entire notification has entered the PTY queue. Howl spends it before
starting the receive, even if the receive fails. A failed task submission
retires the unarmed reservation. Replacement between queue admission and
credential commitment leaves an already queued notification powerless.
Changing focus, replacing the offer, disabling the mode or resetting the
terminal ends permission.
A missing or stale password follows the ordinary consent policy. A paste
password cannot authorize writes. Timed access requires separate consent.

Each selection can remember one explicitly approved read. Reuse requires an identical
OSC 5522 payload, including routing ID, field order and format list, on
the same focused terminal and reset epoch. The broker compares a SHA-256
digest and the host rechecks the original Wattle offer. A repeat fetches
the data again. The provider controls those bytes. No request extends
the deadline. A different admitted payload request on that selection,
failed receive, focus loss, reset, offer replacement or pane retirement
ends reuse. Listing formats leaves permission unchanged. Every write
needs its own fresh release. No password or grant is saved to disk.

Howl reads in request order and skips missing and empty types. All
formats share 64 MiB of opaque data and a 5 s transfer deadline. Read
backing grows on received progress in page-sized geometric allocations.
One 128 MiB mapped-payload capacity budget covers provider receives,
completed snapshots and detached replies across workers until retirement.
This is separate from VT write staging and Wattle's publication budget.
Each pipe also has a 1 s idle limit. Capacity contention, failed growth,
overflow or timeout returns EBUSY before any payload reaches the child. The provider must finish the entire
request before Howl commits OK. A small reply fits in the VT queue.
Above 12 KiB, or when repeated routing could exceed that queue, the
worker takes the complete batch and releases the shared clipboard slot.
It encodes whole packets into the existing 64 KiB write queue as the
PTY becomes writable. Later input and replies stay behind DONE. After
commit, replacing the offer cannot change the approved response. A PTY
hangup discards the undelivered suffix and preserves final child output.
Denial, lost focus, expiry or a replaced offer before admission yields
EPERM. This includes a one-shot source that withdraws its offer before
commitment. Howl refuses duplicate names, a period mixed with formats and
the transport marker. Both selections share one admission slot. Replacing
the other selection leaves a pending request intact. When the primary
manager is absent, a focused primary request returns ENOSYS. Howl never
substitutes ordinary clipboard data. Only the opening OK of a successful
primary read echoes loc=primary.
Legacy OSC 52 text writes require a focused worker and a live input ticket.
The empty selector, c and s target the clipboard. The p selector targets
primary. A refused write cannot wait for another input event. Howl
also attaches an independent optional primary-selection lease on the
same selected seat and connection. A completed nonempty terminal
highlight publishes captured text on primary only, using the release's
exact input authority and worker selection serial. Single clicks,
cancelled drags and drags returned to their anchor do not replace it.
With mode 5522 off, middle-button paste uses the same bounded EOF/UTF-8 and destination
admission policy as ordinary paste, but never falls back to the
ordinary clipboard. Terminal mouse reporting retains its existing
priority, with Shift selecting local gestures; editable fields do not
admit middle-button primary paste. Incoming copy-only drops share the ordinary clipboard's existing
receive lane. The exact entered surface and hovered live terminal pane
are rechecked at drop and during transfer. URI-list references take
priority over plain text: only local absolute file paths are decoded,
bounded, and quoted with the existing POSIX path policy; malformed or
remote references refuse the whole drop without fallback. Complete
validated text or the quoted path batch enters canonical terminal paste
framing. No pre-drop receive, file opening, move action or finish before
local worker admission. Modal/editor/header targets and retired
destinations refuse. Ctrl-click OSC 8 uses the shared canonical worker
and accepted-frame context, refusing subsequent non-cursor semantic
mutations rather than substituting a newer link. HTTP(S)-only bounded
URIs are passed to xdg-open as one literal argument. Successful launch is process
admission, not proof of browser navigation. New Window (Ctrl+Shift+N) opens a fresh
workspace using the default profile. Windows CPU/D3D12 and Linux direct compute
and GLES builds host up to eight windows in one process. The Windows host shares one Win32 display and selected
renderer. Linux direct GPU windows have separate Wayland connections and
frame pools. Each workspace has independent input and clipboard transfers.
One event loop services the windows and retires the renderer after the last
closes. The frame pool watches
obsolete image releases even when painting is idle and retires their
storage as soon as the compositor releases it. A separate shell launch
starts a separate process. Linux CPU and copy builds reexecute /proc/self/exe
for each new window.
The shared launcher bounds outstanding reaped children to sixteen per
parent process and retains no borrowed app or I/O state. Background BEL
and other retained attention facts coalesce per host turn and use the
optional Wattle XDG serial-free attention hint, never an authorized
activation gesture. The existing reactor services its token deadline;
focused windows suppress requests. Compositor urgency/focus behavior
is not guaranteed. Outgoing drags remain unadmitted. Wattle supplies
seat-local consecutive pointer-press counts to the common word/row
selection, tab rename and Settings policy. Rename double-click selects
all committed title text; active preedit keeps its existing field
handling. Terminal mouse reporting still receives each real transition.
Minimize is a compositor-dependent XDG request, not an inferred local
visibility state. Actual private KWin Vulkan minimize/restore preserves
the worker, drains canonical output while minimized, and resumes
painting when the compositor resumes callbacks. Snowman's current
capability policy does not offer minimization. Full GPU parity remains
to be qualified.
Unsupported dispatched effects report explicit notices.

keyboard.zig translates Window input into the held-key router in input.zig.
The application test suite covers XKB named keys and the explicit PC-101
alternate/shortcut policy; French number-row inversion and non-ASCII
scalars on standard letter positions follow the application
shortcut convention, separately from actual layout identity and text.
No general arbitrary custom-keymap normalization equivalence is claimed.
Pending physical modifier transitions require an ordered mask update
or a real no-change fence, never just a currently empty receive queue.
Known side counts, effective masks and independent depressed, latched
and locked components remain distinct. Inherited holds are counted
from the actual Window occurrence and never become fabricated presses.
An inherited release may change attribution without changing the
effective mask. Independent latch/lock contributions cease preserving
a retired physical side when their component clears. Unknown external
depression and depression with any inherited key remain conservative:
the protocol cannot identify every physical cause or arbitrary remap.
Ordered keyboard leave/capability loss and focused keymap replacement
retire old shared routes and pending text before the new occurrence;
the caller resolves any pending modifier against its old facts first.
A replacement map snapshot uses the last received mask values as
interpreted by Window's new keymap.

Provider transaction admission checks the exact current field occurrence.
Serial mismatch alone does not discard a current-field edit; Window
owns the matching-done context-publication gate. Editor deletions are
scalar byte edits excluding selection, and commits use existing field
constraints. Preedit remains separate, bounded to the current 1024-byte
app capacity. A terminal has no editable surrounding buffer: provider
deletion refuses rather than synthesizing Backspace. The accepted
commit uses the canonical text-only event. Rename and Find publish the committed
surrounding text and the painted caret rectangle. Terminal input exposes
only the focused worker and candidate geometry.

From this package, `-Dtext-bundled=true` selects Wattle Text's pinned
FreeType and HarfBuzz. Fontconfig, Wayland and graphics drivers remain
system dependencies. Wattle Icons supplies the Lucide subset used by
the application. There is no runtime icon-font or SVG-parser dependency.
Pane outlines compose after terminal content; split boundaries remain visible when
not hovered. Cursor reference widths scale with physical font size (including the
display scale), rounded and bounded to 1–16 physical pixels. Block cursors continue
to occupy the canonical cell; font changes resize that cell rather than its ink.

## User desktop installation (Linux)

### Home dogfood optimization policy (accepted 22 November 2026)

**ReleaseFast is the accepted build mode for interactive Howl dogfood on Home**
until Captain explicitly revises this policy with a measured reason. This is
not a claim that ReleaseSafe is incorrect: keep ReleaseSafe for supplementary
safety-checking tests and controlled diagnostics, but do not silently promote a
ReleaseSafe executable as the normal Home dogfood candidate.

From `howl-app/`, qualify and stage the actual candidate in its intended mode:

```sh
zig build install check test -Drenderer=compute -Dgpu-pane-proof=true -Doptimize=ReleaseFast --prefix /absolute/staging
```

Also run the maintained root check/test/audit and protocol gates as required.
Record the exact source commit, optimization mode and executable SHA-256 in the
rollout receipt, verify an independent candidate before replacing any daily
binary, and preserve a rollback path. **Compare memory and CPU only at matched
optimization modes** when attributing differences to source. A proposed mode
change needs a same-source, same-workload A/B, an explicit cost/benefit, Captain's
acceptance, and an update to this operational rule.

Why this matters: Home's 22 November `8dd51ab` versus `69d778f` KWin/btop
control found only **+491 KiB** anonymous memory from source changes with both
binaries built ReleaseFast, but **+7640 KiB** when changing only the new build
to ReleaseSafe. The second comparison includes the cost of changing build mode.

Normal `zig build install` keeps Zig's prefix/staging semantics and does not
register a launcher in your desktop. **Run the `install` build step for the
desired optimization mode before promoting a binary.** Plain `zig build`
checks the source but does not refresh `zig-out/bin/howl-app`; the version
string alone cannot distinguish a stale binary from current source.
After building and testing the app, run:

```sh
./install.sh                         # uses this package's zig-out/bin/howl-app
./install.sh /path/to/built/howl-app  # or an explicitly staged binary
```

Run as your desktop user, not root. The script does not build, fetch dependencies,
launch the app, or alter other terminals. It replaces only:

- `~/.local/bin/howl-app`
- `$XDG_DATA_HOME/applications/io.github.laurenceguws.howl.desktop`
- `$XDG_DATA_HOME/icons/hicolor/512x512/apps/io.github.laurenceguws.howl.png`

XDG_DATA_HOME defaults to `~/.local/share`. The launcher records absolute paths,
so the graphical session does not need `~/.local/bin` on PATH. It uses the packaged
512px Howl icon. Reopen your application picker and select **Howl**.

Each file is replaced by rename; running terminals keep their executable.
This is not a transactional multi-file upgrade or rollback manager. Keep your
previous built binary if you need to reinstall it. To uninstall, remove the
three installed files above. Relocating the installed files requires rerunning
the installer.

Installation paths must be absolute and cannot contain line breaks or percent signs
(desktop Exec field-code ambiguity). Spaces and shell metacharacters are escaped.

Installer regression check (requires Python 3, GIO and desktop-file-validate):

    python3 test_install.py /path/to/disposable-parent

This checks the launcher against a mock executable; it does not open a terminal.

Before replacing the executable, the installer probes the staged copy with
--version (five-second timeout) and requires the package version and Howl identity.
It verifies copied bytes and probes the installed path afterward. This catches stale
builds; a version string alone is not proof of a source revision or authenticity.
