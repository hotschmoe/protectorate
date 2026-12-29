const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const msg = @import("../net/msg.zig");
const limits = @import("../net/limits.zig");
const s_exec = @import("../sandbox/exec.zig");
const admission = @import("admission.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

const ArtifactRec = struct {
    rel_path: []const u8,
    abs_path: []const u8,
    size_bytes: u64,
    sha256: [64]u8,
};

const JobEntry = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    runner: *Runner,
    id: []const u8,
    seq: u64 = 0,
    job_dir_path: []const u8,
    log_path: []const u8,
    cwd: []const u8,
    argv: []const []const u8,
    decl_artifacts: []const []const u8,
    timeout_secs: ?u64,

    exclusive: bool = false,
    slots: u32 = 1,
    long_slots: u32 = 0,
    mem_bytes: u64 = 0,
    lease_ttl_ms: ?i64 = null,
    wait_ms: ?i64 = null,
    parent_epoch: ?u64 = null,

    mu: std.Io.Mutex = .init,
    done_cond: std.Io.Condition = .init,
    state: msg.JobState = .queued,
    exit_code: ?i32 = null,
    err_msg: ?[]const u8 = null,
    held_reason: ?[]const u8 = null,
    log_bytes: u64 = 0,
    artifacts: std.ArrayList(ArtifactRec) = .empty,
    child_id: ?std.process.Child.Id = null,
    guard: s_exec.ProcessGuard = .{},
    guard_active: bool = false,
    fence_confirmed: bool = true,
    boot_id: ?[]u8 = null,
    epoch: ?u64 = null,
    lease_id: ?[]u8 = null,
    collecting: bool = false,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    thread_done: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(1),
    started_ms: i64,
    proc_exited: std.atomic.Value(bool) = .init(false),
    kill_issued: bool = false,
    starting: bool = true,
    log_ready: bool = false,
    start_cond: std.Io.Condition = .init,
    run_started_ms: i64 = 0,
    last_renew_ms: i64 = 0,

    fn info_snapshot(self: *JobEntry, arena: std.mem.Allocator) !msg.JobInfo {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var arts = try arena.alloc(msg.JobArtifact, self.artifacts.items.len);
        for (self.artifacts.items, 0..) |ar, i| {
            arts[i] = .{
                .path = try arena.dupe(u8, ar.rel_path),
                .size_bytes = ar.size_bytes,
                .sha256 = try arena.dupe(u8, &ar.sha256),
            };
        }
        return .{
            .job_id = try arena.dupe(u8, self.id),
            .state = self.state,
            .exit_code = self.exit_code,
            .@"error" = if (self.err_msg) |e| try arena.dupe(u8, e) else null,
            .log_bytes = self.log_bytes,
            .artifacts = arts,
            .held_reason = if (self.held_reason) |h| try arena.dupe(u8, h) else null,
            .boot_id = if (self.boot_id) |b| try arena.dupe(u8, b) else null,
            .epoch = self.epoch,
            .lease_id = if (self.lease_id) |l| try arena.dupe(u8, l) else null,
            .collecting = self.collecting,
        };
    }

    fn retain(self: *JobEntry) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *JobEntry) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.deinit();
        }
    }

    fn deinit(self: *JobEntry) void {
        if (self.thread) |t| t.join();
        self.gpa.free(self.id);
        self.gpa.free(self.job_dir_path);
        self.gpa.free(self.log_path);
        self.gpa.free(self.cwd);
        for (self.argv) |arg| self.gpa.free(arg);
        self.gpa.free(self.argv);
        for (self.decl_artifacts) |a| self.gpa.free(a);
        self.gpa.free(self.decl_artifacts);
        if (self.err_msg) |e| self.gpa.free(e);
        if (self.boot_id) |b| self.gpa.free(b);
        if (self.lease_id) |l| self.gpa.free(l);
        for (self.artifacts.items) |ar| {
            self.gpa.free(ar.rel_path);
            self.gpa.free(ar.abs_path);
        }
        self.artifacts.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

const PushTransfer = struct {
    temp_name: []u8,
    expected_offset: u64,
    total_size: u64,
    started_ms: i64,
};

const push_transfer_stale_ms: i64 = 60_000;

pub const Runner = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: ?*const std.process.Environ.Map,
    admission_mgr: ?*admission.AdmissionManager,
    jobs_dir_path: []const u8,
    mu: std.Io.Mutex = .init,
    push_mu: std.Io.Mutex = .init,
    push_transfers: std.StringHashMapUnmanaged(PushTransfer) = .empty,
    push_seq: u64 = 1,
    jobs: std.StringHashMapUnmanaged(*JobEntry) = .empty,
    next_job_seq: u64 = 1,
    supervisor: ?std.Thread = null,
    supervisor_stop: std.atomic.Value(bool) = .init(false),
    closed: std.atomic.Value(bool) = .init(false),

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        home_path: []const u8,
        env: ?*const std.process.Environ.Map,
        adm_mgr: ?*admission.AdmissionManager,
    ) !*Runner {
        const jdir = try std.fs.path.join(gpa, &.{ home_path, "jobs" });
        errdefer gpa.free(jdir);
        try std.Io.Dir.cwd().createDirPath(io, jdir);
        const self = try gpa.create(Runner);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .admission_mgr = adm_mgr,
            .jobs_dir_path = jdir,
        };
        if (adm_mgr) |am| {
            am.set_fence_callback(self, fence_job_cb);
        }
        return self;
    }

    /// Closes the runner (no job is published or started afterwards) and kills every running job's process tree
    /// without freeing anything: the normal teardown's effect on jobs, for a process that must exit while a worker
    /// may still reach the runner.
    pub fn fence_all(self: *Runner) void {
        self.mu.lockUncancelable(self.io);
        self.closed.store(true, .release);
        var list: std.ArrayList(*JobEntry) = .empty;
        defer {
            for (list.items) |job| job.release();
            list.deinit(self.gpa);
        }
        var it = self.jobs.iterator();
        while (it.next()) |e| {
            list.append(self.gpa, e.value_ptr.*) catch break;
            e.value_ptr.*.retain();
        }
        self.mu.unlock(self.io);
        for (list.items) |job| cancel_live(job);
    }

    pub fn deinit(self: *Runner) void {
        self.supervisor_stop.store(true, .release);
        if (self.supervisor) |t| t.join();
        self.mu.lockUncancelable(self.io);
        var list: std.ArrayList(*JobEntry) = .empty;
        var it = self.jobs.iterator();
        while (it.next()) |e| {
            list.append(self.gpa, e.value_ptr.*) catch {};
        }
        self.jobs.deinit(self.gpa);
        self.mu.unlock(self.io);

        for (list.items) |job| {
            cancel_live(job);
            job.release();
        }
        list.deinit(self.gpa);
        self.push_mu.lockUncancelable(self.io);
        var pit = self.push_transfers.iterator();
        while (pit.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.temp_name);
        }
        self.push_transfers.deinit(self.gpa);
        self.push_mu.unlock(self.io);
        self.gpa.free(self.jobs_dir_path);
        self.gpa.destroy(self);
    }

    pub fn submit(self: *Runner, arena: std.mem.Allocator, req: msg.SubmitJob) !msg.JobInfo {
        if (req.argv.len == 0) return error.EmptyArgv;

        if (try self.known(arena, req.job_id)) |info| return info;

        const je = try self.make_entry(req);
        self.mu.lockUncancelable(self.io);
        if (self.closed.load(.acquire)) {
            self.mu.unlock(self.io);
            je.release();
            return error.RunnerClosed;
        }
        if (self.jobs.get(req.job_id) != null) {
            self.mu.unlock(self.io);
            je.release();
            return (try self.known(arena, req.job_id)).?;
        }
        je.seq = self.next_job_seq;
        self.next_job_seq += 1;
        self.jobs.put(self.gpa, je.id, je) catch |err| {
            self.mu.unlock(self.io);
            je.release();
            return err;
        };
        je.retain();
        self.mu.unlock(self.io);
        defer je.release();

        // From here the entry is published and kept alive by refcounts: a failure turns it into a failed job.
        self.start_entry(je) catch |err| self.fail_start(je, err);
        self.ensure_supervisor();
        return je.info_snapshot(arena);
    }

    /// A job already in the table, once it has left its starting state (waiting a bounded time for that).
    fn known(self: *Runner, arena: std.mem.Allocator, job_id: []const u8) !?msg.JobInfo {
        self.mu.lockUncancelable(self.io);
        const existing = self.jobs.get(job_id);
        if (existing) |j| j.retain();
        self.mu.unlock(self.io);
        const job = existing orelse return null;
        defer job.release();
        var waited: i64 = 0;
        job.mu.lockUncancelable(self.io);
        while (job.starting and waited < start_wait_ms) : (waited += 100) {
            job.start_cond.waitTimeout(self.io, &job.mu, .{
                .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake },
            }) catch {};
        }
        job.mu.unlock(self.io);
        return try job.info_snapshot(arena);
    }

    fn start_entry(self: *Runner, je: *JobEntry) !void {
        if (self.closed.load(.acquire)) return error.RunnerClosed;
        try std.Io.Dir.cwd().createDirPath(self.io, je.job_dir_path);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = je.log_path, .data = "" });
        je.mu.lockUncancelable(self.io);
        je.log_ready = true;
        je.state = if (self.admission_mgr != null) .queued else .running;
        je.held_reason = if (self.admission_mgr != null) "admission_queue" else null;
        je.mu.unlock(self.io);
        je.thread = try std.Thread.spawn(.{}, run_job_thread, .{je});
        je.mu.lockUncancelable(self.io);
        je.starting = false;
        je.start_cond.broadcast(self.io);
        je.mu.unlock(self.io);
    }

    fn fail_start(self: *Runner, je: *JobEntry, err: anyerror) void {
        var note_buf: [128]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "node: job did not start: {s}\n", .{@errorName(err)}) catch "node: job did not start\n";
        je.mu.lockUncancelable(self.io);
        defer je.mu.unlock(self.io);
        if (je.log_ready) {
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = je.log_path, .data = note }) catch {};
            je.log_bytes = note.len;
        }
        je.state = .failed;
        je.held_reason = null;
        je.err_msg = je.gpa.dupe(u8, @errorName(err)) catch null;
        je.starting = false;
        je.start_cond.broadcast(self.io);
        je.done_cond.broadcast(self.io);
    }

    fn make_entry(self: *Runner, req: msg.SubmitJob) !*JobEntry {
        const job_dir = try std.fs.path.join(self.gpa, &.{ self.jobs_dir_path, req.job_id });
        errdefer self.gpa.free(job_dir);

        const log_path = try std.fs.path.join(self.gpa, &.{ job_dir, "output.log" });
        errdefer self.gpa.free(log_path);

        const cwd_str = if (req.cwd) |c|
            try self.gpa.dupe(u8, c)
        else
            try self.gpa.dupe(u8, job_dir);
        errdefer self.gpa.free(cwd_str);

        var argv_dup = try self.gpa.alloc([]const u8, req.argv.len);
        var argc_built: usize = 0;
        errdefer {
            for (argv_dup[0..argc_built]) |s| self.gpa.free(s);
            self.gpa.free(argv_dup);
        }
        for (req.argv, 0..) |s, i| {
            argv_dup[i] = try self.gpa.dupe(u8, s);
            argc_built += 1;
        }

        var arts_dup = try self.gpa.alloc([]const u8, req.artifacts.len);
        var artc_built: usize = 0;
        errdefer {
            for (arts_dup[0..artc_built]) |s| self.gpa.free(s);
            self.gpa.free(arts_dup);
        }
        for (req.artifacts, 0..) |s, i| {
            arts_dup[i] = try self.gpa.dupe(u8, s);
            artc_built += 1;
        }

        const je = try self.gpa.create(JobEntry);
        errdefer self.gpa.destroy(je);
        je.* = .{
            .gpa = self.gpa,
            .io = self.io,
            .runner = self,
            .id = try self.gpa.dupe(u8, req.job_id),
            .job_dir_path = job_dir,
            .log_path = log_path,
            .cwd = cwd_str,
            .argv = argv_dup,
            .decl_artifacts = arts_dup,
            .timeout_secs = req.timeout_secs,
            .exclusive = req.exclusive,
            .slots = req.slots,
            .long_slots = req.long_slots,
            .mem_bytes = req.mem_bytes,
            .lease_ttl_ms = req.lease_ttl_ms,
            .wait_ms = req.wait_ms,
            .parent_epoch = req.parent_epoch,
            .state = .queued,
            .held_reason = "starting",
            .started_ms = std.Io.Clock.real.now(self.io).toMilliseconds(),
        };

        return je;
    }

    pub fn get_status(self: *Runner, arena: std.mem.Allocator, job_id: []const u8) !?msg.JobInfo {
        self.mu.lockUncancelable(self.io);
        const je = self.jobs.get(job_id);
        if (je) |j| j.retain();
        self.mu.unlock(self.io);
        const job = je orelse return null;
        defer job.release();
        self.renew_if_collecting(arena, job);
        return try job.info_snapshot(arena);
    }

    pub fn list_all(self: *Runner, arena: std.mem.Allocator) ![]msg.JobInfo {
        self.mu.lockUncancelable(self.io);
        var refs: std.ArrayList(*JobEntry) = .empty;
        defer {
            for (refs.items) |je| je.release();
            refs.deinit(self.gpa);
        }
        var it = self.jobs.iterator();
        while (it.next()) |e| {
            refs.append(self.gpa, e.value_ptr.*) catch break;
            e.value_ptr.*.retain();
        }
        self.mu.unlock(self.io);

        var out = try arena.alloc(msg.JobInfo, refs.items.len);
        for (refs.items, 0..) |je, i| {
            out[i] = try je.info_snapshot(arena);
        }
        return out;
    }

    pub fn cancel(self: *Runner, arena: std.mem.Allocator, job_id: []const u8) !?msg.JobInfo {
        self.mu.lockUncancelable(self.io);
        const je = self.jobs.get(job_id);
        if (je) |j| j.retain();
        self.mu.unlock(self.io);
        const job = je orelse return null;
        defer job.release();
        cancel_live(job);
        return try job.info_snapshot(arena);
    }

    pub fn ack_job(self: *Runner, arena: std.mem.Allocator, job_id: []const u8) !?msg.AckJobReply {
        self.mu.lockUncancelable(self.io);
        const je = self.jobs.get(job_id);
        if (je) |j| j.retain();
        self.mu.unlock(self.io);
        const job = je orelse return null;
        defer job.release();
        defer {
            join_finished_thread(job);
            self.cleanup_terminal_jobs();
        }

        var lid_opt: ?[]u8 = null;
        var ep_opt: ?u64 = null;
        {
            job.mu.lockUncancelable(self.io);
            if (job.lease_id) |lid| lid_opt = self.gpa.dupe(u8, lid) catch null;
            ep_opt = job.epoch;
            job.collecting = false;
            job.mu.unlock(self.io);
        }
        defer if (lid_opt) |l| self.gpa.free(l);

        if (self.admission_mgr) |am| {
            if (lid_opt != null and ep_opt != null) {
                const rr = try am.release(arena, lid_opt.?, ep_opt.?);
                return .{
                    .ok = rr.ok,
                    .fenced = rr.fenced,
                    .quarantined = rr.quarantined,
                };
            }
            return .{
                .ok = true,
                .fenced = true,
                .quarantined = am.quarantined_copy(arena),
            };
        }
        return .{ .ok = true, .fenced = true };
    }

    pub fn read_log(
        self: *Runner,
        arena: std.mem.Allocator,
        job_id: []const u8,
        offset: u64,
        limit: usize,
    ) !?struct { data: []const u8, eof: bool, next_offset: u64 } {
        self.mu.lockUncancelable(self.io);
        const je = self.jobs.get(job_id);
        if (je) |j| j.retain();
        self.mu.unlock(self.io);
        const job = je orelse return null;
        defer job.release();
        self.renew_if_collecting(arena, job);

        var f = std.Io.Dir.cwd().openFile(self.io, job.log_path, .{}) catch {
            job.mu.lockUncancelable(self.io);
            const starting = job.starting;
            job.mu.unlock(self.io);
            if (starting) return .{ .data = "", .eof = false, .next_offset = offset };
            return null;
        };
        defer f.close(self.io);
        const st = try f.stat(self.io);
        if (offset >= st.size) {
            job.mu.lockUncancelable(self.io);
            const finished = is_terminal(job.state);
            job.mu.unlock(self.io);
            return .{ .data = "", .eof = finished, .next_offset = st.size };
        }
        const avail: usize = @intCast(@min(st.size - offset, @as(u64, @min(limit, limits.piece_max))));
        const buf = try arena.alloc(u8, avail);
        const got = try f.readPositionalAll(self.io, buf, offset);
        const next_off = offset + got;
        job.mu.lockUncancelable(self.io);
        const finished = is_terminal(job.state) and next_off >= st.size;
        job.mu.unlock(self.io);
        return .{ .data = buf[0..got], .eof = finished, .next_offset = next_off };
    }

    pub fn read_artifact(
        self: *Runner,
        arena: std.mem.Allocator,
        job_id: []const u8,
        rel_path: []const u8,
        offset: u64,
        limit: usize,
    ) !?struct { data: []const u8, eof: bool, next_offset: u64, size_bytes: u64, sha256: []const u8 } {
        self.mu.lockUncancelable(self.io);
        const je = self.jobs.get(job_id);
        if (je) |j| j.retain();
        self.mu.unlock(self.io);
        const job = je orelse return null;
        defer job.release();
        self.renew_if_collecting(arena, job);

        job.mu.lockUncancelable(self.io);
        var match_abs: ?[]const u8 = null;
        var sha_hex: [64]u8 = undefined;
        var total_size: u64 = 0;
        for (job.artifacts.items) |ar| {
            if (std.mem.eql(u8, ar.rel_path, rel_path)) {
                match_abs = try arena.dupe(u8, ar.abs_path);
                sha_hex = ar.sha256;
                total_size = ar.size_bytes;
                break;
            }
        }
        job.mu.unlock(self.io);

        const abs = match_abs orelse return null;
        var f = std.Io.Dir.cwd().openFile(self.io, abs, .{ .follow_symlinks = false }) catch return null;
        defer f.close(self.io);
        const st = f.stat(self.io) catch return null;
        if (st.kind != .file) return null;
        const hex_dup = try arena.dupe(u8, &sha_hex);
        if (offset >= total_size) {
            return .{ .data = "", .eof = true, .next_offset = total_size, .size_bytes = total_size, .sha256 = hex_dup };
        }
        const avail: usize = @intCast(@min(total_size - offset, @as(u64, @min(limit, limits.piece_max))));
        const buf = try arena.alloc(u8, avail);
        const got = try f.readPositionalAll(self.io, buf, offset);
        const next_off = offset + got;
        return .{
            .data = buf[0..got],
            .eof = next_off >= total_size,
            .next_offset = next_off,
            .size_bytes = total_size,
            .sha256 = hex_dup,
        };
    }

    fn remove_push_transfer(self: *Runner, path: []const u8) void {
        if (self.push_transfers.fetchRemove(path)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value.temp_name);
        }
    }

    fn prune_stale_push_transfers(self: *Runner, arena: std.mem.Allocator, now_ms: i64) void {
        var stale: std.ArrayList([]const u8) = .empty;
        var it = self.push_transfers.iterator();
        while (it.next()) |e| {
            if (now_ms - e.value_ptr.started_ms > push_transfer_stale_ms) {
                stale.append(arena, e.key_ptr.*) catch break;
            }
        }
        for (stale.items) |path| {
            const tr = self.push_transfers.get(path) orelse continue;
            if (split_push_path(arena, path)) |sp| {
                if (open_parent_dir_nofollow(self.io, sp.root, sp.parent_segs)) |pdir_val| {
                    var pdir = pdir_val;
                    pdir.deleteFile(self.io, tr.temp_name) catch {};
                    pdir.close(self.io);
                } else |_| {}
            } else |_| {}
            self.remove_push_transfer(path);
        }
    }

    pub fn push_file(self: *Runner, arena: std.mem.Allocator, req: msg.PushFile) !msg.PushFileReply {
        if (!is_safe_push_path(req.path)) return error.InvalidPath;
        if (req.total_size > limits.artifact_max_bytes) return error.FileTooLarge;
        if (req.offset > req.total_size) return error.InvalidOffset;

        const dec_len = std.base64.standard.Decoder.calcSizeForSlice(req.data_b64) catch return error.InvalidBase64;
        if (dec_len > req.total_size - req.offset) return error.SizeMismatch;

        const chunk = try arena.alloc(u8, dec_len);
        if (dec_len > 0) {
            std.base64.standard.Decoder.decode(chunk, req.data_b64) catch return error.InvalidBase64;
        }

        if (req.eof) {
            if (req.sha256) |exp| {
                if (exp.len != 64) return error.ChecksumMismatch;
            }
        }

        const parts = split_push_path(arena, req.path) catch return error.InvalidPath;

        self.push_mu.lockUncancelable(self.io);
        defer self.push_mu.unlock(self.io);

        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        var parent_dir = try open_parent_dir_nofollow(self.io, parts.root, parts.parent_segs);
        defer parent_dir.close(self.io);

        if (parent_dir.statFile(self.io, parts.leaf, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return error.SymlinkRejected;
            if (st.kind != .file) return error.NotAFile;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        var part_name: []const u8 = "";
        var remove_on_exit = false;
        var renamed = false;
        defer if (remove_on_exit) {
            if (!renamed and part_name.len > 0) {
                parent_dir.deleteFile(self.io, part_name) catch {};
            }
            self.remove_push_transfer(req.path);
        };

        var pf: std.Io.File = undefined;
        var pf_open = false;
        defer if (pf_open) pf.close(self.io);

        if (req.offset == 0) {
            self.prune_stale_push_transfers(arena, now_ms);
            if (self.push_transfers.contains(req.path)) return error.Busy;

            const seq = self.push_seq;
            self.push_seq +%= 1;
            const temp_name = try std.fmt.allocPrint(self.gpa, "{s}.ptpart.{d}", .{ parts.leaf, seq });
            errdefer self.gpa.free(temp_name);
            const key_dup = try self.gpa.dupe(u8, req.path);
            errdefer self.gpa.free(key_dup);

            pf = try parent_dir.createFile(self.io, temp_name, .{
                .read = true,
                .truncate = true,
                .exclusive = true,
            });
            errdefer {
                pf.close(self.io);
                parent_dir.deleteFile(self.io, temp_name) catch {};
            }
            try self.push_transfers.put(self.gpa, key_dup, .{
                .temp_name = temp_name,
                .expected_offset = 0,
                .total_size = req.total_size,
                .started_ms = now_ms,
            });
            pf_open = true;
            part_name = temp_name;
            remove_on_exit = true;
        } else {
            const tr = self.push_transfers.getPtr(req.path) orelse return error.InvalidChunk;
            if (now_ms - tr.started_ms > push_transfer_stale_ms) {
                parent_dir.deleteFile(self.io, tr.temp_name) catch {};
                self.remove_push_transfer(req.path);
                return error.InvalidChunk;
            }
            if (req.total_size != tr.total_size or req.offset != tr.expected_offset) {
                return error.InvalidChunk;
            }
            part_name = tr.temp_name;
            remove_on_exit = true;
            pf = try parent_dir.openFile(self.io, part_name, .{
                .mode = .read_write,
                .allow_directory = false,
                .follow_symlinks = false,
            });
            pf_open = true;
        }

        const pre_st = try pf.stat(self.io);
        if (pre_st.kind != .file) return error.NotAFile;
        if (req.offset > 0 and pre_st.size > req.total_size) return error.SizeMismatch;

        if (chunk.len > 0) {
            try pf.writePositionalAll(self.io, chunk, req.offset);
        }
        const written = req.offset + chunk.len;
        if (self.push_transfers.getPtr(req.path)) |tr| {
            tr.expected_offset = written;
        }

        if (!req.eof) {
            remove_on_exit = false;
            return .{
                .path = try arena.dupe(u8, req.path),
                .written = written,
                .sha256 = null,
            };
        }

        const post_st = try pf.stat(self.io);
        if (written != req.total_size or post_st.size != req.total_size) {
            return error.SizeMismatch;
        }

        var hasher = Sha256.init(.{});
        var pos: u64 = 0;
        var hbuf: [32 * 1024]u8 = undefined;
        while (pos < post_st.size) {
            const to_read: usize = @intCast(@min(@as(u64, hbuf.len), post_st.size - pos));
            const n = try pf.readPositionalAll(self.io, hbuf[0..to_read], pos);
            if (n == 0) break;
            hasher.update(hbuf[0..n]);
            pos += n;
        }
        if (pos != post_st.size) {
            return error.SizeMismatch;
        }

        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const chars = "0123456789abcdef";
        var hex: [64]u8 = undefined;
        for (digest, 0..) |b, i| {
            hex[i * 2] = chars[b >> 4];
            hex[i * 2 + 1] = chars[b & 0x0f];
        }

        if (req.sha256) |exp| {
            if (!std.ascii.eqlIgnoreCase(exp, &hex)) {
                return error.ChecksumMismatch;
            }
        }

        if (comptime builtin.os.tag != .windows) {
            if (req.executable) {
                try pf.setPermissions(self.io, .fromMode(0o755));
            }
        }
        try pf.sync(self.io);
        pf.close(self.io);
        pf_open = false;

        if (parent_dir.statFile(self.io, parts.leaf, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return error.SymlinkRejected;
            if (st.kind != .file) return error.NotAFile;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        try std.Io.Dir.rename(parent_dir, part_name, parent_dir, parts.leaf, self.io);
        renamed = true;
        return .{
            .path = try arena.dupe(u8, req.path),
            .written = written,
            .sha256 = try arena.dupe(u8, &hex),
        };
    }

    pub fn list_files(self: *Runner, arena: std.mem.Allocator, req: msg.ListFiles) !msg.ListFilesReply {
        if (req.path.len == 0 or req.path.len > 4096) return error.InvalidPath;
        if (std.mem.findScalar(u8, req.path, 0) != null) return error.InvalidPath;
        if (!std.fs.path.isAbsolute(req.path)) {
            var segs = std.mem.tokenizeAny(u8, req.path, "/\\");
            while (segs.next()) |seg| {
                if (std.mem.eql(u8, seg, "..")) return error.InvalidPath;
            }
        }

        const real_root = try std.Io.Dir.cwd().realPathFileAlloc(self.io, req.path, arena);
        var root_dir = try std.Io.Dir.cwd().openDir(self.io, real_root, .{ .iterate = true });
        defer root_dir.close(self.io);

        const max_depth: usize = @intCast(@max(@as(u32, 1), @min(req.max_depth, @as(u32, list_files_max_depth_cap))));
        const max_entries: usize = @intCast(@max(@as(u32, 1), @min(req.max_entries, @as(u32, list_files_max_entries_cap))));

        var entries: std.ArrayList(msg.FileEntry) = .empty;
        var stack: std.ArrayList(ListDirFrame) = .empty;
        try stack.append(arena, .{
            .rel_prefix = "",
            .depth = 0,
            .rules = null,
        });

        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        var visited_dirs: usize = 1;
        var examined: usize = 0;
        var approx_bytes: usize = json_escaped_len(real_root) + 256;
        var truncated = approx_bytes > list_files_reply_budget;
        var stop = truncated;

        while (stack.items.len > 0 and !stop) {
            const frame = stack.pop().?;
            const is_root = frame.rel_prefix.len == 0;
            var owned_dir: ?std.Io.Dir = null;
            defer if (owned_dir) |*d| d.close(self.io);

            const cur_dir = if (is_root) root_dir else blk: {
                const opened = open_rel_dir_nofollow(self.io, root_dir, frame.rel_prefix) catch {
                    truncated = true;
                    continue;
                };
                owned_dir = opened;
                break :blk owned_dir.?;
            };

            const gi = try read_gitignore(arena, self.io, cur_dir, frame.rel_prefix, frame.rules);
            if (gi.truncated) truncated = true;
            const active_rules = gi.rules;

            var iter = cur_dir.iterate();
            while (true) {
                const maybe_entry = iter.next(self.io) catch {
                    truncated = true;
                    break;
                };
                const entry = maybe_entry orelse break;

                if (examined >= list_files_max_examined_entries) {
                    truncated = true;
                    stop = true;
                    break;
                }
                examined += 1;

                if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
                if (!req.include_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
                if (entry.kind == .directory and is_default_ignored_dir(entry.name)) continue;

                const kind_str: []const u8 = switch (entry.kind) {
                    .file => "file",
                    .directory => "dir",
                    .sym_link => "symlink",
                    else => continue,
                };

                const rel_path = build_rel_path(&rel_buf, frame.rel_prefix, entry.name) orelse {
                    truncated = true;
                    continue;
                };

                if (is_gitignored(active_rules, rel_path, entry.kind == .directory)) continue;

                const entry_cost = json_escaped_len(rel_path) + json_escaped_len(kind_str) + 64;
                if (entries.items.len >= max_entries or approx_bytes +| entry_cost > list_files_reply_budget) {
                    truncated = true;
                    stop = true;
                    break;
                }

                const size: u64 = if (entry.kind == .file) blk: {
                    const st = cur_dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch {
                        truncated = true;
                        break :blk 0;
                    };
                    break :blk st.size;
                } else 0;

                const rel_dup = try arena.dupe(u8, rel_path);
                try entries.append(arena, .{
                    .path = rel_dup,
                    .kind = kind_str,
                    .size = size,
                });
                approx_bytes +|= entry_cost;

                if (entry.kind == .directory and frame.depth + 1 < max_depth) {
                    if (visited_dirs >= list_files_max_visited_dirs) {
                        truncated = true;
                        stop = true;
                        break;
                    }
                    visited_dirs += 1;
                    try stack.append(arena, .{
                        .rel_prefix = rel_dup,
                        .depth = frame.depth + 1,
                        .rules = active_rules,
                    });
                }
            }
        }

        std.mem.sort(msg.FileEntry, entries.items, {}, struct {
            fn less(_: void, a: msg.FileEntry, b: msg.FileEntry) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);

        return .{
            .root = real_root,
            .entries = entries.items,
            .truncated = truncated,
        };
    }

    fn ensure_supervisor(self: *Runner) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.supervisor == null) self.supervisor = std.Thread.spawn(.{}, supervise_jobs, .{self}) catch null;
    }

    fn renew_if_collecting(self: *Runner, arena: std.mem.Allocator, job: *JobEntry) void {
        const am = self.admission_mgr orelse return;
        var lid_opt: ?[]const u8 = null;
        var ep_opt: ?u64 = null;
        {
            job.mu.lockUncancelable(self.io);
            if (job.collecting and job.lease_id != null and job.epoch != null) {
                lid_opt = arena.dupe(u8, job.lease_id.?) catch null;
                ep_opt = job.epoch;
            }
            job.mu.unlock(self.io);
        }
        if (lid_opt != null and ep_opt != null) {
            _ = am.renew(arena, .{ .lease_id = lid_opt.?, .epoch = ep_opt.? }) catch {};
        }
    }

    const TerminalItem = struct {
        je: *JobEntry,
        collecting: bool,
        seq: u64,
    };

    fn cleanup_terminal_jobs(self: *Runner) void {
        var all_refs: std.ArrayList(*JobEntry) = .empty;
        defer {
            for (all_refs.items) |je| je.release();
            all_refs.deinit(self.gpa);
        }

        self.mu.lockUncancelable(self.io);
        var it = self.jobs.iterator();
        while (it.next()) |e| {
            all_refs.append(self.gpa, e.value_ptr.*) catch break;
            e.value_ptr.*.retain();
        }
        self.mu.unlock(self.io);

        var terminals: std.ArrayList(TerminalItem) = .empty;
        defer terminals.deinit(self.gpa);

        for (all_refs.items) |je| {
            join_finished_thread(je);
            je.mu.lockUncancelable(self.io);
            const eligible = is_terminal(je.state) and !je.starting and je.thread == null;
            const collecting = je.collecting;
            const seq = je.seq;
            je.mu.unlock(self.io);
            if (eligible) {
                terminals.append(self.gpa, .{ .je = je, .collecting = collecting, .seq = seq }) catch break;
            }
        }

        if (terminals.items.len <= max_terminal_jobs) return;

        std.mem.sort(TerminalItem, terminals.items, {}, struct {
            fn less(_: void, a: TerminalItem, b: TerminalItem) bool {
                if (a.collecting != b.collecting) return !a.collecting;
                return a.seq < b.seq;
            }
        }.less);

        const excess = terminals.items.len - max_terminal_jobs;
        var removed: std.ArrayList(*JobEntry) = .empty;
        defer {
            for (removed.items) |je| je.release();
            removed.deinit(self.gpa);
        }

        self.mu.lockUncancelable(self.io);
        for (terminals.items[0..excess]) |item| {
            if (self.jobs.fetchRemove(item.je.id)) |kv| {
                removed.append(self.gpa, kv.value) catch {
                    // Release directly if tracking list OOMs, after unlocking below.
                    self.mu.unlock(self.io);
                    kv.value.release();
                    self.mu.lockUncancelable(self.io);
                };
            }
        }
        self.mu.unlock(self.io);
    }

    fn fence_job_cb(
        ctx: ?*anyopaque,
        io: std.Io,
        lease_id: []const u8,
        epoch: u64,
        job_id_opt: ?[]const u8,
    ) bool {
        const self: *Runner = @ptrCast(@alignCast(ctx orelse return true));
        const jid = job_id_opt orelse return true;
        _ = lease_id;
        _ = epoch;

        self.mu.lockUncancelable(io);
        const je = self.jobs.get(jid);
        if (je) |j| j.retain();
        self.mu.unlock(io);
        const job = je orelse return true;
        defer job.release();

        job.cancel_requested.store(true, .release);
        job.mu.lockUncancelable(io);
        defer job.mu.unlock(io);
        if (job.guard_active) {
            job.guard.terminate();
            job.kill_issued = true;
            const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 3_500;
            while (job.guard_active) {
                const now = std.Io.Clock.awake.now(io).toMilliseconds();
                if (now >= deadline) return false;
                job.done_cond.waitTimeout(io, &job.mu, .{
                    .duration = .{ .raw = .fromMilliseconds(@min(200, deadline - now)), .clock = .awake },
                }) catch {};
            }
        }
        return job.fence_confirmed;
    }
};

fn is_terminal(st: msg.JobState) bool {
    return switch (st) {
        .succeeded, .failed, .interrupted, .cancelled, .abandoned, .lost => true,
        else => false,
    };
}

fn kill_job_proc(job: *JobEntry) void {
    job.mu.lockUncancelable(job.io);
    job.guard.terminate();
    job.mu.unlock(job.io);
}

fn join_finished_thread(job: *JobEntry) void {
    if (!job.thread_done.load(.acquire)) return;
    job.mu.lockUncancelable(job.io);
    const thr = job.thread;
    job.thread = null;
    job.mu.unlock(job.io);
    if (thr) |t| t.join();
}

fn run_job_thread(job: *JobEntry) void {
    defer job.thread_done.store(true, .release);
    var arena_st = std.heap.ArenaAllocator.init(job.gpa);
    defer arena_st.deinit();
    const arena = arena_st.allocator();

    var granted_lid: ?[]u8 = null;
    var granted_ep: ?u64 = null;
    var granted_boot: ?[]u8 = null;

    if (job.runner.admission_mgr) |am| {
        const wait_ms: i64 = job.wait_ms orelse if (job.timeout_secs) |ts| @intCast(@min(ts * 1000, 3_600_000)) else 3_600_000;
        const rep = am.acquire_blocking(arena, .{
            .holder_id = job.id,
            .job_id = job.id,
            .exclusive = job.exclusive,
            .slots = job.slots,
            .long_slots = job.long_slots,
            .mem_bytes = job.mem_bytes,
            .ttl_ms = job.lease_ttl_ms,
            .wait_ms = wait_ms,
            .parent_epoch = job.parent_epoch,
        }, job.id, null) catch |err| {
            job.mu.lockUncancelable(job.io);
            job.state = .failed;
            job.err_msg = job.gpa.dupe(u8, @errorName(err)) catch null;
            job.held_reason = "admission_error";
            job.mu.unlock(job.io);
            return;
        };

        if (!rep.ok) {
            job.mu.lockUncancelable(job.io);
            job.state = if (job.cancel_requested.load(.acquire)) .cancelled else .failed;
            job.err_msg = job.gpa.dupe(u8, rep.reason) catch null;
            job.held_reason = "admission_refused";
            job.mu.unlock(job.io);
            return;
        }

        granted_lid = job.gpa.dupe(u8, rep.lease_id) catch null;
        granted_ep = rep.epoch;
        granted_boot = job.gpa.dupe(u8, rep.boot_id) catch null;

        job.mu.lockUncancelable(job.io);
        job.lease_id = granted_lid;
        job.epoch = granted_ep;
        job.boot_id = granted_boot;
        job.held_reason = null;
        if (job.cancel_requested.load(.acquire)) {
            job.state = .cancelled;
            job.mu.unlock(job.io);
            if (granted_lid != null and granted_ep != null) {
                _ = am.release(arena, granted_lid.?, granted_ep.?) catch {};
            }
            return;
        }
        job.state = .running;
        job.mu.unlock(job.io);
    }

    var child_env = if (job.runner.env) |base_env|
        (base_env.clone(arena) catch std.process.Environ.Map.init(arena))
    else
        std.process.Environ.Map.init(arena);
    child_env.put("PROTECTORATE_JOB_ID", job.id) catch {};
    if (granted_boot) |bid| child_env.put("PROTECTORATE_BOOT_ID", bid) catch {};
    if (granted_lid) |lid| child_env.put("PROTECTORATE_LEASE_ID", lid) catch {};
    if (granted_ep) |ep| {
        if (std.fmt.allocPrint(arena, "{d}", .{ep})) |es| {
            child_env.put("PROTECTORATE_LEASE_EPOCH", es) catch {};
        } else |_| {}
    }
    if (job.runner.admission_mgr) |am| {
        if (am.socket_path()) |sp| {
            child_env.put("PROTECTORATE_ADMISSION_SOCK", sp) catch {};
        }
    }

    var guard = s_exec.ProcessGuard.init_fenced(
        job.gpa,
        job.io,
        job.id,
        if (job.mem_bytes > 0) job.mem_bytes else null,
    );

    var child = std.process.spawn(job.io, .{
        .argv = job.argv,
        .cwd = .{ .path = job.cwd },
        .environ_map = &child_env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (comptime builtin.os.tag != .windows) 0 else null,
    }) catch |err| {
        guard.deinit();
        if (job.runner.admission_mgr) |am| {
            if (granted_lid != null and granted_ep != null) {
                _ = am.release(arena, granted_lid.?, granted_ep.?) catch {};
            }
        }
        job.mu.lockUncancelable(job.io);
        job.state = .failed;
        job.err_msg = job.gpa.dupe(u8, @errorName(err)) catch null;
        job.mu.unlock(job.io);
        return;
    };

    guard.attach_with_io(job.io, child.id);
    {
        job.mu.lockUncancelable(job.io);
        job.child_id = child.id;
        job.guard = guard;
        job.guard_active = true;
        job.run_started_ms = std.Io.Clock.awake.now(job.io).toMilliseconds();
        job.last_renew_ms = job.run_started_ms;
        if (job.cancel_requested.load(.acquire) or job.runner.closed.load(.acquire)) {
            job.guard.terminate();
            job.kill_issued = true;
        }
        job.mu.unlock(job.io);
    }

    const log_file = std.Io.Dir.cwd().openFile(job.io, job.log_path, .{ .mode = .read_write }) catch null;
    defer if (log_file) |lf| lf.close(job.io);

    pump_output(job, &child, log_file);

    const term = child.wait(job.io) catch null;
    job.mu.lockUncancelable(job.io);
    job.proc_exited.store(true, .release);
    job.mu.unlock(job.io);

    var fence_guard: s_exec.ProcessGuard = .{};
    {
        job.mu.lockUncancelable(job.io);
        fence_guard = job.guard;
        job.mu.unlock(job.io);
    }
    const fenced_ok = fence_guard.fence_and_confirm(job.io, 3_000);

    collect_artifacts(job);

    if (!fenced_ok) {
        if (job.runner.admission_mgr) |am| {
            if (granted_lid != null and granted_ep != null) {
                am.fail_fence_now(granted_lid.?, granted_ep.?, "job descendant failed to fence");
            }
        }
    } else if (job.runner.admission_mgr) |am| {
        if (granted_lid != null and granted_ep != null) {
            am.begin_collecting(granted_lid.?, granted_ep.?);
        }
    }

    job.mu.lockUncancelable(job.io);
    job.child_id = null;
    job.guard = .{};
    job.guard_active = false;
    job.fence_confirmed = fenced_ok;
    if (job.runner.admission_mgr != null and fenced_ok and granted_lid != null) {
        job.collecting = true;
    }
    // The wait status decides: a process that ended on its own keeps its own result, and only one our kill ended is cancelled.
    const killed = if (term) |t| (if (comptime builtin.os.tag == .windows) job.kill_issued else t == .signal) else true;
    if (job.cancel_requested.load(.acquire) and killed) {
        job.state = .cancelled;
    } else if (term) |t| {
        switch (t) {
            .exited => |code| {
                job.exit_code = @intCast(code);
                job.state = if (code == 0) .succeeded else .failed;
            },
            .signal => |sig| {
                job.exit_code = 128 + @as(i32, @intCast(@backingInt(sig)));
                job.state = .interrupted;
            },
            else => job.state = .failed,
        }
    } else {
        job.state = .failed;
    }
    job.done_cond.broadcast(job.io);
    job.mu.unlock(job.io);
    fence_guard.deinit();
}

const pipe_chunk = 4096;
const start_wait_ms = 5_000;
const max_terminal_jobs: usize = 128;
const max_log_bytes: u64 = 64 << 20;
const log_truncated_notice = "\n[protectorate-node] log output truncated at 64 MiB limit\n";
const log_content_cap: u64 = max_log_bytes - log_truncated_notice.len;

/// Copies a job's stdout and stderr into its log from this one thread until both pipes close.
fn pump_output(job: *JobEntry, child: *std.process.Child, log_file: ?std.Io.File) void {
    const io = job.io;
    var buffers: [2][pipe_chunk]u8 = undefined;
    var vectors: [2][1][]u8 = undefined;
    var storage: [2]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    defer batch.cancel(io);
    var open: [2]bool = .{ false, false };
    const files = [2]?std.Io.File{ child.stdout, child.stderr };
    for (files, 0..) |maybe, i| {
        const file = maybe orelse continue;
        vectors[i] = .{&buffers[i]};
        batch.addAt(@intCast(i), .{ .file_read_streaming = .{ .file = file, .data = &vectors[i] } });
        open[i] = true;
    }

    var tail_buf: [log_truncated_notice.len]u8 = undefined;
    var tail_len: usize = 0;
    var truncated = false;

    while (open[0] or open[1]) {
        batch.awaitConcurrent(io, .none) catch break;
        while (batch.next()) |completion| {
            const i = completion.index;
            const n = completion.result.file_read_streaming catch 0;
            if (n == 0) {
                open[i] = false;
                continue;
            }
            if (!truncated) {
                job.mu.lockUncancelable(io);
                const written_total = job.log_bytes + tail_len;
                var rem = buffers[i][0..n];
                if (written_total < log_content_cap) {
                    const room: usize = @intCast(@min(@as(u64, rem.len), log_content_cap - written_total));
                    if (log_file) |lf| {
                        lf.writePositionalAll(io, rem[0..room], job.log_bytes) catch {};
                    }
                    job.log_bytes += room;
                    rem = rem[room..];
                }
                if (rem.len > 0) {
                    if (tail_len + rem.len <= log_truncated_notice.len) {
                        @memcpy(tail_buf[tail_len .. tail_len + rem.len], rem);
                        tail_len += rem.len;
                    } else {
                        if (log_file) |lf| {
                            lf.writePositionalAll(io, log_truncated_notice, job.log_bytes) catch {};
                        }
                        job.log_bytes += log_truncated_notice.len;
                        tail_len = 0;
                        truncated = true;
                    }
                }
                job.mu.unlock(io);
            }
            batch.addAt(i, .{ .file_read_streaming = .{ .file = files[i].?, .data = &vectors[i] } });
        }
    }

    if (!truncated and tail_len > 0) {
        job.mu.lockUncancelable(io);
        if (log_file) |lf| {
            lf.writePositionalAll(io, tail_buf[0..tail_len], job.log_bytes) catch {};
        }
        job.log_bytes += tail_len;
        job.mu.unlock(io);
    }
}

const supervise_tick_ms = 250;

/// One thread for every running job: enforces job timeouts and keeps admission leases renewed.
fn supervise_jobs(self: *Runner) void {
    var arena_st = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_st.deinit();
    var clean_tick: usize = 0;
    while (!self.supervisor_stop.load(.acquire)) {
        self.io.sleep(.fromMilliseconds(supervise_tick_ms), .awake) catch return;
        _ = arena_st.reset(.retain_capacity);
        const arena = arena_st.allocator();
        var live: std.ArrayList(*JobEntry) = .empty;
        self.mu.lockUncancelable(self.io);
        var it = self.jobs.iterator();
        while (it.next()) |e| {
            live.append(self.gpa, e.value_ptr.*) catch break;
            e.value_ptr.*.retain();
        }
        self.mu.unlock(self.io);
        for (live.items) |job| supervise_one(self, arena, job);
        for (live.items) |job| job.release();
        live.deinit(self.gpa);

        clean_tick += 1;
        if (clean_tick >= 4) {
            clean_tick = 0;
            self.cleanup_terminal_jobs();
        }
    }
}

/// Cancels a job only while its process has not exited, so a slow fence or artifact collection cannot turn a finished run into a cancelled one.
fn cancel_live(job: *JobEntry) void {
    job.mu.lockUncancelable(job.io);
    const live = !job.proc_exited.load(.acquire);
    if (live) {
        job.cancel_requested.store(true, .release);
        job.kill_issued = true;
    }
    job.mu.unlock(job.io);
    if (live) kill_job_proc(job);
}

fn supervise_one(self: *Runner, arena: std.mem.Allocator, job: *JobEntry) void {
    if (job.cancel_requested.load(.acquire) or job.proc_exited.load(.acquire)) return;
    job.mu.lockUncancelable(job.io);
    const active = job.guard_active;
    const started = job.run_started_ms;
    const last_renew = job.last_renew_ms;
    const lease_id = job.lease_id;
    const epoch = job.epoch;
    job.mu.unlock(job.io);
    if (!active) return;
    const now = std.Io.Clock.awake.now(job.io).toMilliseconds();
    if (job.timeout_secs) |ts| {
        if (now - started >= @as(i64, @intCast(ts * 1000))) return cancel_live(job);
    }
    const am = self.admission_mgr orelse return;
    const lid = lease_id orelse return;
    const ep = epoch orelse return;
    const ttl = job.lease_ttl_ms orelse 30_000;
    const interval_ms = @max(@as(i64, 1_000), @min(@as(i64, 10_000), @divFloor(ttl, 3)));
    if (now - last_renew < interval_ms) return;
    const rep = am.renew(arena, .{ .lease_id = lid, .epoch = ep }) catch null;
    if (rep == null or !rep.?.ok) return cancel_live(job);
    job.mu.lockUncancelable(job.io);
    job.last_renew_ms = now;
    job.mu.unlock(job.io);
}

fn windows_root_len(path: []const u8) usize {
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) {
        return 3;
    }
    if (path.len >= 2 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/')) {
        var i: usize = 2;
        while (i < path.len and path[i] != '\\' and path[i] != '/') : (i += 1) {}
        if (i == 2 or i >= path.len) return 0;
        i += 1;
        const share_start = i;
        while (i < path.len and path[i] != '\\' and path[i] != '/') : (i += 1) {}
        if (i == share_start) return 0;
        if (i < path.len) i += 1;
        return i;
    }
    return 0;
}

fn is_safe_push_path(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096) return false;
    if (std.mem.findScalar(u8, path, 0) != null) return false;
    if (!std.fs.path.isAbsolute(path)) return false;
    const last = path[path.len - 1];
    if (last == '/' or last == '\\') return false;
    if (std.mem.endsWith(u8, path, ".ptpart")) return false;
    var segs = std.mem.tokenizeAny(u8, path, "/\\");
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    if (comptime builtin.os.tag == .windows) {
        const rlen = windows_root_len(path);
        if (rlen == 0 or rlen >= path.len) return false;
    } else {
        if (path[0] != '/' or path.len < 2) return false;
    }
    return true;
}

const SplitPushPath = struct {
    root: []const u8,
    parent_segs: []const []const u8,
    leaf: []const u8,
};

fn split_push_path(arena: std.mem.Allocator, path: []const u8) !SplitPushPath {
    const root_len: usize = if (comptime builtin.os.tag == .windows) windows_root_len(path) else 1;
    if (root_len == 0 or root_len >= path.len) return error.InvalidPath;
    const root = path[0..root_len];
    const rest = path[root_len..];

    var segs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, rest, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;
        try segs.append(arena, seg);
    }
    if (segs.items.len == 0) return error.InvalidPath;
    const leaf = segs.items[segs.items.len - 1];
    if (std.mem.endsWith(u8, leaf, ".ptpart")) return error.InvalidPath;
    return .{
        .root = root,
        .parent_segs = segs.items[0 .. segs.items.len - 1],
        .leaf = leaf,
    };
}

