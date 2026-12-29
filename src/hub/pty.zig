const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const schema = @import("../api/schema.zig");
const byte_ring = @import("../net/byte_ring.zig");
const child_process = @import("../child_process.zig");

pub const max_sessions: usize = 16;
pub const exited_ttl_ms: i64 = 5 * 60 * 1000;
pub const ring_capacity: usize = 4 << 20;
pub const max_write_bytes: usize = 16 << 10;
pub const max_read_bytes: usize = 128 << 10;
pub const max_wait_ms: u32 = 5000;

const min_cols: u32 = 20;
const max_cols: u32 = 400;
const min_rows: u32 = 5;
const max_rows: u32 = 200;
const read_buf_bytes: usize = 8192;
const command_summary_max: usize = 512;
const write_deadline_ms: i64 = 500;
const reap_deadline_ms: i64 = 2000;
const ready_timeout_ms: i64 = 3000;
const spawn_timeout_ms: i64 = 5000;
const poll_slice_ms: i32 = 50;
const pts_prefix = "/dev/pts/";

comptime {
    tiger.comptime_assert(ring_capacity <= byte_ring.max_capacity, "pty ring capacity exceeds byte_ring max");
    tiger.comptime_assert(max_read_bytes <= ring_capacity, "pty max read exceeds ring capacity");
}

const Fd = if (builtin.os.tag == .linux) std.os.linux.fd_t else i32;
const Pid = if (builtin.os.tag == .linux) std.os.linux.pid_t else i32;

pub const EvictedSession = struct {
    sleeve_id: []const u8,
    session_id: u64,
};

pub const OpenRequest = struct {
    sleeve_id: []const u8,
    cwd: []const u8,
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    cols: u32 = 120,
    rows: u32 = 36,
    guard_exe: []const u8,
    is_shell: bool = false,
};

fn clamp_cols(cols: u32) u32 {
    return @max(min_cols, @min(cols, max_cols));
}

fn clamp_rows(rows: u32) u32 {
    return @max(min_rows, @min(rows, max_rows));
}

fn write_stderr(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

fn write_status_fd(fd: Fd, comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    var buf: [256]u8 = undefined;
    const slice = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var off: usize = 0;
    while (off < slice.len) {
        const rc = linux.write(fd, slice.ptr + off, slice.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => continue,
            else => return,
        }
    }
}

fn is_valid_slave_pts(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, pts_prefix)) return false;
    if (path.len <= pts_prefix.len or path.len > 32) return false;
    for (path[pts_prefix.len..]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

pub fn run_pty_exec(init: std.process.Init, args: []const []const u8) !u8 {
    if (comptime builtin.os.tag != .linux) {
        write_stderr(init.io, "protectorate __pty_exec: PTY takeover is only supported on Linux\n", .{});
        return 1;
    } else {
        const linux = std.os.linux;

        // Duplicate stderr to an O_CLOEXEC status fd before setsid/dup2 so any
        // setup or execve failure reaches the parent while successful execve
        // atomically closes it and signals EOF.
        var status_fd: linux.fd_t = undefined;
        while (true) {
            const dup_rc = linux.fcntl(2, linux.F.DUPFD_CLOEXEC, 3);
            const dup_err = linux.errno(dup_rc);
            switch (dup_err) {
                .SUCCESS => {
                    status_fd = @intCast(dup_rc);
                    break;
                },
                .INTR => continue,
                else => {
                    write_status_fd(2, "protectorate __pty_exec: fcntl(F_DUPFD_CLOEXEC) failed: {s}\n", .{@tagName(dup_err)});
                    return 1;
                },
            }
        }
        defer _ = linux.close(status_fd);

        if (args.len < 3 or !std.mem.eql(u8, args[1], "--")) {
            write_status_fd(status_fd, "protectorate __pty_exec: usage: __pty_exec <slave_pts_path> -- <argv...>\n", .{});
            return 1;
        }
        const slave_path = args[0];
        if (!is_valid_slave_pts(slave_path)) {
            write_status_fd(status_fd, "protectorate __pty_exec: invalid slave pts path\n", .{});
            return 1;
        }
        const inner_argv = args[2..];

        var path_buf: [64]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{slave_path}, 0) catch {
            write_status_fd(status_fd, "protectorate __pty_exec: slave pts path too long\n", .{});
            return 1;
        };

        const sid_rc = linux.setsid();
        const sid_err = linux.errno(sid_rc);
        if (sid_err != .SUCCESS) {
            write_status_fd(status_fd, "protectorate __pty_exec: setsid failed: {s}\n", .{@tagName(sid_err)});
            return 1;
        }

        const open_rc = linux.openat(linux.AT.FDCWD, path_z, .{ .ACCMODE = .RDWR }, 0);
        const open_err = linux.errno(open_rc);
        if (open_err != .SUCCESS) {
            write_status_fd(status_fd, "protectorate __pty_exec: open slave pts failed: {s}\n", .{@tagName(open_err)});
            return 1;
        }
        const slave_fd: linux.fd_t = @intCast(open_rc);

        const ctty_rc = linux.ioctl(slave_fd, linux.T.IOCSCTTY, 0);
        const ctty_err = linux.errno(ctty_rc);
        if (ctty_err != .SUCCESS) {
            _ = linux.close(slave_fd);
            write_status_fd(status_fd, "protectorate __pty_exec: TIOCSCTTY failed: {s}\n", .{@tagName(ctty_err)});
            return 1;
        }

        inline for ([3]linux.fd_t{ 0, 1, 2 }) |target_fd| {
            while (true) {
                const d_err = linux.errno(linux.dup2(slave_fd, target_fd));
                switch (d_err) {
                    .SUCCESS => break,
                    .INTR, .BUSY => continue,
                    else => {
                        if (slave_fd > 2) _ = linux.close(slave_fd);
                        write_status_fd(status_fd, "protectorate __pty_exec: dup2({d}) failed: {s}\n", .{ target_fd, @tagName(d_err) });
                        return 1;
                    },
                }
            }
        }
        if (slave_fd > 2) _ = linux.close(slave_fd);

        const err = std.process.replace(init.io, .{
            .argv = inner_argv,
            .environ_map = init.environ_map,
        });
        write_status_fd(status_fd, "protectorate __pty_exec: exec failed: {s}\n", .{@errorName(err)});
        return 1;
    }
}

