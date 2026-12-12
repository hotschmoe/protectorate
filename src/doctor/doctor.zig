const std = @import("std");
const builtin = @import("builtin");
const git_process = @import("../git_process.zig");
const schema = @import("../api/schema.zig");

pub fn run_checks(
    arena: std.mem.Allocator,
    io: std.Io,
    user_home: ?[]const u8,
) !schema.DoctorReport {
    const now_ms: i64 = std.Io.Clock.real.now(io).toMilliseconds();

    const harnesses = try check_harnesses(arena, io, user_home);
    var problems: std.ArrayList([]const u8) = .empty;

    const gh_ok = probe_ok(arena, io, &.{ "gh", "auth", "status" });
    const sandbox_ok = if (builtin.os.tag == .linux)
        (probe_ok(arena, io, &.{ "bwrap", "--ro-bind", "/", "/", "--", "/bin/true" }) or probe_landlock())
    else if (builtin.os.tag == .windows)
        true
    else
        false;
    if (builtin.os.tag == .linux and !sandbox_ok) {
        try problems.append(arena, "neither bubblewrap (bwrap) nor Landlock LSM available");
    } else if (builtin.os.tag == .macos and !sandbox_ok) {
        try problems.append(arena, "sandbox isolation unavailable on macOS (commands run unsandboxed)");
    }
    if (git_process.run(arena, io, .version, null, &.{"--version"}, 4096)) |res| {
        if (!res.term.success()) try problems.append(arena, "git --version failed");
    } else |err| {
        try problems.append(arena, switch (err) {
            error.FileNotFound => "git binary not found",
            else => @errorName(err),
        });
    }

    return .{
        .checked_at_ms = .{ .ms = now_ms },
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .harnesses = harnesses,
        .gh_logged_in = gh_ok,
        .sandbox_ok = sandbox_ok,
        .problems = problems.items,
    };
}