fn open_parent_dir_nofollow(
    io: std.Io,
    root: []const u8,
    parent_segs: []const []const u8,
) !std.Io.Dir {
    var cur = try std.Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false });
    errdefer cur.close(io);

    for (parent_segs) |seg| {
        if (seg.len == 0) continue;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;

        if (cur.statFile(io, seg, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return error.SymlinkRejected;
            if (st.kind != .directory) return error.NotDir;
        } else |err| switch (err) {
            error.FileNotFound => {
                cur.createDir(io, seg, .default_dir) catch |cerr| switch (cerr) {
                    error.PathAlreadyExists => {},
                    else => return cerr,
                };
                const st = try cur.statFile(io, seg, .{ .follow_symlinks = false });
                if (st.kind == .sym_link) return error.SymlinkRejected;
                if (st.kind != .directory) return error.NotDir;
            },
            else => return err,
        }

        const next = try cur.openDir(io, seg, .{ .follow_symlinks = false });
        cur.close(io);
        cur = next;
    }
    return cur;
}

fn is_safe_artifact_rel(rel: []const u8) bool {
    if (rel.len == 0) return false;
    if (std.fs.path.isAbsolute(rel)) return false;
    if (std.mem.findPos(u8, rel, 0, "..") != null) return false;
    var segs = std.mem.tokenizeAny(u8, rel, "/\\");
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn open_artifact_nofollow(io: std.Io, base_path: []const u8, rel: []const u8) ?std.Io.File {
    var base_dir = std.Io.Dir.cwd().openDir(io, base_path, .{}) catch return null;
    defer base_dir.close(io);

    // Reject symlinks on intermediate directory segments as well as the leaf file.
    var i: usize = 0;
    while (i < rel.len) : (i += 1) {
        if (rel[i] == '/' or rel[i] == '\\') {
            if (i > 0) {
                const st = base_dir.statFile(io, rel[0..i], .{ .follow_symlinks = false }) catch return null;
                if (st.kind == .sym_link) return null;
            }
        }
    }
    const leaf_st = base_dir.statFile(io, rel, .{ .follow_symlinks = false }) catch return null;
    if (leaf_st.kind != .file) return null;

    var f = base_dir.openFile(io, rel, .{ .follow_symlinks = false }) catch return null;
    const fst = f.stat(io) catch {
        f.close(io);
        return null;
    };
    if (fst.kind != .file) {
        f.close(io);
        return null;
    }
    return f;
}

fn collect_artifacts(job: *JobEntry) void {
    for (job.decl_artifacts) |rel| {
        if (!is_safe_artifact_rel(rel)) continue;
        var chosen_path = std.fs.path.join(job.gpa, &.{ job.cwd, rel }) catch continue;
        var file_opt: ?std.Io.File = open_artifact_nofollow(job.io, job.cwd, rel);
        if (file_opt == null) {
            job.gpa.free(chosen_path);
            chosen_path = std.fs.path.join(job.gpa, &.{ job.job_dir_path, rel }) catch continue;
            file_opt = open_artifact_nofollow(job.io, job.job_dir_path, rel);
            if (file_opt == null) {
                job.gpa.free(chosen_path);
                continue;
            }
        }
        defer file_opt.?.close(job.io);

        var hasher = Sha256.init(.{});
        var total: u64 = 0;
        var buf: [32 * 1024]u8 = undefined;
        while (true) {
            const n = file_opt.?.readPositionalAll(job.io, &buf, total) catch break;
            if (n == 0) break;
            hasher.update(buf[0..n]);
            total += n;
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const chars = "0123456789abcdef";
        var hex: [64]u8 = undefined;
        for (digest, 0..) |b, i| {
            hex[i * 2] = chars[b >> 4];
            hex[i * 2 + 1] = chars[b & 0x0f];
        }

        const rel_d = job.gpa.dupe(u8, rel) catch {
            job.gpa.free(chosen_path);
            continue;
        };
        job.mu.lockUncancelable(job.io);
        job.artifacts.append(job.gpa, .{
            .rel_path = rel_d,
            .abs_path = chosen_path,
            .size_bytes = total,
            .sha256 = hex,
        }) catch {
            job.gpa.free(rel_d);
            job.gpa.free(chosen_path);
        };
        job.mu.unlock(job.io);
    }
}

const list_files_max_depth_cap: usize = 16;
const list_files_max_entries_cap: usize = 2000;
const list_files_max_visited_dirs: usize = 4096;
const list_files_max_examined_entries: usize = 32_768;
const list_files_gitignore_max_bytes: usize = 64 * 1024;
const list_files_gitignore_max_rules: usize = 256;
const list_files_reply_budget: usize = limits.fleet_control_reply_max - 64 * 1024;
const max_glob_pattern_len: usize = 256;
const max_glob_text_len: usize = 1024;
const max_glob_steps: usize = 4096;

const GitignoreRule = struct {
    pattern: []const u8,
    negated: bool,
    dir_only: bool,
    anchored: bool,
};

const RuleNode = struct {
    parent: ?*const RuleNode,
    base_rel: []const u8,
    rules: []const GitignoreRule,
};

const ListDirFrame = struct {
    rel_prefix: []const u8,
    depth: usize,
    rules: ?*const RuleNode,
};

fn is_default_ignored_dir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, ".dart_tool") or
        std.mem.eql(u8, name, "__pycache__");
}

