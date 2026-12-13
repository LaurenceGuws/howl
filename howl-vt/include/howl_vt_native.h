#ifndef HOWL_VT_NATIVE_H
#define HOWL_VT_NATIVE_H
#include <stdint.h>
#include <stddef.h>
/* VT-owned native vocabulary, independent of Server framing and Zig enum layout.
 * Version 2. Fixed-width values; unknown tags are rejected before terminal mutation. */
#define HVT_NATIVE_VERSION 2u
#define HVT_MAXIMUM_CELL_SCALARS 24u
#define HVT_MAX_SEARCH_QUERY_BYTES 4096u
enum hvt_named_key {
    HVT_KEY_ENTER = 1,
    HVT_KEY_TAB = 2,
    HVT_KEY_BACKSPACE = 3,
    HVT_KEY_ESCAPE = 4,
    HVT_KEY_UP = 5,
    HVT_KEY_DOWN = 6,
    HVT_KEY_LEFT = 7,
    HVT_KEY_RIGHT = 8,
    HVT_KEY_INSERT = 9,
    HVT_KEY_DELETE = 10,
    HVT_KEY_HOME = 11,
    HVT_KEY_END = 12,
    HVT_KEY_PAGE_UP = 13,
    HVT_KEY_PAGE_DOWN = 14,
    HVT_KEY_LEFT_SHIFT = 15,
    HVT_KEY_RIGHT_SHIFT = 16,
    HVT_KEY_LEFT_CONTROL = 17,
    HVT_KEY_RIGHT_CONTROL = 18,
    HVT_KEY_LEFT_ALT = 19,
    HVT_KEY_RIGHT_ALT = 20,
    HVT_KEY_LEFT_SUPER = 21,
    HVT_KEY_RIGHT_SUPER = 22,
    HVT_KEY_LEFT_HYPER = 23,
    HVT_KEY_RIGHT_HYPER = 24,
    HVT_KEY_LEFT_META = 25,
    HVT_KEY_RIGHT_META = 26,
    HVT_KEY_CAPS_LOCK = 27,
    HVT_KEY_NUM_LOCK = 28,
    HVT_KEY_F1 = 29,
    HVT_KEY_F2 = 30,
    HVT_KEY_F3 = 31,
    HVT_KEY_F4 = 32,
    HVT_KEY_F5 = 33,
    HVT_KEY_F6 = 34,
    HVT_KEY_F7 = 35,
    HVT_KEY_F8 = 36,
    HVT_KEY_F9 = 37,
    HVT_KEY_F10 = 38,
    HVT_KEY_F11 = 39,
    HVT_KEY_F12 = 40,
    HVT_KEY_KEYPAD_0 = 41,
    HVT_KEY_KEYPAD_1 = 42,
    HVT_KEY_KEYPAD_2 = 43,
    HVT_KEY_KEYPAD_3 = 44,
    HVT_KEY_KEYPAD_4 = 45,
    HVT_KEY_KEYPAD_5 = 46,
    HVT_KEY_KEYPAD_6 = 47,
    HVT_KEY_KEYPAD_7 = 48,
    HVT_KEY_KEYPAD_8 = 49,
    HVT_KEY_KEYPAD_9 = 50,
    HVT_KEY_KEYPAD_DECIMAL = 51,
    HVT_KEY_KEYPAD_ADD = 52,
    HVT_KEY_KEYPAD_SUBTRACT = 53,
    HVT_KEY_KEYPAD_MULTIPLY = 54,
    HVT_KEY_KEYPAD_DIVIDE = 55,
    HVT_KEY_KEYPAD_SEPARATOR = 56,
    HVT_KEY_KEYPAD_EQUAL = 57,
    HVT_KEY_KEYPAD_ENTER = 58,
    HVT_KEY_SCROLL_LOCK = 59,
    HVT_KEY_PRINT_SCREEN = 60,
    HVT_KEY_PAUSE = 61,
    HVT_KEY_MENU = 62,
    HVT_KEY_F13 = 63,
    HVT_KEY_F14 = 64,
    HVT_KEY_F15 = 65,
    HVT_KEY_F16 = 66,
    HVT_KEY_F17 = 67,
    HVT_KEY_F18 = 68,
    HVT_KEY_F19 = 69,
    HVT_KEY_F20 = 70,
    HVT_KEY_F21 = 71,
    HVT_KEY_F22 = 72,
    HVT_KEY_F23 = 73,
    HVT_KEY_F24 = 74,
    HVT_KEY_F25 = 75,
    HVT_KEY_F26 = 76,
    HVT_KEY_F27 = 77,
    HVT_KEY_F28 = 78,
    HVT_KEY_F29 = 79,
    HVT_KEY_F30 = 80,
    HVT_KEY_F31 = 81,
    HVT_KEY_F32 = 82,
    HVT_KEY_F33 = 83,
    HVT_KEY_F34 = 84,
    HVT_KEY_F35 = 85,
    HVT_KEY_KEYPAD_LEFT = 86,
    HVT_KEY_KEYPAD_RIGHT = 87,
    HVT_KEY_KEYPAD_UP = 88,
    HVT_KEY_KEYPAD_DOWN = 89,
    HVT_KEY_KEYPAD_PAGE_UP = 90,
    HVT_KEY_KEYPAD_PAGE_DOWN = 91,
    HVT_KEY_KEYPAD_HOME = 92,
    HVT_KEY_KEYPAD_END = 93,
    HVT_KEY_KEYPAD_INSERT = 94,
    HVT_KEY_KEYPAD_DELETE = 95,
    HVT_KEY_KEYPAD_BEGIN = 96,
    HVT_KEY_MEDIA_PLAY = 97,
    HVT_KEY_MEDIA_PAUSE = 98,
    HVT_KEY_MEDIA_PLAY_PAUSE = 99,
    HVT_KEY_MEDIA_REVERSE = 100,
    HVT_KEY_MEDIA_STOP = 101,
    HVT_KEY_MEDIA_FAST_FORWARD = 102,
    HVT_KEY_MEDIA_REWIND = 103,
    HVT_KEY_MEDIA_TRACK_NEXT = 104,
    HVT_KEY_MEDIA_TRACK_PREVIOUS = 105,
    HVT_KEY_MEDIA_RECORD = 106,
    HVT_KEY_LOWER_VOLUME = 107,
    HVT_KEY_RAISE_VOLUME = 108,
    HVT_KEY_MUTE_VOLUME = 109,
    HVT_KEY_ISO_LEVEL3_SHIFT = 110,
    HVT_KEY_ISO_LEVEL5_SHIFT = 111,
};
enum hvt_key_action { HVT_PRESS=1, HVT_REPEAT=2, HVT_RELEASE=3 };
enum hvt_mouse_kind { HVT_MOUSE_PRESS=1, HVT_MOUSE_RELEASE=2, HVT_MOUSE_MOVE=3, HVT_MOUSE_WHEEL=4 };
enum hvt_mouse_button { HVT_BUTTON_NONE=0, HVT_BUTTON_LEFT=1, HVT_BUTTON_MIDDLE=2, HVT_BUTTON_RIGHT=3, HVT_BUTTON_WHEEL_UP=4, HVT_BUTTON_WHEEL_DOWN=5 };
enum hvt_focus { HVT_FOCUS_IN=1, HVT_FOCUS_OUT=2 };
enum hvt_modifier { HVT_SHIFT=1, HVT_ALT=2, HVT_CONTROL=4, HVT_SUPER=8, HVT_HYPER=16, HVT_META=32, HVT_CAPS_LOCK=64, HVT_NUM_LOCK=128 };
/* Copied scalar/occupancy observation, not a renderer-complete cell.
 * All scalar slots are initialized. x/y are offsets from the cluster lead;
 * x==0 && y==0 identifies the lead. Continuations resolve the same scalars.
 * width/height describe the full occupied cluster, including OSC 66 multi-cell text.
 * Caller storage survives subsequent terminal mutation. */
