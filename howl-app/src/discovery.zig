//! Read-only launch discovery. Never executes a candidate or evaluates SSH directives.
const std = @import("std");
const win32 = @import("builtin").os.tag == .windows;
const c = if (win32) void else @import("discovery_match");
const config = @import("config.zig");
const path_separators = if (win32) "/\\" else "/";

/// A menu holds at most 512 discovered recipes; saved profiles have a separate bound.
pub const limit = config.scanned_limit;
const path_limit = 4096;
const file_limit = 256 * 1024;
const total_file_limit = 2 * 1024 * 1024;
const files_limit = 64;
const depth_limit = 8;

/// Presentation origin, independent of executable/argument launch semantics.
pub const Kind = config.ScanKind;
/// Borrowed discovery fact; the catalogue owns every recipe byte.
pub const Entry = struct { kind: Kind, recipe: config.Profile };

const Preset = struct { executable: []const u8, name: []const u8, kind: Kind = .shell, arguments: []const []const u8 = &.{} };
const presets = [_]Preset{
    .{ .executable = "bash", .name = "Bash", .arguments = &.{"-i"} },
    .{ .executable = "zsh", .name = "Zsh", .arguments = &.{"-i"} },
    .{ .executable = "fish", .name = "Fish", .arguments = &.{"-i"} },
    .{ .executable = "nu", .name = "Nushell" },
    .{ .executable = "pwsh", .name = "PowerShell", .arguments = &.{"-NoLogo"} },
    .{ .executable = "powershell", .name = "Windows PowerShell", .arguments = &.{"-NoLogo"} },
    .{ .executable = "dash", .name = "Dash", .arguments = &.{"-i"} },
    .{ .executable = "ksh", .name = "Ksh", .arguments = &.{"-i"} },
    .{ .executable = "mksh", .name = "Mksh", .arguments = &.{"-i"} },
    .{ .executable = "yash", .name = "Yash", .arguments = &.{"-i"} },
    .{ .executable = "ash", .name = "Ash", .arguments = &.{"-i"} },
    .{ .executable = "sh", .name = "POSIX sh", .arguments = &.{"-i"} },
    .{ .executable = "tcsh", .name = "Tcsh", .arguments = &.{"-i"} },
    .{ .executable = "csh", .name = "Csh", .arguments = &.{"-i"} },
    .{ .executable = "elvish", .name = "Elvish" },
    .{ .executable = "xonsh", .name = "Xonsh", .arguments = &.{"-i"} },
    .{ .executable = "osh", .name = "Oils osh", .arguments = &.{"-i"} },
    .{ .executable = "ysh", .name = "Oils ysh", .arguments = &.{"-i"} },
    .{ .executable = "python3", .name = "Python", .kind = .repl, .arguments = &.{"-q"} },
    .{ .executable = "python", .name = "Python", .kind = .repl, .arguments = &.{"-q"} },
    .{ .executable = "ipython", .name = "IPython", .kind = .repl },
    .{ .executable = "node", .name = "Node.js", .kind = .repl, .arguments = &.{"--interactive"} },
    .{ .executable = "irb", .name = "Ruby IRB", .kind = .repl },
    .{ .executable = "lua", .name = "Lua", .kind = .repl, .arguments = &.{"-i"} },
    .{ .executable = "luajit", .name = "LuaJIT", .kind = .repl, .arguments = &.{"-i"} },
    .{ .executable = "julia", .name = "Julia", .kind = .repl },
    .{ .executable = "R", .name = "R", .kind = .repl, .arguments = &.{"--no-save"} },
    .{ .executable = "jshell", .name = "Java JShell", .kind = .repl },
    .{ .executable = "iex", .name = "Elixir IEx", .kind = .repl },
    .{ .executable = "ghci", .name = "Haskell GHCi", .kind = .repl },
    .{ .executable = "utop", .name = "OCaml UTop", .kind = .repl },
    .{ .executable = "sqlite3", .name = "SQLite", .kind = .repl },
};

