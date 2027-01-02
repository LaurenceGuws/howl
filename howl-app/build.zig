const std = @import("std");
const vt_build = @import("howl_vt");
const ui_build = @import("wattle_ui");
const text_build = @import("wattle_text");
const unicode_build = @import("wattle_unicode");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const win32 = target.result.os.tag == .windows;
    const renderer_selection = b.option(enum { cpu, compute, compute_direct, gles, d3d12 }, "renderer", "Select CPU, Vulkan compute copy, direct compute export, GLES or Windows D3D12") orelse .cpu;
    const d3d12_window = renderer_selection == .d3d12;
    const gles_window = renderer_selection == .gles;
    const vulkan_window = renderer_selection == .compute or renderer_selection == .compute_direct;
    // zig-audit: acknowledge panic
    // reason: Reject a renderer without the selected target's native presentation contract.
    if ((win32 and (vulkan_window or gles_window)) or (!win32 and d3d12_window)) @panic("renderer unavailable for the selected window platform");
    const pane_proof = b.option(bool, "gpu-pane-proof", "Execute the opt-in real GPU pane proof") orelse false;
    // zig-audit: acknowledge panic
    // reason: The existing pane proof uses Linux GPU device/export admission. Win32 uses its actual native qualification.
    if (win32 and pane_proof) @panic("use test-build:qualification for native Windows GPU panes");
    const vulkan_proof = pane_proof and !gles_window;
    const bundled = b.option(bool, "text-bundled", "Build private FreeType and HarfBuzz through Wattle Text") orelse win32;
    const headers = b.addWriteFiles();
    const pty = b.dependency("howl_pty", .{ .target = target, .optimize = optimize });
    const vt = b.dependency("howl_vt", .{ .target = target, .optimize = optimize });
    const ui = b.dependency("wattle_ui", .{ .target = target, .optimize = optimize, .@"text-line-layout" = false, .backends = @as(enum { cpu, vulkan_raster, all, gles, d3d12 }, if (d3d12_window) .d3d12 else if (gles_window) .gles else if (vulkan_proof or vulkan_window) .all else .cpu), .@"vulkan-dmabuf" = vulkan_window, .@"text-bundled" = bundled });
    const test_step = b.step("test", "Run application ownership and behavior proofs");
    const canonical = vt.module("howl_vt");
    const unicode = canonical.import_table.get("wattle_unicode").?;
    const text = b.dependency("wattle_text", .{ .target = target, .optimize = optimize, .bundled = bundled, .@"line-layout" = false });
    const scalar_editor = ui.module("wattle_ui_editor");
    std.debug.assert(text.module("wattle_text") == ui.module("wattle_text"));
    std.debug.assert(!ui.builder.modules.contains("wattle_unicode"));
    std.debug.assert(!ui.builder.modules.contains("wattle_text_line"));
    const editing = ui_build.addGraphemeEditing(b, ui.path("."), target, optimize, scalar_editor, unicode, test_step);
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
    const desktop_build = if (win32) b.step("test-build:desktop", "Build native Windows desktop discovery proofs") else null;
    const catalogue_tests = if (win32) tests: {
        const header = headers.add("win32-font.h", "#define WIN32_LEAN_AND_MEAN\n#define NO_STRICT\n#define CINTERFACE\n#define INITGUID\n#include <windows.h>\n#include <dwrite_2.h>\n");
        const translation = b.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize, .link_libc = true });
        const abi = b.createModule(.{ .root_source_file = translation.getOutput(), .target = target, .optimize = optimize, .link_libc = false });
        abi.linkSystemLibrary("dwrite", .{});
        root.addImport("win32_font_abi", abi);
        const catalogue_module = b.createModule(.{ .root_source_file = b.path("src/win32_fonts.zig"), .target = target, .optimize = optimize });
        catalogue_module.addImport("win32_font_abi", abi);
        const proof = b.addTest(.{ .name = "howl-win32-fonts", .root_module = catalogue_module, .use_llvm = false, .use_lld = false });
        desktop_build.?.dependOn(&b.addInstallArtifact(proof, .{}).step);
        test_step.dependOn(&b.addRunArtifact(proof).step);
        break :tests proof;
    } else tests: {
        const font_header = headers.add("fontconfig.h", "#include <fontconfig/fontconfig.h>\n");
        const font_translation = b.addTranslateC(.{ .root_source_file = font_header, .target = target, .optimize = optimize });
        const font_module = font_translation.createModule();
        font_module.linkSystemLibrary("fontconfig", .{});
        root.addImport("fontconfig", font_module);
        break :tests null;
    };
    root.addImport("cli_mod", b.dependency("cli_mod", .{ .target = target, .optimize = optimize }).module("cli"));
    if (!win32) {
        const match_header = headers.add("discovery-match.h", "#include <fnmatch.h>\n");
        const match_translation = b.addTranslateC(.{ .root_source_file = match_header, .target = target, .optimize = optimize });
        root.addImport("discovery_match", match_translation.createModule());
    }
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
    const desktop_font_tests = if (win32) tests: {
        const proof = b.createModule(.{ .root_source_file = b.path("src/fonts.zig"), .target = target, .optimize = optimize, .link_libc = true });
        for ([_][]const u8{ "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "wattle_text", "wattle_ui_editor", "wattle_ui_grapheme_editor", "wattle_ui_composition", "test_fonts", "win32_font_abi" }) |name|
            proof.addImport(name, root.import_table.get(name).?);
        const font_linker = text_build.fontProofNeedsLlvm(target);
        const artifact = b.addTest(.{ .name = "howl-desktop-fonts-win32", .root_module = proof, .filters = &.{"Win32 desktop"}, .use_llvm = font_linker, .use_lld = font_linker });
        desktop_build.?.dependOn(&b.addInstallArtifact(artifact, .{}).step);
        test_step.dependOn(&b.addRunArtifact(artifact).step);
        break :tests artifact;
    } else null;
    const profile_tests = if (win32) tests: {
        const proof = b.createModule(.{ .root_source_file = b.path("src/discovery.zig"), .target = target, .optimize = optimize });
        for ([_][]const u8{ "howl_vt", "howl_vt_output_commands" }) |name| proof.addImport(name, root.import_table.get(name).?);
        const artifact = b.addTest(.{ .name = "howl-desktop-profiles-win32", .root_module = proof, .filters = &.{"Win32 desktop"}, .use_llvm = false, .use_lld = false });
        desktop_build.?.dependOn(&b.addInstallArtifact(artifact, .{}).step);
        test_step.dependOn(&b.addRunArtifact(artifact).step);
        break :tests artifact;
    } else null;
    // Exercise the terminal owner without a window or renderer.
    const output_proof = b.createModule(.{ .root_source_file = b.path("src/terminal_output_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    output_proof.addImport("howl_vt", vt.module("howl_vt"));
    output_proof.addImport("howl_pty", pty.module("howl_pty"));
    output_proof.addImport("howl_vt_output", direct_output.owner);
    output_proof.addImport("output_state", direct_output.owner.import_table.get("output_state").?);
    output_proof.addImport("test_fonts", text.module("wattle_text_test_fonts"));
    const font_linker = text_build.fontProofNeedsLlvm(target);
    const output_tests = b.addTest(.{ .name = "howl-app-direct-output-ownership", .root_module = output_proof, .filters = if (win32) &.{"one canonical VT serves borrowed direct output"} else &.{}, .use_llvm = font_linker, .use_lld = font_linker });
    // Compile the independent no-window proof in check; run it on explicit
    // request. The application test root already runs these same test bodies.
    const input_proof = b.createModule(.{ .root_source_file = b.path(if (win32) "src/terminal.zig" else "src/input.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "howl_vt", "howl_pty", "howl_vt_output", "output_state", "howl_vt_output_commands", "howl_vt_output_limits", "test_fonts" }) |name|
        input_proof.addImport(name, root.import_table.get(name).?);
    const input_tests = b.addTest(.{
        .name = if (win32) "howl-worker-win32" else "howl-input",
        .root_module = input_proof,
        .filters = if (win32) &.{"Win32 terminal worker"} else &.{},
        .use_llvm = font_linker,
        .use_lld = font_linker,
    });
    const input_run = b.addRunArtifact(input_tests);
    b.step("test:input", "Prove terminal worker and shared input ownership without a GUI library").dependOn(&input_run.step);
    if (win32) {
        const input_build = b.step("test-build:input", "Build the Windows terminal worker proof and its font fixture");
        input_build.dependOn(&b.addInstallArtifact(input_tests, .{}).step);
        input_build.dependOn(&b.addInstallFileWithDir(text.namedLazyPath("wattle_text_test_font"), .bin, "testdata/primary.ttf").step);
    }
    const window = b.dependency("wattle_window", .{ .target = target, .optimize = optimize, .backends = @as(enum { wattle, win32 }, if (win32) .win32 else .wattle), .dmabuf = vulkan_window or gles_window, .input = !win32 });
    // Settings accepts 4095 committed bytes and the app preedit limit is
    // 1024. The exact same VT Unicode and low-level Text identities
    // compose the bounded visual presentation for every renderer.
    const properties = b.dependency("wattle_unicode", .{ .target = target, .optimize = optimize, .bidi = false, .scripts = true });
    const bidi = unicode_build.addBidiModule(b, properties.path("."), target, optimize, 5120);
    const line = text_build.addLineModuleCapacity(b, text.path("."), target, optimize, text.module("wattle_text"), unicode, 5120);
    const visual = text_build.addVisualModule(b, text.path("."), target, optimize, line, bidi, properties.module("wattle_unicode_script"));
    const presentation = ui_build.addPresentationModule(b, ui.path("."), target, optimize, ui.module("wattle_render"), scalar_editor, text.module("wattle_text"), visual);
    std.debug.assert(presentation.import_table.get("wattle_unicode").? == unicode);
    std.debug.assert(presentation.import_table.get("wattle_ui_editor").? == scalar_editor);
    std.debug.assert(presentation.import_table.get("wattle_render").? == ui.module("wattle_render"));
    std.debug.assert(presentation.import_table.get("wattle_text").? == root.import_table.get("wattle_text").?);
    test_step.dependOn(unicode_build.addBidiProof(b, bidi));
    test_step.dependOn(text_build.addLineProof(b, text.path("."), target, optimize, line, text.module("wattle_text"), text.module("wattle_text_test_fonts")));
    test_step.dependOn(text_build.addVisualProof(b, text.path("."), target, optimize, visual, text.module("wattle_text_test_fonts")));
    root.addImport("wattle_window", window.module(if (win32) "wattle_window_win32" else "wattle_window"));
    if (win32) root.addImport("win32_window_abi", window.module("wattle_window_win32").import_table.get("win32-abi").?);
    const platform = b.dependency("wattle_platform", .{ .target = target, .optimize = optimize });
    root.addImport("wattle_platform", platform.module(if (win32) "wattle_platform_win32" else "wattle_platform"));
    root.addImport("wattle_render", ui.module("wattle_render"));
    root.addImport("wattle_ui", presentation);
    root.addImport("wattle_text_visual", visual);
    root.addImport("wattle_icons", ui.module("wattle_icons"));
    const options = b.addOptions();
    const version = @import("build.zig.zon").version;
    options.addOption([]const u8, "version", version);
    options.addOption(@TypeOf(renderer_selection), "renderer", renderer_selection);
    options.addOption(bool, "vulkan_proof", vulkan_proof);
    options.addOption(bool, "gles_proof", pane_proof and gles_window);
    root.addOptions("app_options", options);
    if (vulkan_window or vulkan_proof) root.addImport("wattle_render_vulkan_frame", ui.module("wattle_render_vulkan_frame"));
    if (gles_window) root.addImport("wattle_render_gles", ui.module("wattle_render_gles"));
    if (d3d12_window) root.addImport("wattle_render_d3d12", ui.module("wattle_render_d3d12"));

    // LLVM keeps publication CPU bounded on this compiler. Use the self-hosted linker.
    const app = b.addExecutable(.{ .name = "howl-app", .root_module = root, .use_llvm = font_linker or optimize != .debug, .use_lld = font_linker });
    b.installArtifact(app);
    const identity = b.addRunArtifact(app);
    identity.addArg("--version");
    identity.expectStdErrEqual("Howl " ++ version ++ " (Zig Wattle app)\n");
    identity.expectExitCode(0);
    test_step.dependOn(&identity.step);
    const cli_fixture = b.addWriteFiles().add("howl/app.json",
        \\{"schema":1,"terminal_font_pixels":15,"default_profile":"local","profiles":[{"id":"fixture","name":"Fixture","shell":"/bin/sh"}]}
    );
    const cli_test = b.addSystemCommand(&.{ "python3", "-B" });
    cli_test.addFileArg(b.path("test_cli.py"));
    cli_test.addArtifactArg(app);
    cli_test.addFileArg(cli_fixture);
    cli_test.addArg(version);
    b.step("test:cli", "Prove offline command admission on the actual executable").dependOn(&cli_test.step);
    test_step.dependOn(&cli_test.step);

    const host_test_module = if (win32) module: {
        const proof = b.createModule(.{ .root_source_file = b.path("src/win32_host.zig"), .target = target, .optimize = optimize, .link_libc = true });
        var imports = root.import_table.iterator();
        while (imports.next()) |entry| proof.addImport(entry.key_ptr.*, entry.value_ptr.*);
        break :module proof;
    } else root;
    const tests = b.addTest(.{ .name = if (win32) "howl-app-win32-host" else "howl-app", .root_module = host_test_module, .filters = if (win32) &.{"Win32 app host"} else &.{}, .use_llvm = font_linker, .use_lld = font_linker });
    if (win32) {
        const host_build = b.step("test-build:host", "Build the native Windows CPU app and host policy proofs");
        host_build.dependOn(&b.addInstallArtifact(app, .{}).step);
        host_build.dependOn(&b.addInstallArtifact(tests, .{}).step);
        host_build.dependOn(&b.addInstallArtifact(output_tests, .{}).step);
        host_build.dependOn(&b.addInstallFileWithDir(text.namedLazyPath("wattle_text_test_font"), .bin, "testdata/primary.ttf").step);
    }
    const check = b.step("check", "Compile the application and its proofs");
    if (win32) {
        const qualification = b.createModule(.{ .root_source_file = b.path("qualification/win32.zig"), .target = target, .optimize = optimize });
        qualification.addImport("win32-abi", root.import_table.get("win32_window_abi").?);
        qualification.addImport("howl_pty", pty.module("howl_pty"));
        qualification.addImport("wattle_platform", root.import_table.get("wattle_platform").?);
        qualification.addImport("debug", b.dependency("debug_mod", .{ .target = target, .optimize = optimize }).module("debug"));
        for ([_][]const u8{ "user32", "kernel32", "imm32", "gdi32", "shell32", "ole32", "uuid" }) |name| qualification.linkSystemLibrary(name, .{});
        const executable = b.addExecutable(.{ .name = "howl-qualify-win32", .root_module = qualification, .use_llvm = false, .use_lld = false });
        const qualification_build = b.step("test-build:qualification", "Build Howl and the native foreground qualification executable");
        qualification_build.dependOn(&b.addInstallArtifact(app, .{}).step);
        qualification_build.dependOn(&b.addInstallArtifact(executable, .{}).step);
        check.dependOn(&executable.step);
        const qualify = b.addRunArtifact(executable);
        qualify.addArtifactArg(app);
        qualify.addPassthruArgs();
        b.step("qualify:win32", "Run the explicitly authorized native foreground qualification").dependOn(&qualify.step);
    }
    inline for (.{ app, tests, output_tests, input_tests }) |artifact| check.dependOn(&artifact.step);
    if (catalogue_tests) |proof| check.dependOn(&proof.step);
    if (desktop_font_tests) |proof| check.dependOn(&proof.step);
    if (profile_tests) |proof| check.dependOn(&proof.step);
    const audit = b.step("audit", "Audit every owned Zig source file");
    const zig_audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    zig_audit.setCwd(b.path("."));
    audit.dependOn(&zig_audit.step);
    check.dependOn(audit);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&ui.builder.top_level_steps.get("test").?.step);
    const output_run = b.addRunArtifact(output_tests);
    test_step.dependOn(&output_run.step);
    b.step("test:terminal-output", "Prove one PTY/VT with independently borrowed Text output").dependOn(&output_run.step);
    const run = b.addRunArtifact(app);
    run.addPassthruArgs();
    b.step("run", "Run howl-app").dependOn(&run.step);
    const bench_module = b.createModule(.{ .root_source_file = b.path("bench/main.zig"), .target = b.graph.host, .optimize = optimize });
    bench_module.addImport("cli", b.dependency("cli_mod", .{ .target = b.graph.host, .optimize = optimize }).module("cli"));
    bench_module.addImport("process", b.dependency("process_mod", .{ .target = b.graph.host, .optimize = optimize }).module("process"));
    const debug_dep = b.dependency("debug_mod", .{ .target = b.graph.host, .optimize = optimize });
    bench_module.addImport("debug", debug_dep.module("debug"));
    test_step.dependOn(&debug_dep.builder.top_level_steps.get("test").?.step);
    const bench = b.addExecutable(.{ .name = "howl-bench", .root_module = bench_module, .use_llvm = false, .use_lld = false });
    b.addNamedLazyPath("howl-bench", bench.getEmittedBin());
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    b.step("benchmark", "Run the terminal racing track").dependOn(&bench_run.step);
    const bench_tests = b.addTest(.{ .name = "howl-bench", .root_module = bench_module, .use_llvm = false, .use_lld = false });
    check.dependOn(&bench.step);
    check.dependOn(&bench_tests.step);
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);
    b.default_step = check;
}