const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    sleeve_id: []u8,
    command: []u8,
    session_id: u64,
    is_shell: bool,
    refs: std.atomic.Value(u32) = .init(1),
    stopping_atomic: std.atomic.Value(bool) = .init(false),

    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    write_mu: std.Io.Mutex = .init,

    master_fd: Fd = -1,
    fd_closed: bool = false,
    pid: Pid = 0,
    reaped: bool = false,

    stopping: bool = false,
    exited: bool = false,
    exited_at_ms: ?i64 = null,
    exit_code: ?i32 = null,
    cols: u32,
    rows: u32,
    ring: byte_ring.ByteRing,
    reader_thread: ?std.Thread = null,

    fn retain(self: *Session) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Session) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.deinit();
        }
    }

    fn deinit(self: *Session) void {
        tiger.assert(self.reader_thread == null);
        tiger.assert(self.fd_closed);
        self.ring.deinit(self.gpa);
        self.gpa.free(self.sleeve_id);
        self.gpa.free(self.command);
        self.gpa.destroy(self);
    }
};

pub const PtyManager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mu: std.Io.Mutex = .init,
    sessions: std.StringHashMapUnmanaged(*Session) = .empty,
    reserved_sleeves: std.StringHashMapUnmanaged(void) = .empty,
    unreaped_pids: std.ArrayList(Pid) = .empty,
    next_session_id: std.atomic.Value(u64) = .init(1),
    shutting_down: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) PtyManager {
        const now_ms: u64 = @bitCast(std.Io.Clock.real.now(io).toMilliseconds());
        const seed_id: u64 = ((now_ms & 0x0000_FFFF_FFFF_FFFF) << 16) | 1;
        tiger.assert(seed_id >= 1);
        return .{
            .gpa = gpa,
            .io = io,
            .next_session_id = .init(seed_id),
        };
    }

    pub fn deinit(self: *PtyManager) void {
        self.begin_shutdown();
        while (true) {
            self.mu.lockUncancelable(self.io);
            var it = self.sessions.iterator();
            const first = it.next() orelse {
                self.sessions.deinit(self.gpa);
                var rit = self.reserved_sleeves.keyIterator();
                while (rit.next()) |k| self.gpa.free(k.*);
                self.reserved_sleeves.deinit(self.gpa);
                self.sweep_unreaped_locked();
                self.unreaped_pids.deinit(self.gpa);
                self.mu.unlock(self.io);
                return;
            };
            const key = first.key_ptr.*;
            const kv = self.sessions.fetchRemove(key).?;
            self.mu.unlock(self.io);
            self.teardown_session(kv.value);
        }
    }

    pub fn begin_shutdown(self: *PtyManager) void {
        self.mu.lockUncancelable(self.io);
        self.shutting_down = true;
        self.sweep_unreaped_locked();
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const s = sp.*;
            s.stopping_atomic.store(true, .release);
            s.mu.lockUncancelable(self.io);
            s.stopping = true;
            s.cond.broadcast(self.io);
            if (comptime builtin.os.tag == .linux) {
                if (!s.reaped and s.pid > 0) {
                    const linux = std.os.linux;
                    _ = linux.kill(-s.pid, linux.SIG.KILL);
                    _ = linux.kill(s.pid, linux.SIG.KILL);
                }
            }
            s.mu.unlock(self.io);
        }
        self.mu.unlock(self.io);
    }

    pub fn kill_all_emergency(self: *PtyManager) void {
        if (comptime builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        const give_up = std.Io.Clock.awake.now(self.io).toMilliseconds() + 500;
        while (!self.mu.tryLock()) {
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= give_up) return;
            self.io.sleep(.fromMilliseconds(10), .awake) catch return;
        }
        defer self.mu.unlock(self.io);
        self.shutting_down = true;
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            const s = sp.*;
            s.stopping_atomic.store(true, .release);
            const s_give_up = std.Io.Clock.awake.now(self.io).toMilliseconds() + 20;
            var locked = s.mu.tryLock();
            while (!locked and std.Io.Clock.awake.now(self.io).toMilliseconds() < s_give_up) {
                self.io.sleep(.fromMilliseconds(1), .awake) catch break;
                locked = s.mu.tryLock();
            }
            if (locked) {
                if (!s.reaped and s.pid > 0) {
                    _ = linux.kill(-s.pid, linux.SIG.KILL);
                    _ = linux.kill(s.pid, linux.SIG.KILL);
                }
                s.mu.unlock(self.io);
            }
        }
    }

    pub fn reserve_slot(self: *PtyManager, arena: std.mem.Allocator, sleeve_id: []const u8) ![]const EvictedSession {
        if (sleeve_id.len == 0) return error.InvalidSleeveId;
        if (comptime builtin.os.tag != .linux) return error.PtyUnsupported;

        var to_teardown: std.ArrayList(*Session) = .empty;
        defer {
            for (to_teardown.items) |s| self.teardown_session(s);
            to_teardown.deinit(self.gpa);
        }

        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        self.sweep_unreaped_locked();
        if (self.shutting_down) return error.ShuttingDown;
        if (self.reserved_sleeves.contains(sleeve_id)) return error.Conflict;

        // Collect expired exited sessions and oldest non-expired exited session
        // before mutating self.sessions so errors never leave partial evictions.
        const EvictCandidate = struct {
            key: []const u8,
            session_id: u64,
        };
        var expired: std.ArrayList(EvictCandidate) = .empty;
        defer expired.deinit(self.gpa);
        var self_expired = false;
        var oldest_key: ?[]const u8 = null;
        var oldest_session_id: u64 = 0;
        var oldest_ts: i64 = std.math.maxInt(i64);
        {
            var it = self.sessions.iterator();
            while (it.next()) |e| {
                const s = e.value_ptr.*;
                const sid = s.session_id;
                s.mu.lockUncancelable(self.io);
                const exited = s.exited;
                const ts = s.exited_at_ms orelse std.math.minInt(i64);
                const is_expired = exited and (if (s.exited_at_ms) |t| (now_ms - t >= exited_ttl_ms) else true);
                s.mu.unlock(self.io);
                if (is_expired) {
                    try expired.append(self.gpa, .{ .key = e.key_ptr.*, .session_id = sid });
                    if (std.mem.eql(u8, e.key_ptr.*, sleeve_id)) {
                        self_expired = true;
                    }
                } else if (exited and (oldest_key == null or ts < oldest_ts)) {
                    oldest_key = e.key_ptr.*;
                    oldest_session_id = sid;
                    oldest_ts = ts;
                }
            }
        }
        if (self.sessions.contains(sleeve_id) and !self_expired) return error.Conflict;

        const remaining = self.sessions.count() - expired.items.len;
        const need_oldest = (remaining + self.reserved_sleeves.count() >= max_sessions);
        if (need_oldest and oldest_key == null) return error.TooManyTerminals;
        const evict_oldest: ?[]const u8 = if (need_oldest) oldest_key else null;

        const evict_count = expired.items.len + @intFromBool(evict_oldest != null);
        const evicted = try arena.alloc(EvictedSession, evict_count);
        for (expired.items, 0..) |item, i| {
            evicted[i] = .{
                .sleeve_id = try arena.dupe(u8, item.key),
                .session_id = item.session_id,
            };
        }
        if (evict_oldest) |k| {
            evicted[expired.items.len] = .{
                .sleeve_id = try arena.dupe(u8, k),
                .session_id = oldest_session_id,
            };
        }

        try to_teardown.ensureTotalCapacity(self.gpa, evict_count);
        const key_dup = try self.gpa.dupe(u8, sleeve_id);
        errdefer self.gpa.free(key_dup);
        try self.reserved_sleeves.ensureUnusedCapacity(self.gpa, 1);

        for (expired.items) |item| {
            const kv = self.sessions.fetchRemove(item.key).?;
            to_teardown.appendAssumeCapacity(kv.value);
        }
        if (evict_oldest) |k| {
            const kv = self.sessions.fetchRemove(k).?;
            to_teardown.appendAssumeCapacity(kv.value);
        }
        self.reserved_sleeves.putAssumeCapacityNoClobber(key_dup, {});
        return evicted;
    }

    pub fn current_session_id(self: *PtyManager, sleeve_id: []const u8) ?u64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const s = self.sessions.get(sleeve_id) orelse return null;
        return s.session_id;
    }

    pub fn release_reservation(self: *PtyManager, sleeve_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.reserved_sleeves.fetchRemove(sleeve_id)) |kv| {
            self.gpa.free(kv.key);
        }
    }

    pub fn open_or_get(self: *PtyManager, arena: std.mem.Allocator, req: OpenRequest) !schema.TerminalStatus {
        if (req.sleeve_id.len == 0) return error.InvalidSleeveId;
        if (req.argv.len == 0) return error.EmptyArgv;
        if (req.guard_exe.len == 0) return error.InvalidGuardExe;
        if (comptime builtin.os.tag != .linux) return error.PtyUnsupported;
        if (try self.status(arena, req.sleeve_id)) |existing| return existing;
        _ = try self.reserve_slot(arena, req.sleeve_id);
        errdefer self.release_reservation(req.sleeve_id);
        return self.open_reserved(arena, req);
    }

    pub fn open_reserved(self: *PtyManager, arena: std.mem.Allocator, req: OpenRequest) !schema.TerminalStatus {
        if (req.sleeve_id.len == 0) return error.InvalidSleeveId;
        if (req.argv.len == 0) return error.EmptyArgv;
        if (req.guard_exe.len == 0) return error.InvalidGuardExe;
        if (comptime builtin.os.tag != .linux) {
            return error.PtyUnsupported;
        } else {
            const linux = std.os.linux;

            {
                self.mu.lockUncancelable(self.io);
                defer self.mu.unlock(self.io);
                if (self.shutting_down) return error.ShuttingDown;
                if (!self.reserved_sleeves.contains(req.sleeve_id)) return error.InvalidState;
                if (self.sessions.contains(req.sleeve_id)) return error.Conflict;
            }

            const cols = clamp_cols(req.cols);
            const rows = clamp_rows(req.rows);

            var committed = false;

            const ptmx_rc = linux.openat(linux.AT.FDCWD, "/dev/ptmx", .{
                .ACCMODE = .RDWR,
                .NOCTTY = true,
                .CLOEXEC = true,
                .NONBLOCK = true,
            }, 0);
            if (linux.errno(ptmx_rc) != .SUCCESS) return error.PtyOpenFailed;
            const master_fd: linux.fd_t = @intCast(ptmx_rc);
            errdefer if (!committed) {
                _ = linux.close(master_fd);
            };

            var unlock: c_int = 0;
            if (linux.errno(linux.ioctl(master_fd, linux.T.IOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS) {
                return error.PtyUnlockFailed;
            }

            var ptn: c_uint = 0;
            if (linux.errno(linux.ioctl(master_fd, linux.T.IOCGPTN, @intFromPtr(&ptn))) != .SUCCESS) {
                return error.PtyNumberFailed;
            }

            var slave_buf: [32]u8 = undefined;
            const slave_path = std.fmt.bufPrint(&slave_buf, "{s}{d}", .{ pts_prefix, ptn }) catch return error.PtyNumberFailed;

            const ws: std.posix.winsize = .{
                .row = @intCast(rows),
                .col = @intCast(cols),
                .xpixel = 0,
                .ypixel = 0,
            };
            if (linux.errno(linux.ioctl(master_fd, linux.T.IOCSWINSZ, @intFromPtr(&ws))) != .SUCCESS) {
                return error.PtyResizeFailed;
            }

            const sleeve_id_dup = try self.gpa.dupe(u8, req.sleeve_id);
            errdefer if (!committed) self.gpa.free(sleeve_id_dup);

            const cmd_dup = try build_command_summary(self.gpa, req.argv);
            errdefer if (!committed) self.gpa.free(cmd_dup);

            // Pre-allocate response strings before publishing so returning after commit is infallible.
            const resp_sleeve_id = try arena.dupe(u8, req.sleeve_id);
            const resp_cmd = try arena.dupe(u8, cmd_dup);

            var ring = try byte_ring.ByteRing.init(self.gpa, ring_capacity);
            errdefer if (!committed) ring.deinit(self.gpa);

            const s = try self.gpa.create(Session);
            errdefer if (!committed) self.gpa.destroy(s);

            const spawn_argv = try arena.alloc([]const u8, req.argv.len + 4);
            spawn_argv[0] = req.guard_exe;
            spawn_argv[1] = "__pty_exec";
            spawn_argv[2] = slave_path;
            spawn_argv[3] = "--";
            @memcpy(spawn_argv[4..], req.argv);

            const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{
                .raw = .fromMilliseconds(spawn_timeout_ms),
                .clock = .awake,
            });
            // Omit .pgid so child_process does not call setpgid(0, 0) before
            // __pty_exec establishes its session via setsid().
            const child = try child_process.spawn_until(self.io, .{
                .argv = spawn_argv,
                .cwd = .{ .path = req.cwd },
                .environ_map = req.env,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .pipe,
            }, deadline);
            const stderr_file = child.stderr;
            defer if (stderr_file) |ef| ef.close(self.io);

            const pid: linux.pid_t = child.id orelse return error.PtySpawnFailed;
            errdefer if (!committed) self.kill_and_reap_bounded(pid);

            const sf = stderr_file orelse return error.PtySpawnFailed;
            try self.wait_helper_ready(sf.handle);

            const session_id = self.next_session_id.fetchAdd(1, .monotonic);
            tiger.assert(session_id >= 1);
            s.* = .{
                .gpa = self.gpa,
                .io = self.io,
                .sleeve_id = sleeve_id_dup,
                .command = cmd_dup,
                .session_id = session_id,
                .is_shell = req.is_shell,
                .master_fd = master_fd,
                .pid = pid,
                .cols = cols,
                .rows = rows,
                .ring = ring,
            };

            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            if (self.shutting_down) return error.ShuttingDown;
            try self.sessions.ensureUnusedCapacity(self.gpa, 1);

            s.reader_thread = try std.Thread.spawn(.{}, reader_main, .{s});
            self.sessions.putAssumeCapacityNoClobber(s.sleeve_id, s);
            if (self.reserved_sleeves.fetchRemove(req.sleeve_id)) |kv| {
                self.gpa.free(kv.key);
            }
            committed = true;
            s.mu.lockUncancelable(self.io);
            const ret_cols = s.cols;
            const ret_rows = s.rows;
            const ret_head = s.ring.head_offset();
            const ret_tail = s.ring.tail_offset();
            const ret_exited = s.exited;
            const ret_exit_code = s.exit_code;
            s.mu.unlock(self.io);
            return .{
                .sleeve_id = resp_sleeve_id,
                .active = true,
                .session_id = session_id,
                .shell = req.is_shell,
                .cols = ret_cols,
                .rows = ret_rows,
                .head_offset = ret_head,
                .tail_offset = ret_tail,
                .exited = ret_exited,
                .exit_code = ret_exit_code,
                .command = resp_cmd,
            };
        }
    }

    fn wait_helper_ready(self: *PtyManager, fd: Fd) !void {
        if (comptime builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        const deadline_ms = std.Io.Clock.awake.now(self.io).toMilliseconds() + ready_timeout_ms;
        var err_buf: [512]u8 = undefined;
        var err_len: usize = 0;

        while (true) {
            const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (now_ms >= deadline_ms) {
                std.log.warn("pty helper readiness timed out after {d} ms", .{ready_timeout_ms});
                return error.PtySpawnFailed;
            }
            const rem_ms: i32 = @intCast(@min(deadline_ms - now_ms, @as(i64, poll_slice_ms)));
            var pfd = [1]linux.pollfd{.{
                .fd = fd,
                .events = linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR,
                .revents = 0,
            }};
            const prc = linux.poll(&pfd, 1, rem_ms);
            switch (linux.errno(prc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.PtySpawnFailed,
            }
            if (prc == 0) continue;

            var tmp: [256]u8 = undefined;
            const rrc = linux.read(fd, &tmp, tmp.len);
            switch (linux.errno(rrc)) {
                .SUCCESS => {
                    if (rrc == 0) {
                        if (err_len > 0) {
                            const msg = std.mem.trimEnd(u8, err_buf[0..err_len], "\r\n");
                            std.log.warn("pty helper failed: {s}", .{msg});
                            return error.PtySpawnFailed;
                        }
                        return;
                    }
                    const space = err_buf.len - err_len;
                    const take = @min(rrc, space);
                    @memcpy(err_buf[err_len .. err_len + take], tmp[0..take]);
                    err_len += take;
                    // Drain briefly to capture the rest of the error message before returning.
                    while (err_len < err_buf.len) {
                        const more = linux.read(fd, err_buf[err_len..].ptr, err_buf.len - err_len);
                        if (linux.errno(more) == .INTR) continue;
                        if (linux.errno(more) != .SUCCESS or more == 0) break;
                        err_len += more;
                    }
                    const msg = std.mem.trimEnd(u8, err_buf[0..err_len], "\r\n");
                    std.log.warn("pty helper failed: {s}", .{msg});
                    return error.PtySpawnFailed;
                },
                .INTR => continue,
                .AGAIN => continue,
                else => return error.PtySpawnFailed,
            }
        }
    }

    pub fn status(self: *PtyManager, arena: std.mem.Allocator, sleeve_id: []const u8) !?schema.TerminalStatus {
        const s = self.acquire(sleeve_id) orelse return null;
        defer s.release();
        return try status_from_session(arena, s);
    }

    pub fn read(
        self: *PtyManager,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        offset: u64,
        max_bytes: u32,
        wait_ms: u32,
    ) !schema.TerminalChunk {
        const s = self.acquire(sleeve_id) orelse {
            return .{
                .sleeve_id = try arena.dupe(u8, sleeve_id),
                .active = false,
            };
        };
        defer s.release();

        const max_bytes_clamped: usize = @intCast(@min(max_bytes, @as(u32, max_read_bytes)));
        const wait_clamped: i64 = @intCast(@min(wait_ms, max_wait_ms));
        var empty_buf: [0]u8 = .{};
        const raw_buf: []u8 = if (max_bytes_clamped > 0) try arena.alloc(u8, max_bytes_clamped) else empty_buf[0..];
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + wait_clamped;

        s.mu.lockUncancelable(self.io);
        while (offset >= s.ring.tail_offset() and !s.exited and !s.stopping) {
            const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (now >= deadline) break;
            const rem = @min(deadline - now, 250);
            s.cond.waitTimeout(self.io, &s.mu, .{
                .duration = .{ .raw = .fromMilliseconds(rem), .clock = .awake },
            }) catch {};
        }
        const rr = s.ring.read_from(offset, raw_buf);
        const exited = s.exited;
        const at_eof = exited and rr.next_offset >= s.ring.tail_offset();
        const exit_code = s.exit_code;
        const cols = s.cols;
        const rows = s.rows;
        s.mu.unlock(self.io);

        const data_b64: []const u8 = if (rr.data.len > 0) blk: {
            const b64_len = std.base64.standard.Encoder.calcSize(rr.data.len);
            const b64_buf = try arena.alloc(u8, b64_len);
            break :blk std.base64.standard.Encoder.encode(b64_buf, rr.data);
        } else "";

        return .{
            .sleeve_id = try arena.dupe(u8, sleeve_id),
            .data_b64 = data_b64,
            .next_offset = rr.next_offset,
            .dropped = rr.dropped,
            .active = true,
            .exited = at_eof,
            .exit_code = exit_code,
            .cols = cols,
            .rows = rows,
        };
    }

    pub fn write(self: *PtyManager, sleeve_id: []const u8, raw_bytes: []const u8) !void {
        if (raw_bytes.len > max_write_bytes) return error.WriteTooLarge;
        const s = self.acquire(sleeve_id) orelse return error.NotFound;
        defer s.release();

        if (comptime builtin.os.tag != .linux) {
            return error.PtyUnsupported;
        } else {
            const linux = std.os.linux;

            s.write_mu.lockUncancelable(self.io);
            defer s.write_mu.unlock(self.io);

            s.mu.lockUncancelable(self.io);
            if (s.stopping or s.fd_closed) {
                s.mu.unlock(self.io);
                return error.NotFound;
            }
            if (s.exited) {
                s.mu.unlock(self.io);
                return error.TerminalExited;
            }
            const fd = s.master_fd;
            s.mu.unlock(self.io);

            if (raw_bytes.len == 0) return;

            const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + write_deadline_ms;
            var sent: usize = 0;
            while (sent < raw_bytes.len) {
                if (s.stopping_atomic.load(.acquire)) return error.NotFound;
                const rc = linux.write(fd, raw_bytes.ptr + sent, raw_bytes.len - sent);
                switch (linux.errno(rc)) {
                    .SUCCESS => sent += rc,
                    .INTR => continue,
                    .AGAIN => {
                        if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= deadline) {
                            return error.WriteTimeout;
                        }
                        self.io.sleep(.fromMilliseconds(5), .awake) catch {};
                    },
                    .IO, .PIPE, .BADF => return error.TerminalExited,
                    else => return error.WriteFailed,
                }
            }
        }
    }

    pub fn resize(self: *PtyManager, sleeve_id: []const u8, cols: u32, rows: u32) !void {
        const s = self.acquire(sleeve_id) orelse return error.NotFound;
        defer s.release();

        if (comptime builtin.os.tag != .linux) {
            return error.PtyUnsupported;
        } else {
            const linux = std.os.linux;

            const clamped_cols = clamp_cols(cols);
            const clamped_rows = clamp_rows(rows);

            s.write_mu.lockUncancelable(self.io);
            defer s.write_mu.unlock(self.io);

            s.mu.lockUncancelable(self.io);
            if (s.stopping or s.fd_closed) {
                s.mu.unlock(self.io);
                return error.NotFound;
            }
            const fd = s.master_fd;
            s.mu.unlock(self.io);

            const ws: std.posix.winsize = .{
                .row = @intCast(clamped_rows),
                .col = @intCast(clamped_cols),
                .xpixel = 0,
                .ypixel = 0,
            };
            if (linux.errno(linux.ioctl(fd, linux.T.IOCSWINSZ, @intFromPtr(&ws))) != .SUCCESS) {
                return error.PtyResizeFailed;
            }

            s.mu.lockUncancelable(self.io);
            s.cols = clamped_cols;
            s.rows = clamped_rows;
            s.mu.unlock(self.io);
        }
    }

    pub fn close(self: *PtyManager, sleeve_id: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        self.sweep_unreaped_locked();
        const kv = self.sessions.fetchRemove(sleeve_id) orelse {
            self.mu.unlock(self.io);
            return false;
        };
        self.mu.unlock(self.io);
        self.teardown_session(kv.value);
        return true;
    }

    fn acquire(self: *PtyManager, sleeve_id: []const u8) ?*Session {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const s = self.sessions.get(sleeve_id) orelse return null;
        s.retain();
        return s;
    }

    fn sweep_unreaped_locked(self: *PtyManager) void {
        if (comptime builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        var write_idx: usize = 0;
        for (self.unreaped_pids.items) |pid| {
            if (pid <= 0) continue;
            var wait_status: i32 = 0;
            const rc = linux.waitpid(pid, &wait_status, linux.W.NOHANG);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) {
                        self.unreaped_pids.items[write_idx] = pid;
                        write_idx += 1;
                    }
                },
                .CHILD => {},
                else => {
                    self.unreaped_pids.items[write_idx] = pid;
                    write_idx += 1;
                },
            }
        }
        self.unreaped_pids.items.len = write_idx;
    }

    fn record_unreaped(self: *PtyManager, pid: Pid) void {
        if (comptime builtin.os.tag != .linux) return;
        if (pid <= 0) return;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.unreaped_pids.append(self.gpa, pid) catch |err| {
            std.log.warn("pty failed to track unreaped pid {d}: {s}", .{ pid, @errorName(err) });
        };
    }

    fn kill_and_reap_bounded(self: *PtyManager, pid: Pid) void {
        if (comptime builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        if (pid <= 0) return;
        _ = linux.kill(-pid, linux.SIG.KILL);
        _ = linux.kill(pid, linux.SIG.KILL);
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + reap_deadline_ms;
        var wait_status: i32 = 0;
        while (true) {
            const rc = linux.waitpid(pid, &wait_status, linux.W.NOHANG);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc != 0) return;
                },
                .INTR => continue,
                .CHILD => return,
                else => break,
            }
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= deadline) break;
            self.io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        self.record_unreaped(pid);
    }

    fn teardown_session(self: *PtyManager, s: *Session) void {
        s.stopping_atomic.store(true, .release);

        s.mu.lockUncancelable(self.io);
        s.stopping = true;
        s.cond.broadcast(self.io);
        if (comptime builtin.os.tag == .linux) {
            if (!s.reaped and s.pid > 0) {
                const linux = std.os.linux;
                _ = linux.kill(-s.pid, linux.SIG.KILL);
                _ = linux.kill(s.pid, linux.SIG.KILL);
            }
        }
        s.mu.unlock(self.io);

        if (s.reader_thread) |thr| {
            thr.join();
            s.reader_thread = null;
        }

        s.write_mu.lockUncancelable(self.io);
        s.mu.lockUncancelable(self.io);
        var fd_to_close: Fd = -1;
        if (!s.fd_closed) {
            s.fd_closed = true;
            fd_to_close = s.master_fd;
            s.master_fd = -1;
        }
        s.mu.unlock(self.io);
        if (comptime builtin.os.tag == .linux) {
            if (fd_to_close >= 0) _ = std.os.linux.close(fd_to_close);
        }
        s.write_mu.unlock(self.io);

        if (!reap_after_stop(s)) {
            self.record_unreaped(s.pid);
        }
        s.release();
    }
};