/// Owns one bounded menu snapshot. Rebuilding or disabling discovery cannot alter live panes.
pub const Catalogue = struct {
    arena: std.heap.ArenaAllocator,
    entries: [limit]Entry = undefined,
    count: u16 = 0,
    visited: [files_limit][]const u8 = undefined,
    files: u8 = 0,
    bytes: usize = 0,
    inspected: usize = 0,

    fn init(allocator: std.mem.Allocator) Catalogue {
        return .{ .arena = .init(allocator) };
    }
    /// Discovers only enabled sources; missing conventional files are ordinary absence.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, value: config.Schema) !*Catalogue {
        const self = try allocator.create(Catalogue);
        self.* = .init(allocator);
        errdefer self.destroy(allocator);
        if (value.discover_shells) try self.shells(io, env, "/etc/shells");
        if (value.discover_ssh_hosts) {
            const a = self.arena.allocator();
            const home = homePath(env) orelse return error.DiscoveryHomeMissing;
            const base = try std.fs.path.join(a, &.{ home, ".ssh" });
            const user_file = try std.fs.path.join(a, &.{ base, "config" });
            if (try resolveExecutable(a, io, .cwd(), env.get("PATH") orelse "", "ssh")) |ssh| {
                try self.sshFile(io, env, user_file, base, ssh, 0);
                if (win32) {
                    if (env.get("ProgramData")) |data| {
                        const system_base = try std.fs.path.join(a, &.{ data, "ssh" });
                        const system_file = try std.fs.path.join(a, &.{ system_base, "ssh_config" });
                        try self.sshFile(io, env, system_file, system_base, ssh, 0);
                    }
                } else try self.sshFile(io, env, "/etc/ssh/ssh_config", "/etc/ssh", ssh, 0);
            }
        }
        return self;
    }
    /// Releases the complete snapshot, including all decoded paths and argument arrays.
    pub fn destroy(self: *Catalogue, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
    fn add(self: *Catalogue, kind: Kind, name: []const u8, program: []const u8, arguments: ?[]const []const u8) !void {
        for (self.entries[0..self.count]) |entry| {
            if (kind == .ssh and entry.kind == .ssh and std.ascii.eqlIgnoreCase(name, entry.recipe.name)) return;
            if (kind != .ssh and entry.kind != .ssh and (std.mem.eql(u8, program, entry.recipe.shell) or std.mem.eql(u8, name, entry.recipe.name))) return;
        }
        if (self.count == limit) return error.DiscoveryEntryLimit;
        const a = self.arena.allocator();
        const copied_args: ?[]const []const u8 = if (arguments) |args| blk: {
            const copies = try a.alloc([]const u8, args.len);
            for (args, copies) |arg, *copy| copy.* = try a.dupe(u8, arg);
            break :blk copies;
        } else null;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(if (kind == .ssh) name else program, &hash, .{});
        const hex = std.fmt.bytesToHex(hash[0..16].*, .lower);
        self.entries[self.count] = .{ .kind = kind, .recipe = .{
            .id = try std.fmt.allocPrint(a, "auto.{s}.{s}", .{ @tagName(kind), hex }),
            .name = try a.dupe(u8, name),
            .shell = try a.dupe(u8, program),
            .arguments = copied_args,
        } };
        self.count += 1;
    }
    fn shells(self: *Catalogue, io: std.Io, env: *const std.process.Environ.Map, shells_file: []const u8) !void {
        const a = self.arena.allocator();
        if (win32) {
            const shell = env.get("ComSpec") orelse "cmd";
            if (try resolveExecutable(a, io, .cwd(), env.get("PATH") orelse "", shell)) |program|
                try self.add(.shell, "Command Prompt", program, &.{"/D"});
        }
        for (presets) |preset| if (try resolveExecutable(a, io, .cwd(), env.get("PATH") orelse "", preset.executable)) |program| {
            try self.add(preset.kind, preset.name, program, preset.arguments);
        };
        if (win32) return;
        const bytes = (try self.read(io, shells_file)) orelse return;
        defer a.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
            if (line.len == 0) continue;
            if (!std.fs.path.isAbsolute(line)) return error.InvalidShellsFile;
            if (try resolveExecutable(a, io, .cwd(), "", line)) |program| {
                const name = std.fs.path.basename(line);
                var known = false;
                for (presets) |preset| if (preset.kind == .shell and std.mem.eql(u8, name, preset.executable)) {
                    try self.add(.shell, preset.name, program, preset.arguments);
                    known = true;
                    break;
                };
                if (!known) try self.add(.shell, name, program, null);
            }
        }
    }
    fn read(self: *Catalogue, io: std.Io, file: []const u8) !?[]u8 {
        if (file.len == 0 or file.len >= path_limit) return error.DiscoveryPathLimit;
        const dir = std.Io.Dir.cwd();
        const stat = dir.statFile(io, file, .{}) catch |failure| {
            if (failure == error.FileNotFound) return null;
            return failure;
        };
        if (stat.kind != .file) return error.InvalidDiscoveryFile;
        if (stat.size > file_limit or stat.size > total_file_limit - self.bytes) return error.DiscoveryFileLimit;
        const bytes = try dir.readFileAlloc(io, file, self.arena.allocator(), .limited(@min(file_limit, total_file_limit - self.bytes)));
        self.bytes += bytes.len;
        if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidDiscoveryText;
        return bytes;
    }
    fn sshFile(self: *Catalogue, io: std.Io, env: *const std.process.Environ.Map, file: []const u8, base: []const u8, ssh: []const u8, depth: u8) SshError!void {
        if (depth >= depth_limit) return error.SshIncludeDepth;
        const a = self.arena.allocator();
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(io, file, a) catch |failure| {
            if (failure == error.FileNotFound) return;
            return failure;
        };
        var retained = false;
        defer if (!retained) a.free(canonical);
        for (self.visited[0..self.files]) |seen| if (std.mem.eql(u8, canonical, seen)) return;
        if (self.files == files_limit) return error.SshIncludeFileLimit;
        self.visited[self.files] = canonical;
        retained = true;
        self.files += 1;
        const bytes = (try self.read(io, canonical)) orelse return;
        defer a.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const split = std.mem.indexOfAny(u8, line, " \t=") orelse line.len;
            const key = line[0..split];
            if (!std.ascii.eqlIgnoreCase(key, "Host") and !std.ascii.eqlIgnoreCase(key, "Include")) continue;
            var tokens: Tokens = .{ .bytes = std.mem.trimStart(u8, line[split..], " \t=") };
            while (try tokens.next()) |token| {
                if (std.ascii.eqlIgnoreCase(key, "Host")) {
                    if (std.mem.indexOfAny(u8, token, "*?![") != null) continue;
                    if (!alias(token)) return error.InvalidSshAlias;
                    try self.add(.ssh, token, ssh, &.{ "-t", "--", token });
                } else {
                    var temporary = std.heap.ArenaAllocator.init(self.arena.child_allocator);
                    defer temporary.deinit();
                    const pattern = try includePath(temporary.allocator(), env, token, base);
                    var matches: Matches = .{ .allocator = temporary.allocator(), .inspected = &self.inspected };
                    const disk = std.fs.path.diskDesignator(pattern);
                    const root = if (win32) disk else "/";
                    if (root.len == 0) return error.InvalidSshInclude;
                    try matches.expand(io, root, std.mem.trimStart(u8, pattern[disk.len..], path_separators), 0);
                    std.mem.sort([]const u8, matches.paths[0..matches.count], {}, struct {
                        fn less(_: void, left: []const u8, right: []const u8) bool {
                            return std.mem.lessThan(u8, left, right);
                        }
                    }.less);
                    for (matches.paths[0..matches.count]) |match| try self.sshFile(io, env, match, base, ssh, depth + 1);
                }
            }
        }
    }
};