typedef struct hvt_cell {
    uint32_t scalars[HVT_MAXIMUM_CELL_SCALARS];
    uint8_t scalar_count, width, height, x, y;
    uint8_t reserved[3];
} hvt_cell;
/* Copied query records use stable history/screen row coordinates. A matching
 * columns/alternate-screen context is required for selection and link lookup.
 * Search is exact, case-sensitive UTF-8 within one row; concealed text is excluded.
 * cut_revision is the observation source cut; scanned_snapshots counts row cuts
 * for a live VT search. These records own no pointer or lifetime. */
enum hvt_selection_kind { HVT_SELECTION_WORD=1, HVT_SELECTION_VISUAL_ROW=2 };
typedef struct hvt_search_match {
    uint64_t cut_revision;
    int32_t row;
    uint16_t start_column, end_column, columns;
    uint8_t found, complete, alternate_screen, _reserved;
    uint32_t scanned_snapshots;
} hvt_search_match;
typedef struct hvt_selection_range {
    int32_t start_row, end_row;
    uint16_t start_column, end_column, columns;
    uint8_t found, alternate_screen, _reserved[2];
} hvt_selection_range;
typedef struct hvt_row_shape { uint16_t content_end_exclusive; uint8_t wrapped, _reserved; } hvt_row_shape;
enum hvt_interaction_flags { HVT_INTERACTION_ALTERNATE_SCROLL=1, HVT_INTERACTION_FOCUS_REPORTING=2 };
enum hvt_mouse_tracking { HVT_TRACK_OFF=0, HVT_TRACK_X10=1, HVT_TRACK_NORMAL=2, HVT_TRACK_BUTTON_EVENT=3, HVT_TRACK_ANY_EVENT=4 };
enum hvt_mouse_protocol { HVT_MOUSE_NONE_PROTOCOL=0, HVT_MOUSE_UTF8=1, HVT_MOUSE_SGR=2, HVT_MOUSE_SGR_PIXEL=3, HVT_MOUSE_URXVT=4 };
typedef struct hvt_interaction {
    uint64_t terminal_revision;
    uint32_t flags;
    uint8_t mouse_tracking, mouse_protocol, pointer_mode, _reserved;
} hvt_interaction;

/* Copied pending terminal requests. kind selects the native data union arm.
 * These are C-defined layouts, never Zig unions or Server wire metadata.
 * occurrence_id is scoped to the matching Terminal lifetime.
 * reply_required describes canonical consume refusal; pointer query_requested
 * separately permits caller policy to reply or consume. Payload copies are
 * complete-or-untouched and checked against the exact current occurrence. */