fn json_escaped_len(s: []const u8) usize {
    var len: usize = 2;
    for (s) |c| {
        len += switch (c) {
            '"', '\\', 0x08, 0x0c, '\n', '\r', '\t' => 2,
            0x00...0x07, 0x0b, 0x0e...0x1f => 6,
            else => 1,
        };
    }
    return len;
}

fn build_rel_path(buf: []u8, prefix: []const u8, name: []const u8) ?[]const u8 {
    const need_slash: usize = if (prefix.len == 0) 0 else 1;
    const total = prefix.len +| need_slash +| name.len;
    if (total > buf.len) return null;
    if (prefix.len > 0) {
        @memcpy(buf[0..prefix.len], prefix);
        buf[prefix.len] = '/';
    }
    const name_dst = buf[prefix.len + need_slash .. total];
    @memcpy(name_dst, name);
    if (comptime builtin.os.tag == .windows) {
        for (name_dst) |*c| {
            if (c.* == '\\') c.* = '/';
        }
    }
    return buf[0..total];
}

fn open_rel_dir_nofollow(io: std.Io, root_dir: std.Io.Dir, rel_prefix: []const u8) !std.Io.Dir {
    var it = std.mem.tokenizeScalar(u8, rel_prefix, '/');
    var cur = root_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.InvalidPath;
        }
        const is_last = it.peek() == null;
        const next = try cur.openDir(io, seg, .{
            .iterate = is_last,
            .follow_symlinks = false,
        });
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    if (!owned) return error.InvalidPath;
    return cur;
}