/// Reconciles an explicit scan into a candidate configuration. Unscanned
/// sources are left alone; missing scanned entries become stale, while their
/// individual enable state survives. The caller stages the result for Save.
pub fn reconcile(current: *const config.Config, io: std.Io, found: *const Catalogue) !config.Config {
    const value = current.value;
    if (!value.discover_shells and !value.discover_ssh_hosts) return error.NoScanSources;
    var entries: [limit]config.ScannedProfile = undefined;
    var count = value.scanned_profiles.len;
    @memcpy(entries[0..count], value.scanned_profiles);
    for (entries[0..count]) |*entry| {
        if ((entry.kind == .ssh and value.discover_ssh_hosts) or (entry.kind != .ssh and value.discover_shells)) entry.stale = true;
    }
    for (found.entries[0..found.count]) |entry| {
        var matched = false;
        for (entries[0..count]) |*cached| {
            if (!std.mem.eql(u8, cached.recipe.id, entry.recipe.id)) continue;
            cached.kind = entry.kind;
            cached.recipe = entry.recipe;
            cached.stale = false;
            matched = true;
            break;
        }
        if (matched) continue;
        if (count == entries.len) return error.DiscoveryEntryLimit;
        entries[count] = .{ .kind = entry.kind, .recipe = entry.recipe };
        count += 1;
    }
    var candidate = value;
    candidate.scanned_profiles = entries[0..count];
    // A previously chosen discovery can disappear on rescan. Keep its cached
    // fact, but return new launches to Local until the user chooses a live one.
    for (candidate.scanned_profiles) |entry| {
        if (!entry.stale or !std.mem.eql(u8, candidate.default_profile, entry.recipe.id)) continue;
        candidate.default_profile = "local";
        break;
    }
    return config.Config.fromValue(current.allocator, io, candidate);
}