fn status_from_session(arena: std.mem.Allocator, s: *Session) !schema.TerminalStatus {
    s.mu.lockUncancelable(s.io);
    const cols = s.cols;
    const rows = s.rows;
    const head_offset = s.ring.head_offset();
    const tail_offset = s.ring.tail_offset();
    const exited = s.exited;
    const exit_code = s.exit_code;
    s.mu.unlock(s.io);
    return .{
        .sleeve_id = try arena.dupe(u8, s.sleeve_id),
        .active = true,
        .session_id = s.session_id,
        .shell = s.is_shell,
        .cols = cols,
        .rows = rows,
        .head_offset = head_offset,
        .tail_offset = tail_offset,
        .exited = exited,
        .exit_code = exit_code,
        .command = try arena.dupe(u8, s.command),
    };
}

fn build_command_summary(gpa: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}![]u8 {
    var total: usize = 0;
    for (argv, 0..) |arg, i| {
        if (i > 0) total += 1;
        total += arg.len;
        if (total >= command_summary_max) {
            total = command_summary_max;
            break;
        }
    }
    const out = try gpa.alloc(u8, total);
    var pos: usize = 0;
    for (argv, 0..) |arg, i| {
        if (pos >= out.len) break;
        if (i > 0) {
            out[pos] = ' ';
            pos += 1;
            if (pos >= out.len) break;
        }
        const take = @min(arg.len, out.len - pos);
        @memcpy(out[pos .. pos + take], arg[0..take]);
        pos += take;
    }
    return out;
}

