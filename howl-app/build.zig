const std = @import("std");
const vt_build = @import("howl_vt");
const wattle_build = @import("wattle");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const host = b.option(enum { sdl, wattle }, "host", "Select the graphical host (Wattle is opt-in during migration)") orelse .sdl;
    const optimize = b.standardOptimizeOption(.{});
    const renderer_selection = b.option(enum { cpu, compute }, "renderer", "Select Wattle Local CPU or opt-in Vulkan compute window") orelse .cpu;
    const gpu_window = renderer_selection == .compute;
    if (gpu_window and host != .wattle) {
        std.log.err("Vulkan compute window requires -Dhost=wattle", .{});
        std.process.exit(1);
    }
    const gpu_proof = b.option(bool, "gpu-pane-proof", "Execute the opt-in real Vulkan compute pane proof") orelse false;
    const static_gui = b.option(bool, "static-gui", "Build pinned SDL3/SDL3_ttf and FreeType/HarfBuzz statically (native Linux)") orelse false;
    const bundled_sdl = if (static_gui) b.dependency("sdl3", .{}) else null;
    const bundled_ttf = if (static_gui) b.dependency("sdl3_ttf", .{}) else null;
    const headers = b.addWriteFiles();
    const header = headers.add("desktop.h",
        \\#include <SDL3/SDL.h>
        \\#include <SDL3_ttf/SDL_ttf.h>
        \\#include <fontconfig/fontconfig.h>
        \\#include <sys/eventfd.h>
        \\#include <poll.h>
        \\#include <unistd.h>
        \\#include <errno.h>
    );
    const translation = b.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize });
    // Keep the C API and linked archive at the same pinned SDL revisions.
    if (bundled_sdl) |sdl| translation.addIncludePath(sdl.path("include"));
    if (bundled_ttf) |ttf| translation.addIncludePath(ttf.path("include"));
    const pty = b.dependency("howl_pty", .{ .target = target, .optimize = optimize });
    const vt = b.dependency("howl_vt", .{ .target = target, .optimize = optimize });
    const text = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"ui"}), .@"text-line-layout" = false, .@"renderer-backends" = @as(enum { cpu, vulkan_raster, all }, if (gpu_proof or gpu_window) .all else .cpu), .@"vulkan-wsi" = gpu_window, .@"text-bundled" = static_gui });
    const test_step = b.step("test", "Run application ownership and behavior proofs");
    const canonical = vt.module("howl_vt");
    const unicode = canonical.import_table.get("wattle_unicode").?;
    const scalar_editor = text.module("wattle_ui_editor");
    std.debug.assert(!text.builder.modules.contains("wattle_unicode"));
    std.debug.assert(!text.builder.modules.contains("wattle_text_line"));
    const editing = wattle_build.ui_build.addGraphemeEditing(b, text.path("wattle-ui"), target, optimize, scalar_editor, unicode, test_step);
    std.debug.assert(editing.grapheme.import_table.get("wattle_unicode").? == unicode);
    std.debug.assert(editing.composition.import_table.get("wattle_unicode").? == unicode);
    std.debug.assert(editing.grapheme.import_table.get("wattle_ui_editor").? == scalar_editor);
    std.debug.assert(editing.composition.import_table.get("wattle_ui_editor").? == scalar_editor);
    const direct_output = vt_build.addOutputModules(b, vt.path("."), target, optimize, vt.module("howl_vt"), text.module("wattle_text"), vt.module("howl_vt_output_commands"), vt.module("howl_vt_output_limits"));
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const font_header = headers.add("fontconfig.h", "#include <fontconfig/fontconfig.h>\n");
    const font_translation = b.addTranslateC(.{ .root_source_file = font_header, .target = target, .optimize = optimize });
    const font_module = font_translation.createModule();
    font_module.linkSystemLibrary("fontconfig", .{});
    root.addImport("fontconfig", font_module);
    // Read-only profile discovery needs only this POSIX ABI, not SDL.
    const match_header = headers.add("discovery-match.h", "#include <fnmatch.h>\n");
    const match_translation = b.addTranslateC(.{ .root_source_file = match_header, .target = target, .optimize = optimize });
    root.addImport("discovery_match", match_translation.createModule());
    root.addImport("desktop", translation.createModule());
    root.addImport("howl_pty", pty.module("howl_pty"));
    root.addImport("howl_vt", vt.module("howl_vt"));
    root.addImport("wattle_text", text.module("wattle_text"));
    root.addImport("wattle_ui_editor", scalar_editor);
    root.addImport("wattle_ui_grapheme_editor", editing.grapheme);
    root.addImport("wattle_ui_composition", editing.composition);
    root.addImport("howl_vt_output", direct_output.owner);
    root.addImport("output_state", direct_output.owner.import_table.get("output_state").?);
    root.addImport("howl_vt_output_commands", vt.module("howl_vt_output_commands"));
    root.addImport("howl_vt_output_limits", vt.module("howl_vt_output_limits"));
    root.addImport("test_fonts", text.module("wattle_text_test_fonts"));
    if (static_gui) {
        if (target.result.os.tag != .linux or target.result.cpu.arch != b.graph.host.result.cpu.arch or target.result.abi != b.graph.host.result.abi)
            // zig-audit: acknowledge panic
            // reason: Reject unsupported targets before linking host-native SDL objects against an incompatible architecture or ABI.
            @panic("static-gui currently supports native-architecture and ABI Linux only");
        const sdl = bundled_sdl.?;
        const ttf = bundled_ttf.?;
        const build_sdl = b.addSystemCommand(&.{"bash"});
        build_sdl.addFileArg(b.path("build-support/static-sdl.sh"));
        build_sdl.addDirectoryArg(sdl.path("."));
        build_sdl.addDirectoryArg(ttf.path("."));
        const output = build_sdl.addOutputDirectoryArg("sdl-static");
        root.addObjectFile(output.path(b, "ttf/libSDL3_ttf.a"));
        root.addObjectFile(output.path(b, "sdl/libSDL3.a"));
    } else {
        root.linkSystemLibrary("SDL3", .{});
        root.linkSystemLibrary("SDL3_ttf", .{});
    }
    root.linkSystemLibrary("fontconfig", .{});
    // Zig 0.17.0-dev.1980+e78ea8f2c: selfhost codegen inflated publication CPU.
    // Use LLVM for this desktop artifact and its proofs; keep the selfhost linker.
    const app = b.addExecutable(.{ .name = "howl-app", .root_module = root, .use_llvm = true, .use_lld = false });

    const tests = b.addTest(.{ .name = "howl-app", .root_module = root, .use_llvm = true, .use_lld = false });
    // Independent PTY/VT + Text output proof uses the same module identities
    // as the terminal worker, without creating an SDL app or second owner.
    const output_proof = b.createModule(.{ .root_source_file = b.path("src/terminal_output_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    output_proof.addImport("howl_vt", vt.module("howl_vt"));
    output_proof.addImport("howl_pty", pty.module("howl_pty"));
    output_proof.addImport("howl_vt_output", direct_output.owner);
    output_proof.addImport("output_state", direct_output.owner.import_table.get("output_state").?);
    output_proof.addImport("test_fonts", text.module("wattle_text_test_fonts"));
    const output_tests = b.addTest(.{ .name = "howl-app-direct-output-ownership", .root_module = output_proof, .use_llvm = true, .use_lld = false });
    // Compile and execute the entire worker's owned proofs independently
    // of the incumbent SDL host, with the same VT/Text module objects.
    const worker_proof = b.createModule(.{ .root_source_file = b.path("src/terminal.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "test_fonts" }) |name|
        worker_proof.addImport(name, root.import_table.get(name).?);
    const worker_tests = b.addTest(.{ .name = "howl-worker", .root_module = worker_proof, .use_llvm = true, .use_lld = false });
    const worker_run = b.addRunArtifact(worker_tests);
    b.step("test:worker", "Prove the exact terminal worker without a GUI library").dependOn(&worker_run.step);
    test_step.dependOn(&worker_run.step);
    // The exact common keyboard and shortcut owner requires no
    // desktop binding. Its transitive worker proofs use the same modules.
    const input_proof = b.createModule(.{ .root_source_file = b.path("src/input.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "test_fonts" }) |name|
        input_proof.addImport(name, root.import_table.get(name).?);
    const input_tests = b.addTest(.{ .name = "howl-input", .root_module = input_proof, .use_llvm = true, .use_lld = false });
    const input_run = b.addRunArtifact(input_tests);
    b.step("test:input", "Prove shared key routing and shortcut ownership without a GUI library").dependOn(&input_run.step);
    test_step.dependOn(&input_run.step);
    // Select the Wattle input adapter only in its independent proof graph.
    // The installed incumbent SDL executable acquires no Window dependency.
    const window = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"window"}), .@"window-backends" = .libwayland, .@"window-input" = true });
    const wattle_input_proof = b.createModule(.{ .root_source_file = b.path("src/wattle_input.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "test_fonts", "wattle_ui_editor", "wattle_ui_grapheme_editor" }) |name|
        wattle_input_proof.addImport(name, root.import_table.get(name).?);
    wattle_input_proof.addImport("wattle_window", window.module("wattle_window_libwayland"));
    const wattle_input_tests = b.addTest(.{ .name = "howl-wattle-input", .root_module = wattle_input_proof, .use_llvm = true, .use_lld = false });
    const wattle_input_run = b.addRunArtifact(wattle_input_tests);
    b.step("test:wattle-input", "Prove actual Wattle facts at the shared keyboard boundary").dependOn(&wattle_input_run.step);
    test_step.dependOn(&wattle_input_run.step);
    const render = text;
    const pane_proof = b.createModule(.{ .root_source_file = b.path("src/wattle_canvas.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "test_fonts", "wattle_text" }) |name|
        pane_proof.addImport(name, root.import_table.get(name).?);
    pane_proof.addImport("wattle_render", render.module("wattle_render"));
    const pane_selection = b.addOptions();
    pane_selection.addOption(bool, "gpu", gpu_proof);
    pane_proof.addOptions("pane_selection", pane_selection);
    if (gpu_proof) pane_proof.addImport("wattle_render_vulkan_frame", render.module("wattle_render_vulkan_frame"));
    const pane_tests = b.addTest(.{ .name = "howl-wattle-pane", .root_module = pane_proof, .use_llvm = true, .use_lld = false });
    const pane_run = b.addRunArtifact(pane_tests);
    b.step("test:wattle-pane", "Prove the retained Wattle pane backend over actual VT cuts").dependOn(&pane_run.step);
    test_step.dependOn(&pane_run.step);
    // Select UI once: the same Text, Editor and Render identities reach
    // the canonical projection, pane backend and retained chrome painter.
    const ui = text;
    // Settings accepts 4095 committed bytes and the app preedit limit is
    // 1024. The exact same VT Unicode and low-level Text identities
    // compose the bounded visual presentation only for the Wattle host.
    const properties = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"unicode"}), .@"unicode-bidi" = false, .@"unicode-scripts" = true });
    const bidi = wattle_build.unicode_build.addBidiModule(b, ui.path("wattle-unicode"), target, optimize, 5120);
    const line = wattle_build.text_build.addLineModuleCapacity(b, ui.path("wattle-text"), target, optimize, ui.module("wattle_text"), unicode, 5120);
    const visual = wattle_build.text_build.addVisualModule(b, ui.path("wattle-text"), target, optimize, line, bidi, properties.module("wattle_unicode_script"));
    const presentation = wattle_build.ui_build.addPresentationModule(b, ui.path("wattle-ui"), target, optimize, ui.module("wattle_render"), scalar_editor, ui.module("wattle_text"), visual);
    std.debug.assert(presentation.import_table.get("wattle_unicode").? == unicode);
    std.debug.assert(presentation.import_table.get("wattle_ui_editor").? == scalar_editor);
    std.debug.assert(presentation.import_table.get("wattle_render").? == render.module("wattle_render"));
    std.debug.assert(presentation.import_table.get("wattle_text").? == root.import_table.get("wattle_text").?);
    test_step.dependOn(wattle_build.unicode_build.addBidiProof(b, bidi));
    test_step.dependOn(wattle_build.text_build.addLineProof(b, ui.path("wattle-text"), target, optimize, line, ui.module("wattle_text"), ui.module("wattle_text_test_fonts")));
    test_step.dependOn(wattle_build.text_build.addVisualProof(b, ui.path("wattle-text"), target, optimize, visual, ui.module("wattle_text_test_fonts")));
    const wattle_root = b.createModule(.{ .root_source_file = b.path("src/wattle_main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "discovery_match", "fontconfig", "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "test_fonts", "wattle_text", "wattle_ui_editor", "wattle_ui_grapheme_editor", "wattle_ui_composition" }) |name|
        wattle_root.addImport(name, root.import_table.get(name).?);
    wattle_root.addImport("wattle_window", window.module("wattle_window_libwayland"));
    const platform = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"platform"}) });
    wattle_root.addImport("wattle_platform", platform.module("wattle_platform"));
    wattle_root.addImport("wattle_render", render.module("wattle_render"));
    // The installed host is still CPU; hardware proof is explicit only.
    const cpu_pane_selection = b.addOptions();
    cpu_pane_selection.addOption(bool, "gpu", false);
    wattle_root.addOptions("pane_selection", cpu_pane_selection);
    wattle_root.addImport("wattle_ui", presentation);
    wattle_root.addImport("wattle_text_visual", visual);
    wattle_root.addImport("wattle_icons", ui.module("wattle_icons"));
    const cpu_selection = b.addOptions();
    cpu_selection.addOption(bool, "compute", false);
    wattle_root.addOptions("host_selection", cpu_selection);
    // Always keep the existing CPU proof graph. Only the executable's
    // selected backend specializes these same application sources.
    const selected_wattle_root = if (gpu_window) blk: {
        const module = b.createModule(.{ .root_source_file = b.path("src/wattle_main.zig"), .target = target, .optimize = optimize, .link_libc = true });
        var imports = wattle_root.import_table.iterator();
        while (imports.next()) |entry| {
            if (!std.mem.eql(u8, entry.key_ptr.*, "host_selection")) module.addImport(entry.key_ptr.*, entry.value_ptr.*);
        }
        const selection = b.addOptions();
        selection.addOption(bool, "compute", true);
        module.addOptions("host_selection", selection);
        module.addImport("wattle_render_vulkan_frame", render.module("wattle_render_vulkan_frame"));
        break :blk module;
    } else wattle_root;
    const wattle_app = b.addExecutable(.{ .name = "howl-app", .root_module = selected_wattle_root, .use_llvm = true, .use_lld = false });
    const field_tests = b.addTest(.{ .name = "howl-wattle-fields", .root_module = wattle_root, .use_llvm = true, .use_lld = false });
    const field_run = b.addRunArtifact(field_tests);
    b.step("test:wattle-fields", "Prove actual Wattle editable field ownership and paint").dependOn(&field_run.step);
    test_step.dependOn(&field_run.step);
    const selected_app = if (host == .wattle) wattle_app else app;
    b.installArtifact(selected_app);
    b.step("build:wattle", "Compile the opt-in Wattle Local host").dependOn(&wattle_app.step);
    const check = b.step("check", "Compile both graphical hosts and the shared proofs");
    check.dependOn(&app.step);
    check.dependOn(&wattle_app.step);
    check.dependOn(&field_tests.step);
    check.dependOn(&tests.step);
    check.dependOn(&output_tests.step);
    check.dependOn(&worker_tests.step);
    check.dependOn(&input_tests.step);
    check.dependOn(&wattle_input_tests.step);
    check.dependOn(&pane_tests.step);
    const audit = b.step("audit", "Audit every owned Zig source file");
    const zig_audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    zig_audit.setCwd(b.path("."));
    audit.dependOn(&zig_audit.step);
    check.dependOn(audit);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&text.builder.top_level_steps.get("test").?.step);
    const output_run = b.addRunArtifact(output_tests);
    test_step.dependOn(&output_run.step);
    b.step("test:terminal-output", "Prove one PTY/VT with independently borrowed Text output").dependOn(&output_run.step);
    const run = b.addRunArtifact(selected_app);
    run.addPassthruArgs();
    b.step("run", "Run howl-app").dependOn(&run.step);
    b.default_step = check;
}