test "explicit rescans refresh facts, retain missing entries and preserve per-entry choices" {
    var current = try config.Config.parse(std.testing.allocator, std.testing.io,
        \\{"schema":1,"terminal_font_pixels":15,"default_profile":"auto.ssh.old","discover_shells":true,"discover_ssh_hosts":true,"scanned_profiles":[{"kind":"shell","recipe":{"id":"auto.shell.bash","name":"Bash","shell":"/bin/bash"},"enabled":false},{"kind":"ssh","recipe":{"id":"auto.ssh.old","name":"Old host","shell":"/usr/bin/ssh"}}]}
    );
    defer current.deinit();
    var found = Catalogue.init(std.testing.allocator);
    defer found.arena.deinit();
    found.entries[0] = .{ .kind = .shell, .recipe = .{ .id = "auto.shell.bash", .name = "Updated Bash", .shell = "/usr/bin/bash" } };
    found.entries[1] = .{ .kind = .ssh, .recipe = .{ .id = "auto.ssh.new", .name = "New host", .shell = "/usr/bin/ssh" } };
    found.count = 2;
    var staged = try reconcile(&current, std.testing.io, &found);
    defer staged.deinit();
    try std.testing.expectEqual(@as(usize, 3), staged.value.scanned_profiles.len);
    try std.testing.expectEqualStrings("Updated Bash", staged.value.scanned_profiles[0].recipe.name);
    try std.testing.expect(!staged.value.scanned_profiles[0].enabled and !staged.value.scanned_profiles[0].stale);
    try std.testing.expect(staged.value.scanned_profiles[1].enabled and staged.value.scanned_profiles[1].stale);
    try std.testing.expect(staged.value.scanned_profiles[2].enabled and !staged.value.scanned_profiles[2].stale);
    try std.testing.expectEqualStrings("local", (try staged.defaultProfile()).id);
    try std.testing.expectEqualStrings("auto.ssh.old", (try current.defaultProfile()).id);
    try std.testing.expectEqualStrings("Old host", current.value.scanned_profiles[1].recipe.name);
    try std.testing.expect(!current.value.scanned_profiles[1].stale);

    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    try staged.saveAt(std.testing.io, temporary.dir, "app.json");
    var persisted = try config.Config.loadAt(std.testing.allocator, std.testing.io, temporary.dir, "app.json");
    defer persisted.deinit();
    try std.testing.expect(persisted.value.scanned_profiles[1].stale);
    try std.testing.expect(!persisted.value.scanned_profiles[0].enabled);

    var partial_schema = persisted.value;
    partial_schema.discover_shells = false;
    var partial = try config.Config.fromValue(std.testing.allocator, std.testing.io, partial_schema);
    defer partial.deinit();
    found.entries[0] = found.entries[1];
    found.count = 1;
    var ssh_only = try reconcile(&partial, std.testing.io, &found);
    defer ssh_only.deinit();
    try std.testing.expect(!ssh_only.value.scanned_profiles[0].stale);
    try std.testing.expect(!ssh_only.value.scanned_profiles[0].enabled);
    try std.testing.expect(ssh_only.value.scanned_profiles[1].stale);
    var no_sources = config.Config.defaults(std.testing.allocator);
    defer no_sources.deinit();
    try std.testing.expectError(error.NoScanSources, reconcile(&no_sources, std.testing.io, &found));
}

// The recursive reader has one exact error set; recursion cannot infer it.
const SshError = std.Io.Dir.RealPathFileAllocError ||
    @typeInfo(@typeInfo(@TypeOf(Catalogue.read)).@"fn".return_type.?).error_union.error_set ||
    @typeInfo(@typeInfo(@TypeOf(Catalogue.add)).@"fn".return_type.?).error_union.error_set ||
    @typeInfo(@typeInfo(@TypeOf(includePath)).@"fn".return_type.?).error_union.error_set ||
    @typeInfo(@typeInfo(@TypeOf(Tokens.next)).@"fn".return_type.?).error_union.error_set ||
    GlobError || error{ SshIncludeDepth, SshIncludeFileLimit, InvalidSshAlias };

/// Resolve an executable against the selected child directory and PATH; paths
/// containing slashes bypass PATH. Own the absolute candidate, preserving symlink names.
pub fn resolveExecutable(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, name: []const u8) !?[]const u8 {
    if (path.len > 64 * 1024) return error.DiscoveryPathLimit;
    if (name.len == 0 or name.len >= path_limit or std.mem.indexOfScalar(u8, name, 0) != null) return error.DiscoveryPathLimit;
    const direct = std.mem.indexOfAny(u8, name, path_separators) != null;
    if (win32 and std.fs.path.diskDesignator(name).len != 0 and !std.fs.path.isAbsolute(name)) return null;
    const suffix = win32 and std.fs.path.extension(name).len == 0;
    const executable = if (suffix) try std.fmt.allocPrint(a, "{s}.exe", .{name}) else name;
    defer if (suffix) a.free(executable);
    if (win32 and !std.ascii.eqlIgnoreCase(std.fs.path.extension(executable), ".exe")) return null;
    var directories = std.mem.splitScalar(u8, if (direct) "" else path, std.fs.path.delimiter);
    while (directories.next()) |raw_directory| {
        const directory = if (win32 and raw_directory.len >= 2 and raw_directory[0] == '"' and raw_directory[raw_directory.len - 1] == '"') raw_directory[1 .. raw_directory.len - 1] else raw_directory;
        const candidate = if (direct) try a.dupe(u8, executable) else try std.fs.path.join(a, &.{ if (directory.len == 0) "." else directory, executable });
        defer a.free(candidate);
        if (candidate.len >= path_limit) return error.DiscoveryPathLimit;
        if (win32) {
            // Inspect the entry itself before following ordinary filesystem
            // links. App Execution Aliases are reparse objects, not installed
            // executable files, and must not be opened or executed by a scan.
            const metadata = dir.statFile(io, candidate, .{ .follow_symlinks = false }) catch |failure| switch (failure) {
                error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NotDir, error.IsDir, error.BadPathName => continue,
                else => return failure,
            };
            const kind = if (metadata.kind == .sym_link) (dir.statFile(io, candidate, .{}) catch |failure| switch (failure) {
                error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NotDir, error.IsDir, error.BadPathName => continue,
                else => return failure,
            }).kind else metadata.kind;
            if (kind != .file) continue;
        } else {
            dir.access(io, candidate, .{ .execute = true }) catch |failure| {
                if (failure == error.FileNotFound or failure == error.AccessDenied or failure == error.PermissionDenied or failure == error.NotDir) {
                    if (direct) return null;
                    continue;
                }
                return failure;
            };
            if ((try dir.statFile(io, candidate, .{})).kind != .file) continue;
        }
        // Canonicalise the directory, preserving executable symlink names such as sh.
        const parent = try dir.realPathFileAlloc(io, std.fs.path.dirname(candidate) orelse ".", a);
        defer a.free(parent);
        return try std.fs.path.join(a, &.{ parent, std.fs.path.basename(candidate) });
    }
    return null;
}