const GitignoreReadResult = struct {
    rules: ?*const RuleNode,
    truncated: bool,
};

fn read_gitignore(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    base_rel: []const u8,
    parent_rules: ?*const RuleNode,
) !GitignoreReadResult {
    var f = dir.openFile(io, ".gitignore", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .rules = parent_rules, .truncated = false },
        else => return .{ .rules = parent_rules, .truncated = true },
    };
    defer f.close(io);
    const st = f.stat(io) catch return .{ .rules = parent_rules, .truncated = true };
    if (st.kind != .file) return .{ .rules = parent_rules, .truncated = true };
    var gi_truncated = st.size > @as(u64, list_files_gitignore_max_bytes);
    const to_read: usize = @intCast(@min(st.size, @as(u64, list_files_gitignore_max_bytes)));
    if (to_read == 0) return .{ .rules = parent_rules, .truncated = false };
    const buf = try arena.alloc(u8, to_read);
    const n = f.readPositionalAll(io, buf, 0) catch return .{ .rules = parent_rules, .truncated = true };
    if (n < to_read) gi_truncated = true;
    var content = buf[0..n];
    if (gi_truncated) {
        if (std.mem.findScalarLast(u8, content, '\n')) |nl| {
            content = content[0..nl];
        } else {
            return .{ .rules = parent_rules, .truncated = true };
        }
    }
    const parsed = try parse_gitignore(arena, content);
    if (parsed.truncated) gi_truncated = true;
    if (parsed.rules.len == 0) return .{ .rules = parent_rules, .truncated = gi_truncated };
    const node = try arena.create(RuleNode);
    node.* = .{
        .parent = parent_rules,
        .base_rel = base_rel,
        .rules = parsed.rules,
    };
    return .{ .rules = node, .truncated = gi_truncated };
}