#define HVT_MAX_REQUEST_PAYLOAD_BYTES 1048576u
enum hvt_request_kind { HVT_REQUEST_NONE=0, HVT_REQUEST_CLIPBOARD=1, HVT_REQUEST_NOTIFICATION=2, HVT_REQUEST_POINTER_SHAPE=3, HVT_REQUEST_FILE_TRANSFER=4, HVT_REQUEST_DRAG_DROP=5, HVT_REQUEST_CONTAINER=6, HVT_REQUEST_COLOR_PREFERENCE=7, HVT_REQUEST_MEDIA_COPY=8, HVT_REQUEST_BELL=9, HVT_REQUEST_LEGACY_CONTROL=10, HVT_REQUEST_DCS=11, HVT_REQUEST_STRING_CONTROL=12, HVT_REQUEST_PROGRAM_STATUS=13 };
enum hvt_clipboard_operation { HVT_CLIPBOARD_SET=1, HVT_CLIPBOARD_QUERY=2, HVT_CLIPBOARD_PACKET=3 };
enum hvt_clipboard_protocol { HVT_CLIPBOARD_OSC52=1, HVT_CLIPBOARD_KITTY_5522=2 };
enum hvt_notification_kind { HVT_NOTIFICATION_MESSAGE=1, HVT_NOTIFICATION_STEAL_FOCUS=2, HVT_NOTIFICATION_REQUEST_ATTENTION=3 };
enum hvt_file_protocol { HVT_FILE_ITERM2_1337=1, HVT_FILE_KITTY_5113=2 };
enum hvt_drag_kind { HVT_DRAG_ENABLE=1, HVT_DRAG_DISABLE=2, HVT_DRAG_ACCEPT=3, HVT_DRAG_REQUEST=4, HVT_DRAG_COMPLETE=5, HVT_DRAG_QUERY=6, HVT_DRAG_CONTINUATION=7, HVT_DRAG_UNSUPPORTED=8 };
enum hvt_container_operation { HVT_CONTAINER_DEICONIFY=1, HVT_CONTAINER_ICONIFY=2, HVT_CONTAINER_MOVE=3, HVT_CONTAINER_RESIZE_PIXELS=4, HVT_CONTAINER_RAISE=5, HVT_CONTAINER_LOWER=6, HVT_CONTAINER_RESIZE_ROWS=7, HVT_CONTAINER_RESIZE_COLUMNS=8, HVT_CONTAINER_RESIZE_CELLS=9, HVT_CONTAINER_REPORT_STATE=10, HVT_CONTAINER_REPORT_POSITION=11, HVT_CONTAINER_REPORT_SCREEN_CELLS=12, HVT_CONTAINER_REPORT_ICON_TITLE=13 };
enum hvt_legacy_operation { HVT_LEGACY_TEK_POINT_PLOT=1, HVT_LEGACY_TEK_GRAPH=2, HVT_LEGACY_TEK_INCREMENTAL_PLOT=3, HVT_LEGACY_TEK_ALPHA=4, HVT_LEGACY_TEK_COPY=5, HVT_LEGACY_TEK_SPECIAL_POINT_PLOT=6, HVT_LEGACY_TEK_WRITE_THRU_SHORT_DASHED=7, HVT_LEGACY_HP_MEMORY_LOCK=8 };
enum hvt_dcs_operation { HVT_DCS_XTSETTCAP=1, HVT_DCS_DECUDK=2, HVT_DCS_DECAUPSS=3, HVT_DCS_ITERM_TMUX_HOOK=4, HVT_DCS_ITERM_SSH_HOOK=5, HVT_DCS_ITERM_TMUX_WRAP=6, HVT_DCS_KITTY_REMOTE_COMMAND=7, HVT_DCS_KITTY_OVERLAY_READY=8, HVT_DCS_KITTY_RESULT=9, HVT_DCS_KITTY_PRINT=10, HVT_DCS_KITTY_ECHO=11, HVT_DCS_KITTY_SSH=12, HVT_DCS_KITTY_ASKPASS=13, HVT_DCS_KITTY_CLONE=14, HVT_DCS_KITTY_EDIT=15 };
enum hvt_string_operation { HVT_STRING_APC=1, HVT_STRING_PM=2, HVT_STRING_SOS=3 };
/* OSC 7501: default-disabled host effect. These tags are additive to native v2.
 * PROCESS_EXITED is a reserved historical tag; process exit belongs to the host. */
enum hvt_program_status_action { HVT_PROGRAM_STATUS_NONE=0, HVT_PROGRAM_STATUS_REPORT=1, HVT_PROGRAM_STATUS_CLEAR=2, HVT_PROGRAM_STATUS_PROCESS_EXITED=3, HVT_PROGRAM_STATUS_PROMPT_STARTED=4 };
enum hvt_program_state { HVT_PROGRAM_STATE_NONE=0, HVT_PROGRAM_STATE_IDLE=1, HVT_PROGRAM_STATE_WORKING=2, HVT_PROGRAM_STATE_DONE=3, HVT_PROGRAM_STATE_BLOCKED=4, HVT_PROGRAM_STATE_ERROR=5 };
enum hvt_program_kind { HVT_PROGRAM_KIND_NONE=0, HVT_PROGRAM_KIND_PERMISSION=1, HVT_PROGRAM_KIND_QUESTION=2, HVT_PROGRAM_KIND_AUTH=3 };
enum hvt_color_preference { HVT_COLOR_DARK=1, HVT_COLOR_LIGHT=2 };
enum hvt_container_state { HVT_CONTAINER_STATE_NORMAL=1, HVT_CONTAINER_STATE_ICONIFIED=2 };
typedef struct hvt_request_clipboard {
    uint8_t operation, protocol; uint16_t _reserved; uint32_t selection_len;
} hvt_request_clipboard;
typedef struct hvt_request_notification {
    uint16_t command; uint8_t kind, _reserved;
} hvt_request_notification;
typedef struct hvt_request_pointer {
    uint64_t reset_generation;
    uint8_t alternate_screen, query_requested, _reserved[6];
} hvt_request_pointer;
typedef struct hvt_request_file { uint8_t protocol, _reserved[7]; } hvt_request_file;
typedef struct hvt_request_drag {
    uint32_t client_id, operation, index;
    uint8_t kind, command, more, remote, has_client_id, has_operation, has_index, _reserved;
} hvt_request_drag;
typedef struct hvt_request_container {
    uint8_t operation, _reserved[3];
    uint32_t x, y, width, height, rows, columns;
} hvt_request_container;
typedef struct hvt_request_media { uint16_t parameter; uint8_t is_private, _reserved; } hvt_request_media;
typedef struct hvt_request_legacy { uint8_t operation, _reserved[7]; } hvt_request_legacy;
typedef struct hvt_request_dcs { uint8_t operation, _reserved[7]; } hvt_request_dcs;
typedef struct hvt_request_string { uint8_t operation, _reserved[7]; } hvt_request_string;
/* Native status fields describe the exact copied OSC body, not a second
 * parse/retained message. id/title/msg offsets and lengths index the bytes
 * returned by hvt_copy_request_payload for the same occurrence_id. App is
 * a validated ASCII name, title/msg are base64 encoded; UTF-8 decoding and
 * presentation policy remain with the native caller. Absent title/msg have
 * zero offset and length; present empty text has a nonzero offset and zero
 * length (the offset may equal payload_len).
 * PROMPT_STARTED is an ordered OSC 133 A lifecycle event with empty payload.
 * No pointer survives consume/reset; old queued reset_generation is retained.
 * This arm fits the original 32-byte v2 union without changing its layout. */