fn homePath(env: *const std.process.Environ.Map) ?[]const u8 {
    return env.get(if (win32) "USERPROFILE" else "HOME");
}

/// Select the platform's inherited local shell without executing discovery candidates.
pub fn defaultShell(env: *const std.process.Environ.Map) error{ShellUnavailable}![]const u8 {
    if (win32) {
        const shell = env.get("ComSpec") orelse return error.ShellUnavailable;
        if (!std.fs.path.isAbsolute(shell)) return error.ShellUnavailable;
        return shell;
    }
    return env.get("SHELL") orelse "/bin/sh";
}
fn alias(value: []const u8) bool {
    if (value.len == 0 or value.len > 240 or value[0] == '-') return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "._-:+/%", byte) == null) return false;
    return true;
}
fn includePath(a: std.mem.Allocator, env: *const std.process.Environ.Map, input: []const u8, base: []const u8) ![]const u8 {
    var buffer: [path_limit]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var i: usize = 0;
    if (input.len >= 2 and input[0] == '~' and std.fs.path.isSep(input[1])) {
        try out.writeAll(homePath(env) orelse return error.DiscoveryHomeMissing);
        i = 1;
    } else if (std.mem.startsWith(u8, input, "~")) return error.UnsupportedSshInclude;
    while (i < input.len) {
        if (input[i] == '$' and i + 1 < input.len and input[i + 1] == '{') {
            const end = std.mem.indexOfScalarPos(u8, input, i + 2, '}') orelse return error.InvalidSshInclude;
            try out.writeAll(env.get(input[i + 2 .. end]) orelse return error.UnsupportedSshInclude);
            i = end + 1;
        } else if (input[i] == '%') {
            if (i + 1 == input.len) return error.InvalidSshInclude;
            switch (input[i + 1]) {
                '%' => try out.writeByte('%'),
                'd' => try out.writeAll(homePath(env) orelse return error.DiscoveryHomeMissing),
                else => return error.UnsupportedSshInclude,
            }
            i += 2;
        } else {
            try out.writeByte(input[i]);
            i += 1;
        }
    }
    const expanded = out.buffered();
    if (expanded.len == 0 or std.mem.indexOfScalar(u8, expanded, 0) != null) return error.InvalidSshInclude;
    const result = if (std.fs.path.isAbsolute(expanded)) try a.dupe(u8, expanded) else try std.fs.path.join(a, &.{ base, expanded });
    errdefer a.free(result);
    if (result.len >= path_limit or !std.fs.path.isAbsolute(result)) return error.DiscoveryPathLimit;
    return result;
}
const GlobError = std.mem.Allocator.Error || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error ||
    error{ SshIncludeFileLimit, SshIncludeDirectoryLimit, DiscoveryPathLimit, NoSpaceLeft, UnsupportedSshInclude, SshIncludePatternLimit };