const ParsedGitignore = struct {
    rules: []const GitignoreRule,
    truncated: bool,
};

fn parse_gitignore(arena: std.mem.Allocator, raw: []const u8) !ParsedGitignore {
    var rules: std.ArrayList(GitignoreRule) = .empty;
    var truncated = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        var line = raw_line;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        while (line.len > 0 and line[line.len - 1] == ' ') {
            if (line.len >= 2 and line[line.len - 2] == '\\') break;
            line = line[0 .. line.len - 1];
        }
        if (line.len == 0 or line[0] == '#') continue;

        if (rules.items.len >= list_files_gitignore_max_rules) {
            truncated = true;
            break;
        }

        var negated = false;
        if (line[0] == '!') {
            negated = true;
            line = line[1..];
            if (line.len == 0) continue;
        }
        if (line.len >= 2 and line[0] == '\\' and (line[1] == '#' or line[1] == '!')) {
            line = line[1..];
        }

        var dir_only = false;
        if (line[line.len - 1] == '/') {
            dir_only = true;
            while (line.len > 0 and line[line.len - 1] == '/') line = line[0 .. line.len - 1];
            if (line.len == 0) continue;
        }

        var anchored = false;
        if (line[0] == '/') {
            anchored = true;
            while (line.len > 0 and line[0] == '/') line = line[1..];
            if (line.len == 0) continue;
        } else if (std.mem.findScalar(u8, line, '/') != null) {
            anchored = true;
        }

        try rules.append(arena, .{
            .pattern = line,
            .negated = negated,
            .dir_only = dir_only,
            .anchored = anchored,
        });
    }
    return .{ .rules = rules.items, .truncated = truncated };
}