fn decode_wait_status(status: i32) ?i32 {
    if (comptime builtin.os.tag != .linux) {
        return null;
    } else {
        const linux = std.os.linux;
        const s: u32 = @bitCast(status);
        if (linux.W.IFEXITED(s)) return @intCast(linux.W.EXITSTATUS(s));
        if (linux.W.IFSIGNALED(s)) return 128 + @as(i32, @intCast(@backingInt(linux.W.TERMSIG(s))));
        return null;
    }
}

fn check_reap_child(s: *Session) bool {
    if (comptime builtin.os.tag != .linux) {
        return true;
    } else {
        const linux = std.os.linux;

        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        if (s.reaped) return true;
        if (s.pid <= 0) {
            s.reaped = true;
            return true;
        }

        var status: i32 = 0;
        const rc = linux.waitpid(s.pid, &status, linux.W.NOHANG);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                s.reaped = true;
                s.exit_code = decode_wait_status(status);
                return true;
            },
            .INTR => return false,
            .CHILD => {
                s.reaped = true;
                return true;
            },
            else => return false,
        }
    }
}

fn mark_session_exited(s: *Session) void {
    s.mu.lockUncancelable(s.io);
    s.exited = true;
    if (s.exited_at_ms == null) {
        s.exited_at_ms = std.Io.Clock.awake.now(s.io).toMilliseconds();
    }
    s.cond.broadcast(s.io);
    s.mu.unlock(s.io);
}

