const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const windows = target.result.os.tag == .windows;
    const module = b.addModule("howl_pty", .{
        .root_source_file = b.path(if (windows) "src/howl_pty_windows.zig" else "src/howl_pty.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (windows) module.linkSystemLibrary("kernel32", .{});
    const tests = b.addTest(.{
        .name = "howl-pty",
        .root_module = module,
        .use_llvm = false,
        .use_lld = false,
    });
    const check = b.step("check", "Compile the platform PTY owner and lifecycle proofs");
    const audit = b.step("audit", "Audit every owned Zig source file");
    const zig_audit = b.addSystemCommand(&.{ "zig-audit", "check" });
    zig_audit.setCwd(b.path("."));
    audit.dependOn(&zig_audit.step);
    check.dependOn(audit);
    check.dependOn(&tests.step);
    const run_tests = b.addRunArtifact(tests);
    run_tests.addPassthruArgs();
    const test_step = b.step("test", "Run the platform PTY lifecycle proofs");
    test_step.dependOn(&run_tests.step);
    if (windows) {
        const proof_root = b.createModule(.{
            .root_source_file = b.path("src/windows_pty_proof.zig"),
            .target = target,
            .optimize = optimize,
        });
        proof_root.addImport("howl_pty", module);
        const proof = b.addExecutable(.{
            .name = "howl-pty-windows-proof",
            .root_module = proof_root,
            .use_llvm = false,
            .use_lld = false,
        });
        check.dependOn(&proof.step);
        test_step.dependOn(&b.addRunArtifact(proof).step);
        const test_build = b.step("test-build", "Build the native Windows PTY witnesses for execution on Windows");
        test_build.dependOn(&b.addInstallArtifact(tests, .{}).step);
        test_build.dependOn(&b.addInstallArtifact(proof, .{}).step);
    }
    b.default_step = check;
}
