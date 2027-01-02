//! Local launcher grammar and one-shot startup selection. No UI or PTY admission.
const std = @import("std");
const cli = @import("cli_mod");
const config = @import("config.zig");
const discovery = @import("discovery.zig");
const version = @import("app_options").version;

const Action = enum { launch, completion };
const Shell = enum { bash, fish, zsh, nu, pwsh };
const G = cli.Grammar(Action);
const limits: cli.Limits = .{ .tokens = 64, .bytes = 16 * 1024 };
/// CLI tokens plus the exact completion endpoint and its unfinished token.
pub const argument_capacity = limits.tokens + 1;

const root: G.Command = .{
    .name = "howl-app",
    .description = "Local graphical terminal; without arguments, open the saved default profile",
    .action = .launch,
    .forward = true,
    .options = &.{
        .{ .name = "profile", .description = "Select an available profile for the initial pane", .kind = .text, .value_name = "ID" },
        .{ .name = "cwd", .description = "Override the initial pane working directory", .kind = .text, .value_name = "DIRECTORY" },
        .{ .name = "hold", .description = "Keep the pane after an explicit command exits" },
    },
    .children = &.{.{
        .name = "completion",
        .description = "Generate a sourceable shell completion script without modifying the shell",
        .action = .completion,
        .delimiter = .forbidden,
        .arguments = &.{.{ .name = "SHELL", .description = "Shell adapter", .choices = cli.enumChoices(Shell) }},
    }},
    .examples = &.{ "howl-app --profile local", "howl-app --cwd /home", "howl-app -- nvim README.md", "howl-app --hold -- ls", "howl-app completion fish" },
};

comptime {
    G.validate(&root);
}

/// Borrowed initial-pane overrides. The original process argv remains alive.
pub const Launch = struct {
    profile: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    forwarded: []const []const u8 = &.{},
    hold: bool = false,
};

/// Offline outcomes return an exit status; only a launch may start the application.
pub const Dispatch = union(enum) {
    launch: Launch,
    exit: u8,
};

/// One selected recipe borrows configuration and request storage or the caller's arena.
pub const Selection = struct {
    profile: config.Profile,
    origin: config.RecipeOrigin = .saved,
};

fn launchFrom(call: G.Invocation) Launch {
    return .{
        .profile = if (call.option("profile")) |value| value.text else null,
        .cwd = if (call.option("cwd")) |value| value.text else null,
        .forwarded = call.forwarded,
        .hold = call.option("hold") != null,
    };
}

fn stdoutWriter(init: std.process.Init, buffer: []u8) std.Io.File.Writer {
    return std.Io.File.stdout().writer(init.io, buffer);
}

/// Report bounded, value-free product admission failures without launching.
pub fn writeError(init: std.process.Init, message: []const u8) !u8 {
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
    try stderr.interface.print("howl-app: {s}\nTry 'howl-app --help'.\n", .{message});
    try stderr.interface.flush();
    return 2;
}