fn is_gitignored(rules_opt: ?*const RuleNode, rel_path: []const u8, is_dir: bool) bool {
    var chain: [list_files_max_depth_cap + 2]*const RuleNode = undefined;
    var count: usize = 0;
    var cur = rules_opt;
    while (cur) |node| {
        if (count >= chain.len) break;
        chain[count] = node;
        count += 1;
        cur = node.parent;
    }
    if (count == 0) return false;

    var ignored = false;
    var idx = count;
    while (idx > 0) {
        idx -= 1;
        const node = chain[idx];
        const sub_rel = if (node.base_rel.len == 0)
            rel_path
        else blk: {
            if (!std.mem.startsWith(u8, rel_path, node.base_rel)) continue;
            if (rel_path.len <= node.base_rel.len or rel_path[node.base_rel.len] != '/') continue;
            break :blk rel_path[node.base_rel.len + 1 ..];
        };
        const base_name = if (std.mem.findScalarLast(u8, sub_rel, '/')) |slash|
            sub_rel[slash + 1 ..]
        else
            sub_rel;

        for (node.rules) |rule| {
            if (rule.dir_only and !is_dir) continue;
            const target = if (rule.anchored) sub_rel else base_name;
            if (gitignore_glob_match(rule.pattern, target)) {
                ignored = !rule.negated;
            }
        }
    }
    return ignored;
}