// Match one Windows filesystem component with the SSH include glob operators.
// A single remembered '*' retry point bounds storage even for hostile input.
fn windowsGlob(pattern: []const u8, name: []const u8) GlobError!bool {
    if (name.len != 0 and name[0] == '.' and (pattern.len == 0 or pattern[0] != '.')) return false;
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    var steps: usize = 0;
    while (n < name.len) {
        steps += 1;
        if (steps > 64 * 1024) return error.SshIncludePatternLimit;
        if (p < pattern.len) {
            if (pattern[p] == '*') {
                p += 1;
                star = p;
                retry = n;
                continue;
            }
            const token = try globToken(pattern, p, name[n]);
            steps += token.next - p;
            if (token.matches) {
                p = token.next;
                n += 1;
                continue;
            }
        }
        p = star orelse return false;
        retry += 1;
        n = retry;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn globToken(pattern: []const u8, start: usize, byte: u8) GlobError!struct { next: usize, matches: bool } {
    const folded = std.ascii.toLower(byte);
    if (pattern[start] == '?') return .{ .next = start + 1, .matches = true };
    if (pattern[start] != '[') return .{ .next = start + 1, .matches = folded == std.ascii.toLower(pattern[start]) };
    var p = start + 1;
    const negate = p < pattern.len and (pattern[p] == '!' or pattern[p] == '^');
    if (negate) p += 1;
    const first = p;
    var matched = false;
    while (p < pattern.len) {
        if (pattern[p] == ']' and p != first) return .{ .next = p + 1, .matches = matched != negate };
        if (pattern[p] == '[' and p + 1 < pattern.len and std.mem.indexOfScalar(u8, ":.=", pattern[p + 1]) != null)
            return error.UnsupportedSshInclude;
        const low = std.ascii.toLower(pattern[p]);
        if (p + 2 < pattern.len and pattern[p + 1] == '-' and pattern[p + 2] != ']') {
            const high = std.ascii.toLower(pattern[p + 2]);
            matched = matched or (folded >= low and folded <= high);
            p += 3;
        } else {
            matched = matched or folded == low;
            p += 1;
        }
    }
    // An unclosed bracket is a literal, as in the POSIX component matcher.
    return .{ .next = start + 1, .matches = byte == '[' };
}

const Matches = struct {
    allocator: std.mem.Allocator,
    inspected: *usize,
    paths: [files_limit][]const u8 = undefined,
    count: u8 = 0,
    fn expand(self: *Matches, io: std.Io, base: []const u8, rest: []const u8, depth: u8) GlobError!void {
        if (depth == 32) return error.DiscoveryPathLimit;
        const split = std.mem.indexOfAny(u8, rest, path_separators) orelse rest.len;
        const component = rest[0..split];
        const tail = if (split < rest.len) rest[split + 1 ..] else null;
        var path_buffer: [path_limit]u8 = undefined;
        if (std.mem.indexOfAny(u8, component, "*?[") == null) {
            const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ base, component });
            if (tail) |next| return self.expand(io, path, next, depth + 1);
            return self.append(path);
        }
        var directory = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch |failure| {
            if (failure == error.FileNotFound or failure == error.NotDir) return;
            return failure;
        };
        defer directory.close(io);
        var pattern_buffer: [path_limit + 1]u8 = undefined;
        const pattern = try std.fmt.bufPrintSentinel(&pattern_buffer, "{s}", .{component}, 0);
        var iterator = directory.iterate();
        while (try iterator.next(io)) |entry| {
            if (self.inspected.* == 8192) return error.SshIncludeDirectoryLimit;
            self.inspected.* += 1;
            var name_buffer: [path_limit + 1]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&name_buffer, "{s}", .{entry.name}, 0);
            if (win32) {
                if (!try windowsGlob(component, entry.name)) continue;
            } else if (c.fnmatch(pattern.ptr, name.ptr, c.FNM_PERIOD) != 0) continue;
            const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ base, entry.name });
            if (tail) |next| try self.expand(io, path, next, depth + 1) else try self.append(path);
        }
    }
    fn append(self: *Matches, path: []const u8) (std.mem.Allocator.Error || error{SshIncludeFileLimit})!void {
        if (self.count == files_limit) return error.SshIncludeFileLimit;
        self.paths[self.count] = try self.allocator.dupe(u8, path);
        self.count += 1;
    }
};

const Tokens = struct {
    bytes: []const u8,
    scratch: [path_limit]u8 = undefined,
    fn next(self: *Tokens) error{ InvalidSshConfig, DiscoveryPathLimit }!?[]const u8 {
        self.bytes = std.mem.trimStart(u8, self.bytes, " \t\r");
        if (self.bytes.len == 0 or self.bytes[0] == '#') return null;
        var count: usize = 0;
        var quote: ?u8 = null;
        var i: usize = 0;
        while (i < self.bytes.len) : (i += 1) {
            const byte = self.bytes[i];
            if (byte == '\\') {
                i += 1;
                if (i == self.bytes.len) return error.InvalidSshConfig;
            } else if (quote) |q| {
                if (byte == q) {
                    quote = null;
                    continue;
                }
            } else if (byte == '"' or byte == '\'') {
                quote = byte;
                continue;
            } else if (byte == '#' or byte == ' ' or byte == '\t' or byte == '\r') break;
            if (count == self.scratch.len) return error.DiscoveryPathLimit;
            self.scratch[count] = self.bytes[i];
            count += 1;
        }
        if (quote != null) return error.InvalidSshConfig;
        self.bytes = self.bytes[i..];
        return self.scratch[0..count];
    }
};