/// Classify the request before configuration, fonts, Wayland or PTY creation.
pub noinline fn dispatch(init: std.process.Init, argv: []const []const u8) !Dispatch {
    if (argv.len != 0 and std.mem.eql(u8, argv[0], cli.introspection.endpoint)) {
        if (argv.len != 1) return .{ .exit = 2 };
        var buffer: [4096]u8 = undefined;
        var output = stdoutWriter(init, &buffer);
        try G.writeSchema(&root, limits, &output.interface);
        try output.interface.flush();
        return .{ .exit = 0 };
    }
    if (argv.len != 0 and std.mem.eql(u8, argv[0], cli.shell.endpoint)) {
        if (argv.len < 2) return .{ .exit = 2 };
        writeCompletion(init, argv[1 .. argv.len - 1], argv[argv.len - 1]) catch return .{ .exit = 2 };
        return .{ .exit = 0 };
    }
    var scratch: [limits.tokens]cli.Binding = undefined;
    switch (G.parse(&root, argv, &scratch, limits)) {
        .help => |scope| {
            var buffer: [4096]u8 = undefined;
            var output = stdoutWriter(init, &buffer);
            try G.writeHelp(scope, &output.interface, try cli.fileStyle(std.Io.File.stdout(), init.io, init.environ_map));
            try output.interface.flush();
            return .{ .exit = 0 };
        },
        .version => {
            // Preserve the existing installer and build identity contract on stderr.
            var buffer: [256]u8 = undefined;
            var output = std.Io.File.stderr().writer(init.io, &buffer);
            try output.interface.print("Howl {s} (Zig Wattle app)\n", .{version});
            try output.interface.flush();
            return .{ .exit = 0 };
        },
        .failure => |failure| {
            var buffer: [1024]u8 = undefined;
            var output = std.Io.File.stderr().writer(init.io, &buffer);
            try G.writeDiagnostic(failure, &output.interface, try cli.fileStyle(std.Io.File.stderr(), init.io, init.environ_map));
            try output.interface.flush();
            return .{ .exit = 2 };
        },
        .invoke => |call| switch (call.action) {
            .launch => {
                const request = launchFrom(call);
                if (request.forwarded.len == 0) {
                    if (request.hold) return .{ .exit = try writeError(init, "--hold requires an explicit command after --") };
                    for (argv) |word| if (std.mem.eql(u8, word, "--"))
                        return .{ .exit = try writeError(init, "expected an executable after --") };
                }
                return .{ .launch = request };
            },
            .completion => {
                var buffer: [4096]u8 = undefined;
                var output = stdoutWriter(init, &buffer);
                switch (call.argument(0).?.asEnum(Shell).?) {
                    .bash => try cli.shell.writeBash(root.name, &output.interface),
                    .fish => try cli.shell.writeFish(root.name, &output.interface),
                    .zsh => try cli.shell.writeZsh(root.name, &output.interface),
                    .nu => try cli.shell.writeNu(root.name, &output.interface),
                    .pwsh => try cli.shell.writePwsh(root.name, &output.interface),
                }
                try output.interface.flush();
                return .{ .exit = 0 };
            },
        },
    }
}

fn profileCandidate(records: *cli.shell.Records, scope: G.Scope, request: G.ValueRequest, profile: config.Profile) !void {
    if (!std.mem.startsWith(u8, profile.id, request.prefix) or !request.accepts(scope, profile.id)) return;
    try records.writeAttached(request.attachment, profile.id, "Profile");
}

