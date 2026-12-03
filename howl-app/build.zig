const std = @import("std");
const vt_build = @import("howl_vt");
const wattle_build = @import("wattle");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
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
        \\#include <fnmatch.h>
    );
    const translation = b.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize });
    // Keep the C API and linked archive at the same pinned SDL revisions.
    if (bundled_sdl) |sdl| translation.addIncludePath(sdl.path("include"));
    if (bundled_ttf) |ttf| translation.addIncludePath(ttf.path("include"));
    const pty = b.dependency("howl_pty", .{ .target = target, .optimize = optimize });
    const vt = b.dependency("howl_vt", .{ .target = target, .optimize = optimize });
    const text = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{ "text", "ui" }), .@"ui-editor-only" = true, .@"text-line-layout" = false, .@"text-bundled" = static_gui });
    const test_step = b.step("test", "Run application ownership and behavior proofs");
    const canonical = vt.module("howl_vt");
    const unicode = canonical.import_table.get("wattle_unicode").?;
    const scalar_editor = text.module("wattle_ui_editor");
    std.debug.assert(!text.builder.modules.contains("wattle_unicode"));
    std.debug.assert(!text.builder.modules.contains("wattle_ui"));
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
    b.installArtifact(app);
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
    const render = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"render"}), .@"renderer-backends" = .cpu });
    const pane_proof = b.createModule(.{ .root_source_file = b.path("src/wattle_canvas.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "test_fonts", "wattle_text" }) |name|
        pane_proof.addImport(name, root.import_table.get(name).?);
    pane_proof.addImport("wattle_render", render.module("wattle_render"));
    const pane_tests = b.addTest(.{ .name = "howl-wattle-pane", .root_module = pane_proof, .use_llvm = true, .use_lld = false });
    const pane_run = b.addRunArtifact(pane_tests);
    b.step("test:wattle-pane", "Prove the retained Wattle pane backend over actual VT cuts").dependOn(&pane_run.step);
    test_step.dependOn(&pane_run.step);
    const check = b.step("check", "Compile the direct Zig SDL app and its proofs");
    check.dependOn(&app.step);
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
    const run = b.addRunArtifact(app);
    run.addPassthruArgs();
    b.step("run", "Run howl-app").dependOn(&run.step);
    b.default_step = check;
}