test "SSH alias discovery follows quoted relative Includes, deduplicates cycles and never evaluates commands" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = std.testing.io;
    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try temporary.dir.createDir(io, "conf space", .default_dir);
    try temporary.dir.writeFile(io, .{ .sub_path = "config", .data = "Host first other *.wild !excluded [ab]ox\nInclude \"conf space/*.conf\"\nMatch exec \"touch NEVER\"\nProxyCommand $(touch NEVER)\nHost first\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "conf space/a.conf", .data = "hOsT=third # note\nHost .host machine/.host\nInclude config\n" });
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", root);
    var catalogue = Catalogue.init(std.testing.allocator);
    defer catalogue.arena.deinit();
    const file = try std.fs.path.join(std.testing.allocator, &.{ root, "config" });
    defer std.testing.allocator.free(file);
    try catalogue.sshFile(io, &env, file, root, "/usr/bin/ssh", 0);
    try std.testing.expectEqual(@as(u16, 5), catalogue.count);
    try std.testing.expectEqualStrings("third", catalogue.entries[2].recipe.name);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-t", "--", "third" }), catalogue.entries[2].recipe.arguments.?);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "NEVER", .{}));
    var recipe = try config.Recipe.copy(std.testing.allocator, catalogue.entries[2].recipe);
    defer recipe.deinit();
    catalogue.entries[2].recipe = .{};
    try std.testing.expectEqualStrings("third", recipe.value.arguments.?[2]);
}

test "Win32 desktop executable, config and read-only profile discovery" {
    if (!win32) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = try std.process.Environ.createMap(std.testing.environ, a);
    defer env.deinit();
    const shell = try defaultShell(&env);
    const system_dir = std.fs.path.dirname(shell) orelse return error.ShellUnavailable;
    const ssh_dir = try std.fs.path.join(a, &.{ system_dir, "OpenSSH" });
    defer a.free(ssh_dir);
    const path = try std.fmt.allocPrint(a, "\"{s}\";{s};{s}", .{ system_dir, ssh_dir, env.get("PATH") orelse "" });
    defer a.free(path);
    try env.put("PATH", path);
    const resolved = (try resolveExecutable(a, io, .cwd(), path, "cmd")) orelse return error.ExecutableNotFound;
    defer a.free(resolved);
    try std.testing.expect(std.ascii.eqlIgnoreCase(std.fs.path.basename(resolved), "cmd.exe"));
    try std.testing.expect(try resolveExecutable(a, io, .cwd(), path, "cmd.bat") == null);

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try env.put("USERPROFILE", root);
    try env.put("ProgramData", root);
    try env.put("APPDATA", root);
    if (env.orderedRemove("XDG_CONFIG_HOME")) {}
    const expected_config = try std.fs.path.join(a, &.{ root, "howl", "app.json" });
    defer a.free(expected_config);
    const config_path = try config.Config.path(a, &env);
    defer a.free(config_path);
    try std.testing.expectEqualStrings(expected_config, config_path);
    var cfg = config.Config.defaults(a);
    defer cfg.deinit();
    try cfg.save(io, &env);
    var loaded = try config.Config.load(a, io, &env);
    defer loaded.deinit();
    try std.testing.expectEqual(cfg.value.terminal_font_pixels, loaded.value.terminal_font_pixels);

    try temporary.dir.createDirPath(io, ".ssh/conf space");
    try temporary.dir.writeFile(io, .{ .sub_path = ".ssh/config", .data = "Host first\nInclude \"conf space/[a-c]?.conf\"\nMatch exec \"touch NEVER\"\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = ".ssh/conf space/a1.conf", .data = "Host third\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = ".ssh/conf space/z1.conf", .data = "Host excluded\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = ".ssh/conf space/.a1.conf", .data = "Host hidden\n" });
    loaded.value.discover_shells = true;
    loaded.value.discover_ssh_hosts = true;
    const catalogue = try Catalogue.create(a, io, &env, loaded.value);
    defer catalogue.destroy(a);
    var shell_found = false;
    var aliases: usize = 0;
    for (catalogue.entries[0..catalogue.count]) |entry| {
        if (entry.kind == .shell and std.mem.eql(u8, entry.recipe.name, "Command Prompt")) shell_found = true;
        if (entry.kind == .ssh) {
            try std.testing.expect(std.mem.eql(u8, entry.recipe.name, "first") or std.mem.eql(u8, entry.recipe.name, "third"));
            aliases += 1;
        }
    }
    try std.testing.expect(shell_found);
    try std.testing.expectEqual(@as(usize, 2), aliases);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "NEVER", .{}));
    if (try resolveExecutable(a, io, .cwd(), path, "pwsh")) |powershell| {
        defer a.free(powershell);
        for (catalogue.entries[0..catalogue.count]) |entry| {
            if (entry.kind == .shell and std.ascii.eqlIgnoreCase(entry.recipe.shell, powershell)) break;
        } else return error.MissingPowerShellProfile;
        std.debug.print("Win32 desktop PowerShell={s}\n", .{powershell});
    }
    std.debug.print("Win32 desktop profiles: {d}, SSH aliases: {d}, local executable: {s}\n", .{ catalogue.count, aliases, resolved });
}

test "discovery rejects ambiguous aliases, unsupported expansions, malformed quotes and explicit bounds" {
    try std.testing.expect(!alias("-oProxyCommand=bad"));
    try std.testing.expect(!alias("$(echo bad)"));
    try std.testing.expect(alias("server:22"));
    try std.testing.expect(alias("machine/.host"));
    try std.testing.expect(alias("vsock%3"));
    var tokens: Tokens = .{ .bytes = "\"broken" };
    try std.testing.expectError(error.InvalidSshConfig, tokens.next());
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/test");
    try env.put("PART", "hosts/*.conf");
    try std.testing.expectError(error.UnsupportedSshInclude, includePath(std.testing.allocator, &env, "%h/conf", "/unused"));
    const expanded = try includePath(std.testing.allocator, &env, "~/.ssh/$" ++ "{PART}", "/unused");
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("/home/test/.ssh/hosts/*.conf", expanded);
}

test "entry overflow and aggregate file limit fail without accepting an extra recipe" {
    var catalogue = Catalogue.init(std.testing.allocator);
    defer catalogue.arena.deinit();
    for (0..limit) |i| {
        var name: [32]u8 = undefined;
        const alias_name = try std.fmt.bufPrint(&name, "host-{d}", .{i});
        try catalogue.add(.ssh, alias_name, "/usr/bin/ssh", &.{ "-t", "--", alias_name });
    }
    try std.testing.expectError(error.DiscoveryEntryLimit, catalogue.add(.ssh, "extra", "/usr/bin/ssh", &.{ "-t", "--", "extra" }));
    try std.testing.expectEqual(@as(u16, limit), catalogue.count);
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = "Host x\n" });
    const file = try temporary.dir.realPathFileAlloc(std.testing.io, "config", std.testing.allocator);
    defer std.testing.allocator.free(file);
    catalogue.bytes = total_file_limit;
    try std.testing.expectError(error.DiscoveryFileLimit, catalogue.read(std.testing.io, file));
}

