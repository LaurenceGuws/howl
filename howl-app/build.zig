const std = @import("std");
const vt_build = @import("howl_vt");
const wattle_build = @import("wattle");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const renderer_selection = b.option(enum { cpu, compute }, "renderer", "Select CPU or Vulkan compute rendering") orelse .cpu;
    const gpu_window = renderer_selection == .compute;
    const gpu_proof = b.option(bool, "gpu-pane-proof", "Execute the opt-in real Vulkan compute pane proof") orelse false;
    const bundled = b.option(bool, "text-bundled", "Build private FreeType and HarfBuzz through Wattle Text") orelse false;
    const headers = b.addWriteFiles();
    const pty = b.dependency("howl_pty", .{ .target = target, .optimize = optimize });
    const vt = b.dependency("howl_vt", .{ .target = target, .optimize = optimize });
    const ui = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"ui"}), .@"text-line-layout" = false, .@"renderer-backends" = @as(enum { cpu, vulkan_raster, all }, if (gpu_proof or gpu_window) .all else .cpu), .@"vulkan-dmabuf" = gpu_window, .@"text-bundled" = bundled });
    const test_step = b.step("test", "Run application ownership and behavior proofs");
    const canonical = vt.module("howl_vt");
    const unicode = canonical.import_table.get("wattle_unicode").?;
    const scalar_editor = ui.module("wattle_ui_editor");
    std.debug.assert(!ui.builder.modules.contains("wattle_unicode"));
    std.debug.assert(!ui.builder.modules.contains("wattle_text_line"));
    const editing = wattle_build.ui_build.addGraphemeEditing(b, ui.path("wattle-ui"), target, optimize, scalar_editor, unicode, test_step);
    std.debug.assert(editing.grapheme.import_table.get("wattle_unicode").? == unicode);
    std.debug.assert(editing.composition.import_table.get("wattle_unicode").? == unicode);
    std.debug.assert(editing.grapheme.import_table.get("wattle_ui_editor").? == scalar_editor);
    std.debug.assert(editing.composition.import_table.get("wattle_ui_editor").? == scalar_editor);
    const direct_output = vt_build.addOutputModules(b, vt.path("."), target, optimize, vt.module("howl_vt"), ui.module("wattle_text"), vt.module("howl_vt_output_commands"), vt.module("howl_vt_output_limits"));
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
    root.addImport("cli_mod", b.dependency("cli_mod", .{ .target = target, .optimize = optimize }).module("cli"));
    const match_header = headers.add("discovery-match.h", "#include <fnmatch.h>\n");
    const match_translation = b.addTranslateC(.{ .root_source_file = match_header, .target = target, .optimize = optimize });
    root.addImport("discovery_match", match_translation.createModule());
    root.addImport("howl_pty", pty.module("howl_pty"));
    root.addImport("howl_vt", vt.module("howl_vt"));
    root.addImport("wattle_text", ui.module("wattle_text"));
    root.addImport("wattle_ui_editor", scalar_editor);
    root.addImport("wattle_ui_grapheme_editor", editing.grapheme);
    root.addImport("wattle_ui_composition", editing.composition);
    root.addImport("howl_vt_output", direct_output.owner);
    root.addImport("output_state", direct_output.owner.import_table.get("output_state").?);
    root.addImport("howl_vt_output_commands", vt.module("howl_vt_output_commands"));
    root.addImport("howl_vt_output_limits", vt.module("howl_vt_output_limits"));
    root.addImport("test_fonts", ui.module("wattle_text_test_fonts"));
    // Exercise the terminal owner without a window or renderer.
    const output_proof = b.createModule(.{ .root_source_file = b.path("src/terminal_output_test.zig"), .target = target, .optimize = optimize, .link_libc = true });
    output_proof.addImport("howl_vt", vt.module("howl_vt"));
    output_proof.addImport("howl_pty", pty.module("howl_pty"));
    output_proof.addImport("howl_vt_output", direct_output.owner);
    output_proof.addImport("output_state", direct_output.owner.import_table.get("output_state").?);
    output_proof.addImport("test_fonts", ui.module("wattle_text_test_fonts"));
    const output_tests = b.addTest(.{ .name = "howl-app-direct-output-ownership", .root_module = output_proof, .use_llvm = true, .use_lld = false });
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
    const window = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"window"}), .@"window-backends" = @as(enum { wattle }, .wattle), .@"window-dmabuf" = gpu_window, .@"window-input" = true });
    // Settings accepts 4095 committed bytes and the app preedit limit is
    // 1024. The exact same VT Unicode and low-level Text identities
    // compose the bounded visual presentation for every renderer.
    const properties = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"unicode"}), .@"unicode-bidi" = false, .@"unicode-scripts" = true });
    const bidi = wattle_build.unicode_build.addBidiModule(b, ui.path("wattle-unicode"), target, optimize, 5120);
    const line = wattle_build.text_build.addLineModuleCapacity(b, ui.path("wattle-text"), target, optimize, ui.module("wattle_text"), unicode, 5120);
    const visual = wattle_build.text_build.addVisualModule(b, ui.path("wattle-text"), target, optimize, line, bidi, properties.module("wattle_unicode_script"));
    const presentation = wattle_build.ui_build.addPresentationModule(b, ui.path("wattle-ui"), target, optimize, ui.module("wattle_render"), scalar_editor, ui.module("wattle_text"), visual);
    std.debug.assert(presentation.import_table.get("wattle_unicode").? == unicode);
    std.debug.assert(presentation.import_table.get("wattle_ui_editor").? == scalar_editor);
    std.debug.assert(presentation.import_table.get("wattle_render").? == ui.module("wattle_render"));
    std.debug.assert(presentation.import_table.get("wattle_text").? == root.import_table.get("wattle_text").?);
    test_step.dependOn(wattle_build.unicode_build.addBidiProof(b, bidi));
    test_step.dependOn(wattle_build.text_build.addLineProof(b, ui.path("wattle-text"), target, optimize, line, ui.module("wattle_text"), ui.module("wattle_text_test_fonts")));
    test_step.dependOn(wattle_build.text_build.addVisualProof(b, ui.path("wattle-text"), target, optimize, visual, ui.module("wattle_text_test_fonts")));
    root.addImport("wattle_window", window.module("wattle_window"));
    const platform = b.dependency("wattle", .{ .target = target, .optimize = optimize, .packages = @as([]const []const u8, &.{"platform"}) });
    root.addImport("wattle_platform", platform.module("wattle_platform"));
    root.addImport("wattle_render", ui.module("wattle_render"));
    root.addImport("wattle_ui", presentation);
    root.addImport("wattle_text_visual", visual);
    root.addImport("wattle_icons", ui.module("wattle_icons"));
    const options = b.addOptions();
    const version = @import("build.zig.zon").version;
    options.addOption([]const u8, "version", version);
    options.addOption(bool, "compute", gpu_window);
    options.addOption(bool, "gpu_proof", gpu_proof);
    root.addOptions("app_options", options);
    if (gpu_window or gpu_proof) root.addImport("wattle_render_vulkan_frame", ui.module("wattle_render_vulkan_frame"));

    // LLVM keeps publication CPU bounded on this compiler. Use the self-hosted linker.
    const app = b.addExecutable(.{ .name = "howl-app", .root_module = root, .use_llvm = true, .use_lld = false });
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

    const tests = b.addTest(.{ .name = "howl-app", .root_module = root, .use_llvm = true, .use_lld = false });
    const check = b.step("check", "Compile the application and its proofs");
    inline for (.{ app, tests, output_tests, worker_tests, input_tests }) |artifact| check.dependOn(&artifact.step);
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
    b.default_step = check;
}