pub fn check_harnesses(arena: std.mem.Allocator, io: std.Io, user_home: ?[]const u8) ![]const schema.DoctorHarness {
    const linux_env = read_self_environ(arena, io);
    var harnesses: std.ArrayList(schema.DoctorHarness) = .empty;
    const specs = [_]struct {
        name: []const u8,
        bin: []const u8,
        cred_rels: []const []const u8,
        env_keys: []const [:0]const u8,
        install: []const u8,
        update: []const []const u8,
    }{
        .{
            .name = "claude",
            .bin = "claude",
            .cred_rels = &.{".claude/.credentials.json"},
            .env_keys = &.{"ANTHROPIC_API_KEY"},
            .install = "npm i -g @anthropic-ai/claude-code",
            .update = &.{ "claude", "update" },
        },
        .{
            .name = "codex",
            .bin = "codex",
            .cred_rels = &.{".codex/auth.json"},
            .env_keys = &.{"OPENAI_API_KEY"},
            .install = "npm i -g @openai/codex",
            .update = &.{ "codex", "update" },
        },
        .{
            .name = "grok",
            .bin = "grok",
            .cred_rels = &.{ ".grok/auth.json", ".grok/user-settings.json" },
            .env_keys = &.{"XAI_API_KEY"},
            .install = "npm i -g @vibe-kit/grok-cli",
            .update = &.{ "grok", "update" },
        },
        .{
            .name = "antigravity",
            .bin = "agy",
            .cred_rels = &.{".gemini"},
            .env_keys = &.{"GEMINI_API_KEY"},
            .install = "https://antigravity.google/docs/getting-started",
            .update = &.{ "agy", "update" },
        },
        .{
            .name = "pi",
            .bin = "pi",
            .cred_rels = &.{ ".pi/agent/models.json", ".pi/agent/auth.json" },
            .env_keys = &.{ "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "XAI_API_KEY", "GEMINI_API_KEY" },
            .install = "npm i -g @mariozechner/pi-coding-agent",
            .update = &.{ "pi", "update", "self" },
        },
    };

    for (specs) |sp| {
        const ver = probe_version(arena, io, &.{ sp.bin, "--version" });
        const present = ver != null;
        var login = false;
        if (user_home) |h| {
            for (sp.cred_rels) |rel| {
                if (home_path_exists(arena, io, h, rel)) {
                    login = true;
                    break;
                }
            }
        }
        if (!login) {
            for (sp.env_keys) |ek| {
                if (has_env_nonempty(arena, linux_env, ek)) {
                    login = true;
                    break;
                }
            }
        }
        var reasons: std.ArrayList([]const u8) = .empty;
        if (!present) try reasons.append(arena, "binary not on PATH");
        if (!login) try reasons.append(arena, "credentials not found");

        const resolved_path = if (present) (resolve_bin_path(arena, io, linux_env, sp.bin) orelse sp.bin) else "";

        try harnesses.append(arena, .{
            .name = sp.name,
            .present = present,
            .path = resolved_path,
            .version = ver orelse "",
            .install = sp.install,
            .login = login,
            .eligible = present and login,
            .reasons = reasons.items,
            .update = sp.update,
        });
    }

    return harnesses.items;
}

fn home_path_exists(arena: std.mem.Allocator, io: std.Io, home: []const u8, rel: []const u8) bool {
    const p = std.fs.path.join(arena, &.{ home, rel }) catch return false;
    if (p.len == 0) return false;
    if (std.Io.Dir.cwd().statFile(io, p, .{})) |_| return true else |_| {}
    if (std.Io.Dir.cwd().openDir(io, p, .{})) |dval| {
        var d = dval;
        d.close(io);
        return true;
    } else |_| {}
    return false;
}

fn read_self_environ(arena: std.mem.Allocator, io: std.Io) ?[]const u8 {
    if (comptime builtin.os.tag != .linux or builtin.link_libc) return null;
    var f = std.Io.Dir.cwd().openFile(io, "/proc/self/environ", .{}) catch return null;
    defer f.close(io);
    var out: std.ArrayList(u8) = .empty;
    var tmp: [8192]u8 = undefined;
    var bufs = [_][]u8{&tmp};
    while (out.items.len < 256 * 1024) {
        const n = f.readStreaming(io, &bufs) catch break;
        if (n == 0) break;
        out.appendSlice(arena, tmp[0..n]) catch break;
    }
    return out.items;
}

fn env_get(arena: std.mem.Allocator, linux_env: ?[]const u8, key: [:0]const u8) ?[]const u8 {
    if (comptime builtin.os.tag == .windows) {
        const wkey = std.unicode.wtf8ToWtf16LeAllocZ(arena, key) catch return null;
        const env: std.process.Environ = .{ .block = .global };
        const wval = env.getWindows(wkey.ptr) orelse return null;
        return std.unicode.wtf16LeToWtf8Alloc(arena, wval) catch null;
    } else if (comptime builtin.link_libc) {
        const val = std.c.getenv(key.ptr) orelse return null;
        return arena.dupe(u8, std.mem.sliceTo(val, 0)) catch null;
    } else if (comptime builtin.os.tag == .linux) {
        const raw = linux_env orelse return null;
        var it = std.mem.splitScalar(u8, raw, 0);
        while (it.next()) |entry| {
            if (entry.len > key.len and entry[key.len] == '=' and std.mem.startsWith(u8, entry, key)) {
                return entry[key.len + 1 ..];
            }
        }
        return null;
    } else {
        return null;
    }
}

fn has_env_nonempty(arena: std.mem.Allocator, linux_env: ?[]const u8, key: [:0]const u8) bool {
    const v = env_get(arena, linux_env, key) orelse return false;
    return v.len > 0;
}

fn resolve_bin_path(arena: std.mem.Allocator, io: std.Io, linux_env: ?[]const u8, bin: []const u8) ?[]const u8 {
    const path_val = env_get(arena, linux_env, "PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_val, std.fs.path.delimiter);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (comptime builtin.os.tag == .windows) {
            const exts = [_][]const u8{ "", ".exe", ".cmd", ".bat" };
            for (exts) |ext| {
                const name = if (ext.len == 0) bin else (std.fmt.allocPrint(arena, "{s}{s}", .{ bin, ext }) catch continue);
                const cand = std.fs.path.join(arena, &.{ dir, name }) catch continue;
                const st = std.Io.Dir.cwd().statFile(io, cand, .{}) catch continue;
                if (st.kind == .file) return cand;
            }
        } else {
            const cand = std.fs.path.join(arena, &.{ dir, bin }) catch continue;
            const st = std.Io.Dir.cwd().statFile(io, cand, .{}) catch continue;
            if (st.kind != .file) continue;
            if (comptime std.Io.File.Permissions.has_executable_bit) {
                if (st.permissions.toMode() & 0o111 == 0) continue;
            }
            return cand;
        }
    }
    return null;
}

fn probe_version(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) ?[]const u8 {
    const res = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch return null;
    if (!res.term.success()) return null;
    const raw = if (res.stdout.len > 0) res.stdout else res.stderr;
    const first_line = std.mem.sliceTo(raw, '\n');
    return arena.dupe(u8, std.mem.trim(u8, first_line, " \t\r")) catch null;
}

fn probe_ok(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) bool {
    const res = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(8192),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch return false;
    return res.term.success();
}

fn probe_landlock() bool {
    if (comptime builtin.os.tag != .linux) return false;
    const rc = std.os.linux.syscall3(.landlock_create_ruleset, 0, 0, 1);
    return std.os.linux.errno(rc) == .SUCCESS and rc >= 1;
}