fn allocationProof(a: std.mem.Allocator) !void {
    const catalogue = try a.create(Catalogue);
    catalogue.* = .init(a);
    defer catalogue.destroy(a);
    try catalogue.add(.ssh, "alias", "/usr/bin/ssh", &.{ "-t", "--", "alias" });
    var recipe = try config.Recipe.copy(a, catalogue.entries[0].recipe);
    defer recipe.deinit();
}
test "discovery and recipe ownership release every allocation on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProof, .{});
}

test "installed discovery uses executable files, preserves per-program flags and never starts candidates" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = std.testing.io;
    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    for ([_][]const u8{ "nu", "node" }) |name| try temporary.dir.writeFile(io, .{
        .sub_path = name,
        .data = "#!/bin/sh\nprintf ran > MUST_NOT_RUN\n",
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    try temporary.dir.createDir(io, "bash", .default_dir);
    try temporary.dir.writeFile(io, .{ .sub_path = "pwsh", .data = "not executable" });
    const shell = try std.fs.path.join(std.testing.allocator, &.{ root, "nu" });
    defer std.testing.allocator.free(shell);
    try temporary.dir.writeFile(io, .{ .sub_path = "shells", .data = shell });
    const shell_file = try std.fs.path.join(std.testing.allocator, &.{ root, "shells" });
    defer std.testing.allocator.free(shell_file);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", root);
    var catalogue = Catalogue.init(std.testing.allocator);
    defer catalogue.arena.deinit();
    try catalogue.shells(io, &env, shell_file);
    try std.testing.expectEqual(@as(u16, 2), catalogue.count);
    try std.testing.expectEqualStrings("Nushell", catalogue.entries[0].recipe.name);
    try std.testing.expectEqual(@as(usize, 0), catalogue.entries[0].recipe.arguments.?.len);
    try std.testing.expectEqualStrings("--interactive", catalogue.entries[1].recipe.arguments.?[0]);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "MUST_NOT_RUN", .{}));
}

test "include depth, directory scanning and match storage have independent finite bounds" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = std.testing.io;
    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    for (0..10) |index| {
        var name: [32]u8 = undefined;
        var data: [64]u8 = undefined;
        try temporary.dir.writeFile(io, .{
            .sub_path = try std.fmt.bufPrint(&name, "level-{d}", .{index}),
            .data = try std.fmt.bufPrint(&data, "Include level-{d}\n", .{index + 1}),
        });
    }
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var catalogue = Catalogue.init(std.testing.allocator);
    defer catalogue.arena.deinit();
    const first = try std.fs.path.join(std.testing.allocator, &.{ root, "level-0" });
    defer std.testing.allocator.free(first);
    try std.testing.expectError(error.SshIncludeDepth, catalogue.sshFile(io, &env, first, root, "/usr/bin/ssh", 0));
    var examined: usize = 8192;
    var matches: Matches = .{ .allocator = std.testing.allocator, .inspected = &examined };
    try std.testing.expectError(error.SshIncludeDirectoryLimit, matches.expand(io, root, "*", 0));
    matches.count = files_limit;
    try std.testing.expectError(error.SshIncludeFileLimit, matches.append("extra"));
}
