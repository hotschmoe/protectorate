const std = @import("std");
const builtin = @import("builtin");
const child_process = @import("../child_process.zig");
const tiger = @import("../tiger.zig");
const proto = @import("protocol.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");
const grok = @import("grok.zig");
const pi = @import("pi.zig");
const antigravity = @import("antigravity.zig");
const spec = @import("../sandbox/spec.zig");

pub const OnEventFn = *const fn (ctx: ?*anyopaque, ev: proto.DriverEvent) void;
pub const OnExitFn = *const fn (ctx: ?*anyopaque, g: u64, exit_code: ?u8, stderr_tail: []const u8) void;

pub const Config = struct {
    harness: proto.Harness,
    g: u64,
    program: []const u8,
    cwd: []const u8,
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    resume_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    permission: proto.Permission = .unsupervised,
    extra_args: []const []const u8 = &.{},
    sandbox_mode: spec.GuardMode = .none,
    guard_exe: ?[]const u8 = null,
    sandbox: ?spec.SandboxSpec = null,
    cgroup_path: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
    on_event: OnEventFn,
    on_exit: OnExitFn,
    ctx: ?*anyopaque = null,
};

const DriverImpl = union(enum) {
    claude: claude.Claude,
    codex: codex.Codex,
    grok: grok.Grok,
    pi: pi.Pi,
    antigravity: antigravity.Antigravity,
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    g: u64,
    on_event: OnEventFn,
    on_exit: OnExitFn,
    ctx: ?*anyopaque,

    mu: std.Io.Mutex = .init,
    driver_arena: std.heap.ArenaAllocator,
    out: proto.Out,
    impl: DriverImpl,
    child: std.process.Child,
    stopping: std.atomic.Value(bool) = .init(false),
    last_io_ms: std.atomic.Value(i64) = .init(0),

    stderr_mu: std.Io.Mutex = .init,
    stderr_buf: [16 * 1024]u8 = undefined,
    stderr_len: usize = 0,

    stdout_thread: ?std.Thread = null,
    stderr_thread: ?std.Thread = null,

    pub fn spawn(gpa: std.mem.Allocator, io: std.Io, cfg: Config) !*Session {
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .g = cfg.g,
            .on_event = cfg.on_event,
            .on_exit = cfg.on_exit,
            .ctx = cfg.ctx,
            .driver_arena = std.heap.ArenaAllocator.init(gpa),
            .out = undefined,
            .impl = undefined,
            .child = undefined,
        };
        errdefer self.driver_arena.deinit();
        const a = self.driver_arena.allocator();
        self.out = proto.Out.init_split(a, gpa, cfg.g);
        errdefer self.out.deinit();

        const s_spec: proto.SpawnSpec = .{
            .harness = cfg.harness,
            .program = cfg.program,
            .cwd = cfg.cwd,
            .g = cfg.g,
            .model = cfg.model,
            .provider = cfg.provider,
            .effort = cfg.effort,
            .resume_id = cfg.resume_id,
            .session_id = cfg.session_id,
            .permission = cfg.permission,
            .extra_args = cfg.extra_args,
        };

        const raw_argv = switch (cfg.harness) {
            .claude => try claude.Claude.build_argv(a, s_spec),
            .codex => try codex.Codex.build_argv(a, s_spec),
            .grok => try grok.Grok.build_argv(a, s_spec),
            .pi_vendor, .pi_local => try pi.Pi.build_argv(a, s_spec),
            .antigravity => try antigravity.Antigravity.build_argv(a, s_spec),
        };

        const sandbox_argv = switch (cfg.sandbox_mode) {
            .bwrap => if (builtin.os.tag == .linux and cfg.sandbox != null)
                try spec.build_bwrap_argv(a, cfg.sandbox.?, raw_argv)
            else
                raw_argv,
            .landlock => if (builtin.os.tag == .linux and cfg.sandbox != null and cfg.guard_exe != null)
                try spec.build_guard_argv(a, cfg.guard_exe.?, cfg.sandbox.?, raw_argv)
            else
                raw_argv,
            .none => raw_argv,
        };

        const final_argv = if (cfg.cgroup_path) |path| blk: {
            const exe = cfg.guard_exe orelse return error.MissingGuardExecutable;
            const prefix = [_][]const u8{ exe, "__sleeve_cgroup", path };
            break :blk try std.mem.concat(a, []const u8, &.{ &prefix, sandbox_argv });
        } else sandbox_argv;
        const sess_id = try a.dupe(u8, cfg.session_id orelse "pt-sess");
        const cwd_d = try a.dupe(u8, cfg.cwd);
        const mod_d = if (cfg.model) |m| try a.dupe(u8, m) else null;
        const prov_d = if (cfg.provider) |p| try a.dupe(u8, p) else null;
        const eff_d = if (cfg.effort) |e| try a.dupe(u8, e) else null;
        const res_d = if (cfg.resume_id) |r| try a.dupe(u8, r) else null;

        self.impl = switch (cfg.harness) {
            .claude => .{ .claude = .{
                .session_id = sess_id,
                .uuid_base = "00000000-0000-4000-8000-",
                .model = mod_d,
                .provider = prov_d,
                .effort = eff_d,
                .supervised = cfg.permission == .supervised,
            } },
            .codex => .{ .codex = .{
                .cwd = cwd_d,
                .model = mod_d,
                .provider = prov_d,
                .effort = eff_d,
                .resume_id = res_d,
                .supervised = cfg.permission == .supervised,
            } },
            .grok => .{ .grok = .{
                .cwd = cwd_d,
                .model = mod_d,
                .effort = eff_d,
                .resume_id = res_d,
                .supervised = cfg.permission == .supervised,
            } },
            .pi_vendor, .pi_local => .{ .pi = .{
                .harness = cfg.harness,
                .session_id = sess_id,
                .model = mod_d,
                .provider = prov_d,
            } },
            .antigravity => .{ .antigravity = .{
                .session_id = res_d orelse sess_id,
                .model = mod_d,
                .provider = prov_d,
                .effort = eff_d,
                .supervised = cfg.permission == .supervised,
            } },
        };
        self.child = try std.process.spawn(io, .{
            .argv = final_argv,
            .cwd = .{ .path = cfg.cwd },
            .environ_map = cfg.environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (builtin.os.tag != .windows) 0 else null,
        });
        return self;
    }

    pub fn child_id(self: *Session) ?std.process.Child.Id {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.child.id;
    }

    pub fn begin(self: *Session) !void {
        self.start_protocol() catch |err| switch (err) {
            error.WriteFailed => {},
            else => return err,
        };
        const stderr_f = self.child.stderr.?;
        self.stderr_thread = try std.Thread.spawn(.{}, stderr_loop, .{ self, stderr_f });
        self.child.stderr = null;
        const stdout_f = self.child.stdout.?;
        self.child.stdout = null;
        errdefer self.child.stdout = stdout_f;
        self.stdout_thread = try std.Thread.spawn(.{}, stdout_loop, .{ self, stdout_f });
    }

    fn start_protocol(self: *Session) !void {
        var call_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer call_arena.deinit();
        const ev_alloc = call_arena.allocator();
        const evs = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            self.out.event_alloc = ev_alloc;
            defer self.out.event_alloc = self.driver_arena.allocator();
            switch (self.impl) {
                .claude => |*c| try c.start(&self.out),
                .codex => |*c| try c.start(&self.out),
                .grok => |*c| try c.start(&self.out),
                .pi => |*p| try p.start(&self.out),
                .antigravity => |*ag| try ag.start(&self.out),
            }
            break :blk try self.take_pending_locked(ev_alloc);
        };
        for (evs) |ev| self.on_event(self.ctx, ev);
    }

    fn write_stdin_locked(self: *Session) !void {
        defer self.out.writes.clearRetainingCapacity();
        const stdin_f = self.child.stdin orelse return error.Closed;
        var wbuf: [4096]u8 = undefined;
        var w = stdin_f.writer(self.io, &wbuf);
        for (self.out.writes.items) |wr| {
            tiger.assert(std.mem.findScalar(u8, wr.json_line, '\n') == null);
            try w.interface.writeAll(wr.json_line);
            try w.interface.writeByte('\n');
        }
        try w.interface.flush();
    }

    fn take_pending_locked(self: *Session, event_alloc: std.mem.Allocator) ![]proto.DriverEvent {
        defer self.out.events.clearRetainingCapacity();
        try self.write_stdin_locked();
        const items = try event_alloc.dupe(proto.DriverEvent, self.out.events.items);
        return items;
    }

    pub fn send_user(self: *Session, request_id: []const u8, text: []const u8, steer: ?[]const u8) !void {
        var call_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer call_arena.deinit();
        const ev_alloc = call_arena.allocator();
        const evs = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            self.out.now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
            self.out.event_alloc = ev_alloc;
            defer self.out.event_alloc = self.driver_arena.allocator();
            switch (self.impl) {
                .claude => |*c| try c.send_user(request_id, text, steer, &self.out),
                .codex => |*c| try c.send_user(request_id, text, steer, &self.out),
                .grok => |*g| try g.send_user(request_id, text, steer, &self.out),
                .pi => |*p| try p.send_user(request_id, text, steer, &self.out),
                .antigravity => |*ag| try ag.send_user(request_id, text, steer, &self.out),
            }
            break :blk try self.take_pending_locked(ev_alloc);
        };
        for (evs) |ev| self.on_event(self.ctx, ev);
    }

    pub fn interrupt(self: *Session) !void {
        var call_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer call_arena.deinit();
        const ev_alloc = call_arena.allocator();
        const evs = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            self.out.now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
            self.out.event_alloc = ev_alloc;
            defer self.out.event_alloc = self.driver_arena.allocator();
            switch (self.impl) {
                .claude => |*c| try c.interrupt(&self.out),
                .codex => |*c| try c.interrupt(&self.out),
                .grok => |*g| try g.interrupt(&self.out),
                .pi => |*p| try p.interrupt(&self.out),
                .antigravity => |*ag| {
                    try ag.interrupt(&self.out);
                    if (comptime builtin.os.tag != .windows) {
                        if (self.child.id) |pid| {
                            std.posix.kill(-pid, .INT) catch {};
                            std.posix.kill(pid, .INT) catch {};
                        }
                    }
                },
            }
            break :blk try self.take_pending_locked(ev_alloc);
        };
        for (evs) |ev| self.on_event(self.ctx, ev);
    }

    pub fn respond_approval(self: *Session, id: []const u8, decision: proto.Decision) !void {
        var call_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer call_arena.deinit();
        const ev_alloc = call_arena.allocator();
        const evs = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            self.out.now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
            self.out.event_alloc = ev_alloc;
            defer self.out.event_alloc = self.driver_arena.allocator();
            switch (self.impl) {
                .claude => |*c| try c.respond_approval(id, decision, &self.out),
                .codex => |*c| try c.respond_approval(id, decision, &self.out),
                .grok => |*g| try g.respond_approval(id, decision, &self.out),
                .pi => |*p| try p.respond_approval(id, decision, &self.out),
                .antigravity => |*ag| try ag.respond_approval(id, decision, &self.out),
            }
            break :blk try self.take_pending_locked(ev_alloc);
        };
        for (evs) |ev| self.on_event(self.ctx, ev);
    }

    pub fn compact(self: *Session) !void {
        var call_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer call_arena.deinit();
        const ev_alloc = call_arena.allocator();
        const evs = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            self.out.now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
            self.out.event_alloc = ev_alloc;
            defer self.out.event_alloc = self.driver_arena.allocator();
            switch (self.impl) {
                .claude => |*c| try c.compact(&self.out),
                .pi => |*p| try p.compact(&self.out),
                .codex, .grok, .antigravity => return error.Unsupported,
            }
            break :blk try self.take_pending_locked(ev_alloc);
        };
        for (evs) |ev| self.on_event(self.ctx, ev);
    }

    pub fn request_stop(self: *Session) void {
        self.stopping.store(true, .release);
    }

    pub fn kill_and_destroy(self: *Session) void {
        tiger.assert(self.stopping.load(.acquire));
        self.mu.lockUncancelable(self.io);
        self.kill_child_locked();
        self.mu.unlock(self.io);

        if (self.stdout_thread) |t| t.join();
        if (self.stderr_thread) |t| t.join();
        self.out.deinit();
        self.driver_arena.deinit();
        self.gpa.destroy(self);
    }

    fn kill_child_locked(self: *Session) void {
        if (comptime builtin.os.tag != .windows) {
            if (self.child.id) |pid| {
                std.posix.kill(-pid, .KILL) catch {};
                std.posix.kill(pid, .KILL) catch {};
            }
        }
        self.child.kill(self.io);
    }

    fn finish_child(self: *Session, kill: bool) ?std.process.Child.Term {
        while (!self.stopping.load(.acquire)) {
            {
                self.mu.lockUncancelable(self.io);
                defer self.mu.unlock(self.io);
                const pid = self.child.id orelse return null;
                if (kill) {
                    self.kill_child_locked();
                    return null;
                }
                if (child_process.has_exited(pid) catch {
                    self.kill_child_locked();
                    return null;
                }) {
                    if (comptime builtin.os.tag != .windows) {
                        std.posix.kill(-pid, .KILL) catch {};
                    }
                    if (self.stopping.load(.acquire)) return null;
                    const previous = self.io.swapCancelProtection(.blocked);
                    defer _ = self.io.swapCancelProtection(previous);
                    return self.child.wait(self.io) catch null;
                }
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch unreachable;
        }
        return null;
    }

    fn stdout_loop(self: *Session, stdout_f: std.Io.File) void {
        defer stdout_f.close(self.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var r = stdout_f.reader(self.io, &rbuf);
        var line_aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer line_aw.deinit();
        var line_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer line_arena.deinit();

        var failed = false;
        while (!self.stopping.load(.acquire)) {
            line_aw.clearRetainingCapacity();
            // Split strictly on LF ('\n'). Unicode line/paragraph separators U+2028
            // and U+2029 are valid JSON string characters and MUST NOT be treated as
            // record boundaries.
            _ = r.interface.streamDelimiterLimit(&line_aw.writer, '\n', .limited(16 << 20)) catch |err| {
                if (err == error.StreamTooLong) {
                    const evs = blk: {
                        self.mu.lockUncancelable(self.io);
                        defer self.mu.unlock(self.io);
                        self.out.now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
                        self.out.event_alloc = line_arena.allocator();
                        defer self.out.event_alloc = self.driver_arena.allocator();
                        self.out.emit_error(.protocol, "driver stdout line exceeded 16 MiB limit") catch break :blk &[_]proto.DriverEvent{};
                        break :blk self.take_pending_locked(line_arena.allocator()) catch &[_]proto.DriverEvent{};
                    };
                    for (evs) |ev| self.on_event(self.ctx, ev);
                    _ = line_arena.reset(.{ .retain_with_limit = 256 * 1024 });
                }
                failed = true;
                break;
            };
            const at_eof = blk: {
                const b = r.interface.peekByte() catch |err| switch (err) {
                    error.EndOfStream => break :blk true,
                    else => {
                        failed = true;
                        break;
                    },
                };
                if (b == '\n') r.interface.toss(1);
                break :blk false;
            };
            const line = std.mem.trim(u8, line_aw.written(), "\r");
            if (line.len > 0) {
                const evs = self.process_line(line_arena.allocator(), line) catch &.{};
                for (evs) |ev| self.on_event(self.ctx, ev);
                _ = line_arena.reset(.{ .retain_with_limit = 256 * 1024 });
                self.mu.lockUncancelable(self.io);
                failed = self.out.refused;
                self.mu.unlock(self.io);
            }
            if (at_eof or failed) break;
        }

        const term = self.finish_child(failed);
        if (term != null or !self.stopping.load(.acquire)) {
            const code: ?u8 = if (term) |t| switch (t) {
                .exited => |c| c,
                .signal => |sig| if (builtin.os.tag != .windows and sig == .KILL) 137 else 1,
                else => 1,
            } else null;
            if (self.stderr_thread) |t| {
                t.join();
                self.stderr_thread = null;
            }
            var tail_copy: [16 * 1024]u8 = undefined;
            self.stderr_mu.lockUncancelable(self.io);
            const n = self.stderr_len;
            @memcpy(tail_copy[0..n], self.stderr_buf[0..n]);
            self.stderr_mu.unlock(self.io);
            self.on_exit(self.ctx, self.g, code, tail_copy[0..n]);
        }
    }

    fn process_line(self: *Session, line_arena: std.mem.Allocator, line: []const u8) ![]proto.DriverEvent {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        self.out.now_ms = now_ms;
        self.last_io_ms.store(now_ms, .release);
        self.out.event_alloc = line_arena;
        defer self.out.event_alloc = self.driver_arena.allocator();
        switch (self.impl) {
            .claude => |*c| try c.on_line(line_arena, line, &self.out),
            .codex => |*c| try c.on_line(line_arena, line, &self.out),
            .grok => |*g| try g.on_line(line_arena, line, &self.out),
            .pi => |*p| try p.on_line(line_arena, line, &self.out),
            .antigravity => |*ag| try ag.on_line(line_arena, line, &self.out),
        }
        return self.take_pending_locked(line_arena);
    }

    fn stderr_loop(self: *Session, stderr_f: std.Io.File) void {
        defer stderr_f.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var r = stderr_f.reader(self.io, &rbuf);
        var tmp: [2048]u8 = undefined;
        while (!self.stopping.load(.acquire)) {
            const n = r.interface.readSliceShort(&tmp) catch break;
            if (n == 0) break;
            self.stderr_mu.lockUncancelable(self.io);
            const keep = @min(n, self.stderr_buf.len);
            const incoming = tmp[n - keep .. n];
            if (self.stderr_len + incoming.len <= self.stderr_buf.len) {
                @memcpy(self.stderr_buf[self.stderr_len .. self.stderr_len + incoming.len], incoming);
                self.stderr_len += incoming.len;
            } else {
                const shift = (self.stderr_len + incoming.len) - self.stderr_buf.len;
                const rem = self.stderr_len - shift;
                @memmove(self.stderr_buf[0..rem], self.stderr_buf[shift..self.stderr_len]);
                @memcpy(self.stderr_buf[rem..], incoming);
                self.stderr_len = self.stderr_buf.len;
            }
            self.stderr_mu.unlock(self.io);
        }
    }
};