fn reap_after_stop(s: *Session) bool {
    if (comptime builtin.os.tag != .linux) {
        mark_session_exited(s);
        return true;
    } else {
        const deadline = std.Io.Clock.awake.now(s.io).toMilliseconds() + reap_deadline_ms;
        while (true) {
            if (check_reap_child(s)) {
                mark_session_exited(s);
                return true;
            }
            if (std.Io.Clock.awake.now(s.io).toMilliseconds() >= deadline) {
                mark_session_exited(s);
                return false;
            }
            s.io.sleep(.fromMilliseconds(5), .awake) catch {
                mark_session_exited(s);
                return false;
            };
        }
    }
}

fn reader_main(s: *Session) void {
    if (comptime builtin.os.tag != .linux) {
        return;
    } else {
        const linux = std.os.linux;

        var buf: [read_buf_bytes]u8 = undefined;
        var saw_eof = false;

        while (!s.stopping_atomic.load(.acquire)) {
            if (!saw_eof) {
                var pfd = [1]linux.pollfd{.{
                    .fd = s.master_fd,
                    .events = linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR,
                    .revents = 0,
                }};
                const prc = linux.poll(&pfd, 1, poll_slice_ms);
                switch (linux.errno(prc)) {
                    .SUCCESS => {},
                    .INTR => continue,
                    else => {
                        saw_eof = true;
                        continue;
                    },
                }
                if (prc > 0) {
                    if ((pfd[0].revents & linux.POLL.IN) != 0) {
                        drain_master_fd(s, &buf, &saw_eof);
                    }
                    if ((pfd[0].revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                        drain_master_fd(s, &buf, &saw_eof);
                        saw_eof = true;
                    }
                }
            } else {
                s.io.sleep(.fromMilliseconds(poll_slice_ms), .awake) catch {};
            }

            if (check_reap_child(s)) {
                if (!s.stopping_atomic.load(.acquire)) {
                    drain_master_fd(s, &buf, &saw_eof);
                }
                s.write_mu.lockUncancelable(s.io);
                s.mu.lockUncancelable(s.io);
                var fd_to_close: Fd = -1;
                if (!s.fd_closed) {
                    s.fd_closed = true;
                    fd_to_close = s.master_fd;
                    s.master_fd = -1;
                }
                s.mu.unlock(s.io);
                if (fd_to_close >= 0) _ = linux.close(fd_to_close);
                s.write_mu.unlock(s.io);

                mark_session_exited(s);
                return;
            }
        }
    }
}

fn drain_master_fd(s: *Session, buf: *[read_buf_bytes]u8, saw_eof: *bool) void {
    if (comptime builtin.os.tag != .linux) {
        return;
    } else {
        const linux = std.os.linux;

        while (!s.stopping_atomic.load(.acquire)) {
            const rrc = linux.read(s.master_fd, buf, buf.len);
            switch (linux.errno(rrc)) {
                .SUCCESS => {
                    if (rrc == 0) {
                        saw_eof.* = true;
                        return;
                    }
                    s.mu.lockUncancelable(s.io);
                    s.ring.write(buf[0..rrc]);
                    s.cond.broadcast(s.io);
                    s.mu.unlock(s.io);
                },
                .INTR => continue,
                .AGAIN => return,
                else => {
                    saw_eof.* = true;
                    return;
                },
            }
        }
    }
}