typedef struct hvt_request_program_status {
    uint64_t reset_generation;
    uint16_t id_offset, id_len, title_offset, title_len, msg_offset, msg_len, app_offset, app_len;
    uint8_t action, state, kind, progress, has_progress, reserved[3];
} hvt_request_program_status;
typedef union hvt_request_data {
    hvt_request_clipboard clipboard;
    hvt_request_notification notification;
    hvt_request_pointer pointer_shape;
    hvt_request_file file_transfer;
    hvt_request_drag drag_drop;
    hvt_request_container container;
    hvt_request_media media_copy;
    hvt_request_legacy legacy_control;
    hvt_request_dcs dcs;
    hvt_request_string string_control;
    hvt_request_program_status program_status;
} hvt_request_data;
typedef struct hvt_request {
    uint64_t occurrence_id, terminal_revision;
    uint32_t payload_len;
    uint8_t kind, reply_required; uint16_t _reserved;
    hvt_request_data data;
} hvt_request;

#ifdef __cplusplus
extern "C" {
#endif
/* Standalone VT native owner contract.
 * Callers supply valid aligned storage for every advertised logical extent.
 * Fixed results/counts and owner slots must be disjoint from other argument storage.
 * Length/ceiling, address-addition and required-capacity admission precedes slices.
 * Null byte pointers are allowed only for zero logical input/copy extents.
 * All reserved input fields must be zero; every reserved output is zero.
 * Buffers remain untouched on failure; only fixed records/counts are initialized. */
#define HVT_MAX_SCREEN_CELLS 1048576u
#define HVT_MAX_INPUT_BYTES 65536u
#define HVT_INPUT_BUFFER_BYTES 512u
#define HVT_PASTE_EXTRA_BYTES 12u
#define HVT_MAX_COPY_BYTES 1048576u
/* Copied graphics is independent of Render and Server encoding. */
#define HVT_MAX_IMAGES 256u
#define HVT_MAX_IMAGE_PLACEMENTS 16384u
#define HVT_MAX_IMAGE_DIMENSION 4096u
#define HVT_MAX_IMAGE_BYTES 16777216u
#define HVT_MAX_IMAGE_STORAGE_BYTES 67108864u
typedef struct hvt_image {
    uint64_t generation;
    uint32_t image_id, width, height, byte_count;
} hvt_image;
typedef struct hvt_image_placement {
    uint64_t generation;
    uint32_t image_id, source_x, source_y, source_width, source_height;
    /* Drawn pixel offset from row/column anchor, including fit padding. */
    uint32_t cell_x, cell_y, pixel_width, pixel_height;
    int32_t z;
    uint16_t row, column;
    uint32_t reserved;
} hvt_image_placement;
typedef struct hvt_graphics {
    uint64_t terminal_revision, graphics_revision, content_revision;
    uint32_t image_count, placement_count, history_offset, cell_width, cell_height;
    uint16_t rows, columns;
    uint8_t alternate_screen, reserved[7];
} hvt_graphics;
/* Immutable logical-output snapshots own their copied bytes and loss records.
 * DATA preserves canonical primary output even while alternate screen is active.
 * max_entries counts text AND loss entries; line_count counts text entries only.
 * max_bytes (1..HVT_MAX_COPY_BYTES) bounds text+open line, not the loss array.
 * Non-DATA kinds retain only reported_id; every other field is zero/null. */
enum hvt_output_kind {
    HVT_OUTPUT_DATA=1, HVT_OUTPUT_CURSOR_STALE=2, HVT_OUTPUT_CURSOR_AHEAD=3,
    HVT_OUTPUT_LINE_TOO_LONG=4, HVT_OUTPUT_OPEN_LINE_TOO_LONG=5
};
enum hvt_output_loss_reason { HVT_OUTPUT_LOSS_LINE_TOO_LONG=1 };
typedef struct hvt_output hvt_output;
typedef struct hvt_output_loss {
    uint64_t id, byte_count;
    uint8_t reason, reserved[7];
} hvt_output_loss;
typedef struct hvt_output_view {
    const uint8_t *text; size_t text_len;
    const uint8_t *open_line; size_t open_line_len;
    const hvt_output_loss *losses; size_t loss_count;
    uint64_t terminal_revision, oldest, cursor, newest, reported_id;
    uint16_t line_count;
    uint8_t kind, more, open_line_omitted, reserved[3];
} hvt_output_view;
enum hvt_status {
    HVT_OK=0, HVT_INVALID_ARGUMENT=1, HVT_VERSION_MISMATCH=2,
    HVT_OUT_OF_MEMORY=3, HVT_RESOURCE_LIMIT=4, HVT_BUFFER_TOO_SMALL=5,
    HVT_STALE_REQUEST=6, HVT_REPLY_REQUIRED=7, HVT_CONTEXT_CHANGED=8,
    HVT_REQUEST_MISMATCH=9, HVT_INTERNAL=10, /* reserved; not a canonical error catch-all */
    HVT_BUSY=11
};
enum hvt_input_block {
    HVT_INPUT_READY=0, HVT_INPUT_OUT_OF_MEMORY=1, HVT_INPUT_SCALAR_CAPACITY=2,
    HVT_INPUT_HISTORY_CAPACITY=3, HVT_INPUT_REPLY_LIMIT=4
};
enum hvt_mutation {
    HVT_MUTATION_CURSOR=1, HVT_MUTATION_TEXT=2, HVT_MUTATION_VIEWPORT=4,
    HVT_MUTATION_IMAGES=8, HVT_MUTATION_MODE=16, HVT_MUTATION_TITLE=32,
    HVT_MUTATION_ICON=64, HVT_MUTATION_HISTORY_LOSS=128
};
typedef struct hvt_terminal hvt_terminal;
#define HVT_MAX_OBSERVATION_REFERENCES 1024u
typedef struct hvt_observation hvt_observation;
typedef struct hvt_config {
    uint16_t rows, columns, history_rows, reserved;
    uint32_t cell_width, cell_height;
} hvt_config;
typedef struct hvt_state {
    uint64_t terminal_revision, content_revision;
    uint32_t history_row_base, history_count, history_offset, cell_width, cell_height;
    uint16_t rows, columns, cursor_row, cursor_column;
    uint8_t alternate_screen, cursor_visible, synchronized_output, reserved;
} hvt_state;
typedef struct hvt_feed_progress {
    uint64_t terminal_revision, content_revision;
    size_t consumed;
    uint32_t mutations;
    uint8_t synchronized_ended, trailing_effect, held, reserved;
    uint8_t input_block, reserved_input[7];
} hvt_feed_progress;
typedef struct hvt_animation {
    uint32_t next_ms;
    uint8_t changed, deadline_present, reserved[2];
} hvt_animation;

/* One serialized caller per owner; no thread, transport, process, scheduler or clock.
 * All fixed outputs/counts are initialized before later validation.
 * Ordinary query buffers/records are caller-owned copies. Optional hvt_observation
 * grants only retired-safe, synchronous module composition and owns no VT state.
 * Copying a handle creates no owner. Release once after all calls finish.
 * Constructor requires a null slot and publishes only complete state.
 * Rows/columns nonzero, rows*columns<=MAX_SCREEN_CELLS, config reserved=0.
 * Create cell dimensions are both zero (initially unknown) or both nonzero.
 * Release accepts both NULL slot pointer and NULL contained owner as no-ops. */
uint32_t hvt_abi_version(void);

/* An optional-native read capability: no C-readable VT data or mutation.
 * Source owner and one reference per successful open retain a small wrapper.
 * It never keeps terminal state alive or blocks source destruction.
 * Open requires matching version and a null out slot, preserves it on failure,
 * performs lazy allocation/reference admission and changes no VT revision.
 * All calls on source owner serialize with capture and source destruction.
 * Every reference must release once; copying a pointer adds no reference.
 * After source destruction it is safe to release; reads report a closed source
 * without touching freed VT. A new VT cannot revive the old capability.
 * Output slot/handle storage and all other input/result ranges are disjoint. */
uint32_t hvt_observation_open(uint32_t version, hvt_terminal *, hvt_observation **out);
/* Clears a caller reference, including a closed-source capability.
 * NULL slot/value are successful no-ops. Serializes with use of that reference;
 * independent retained references may release concurrently. */
uint32_t hvt_observation_release(hvt_observation **owner);


uint32_t hvt_create(uint32_t version, const hvt_config *, hvt_terminal **out);
void hvt_release(hvt_terminal **);
uint32_t hvt_observe(const hvt_terminal *, uint32_t history_offset, hvt_state *);

/* One serialized observation cut: ALL retained images in canonical order, and
 * only visible physical/Unicode-placeholder placements, densely filtered.
 * history_offset is clamped; zero cell dimensions mean unknown.
 * content_revision is graphics image-content identity, not VT contentSequence.
 * RGBA8 image bytes are tightly packed; byte_count == width*height*4.
 * Both arrays and fixed output must be disjoint. Capacities above their named
 * ceilings are rejected. Null arrays require zero capacity.
 * BUFFER_TOO_SMALL returns the coherent manifest and required counts without
 * writing either array. Other failures zero the fixed record. Unused tails
 * remain untouched. No terminal borrow or allocation escapes this call. */
uint32_t hvt_copy_graphics(const hvt_terminal *, uint32_t history_offset,
    hvt_image *, size_t image_capacity,
    hvt_image_placement *, size_t placement_capacity, hvt_graphics *);
/* Copy exact current image bytes for a manifest from THIS live owner. Caller
 * serializes mutation across calls or retries a fresh manifest on CONTEXT_CHANGED.
 * The guard rejects ANY intervening terminal mutation, including unrelated text.
 * Zero id/generation is invalid. Missing/replaced identity is CONTEXT_CHANGED.
 * BUFFER_TOO_SMALL alone reports required bytes; other failures zero the count.
 * Capacity is bounded by HVT_MAX_IMAGE_BYTES. Copies survive source destruction;
 * no shared snapshot cache, locking or automatic retry is supplied. */
uint32_t hvt_copy_image_pixels(const hvt_terminal *, uint64_t terminal_revision,
    uint32_t image_id, uint64_t image_generation, uint8_t *, size_t capacity, size_t *required);

/* Source mutation/destruction and open serialize externally. Version is checked
 * first; out requires a null slot and publishes only a complete immutable result.
 * Canonical cursor/retention/size outcomes are successful query kinds, not ABI
 * errors: reported_id is oldest/newest/line id/0 respectively. DATA has id=0.
 * No source, Reader or worker is retained. Existing result owners
 * survive source mutation/destruction; creating one never changes VT state. */
uint32_t hvt_output_open(uint32_t version, const hvt_terminal *, uint64_t cursor,
    uint16_t max_entries, size_t max_bytes, hvt_output **out);
/* Result-owned immutable spans, no NUL terminator promise. Empty spans are null.
 * Borrowed pointers last only until result release; no read/use may race release.
 * DATA.more concerns further finalized entries; open_line_omitted is independent.
 * Read is allocation-free and zeros its fixed output on invalid-null failure. */
uint32_t hvt_output_read(const hvt_output *, hvt_output_view *);
/* End all reads/borrows first. Both null forms are no-ops; clears slot before free.
 * Keep all originating matching-build libraries loaded through result release. */
void hvt_output_release(hvt_output **);


/* Feed one canonical service-boundary prefix, input<=MAX_INPUT_BYTES.
 * On OK, consumed is exact; continue at that offset. If input_block is nonzero,
 * decoded work is retained but not fully applied (including scalar, REP,
 * OSC 66 clusters, explicit LF/NEL, ordinary graphic-wrap history admission,
 * OSC 5522 body growth or completed packet retention, or a completed Kitty
 * graphics APC awaiting reply headroom).
 * Do not mutate geometry or replay consumed bytes. For HVT_INPUT_REPLY_LIMIT,
 * drain retained replies; otherwise release memory pressure. Call hvt_feed
 * again with the unconsumed suffix (or NULL,0 if none). A still-blocked retry
 * consumes zero bytes. A resumed reply or clipboard request can also end
 * the prefix with zero newly consumed bytes. Service that output before
 * continuing. Retry on progress/backoff, never busy-spin. A capacity
 * block is a bound, not a transient allocation failure. Explicit hvt_reset
 * discards the pending input. Non-joining graphic/REP placement beginning at the
 * bottom margin retries its scroll, including multicell escape and presentation
 * widening. A chained graphic case from above and single-row OSC 66 wraps are
 * covered, as are CSI scroll-up and multi-row OSC 66 under primary
 * top-anchored full-width history. Other chained paths remain unqualified.
 * Replies, requests and synchronized release
 * can also end the prefix. Time is caller-supplied monotonic nanoseconds.
 * Other failures still report invalid progress after possible partial mutation. */
uint32_t hvt_feed(hvt_terminal *, const uint8_t *, size_t length,
    uint64_t timestamp_ns, hvt_feed_progress *);
/* Resize returns HVT_BUSY while decoded input is retained and is atomic on failure;
 * history capacity is fixed by construction.
 * A zero cell pair preserves current known-or-unknown pixels. A nonzero pair
 * replaces pixels atomically with topology/replies; mixed zero pair is invalid. */
uint32_t hvt_resize(hvt_terminal *, uint16_t rows, uint16_t columns,
    uint32_t cell_width, uint32_t cell_height);
/* Apply canonical RIS and advance semantic/content identity exactly once.
 * Preserve dimensions, retained history, cell pixels and allocations, previously
 * queued reply bytes and retained requests. This is not constructor state or
 * a fresh byte stream; caller still services retained work explicitly. */
uint32_t hvt_reset(hvt_terminal *);
uint32_t hvt_service_animations(hvt_terminal *, uint64_t timestamp_ns, hvt_animation *);

/* Preflight capacity before encoding, including stateful locator/mouse effects.
 * Key/mouse/focus require INPUT_BUFFER_BYTES; paste requires length+PASTE_EXTRA_BYTES,
 * even when current mode needs fewer bytes. These are capacity bounds, not size queries.
 * Success writes only actual bytes. Failure writes no bytes and written=0.
 * Tags/booleans must be defined. buttons_down bits 0/1/2 mean left/middle/right;
 * bits 3..7 are invalid. Every modifier bit is defined. When pixels_present=0,
 * pixel_x/y are ignored. Paste input and required output prefix must be disjoint.
 * Canonical locator allocation/reply failure may retain latest pointer facts;
 * facade capacity/metadata rejection occurs before that operation.
 * No pointer into input/output is retained. Plain committed bytes need no encoding. */
uint32_t hvt_encode_named_key(hvt_terminal *, uint8_t key, uint8_t action, uint8_t mods,
    uint8_t *out, size_t capacity, size_t *written);
uint32_t hvt_encode_unicode_key(hvt_terminal *, uint32_t scalar, uint8_t action, uint8_t mods,
    uint8_t *out, size_t capacity, size_t *written);
uint32_t hvt_encode_mouse(hvt_terminal *, uint8_t kind, uint8_t button, uint8_t mods,
    uint8_t buttons_down, int32_t row, uint16_t column, uint8_t pixels_present,
    uint32_t pixel_x, uint32_t pixel_y, uint8_t *out, size_t capacity, size_t *written);
uint32_t hvt_encode_focus(hvt_terminal *, uint8_t focus, uint8_t *out,
    size_t capacity, size_t *written);
uint32_t hvt_encode_paste(hvt_terminal *, const uint8_t *, size_t length,
    uint8_t *out, size_t capacity, size_t *written);

/* Complete-or-untouched reply copy reports exact required bytes.
 * Explicit consume advances only the prefix successfully written externally.
 * Invalid consume count preserves queue; count zero is a no-op. */
uint32_t hvt_copy_replies(const hvt_terminal *, uint8_t *, size_t capacity, size_t *required);
uint32_t hvt_consume_replies(hvt_terminal *, size_t count);

/* Native copied VT queries; snapshots are synchronous copies, not a C view owner.
 * Search follows native VT bounded retained-history semantics; exact row-local
 * UTF-8 matching excludes concealed content, never joins soft wraps.
 * Search result complete/cut_revision/scanned_snapshots retain existing VT semantics.
 * Selection/link coordinates are stable with explicit columns/bank context.
 * All one-byte boolean input parameters are strictly 0 or 1. Byte copy capacities<=MAX_COPY_BYTES.
 * Selection shortage writes nothing, written=0; exact required length is not promised.
 * Hyperlink reports exact required bytes; no link is required=0.
 * Row-shape shortage writes nothing and reports exact required rows;
 * oversized arrays write only the advertised rows, preserving trailing storage.
 * Copied records/bytes survive all later terminal mutation and destruction. */
uint32_t hvt_copy_cell(const hvt_terminal *, uint32_t history_offset,
    uint16_t row, uint16_t column, hvt_cell *);
uint32_t hvt_search(const hvt_terminal *, const uint8_t *, size_t length,
    uint8_t reverse, uint8_t origin_present, int32_t row, uint16_t column, hvt_search_match *);
uint32_t hvt_expand_selection(const hvt_terminal *, uint8_t kind, uint32_t history_offset,
    int32_t row, uint16_t column, uint16_t expected_columns, uint8_t alternate, hvt_selection_range *);
uint32_t hvt_copy_selection(const hvt_terminal *, int32_t start_row, uint16_t start_column,
    int32_t end_row, uint16_t end_column, uint16_t expected_columns, uint8_t alternate,
    uint8_t *, size_t capacity, size_t *written);
uint32_t hvt_copy_hyperlink(const hvt_terminal *, uint32_t history_offset,
    int32_t row, uint16_t column, uint16_t expected_columns, uint8_t alternate,
    uint8_t *, size_t capacity, size_t *required);
uint32_t hvt_copy_row_shapes(const hvt_terminal *, uint32_t history_offset,
    hvt_row_shape *, size_t capacity, size_t *required);
uint32_t hvt_get_interaction(const hvt_terminal *, hvt_interaction *);

/* Exact FIFO-head request access and canonical named replies. No implicit host policy.
 * Reply bodies<=MAX_INPUT_BYTES; canonical reply/pointer/title limits also apply.
 * Payload copy is complete-or-untouched with exact required<=MAX_REQUEST_PAYLOAD_BYTES.
 * IDs are scoped to one terminal lifetime; stale/type/required-reply rejection preserves head.
 * Pointer query_requested remains distinct from canonical reply_required. */
/* Enabled must be 0 or 1. Enabling explicitly opts the VT owner into OSC
 * 7501 capability replies and typed status/prompt events; the default is disabled.
 * Disabling affects future input, not pending exact-head requests. A host
 * must still apply policy and consume already queued status events. */
uint32_t hvt_set_program_status_consumer(hvt_terminal *, uint8_t enabled);
uint32_t hvt_request_head(const hvt_terminal *, hvt_request *);
uint32_t hvt_copy_request_payload(const hvt_terminal *, uint64_t id,
    uint8_t *, size_t capacity, size_t *required);
uint32_t hvt_consume_request(hvt_terminal *, uint64_t id);
uint32_t hvt_reply_clipboard(hvt_terminal *, uint64_t id, const uint8_t *, size_t length);

/* Typed OSC 5522 (additive to v2). The caller owns permission, provider data,
 * clock, gesture and transport order. Exact-head mismatches return REQUEST_MISMATCH,
 * stale IDs return STALE_REQUEST. Failed reply admission retains the request/cursor;
 * a started read or owned write cannot be retired via generic consume. */
#define HVT_KITTY_PACKET_BYTES 8192u
#define HVT_KITTY_CHUNK_BYTES 4096u
#define HVT_KITTY_SNAPSHOT_BYTES 12288u
#define HVT_KITTY_STREAM_WINDOW 65536u
#define HVT_KITTY_WRITE_BYTES 67108864u
/* A conservative descriptor ceiling for a single bounded decoded request. */
#define HVT_KITTY_NAMES 4096u
#define HVT_KITTY_PASSWORD_BYTES 32u
enum hvt_kitty_location { HVT_KITTY_CLIPBOARD=1, HVT_KITTY_PRIMARY=2 };
enum hvt_kitty_status { HVT_KITTY_DONE=1, HVT_KITTY_EIO=2, HVT_KITTY_EINVAL=3, HVT_KITTY_ENOSYS=4, HVT_KITTY_EPERM=5, HVT_KITTY_EBUSY=6, HVT_KITTY_EFBIG=7 };
enum hvt_kitty_write_progress { HVT_KITTY_IGNORED=1, HVT_KITTY_STAGED=2, HVT_KITTY_READY=3, HVT_KITTY_ABORTED=4 };
typedef struct hvt_kitty_span { const uint8_t *bytes; size_t length; } hvt_kitty_span;
typedef struct hvt_kitty_representation { hvt_kitty_span mime, data; } hvt_kitty_representation;
typedef struct hvt_kitty_read_info {
    uint32_t routing_bytes;
    uint8_t location, fits_snapshot, password_present, reserved;
    uint8_t password_digest[32];
} hvt_kitty_read_info;
typedef struct hvt_kitty_write_info {
    size_t unique_bytes, count;
    uint8_t location, reserved[7];
} hvt_kitty_write_info;
typedef struct hvt_kitty_write_data hvt_kitty_write_data;
typedef struct hvt_kitty_read_stream hvt_kitty_read_stream;

/* Inspection copies the complete decoded MIME list; on shortage only required
 * is set. Digest is SHA-256 of a nonempty password with a validated nonempty
 * name, not an authorization token. No raw password is returned. */
uint32_t hvt_kitty_read_inspect(const hvt_terminal *, uint64_t id, hvt_kitty_read_info *, uint8_t *, size_t capacity, size_t *required);
uint32_t hvt_kitty_write_inspect(const hvt_terminal *, uint64_t id, uint8_t *location);
uint32_t hvt_kitty_decline(hvt_terminal *, uint64_t id);
uint32_t hvt_kitty_read_begin(hvt_terminal *, uint64_t id, uint8_t location);
uint32_t hvt_kitty_read_data(hvt_terminal *, uint64_t id, const hvt_kitty_representation *, uint8_t last);
uint32_t hvt_kitty_read_list(hvt_terminal *, uint64_t id, const hvt_kitty_span *names, size_t count, uint8_t last);
/* DONE completes an opened read; ENOSYS/EPERM/EBUSY refuse before OK. */
uint32_t hvt_kitty_read_status(hvt_terminal *, uint64_t id, uint8_t status);
/* Atomic complete responses; representations match every requested MIME in order.
 * Empty data slots mean absent/empty types. No caller storage survives a call. */
uint32_t hvt_kitty_read_inventory(hvt_terminal *, uint64_t id, uint8_t location, const hvt_kitty_span *names, size_t count);
uint32_t hvt_kitty_read_snapshot(hvt_terminal *, uint64_t id, uint8_t location, const hvt_kitty_representation *items, size_t count);
/* Irreversibly admit a detached reply after earlier VT replies drain. Open copies
 * descriptor records, NOT payloads. Keep all MIME/data bytes immutable, valid
 * and disjoint from output windows until release, even after source destruction.
 * The caller serializes this stream before later replies/input. The aggregate
 * canonical detached payload limit is UINT32_MAX; no host-policy limit here.
 * Open requires matching version and a null slot; failure preserves both.
 * Fill requires a full STREAM_WINDOW until DONE, returns a whole-packet prefix
 * and remaining encoded bytes. Completed fill is a zero-byte success.
 * No allocation or provider access in fill; release accepts both null forms. */
uint32_t hvt_kitty_stream_open(uint32_t version, hvt_terminal *, uint64_t id, uint8_t location, const hvt_kitty_representation *items, size_t count, hvt_kitty_read_stream **out);
uint32_t hvt_kitty_stream_fill(hvt_kitty_read_stream *, uint8_t *, size_t capacity, size_t *written, size_t *remaining);
void hvt_kitty_stream_release(hvt_kitty_read_stream **);

uint32_t hvt_kitty_write_begin(hvt_terminal *, uint64_t id, uint8_t location);
uint32_t hvt_kitty_write_stage(hvt_terminal *, uint64_t id, uint8_t *progress);
uint32_t hvt_kitty_write_prepared(const hvt_terminal *, uint64_t id, hvt_kitty_write_info *);
/* Move completed ownership once. A null out slot is required; no DONE is
 * emitted by take. Result borrows survive source reset/destruction and end
 * at release. Alias entries share their exact data address; no payload copy.
 * Use prepared for pre-move metadata, entry for immutable moved data. */
uint32_t hvt_kitty_write_take(uint32_t version, hvt_terminal *, uint64_t id, hvt_kitty_write_data **out);
uint32_t hvt_kitty_write_info_read(const hvt_kitty_write_data *, hvt_kitty_write_info *);
uint32_t hvt_kitty_write_entry(const hvt_kitty_write_data *, size_t index, hvt_kitty_representation *);
void hvt_kitty_write_release(hvt_kitty_write_data **);
/* DONE requires a preceding take; failure statuses do not. Reject applies
 * to a valid start; abort retires staging without consuming an unrelated head.
 * If abort hits reply pressure its first failure status is retained for retry.
 * Abandon retires staging on transport loss, without fabricating a reply. */
uint32_t hvt_kitty_write_ack(hvt_terminal *, uint64_t id, uint8_t status);
uint32_t hvt_kitty_write_reject(hvt_terminal *, uint64_t id, uint8_t status);
uint32_t hvt_kitty_write_abort(hvt_terminal *, uint8_t status, uint8_t *aborted);
uint32_t hvt_kitty_write_abandon(hvt_terminal *);

/* Explicit mode-5522 consuming-host opt-in. Generation zero means inactive.
 * Generation fences disable/restore/reset; the caller still binds the actual
 * gesture and offer and owns one-use permission. Encode is pure input framing,
 * not a grant. Password must be exactly 32 UTF-8 bytes. On short output only
 * required is set; the caller must erase credential-bearing output when done. */
uint32_t hvt_set_paste_event_consumer(hvt_terminal *, uint8_t enabled);
/* The caller also binds pending consent to this canonical reset epoch. */
uint32_t hvt_reset_generation(const hvt_terminal *, uint64_t *generation);
uint32_t hvt_paste_event_generation(const hvt_terminal *, uint64_t *generation);
uint32_t hvt_encode_kitty_paste(const hvt_terminal *, uint64_t generation, uint8_t location, const hvt_kitty_span *names, size_t count, const uint8_t *password, size_t password_len, uint8_t *, size_t capacity, size_t *required);

uint32_t hvt_reply_pointer_shape(hvt_terminal *, uint64_t id, const uint8_t *, size_t length);
uint32_t hvt_reply_color_preference(hvt_terminal *, uint64_t id, uint8_t preference);
uint32_t hvt_reply_container_state(hvt_terminal *, uint64_t id, uint8_t state);
uint32_t hvt_reply_container_position(hvt_terminal *, uint64_t id, uint32_t x, uint32_t y);
uint32_t hvt_reply_container_screen_cells(hvt_terminal *, uint64_t id, uint32_t rows, uint32_t columns);
uint32_t hvt_reply_container_icon_title(hvt_terminal *, uint64_t id, const uint8_t *, size_t length);
uint32_t hvt_decline_container(hvt_terminal *, uint64_t id);

#ifdef __cplusplus
}
#endif
#endif