const GlobClass = struct {
    end: usize,
    negated: bool,
    content: []const u8,
};

fn parse_glob_class(pat: []const u8, start: usize) ?GlobClass {
    tiger.assert(start < pat.len and pat[start] == '[');
    var i = start + 1;
    if (i >= pat.len) return null;
    var negated = false;
    if (pat[i] == '!' or pat[i] == '^') {
        negated = true;
        i += 1;
        if (i >= pat.len) return null;
    }
    const content_start = i;
    if (pat[i] == ']') i += 1;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (pat[i] == ']') {
            return .{
                .end = i + 1,
                .negated = negated,
                .content = pat[content_start..i],
            };
        }
    }
    return null;
}

fn match_glob_class(content: []const u8, negated: bool, ch: u8) bool {
    if (ch == '/') return false;
    var matched = false;
    var i: usize = 0;
    while (i < content.len) {
        const lo: u8 = if (content[i] == '\\' and i + 1 < content.len) blk: {
            const c = content[i + 1];
            i += 2;
            break :blk c;
        } else blk: {
            const c = content[i];
            i += 1;
            break :blk c;
        };
        if (i + 1 < content.len and content[i] == '-') {
            const hi: u8 = if (content[i + 1] == '\\' and i + 2 < content.len) blk: {
                const c = content[i + 2];
                i += 3;
                break :blk c;
            } else blk: {
                const c = content[i + 1];
                i += 2;
                break :blk c;
            };
            if (lo <= hi and ch >= lo and ch <= hi) matched = true;
        } else if (ch == lo) {
            matched = true;
        }
    }
    return if (negated) !matched else matched;
}