fn writeCompletion(init: std.process.Init, argv: []const []const u8, prefix: []const u8) !void {
    var scratch: [limits.tokens]cli.Binding = undefined;
    var candidates: [cli.shell.max_records]cli.Candidate = undefined;
    const suggestions = switch (G.complete(&root, argv, prefix, &scratch, &candidates, limits)) {
        .failure => return error.InvalidCompletionRequest,
        .suggestions => |value| value,
    };
    var bytes: [cli.shell.max_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var records: cli.shell.Records = .{ .writer = &writer };
    for (suggestions.candidates) |candidate| try records.writeStatic(candidate);
    if (suggestions.value) |request| {
        if (request.source == .option and suggestions.scope.current().action == .launch) {
            const name = request.source.option.name;
            if (std.mem.eql(u8, name, "profile")) {
                var current = try config.Config.load(init.gpa, init.io, init.environ_map);
                defer current.deinit();
                for (0..current.profileCount()) |index| {
                    if (records.count == cli.shell.max_records) break;
                    try profileCandidate(&records, suggestions.scope, request, try current.profile(@intCast(index)));
                }
                for (current.value.scanned_profiles) |entry| {
                    if (records.count == cli.shell.max_records) break;
                    if (entry.enabled and !entry.stale) try profileCandidate(&records, suggestions.scope, request, entry.recipe);
                }
            } else if (std.mem.eql(u8, name, "cwd")) {
                var paths: [cli.shell.max_records]cli.paths.Match = undefined;
                var storage: [cli.shell.max_bytes]u8 = undefined;
                const found = try cli.paths.collect(init.io, .cwd(), request.prefix, &paths, &storage, .{ .directories_only = true, .follow_symlinks = true });
                for (found) |entry| {
                    if (!request.accepts(suggestions.scope, entry.value)) continue;
                    records.writeAttached(request.attachment, entry.value, "Directory") catch |failure| switch (failure) {
                        error.ResponseLimit => break,
                        else => return failure,
                    };
                }
            }
        }
    }
    var output_buffer: [4096]u8 = undefined;
    var output = stdoutWriter(init, &output_buffer);
    try output.interface.writeAll(writer.buffered());
    try output.interface.flush();
}

/// Resolve and validate the initial recipe before any graphical initialization.
/// Allocated absolute paths belong to the caller's arena; no configuration is mutated.
pub fn select(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, current: *const config.Config, request: Launch) !Selection {
    if (request.hold and request.forwarded.len == 0) return error.HoldRequiresCommand;
    var recipe = if (request.profile) |id| try current.profileByID(id) else try current.defaultProfile();
    if (request.cwd == null and request.forwarded.len == 0) return .{ .profile = recipe };
    if (request.cwd) |cwd| {
        if (cwd.len == 0) return error.InvalidWorkingDirectory;
        recipe.cwd = cwd;
    }
    if (request.forwarded.len != 0) {
        if (request.forwarded[0].len == 0) return error.ExecutableNotFound;
        recipe.shell = request.forwarded[0];
        recipe.command = "";
        recipe.arguments = request.forwarded[1..];
    }
    try config.validateProfile(recipe);
    const owned_dir: ?std.Io.Dir = if (recipe.cwd.len != 0) try std.Io.Dir.cwd().openDir(io, recipe.cwd, .{}) else null;
    defer if (owned_dir) |dir| dir.close(io);
    const dir = owned_dir orelse std.Io.Dir.cwd();
    if (owned_dir != null) recipe.cwd = try dir.realPathFileAlloc(io, ".", a);
    if (request.forwarded.len != 0) {
        var path = env.get("PATH");
        for (recipe.environment) |entry| if (if (@import("builtin").os.tag == .windows) std.ascii.eqlIgnoreCase(entry.name, "PATH") else std.mem.eql(u8, entry.name, "PATH")) {
            path = entry.value;
        };
        if (path == null and std.mem.indexOfAny(u8, recipe.shell, if (@import("builtin").os.tag == .windows) "/\\" else "/") == null) return error.ExecutableNotFound;
        recipe.shell = try discovery.resolveExecutable(a, io, dir, path orelse "", recipe.shell) orelse return error.ExecutableNotFound;
    }
    try config.validateProfile(recipe);
    return .{ .profile = recipe, .origin = if (request.forwarded.len != 0 and !request.hold) .one_shot else .transient };
}

test "root launches exactly forwarded words without interpreting child options" {
    var scratch: [limits.tokens]cli.Binding = undefined;
    const argv = [_][]const u8{ "--profile", "local", "--cwd=/home", "--", "nvim", "--help", "a b", "", "--", "$HOME" };
    const result = G.parse(&root, &argv, &scratch, limits);
    const request = launchFrom(result.invoke);
    try std.testing.expectEqualStrings("local", request.profile.?);
    try std.testing.expectEqualStrings("/home", request.cwd.?);
    try std.testing.expectEqualSlices([]const u8, argv[4..], request.forwarded);
    try std.testing.expect(!request.hold);
    const held = launchFrom(G.parse(&root, &.{ "--hold", "--", "sh", "--hold" }, &scratch, limits).invoke);
    try std.testing.expect(held.hold);
    try std.testing.expectEqualSlices([]const u8, &.{ "sh", "--hold" }, held.forwarded);
    try std.testing.expect(G.parse(&root, &.{"--help"}, &scratch, limits) == .help);
    try std.testing.expect(G.parse(&root, &.{"--version"}, &scratch, limits) == .version);
    try std.testing.expect(G.parse(&root, &.{"--bogus"}, &scratch, limits) == .failure);
    try std.testing.expect(G.parse(&root, &.{"--profile"}, &scratch, limits) == .failure);
    try std.testing.expect(G.parse(&root, &.{ "completion", "fish" }, &scratch, limits).invoke.action == .completion);
}

test "initial launch preserves saved profile and exact literal args within recipe bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var current = try config.Config.parse(std.testing.allocator, std.testing.io,
        \\{"schema":1,"terminal_font_pixels":15,"default_profile":"one","profiles":[{"id":"one","name":"One","shell":"/bin/sh","command":"echo saved","environment":[{"name":"TEST","value":"one"}]}]}
    );
    defer current.deinit();
    const selected = try select(arena.allocator(), std.testing.io, &env, &current, .{ .profile = "one", .cwd = "/", .forwarded = &.{ "sh", "-c", "echo literal", "", "--help" } });
    try std.testing.expectEqual(config.RecipeOrigin.one_shot, selected.origin);
    try std.testing.expectEqual(config.RecipeOrigin.transient, (try select(arena.allocator(), std.testing.io, &env, &current, .{ .cwd = "/" })).origin);
    try std.testing.expectEqual(config.RecipeOrigin.transient, (try select(arena.allocator(), std.testing.io, &env, &current, .{ .hold = true, .forwarded = &.{"sh"} })).origin);
    try std.testing.expectError(error.HoldRequiresCommand, select(arena.allocator(), std.testing.io, &env, &current, .{ .hold = true }));
    try std.testing.expect(std.fs.path.isAbsolute(selected.profile.shell));
    try std.testing.expectEqualStrings("sh", std.fs.path.basename(selected.profile.shell));
    try std.testing.expectEqualStrings("/", selected.profile.cwd);
    try std.testing.expectEqualSlices([]const u8, &.{ "-c", "echo literal", "", "--help" }, selected.profile.arguments.?);
    try std.testing.expectEqualStrings("", selected.profile.command);
    try std.testing.expectEqualStrings("one", selected.profile.environment[0].value);
    try std.testing.expectEqualStrings("echo saved", (try current.defaultProfile()).command);
    try std.testing.expectEqual(config.RecipeOrigin.saved, (try select(arena.allocator(), std.testing.io, &env, &current, .{ .profile = "local" })).origin);
    try std.testing.expectError(error.InvalidDefaultProfile, select(arena.allocator(), std.testing.io, &env, &current, .{ .profile = "unknown" }));
    try std.testing.expectError(error.ExecutableNotFound, select(arena.allocator(), std.testing.io, &env, &current, .{ .forwarded = &.{"/nonexistent/howl-test-executable"} }));
    try std.testing.expectError(error.InvalidWorkingDirectory, select(arena.allocator(), std.testing.io, &env, &current, .{ .cwd = "" }));
}

test "offline child neither inherits nor admits direct launch options" {
    var scratch: [limits.tokens]cli.Binding = undefined;
    var candidates: [32]cli.Candidate = undefined;
    const before = G.parse(&root, &.{ "--profile", "local", "completion", "fish" }, &scratch, limits);
    try std.testing.expectEqual(cli.Code.unexpected_argument, before.failure.code);
    const after = G.parse(&root, &.{ "completion", "fish", "--cwd", "/" }, &scratch, limits);
    try std.testing.expectEqual(cli.Code.unknown_option, after.failure.code);
    const child = G.complete(&root, &.{"completion"}, "--", &scratch, &candidates, limits).suggestions;
    try std.testing.expectEqual(@as(usize, 1), child.candidates.len);
    try std.testing.expectEqualStrings("help", child.candidates[0].spelling.long);
    const parent = G.complete(&root, &.{ "--profile", "local" }, "comp", &scratch, &candidates, limits).suggestions;
    try std.testing.expectEqual(@as(usize, 0), parent.candidates.len);
}