fn gitignore_glob_match(pat: []const u8, text: []const u8) bool {
    if (pat.len > max_glob_pattern_len or text.len > max_glob_text_len) return false;

    var dp: [2][max_glob_text_len + 1]bool = .{
        @splat(false),
        @splat(false),
    };
    var cur_idx: usize = 0;
    dp[cur_idx][0] = true;

    var pi: usize = 0;
    var steps: usize = 0;
    while (pi < pat.len) {
        const next_idx: usize = 1 - cur_idx;
        const cur = dp[cur_idx][0 .. text.len + 1];
        const next = dp[next_idx][0 .. text.len + 1];
        @memset(next, false);

        if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
            var next_pi = pi + 2;
            while (next_pi < pat.len and pat[next_pi] == '*') : (next_pi += 1) {}
            if (next_pi < pat.len and pat[next_pi] == '/') {
                // `**/` matches zero or more complete path components ending in '/'.
                var active = false;
                for (0..text.len + 1) |ti| {
                    if (cur[ti]) {
                        steps += 1;
                        if (steps > max_glob_steps) return false;
                        active = true;
                        next[ti] = true;
                    }
                    if (active and ti < text.len and text[ti] == '/') {
                        next[ti + 1] = true;
                    }
                }
                pi = next_pi + 1;
            } else {
                // `**` matches zero or more bytes including '/'.
                var active = false;
                for (0..text.len + 1) |ti| {
                    if (cur[ti]) {
                        steps += 1;
                        if (steps > max_glob_steps) return false;
                        active = true;
                    }
                    if (active) next[ti] = true;
                }
                pi = next_pi;
            }
        } else if (pat[pi] == '*') {
            // Single `*` matches zero or more non-'/' bytes without clobbering `**` state.
            var active = false;
            for (0..text.len + 1) |ti| {
                if (cur[ti]) {
                    steps += 1;
                    if (steps > max_glob_steps) return false;
                    active = true;
                }
                if (active) next[ti] = true;
                if (ti < text.len and text[ti] == '/') active = false;
            }
            pi += 1;
        } else if (pat[pi] == '?') {
            for (0..text.len) |ti| {
                if (!cur[ti]) continue;
                steps += 1;
                if (steps > max_glob_steps) return false;
                if (text[ti] != '/') next[ti + 1] = true;
            }
            pi += 1;
        } else if (pat[pi] == '\\') {
            const lit: u8 = if (pi + 1 < pat.len) blk: {
                const c = pat[pi + 1];
                pi += 2;
                break :blk c;
            } else blk: {
                pi += 1;
                break :blk '\\';
            };
            for (0..text.len) |ti| {
                if (!cur[ti]) continue;
                steps += 1;
                if (steps > max_glob_steps) return false;
                if (text[ti] == lit) next[ti + 1] = true;
            }
        } else if (pat[pi] == '[') {
            if (parse_glob_class(pat, pi)) |cls| {
                for (0..text.len) |ti| {
                    if (!cur[ti]) continue;
                    steps += 1;
                    if (steps > max_glob_steps) return false;
                    if (match_glob_class(cls.content, cls.negated, text[ti])) next[ti + 1] = true;
                }
                pi = cls.end;
            } else {
                for (0..text.len) |ti| {
                    if (!cur[ti]) continue;
                    steps += 1;
                    if (steps > max_glob_steps) return false;
                    if (text[ti] == '[') next[ti + 1] = true;
                }
                pi += 1;
            }
        } else {
            const lit = pat[pi];
            for (0..text.len) |ti| {
                if (!cur[ti]) continue;
                steps += 1;
                if (steps > max_glob_steps) return false;
                if (text[ti] == lit) next[ti + 1] = true;
            }
            pi += 1;
        }

        var any = false;
        for (next) |ok| {
            if (ok) {
                any = true;
                break;
            }
        }
        if (!any) return false;
        cur_idx = next_idx;
    }

    return dp[cur_idx][text.len];
}
