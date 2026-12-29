const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const version = @import("../version.zig");
const json_util = @import("../json_util.zig");
const model = @import("../core/model.zig");
const event = @import("../core/event.zig");
const intent = @import("../core/intent.zig");
const state = @import("../core/state.zig");
const apply = @import("../core/apply.zig");
const store = @import("../journal/store.zig");
const h_index = @import("../history/index.zig");
const h_seg = @import("../history/segment.zig");
const q_readers = @import("../quota/readers.zig");
const q_select = @import("../quota/select.zig");
const s_spec = @import("../sandbox/spec.zig");
const s_exec = @import("../sandbox/exec.zig");
const d_proto = @import("../drivers/protocol.zig");
const d_session = @import("../drivers/session.zig");
const u_ver = @import("../update/version.zig");
const u_store = @import("../update/store.zig");
const doctor = @import("../doctor/doctor.zig");
const schema = @import("../api/schema.zig");
const noise = @import("../net/noise.zig");
const msg = @import("../net/msg.zig");
const limits = @import("../net/limits.zig");
const home = @import("home.zig");
const transcript = @import("transcript.zig");
const stream = @import("stream.zig");
const brief = @import("brief.zig");
const git = @import("git.zig");
const fleet = @import("fleet.zig");
const model_catalog = @import("model_catalog.zig");
const drv_pi = @import("../drivers/pi.zig");
const previews_mod = @import("previews.zig");
const extensions_mod = @import("extensions.zig");
const pty_mod = @import("pty.zig");
const inbox_policy = @import("../core/inbox_policy.zig");
const listening_ports = @import("../listening_ports.zig");
const guides_assets = @import("guides_assets");
const gauge = @import("../net/gauge.zig");

const log_mirror_max: u64 = 16 << 20;
const log_mirror_poll_budget: u64 = 1024 * 1024;
const status_failures_max: u8 = 5;
const activity_heartbeat_ms: i64 = 60_000;
const no_driver_exit = std.math.maxInt(u8);
const envoy_md = @embedFile("envoy.md");
const envoy_stamp_prefix = "<!-- protectorate-envoy-version: ";
const envoy_stamp_suffix = " -->\n";
const guide_stamp_prefix = "<!-- protectorate-guide-version: ";
const guide_stamp_suffix = " -->\n";

pub const spawn_harnesses = [_]model.Harness{ .claude, .codex, .grok, .pi_local };

const small_task_cost_usd = 0.05;
const medium_task_cost_usd = 0.50;
const default_task_size: q_select.TaskSize = .medium;

/// How long close_and_destroy waits for background workers (dispatch, cancel and update calls): the
/// fleet is shut down first so their calls fail at once; a worker still running after this is stuck in
/// blocking work, and the process ends without freeing what it uses.
const teardown_wait_ms: i64 = 15_000;
/// How long ending the process without teardown waits for the lock that guards the sleeve table.
const fence_lock_wait_ms: i64 = 2_000;

pub const NodeTelemetry = struct {
    inv_arena: std.heap.ArenaAllocator.State = .{},
    dyn_arena: std.heap.ArenaAllocator.State = .{},
    inventory: ?msg.Inventory = null,
    sample: ?msg.Sample = null,
    lan_ip: ?[]u8 = null,
    listening_ports: []msg.ListeningPort = &.{},
    presence: msg.Presence = .{ .state = .unknown },
    boot_id: []const u8 = "",
    quarantined: ?[]const u8 = null,
    last_error: ?[]const u8 = null,
    pending_update: ?[]const u8 = null,

    fn free_dynamic(self: *NodeTelemetry, gpa: std.mem.Allocator) void {
        if (self.lan_ip) |ip| {
            gpa.free(ip);
            self.lan_ip = null;
        }
        for (self.listening_ports) |p| {
            gpa.free(p.bind);
            gpa.free(p.process);
        }
        if (self.listening_ports.len > 0) {
            gpa.free(self.listening_ports);
            self.listening_ports = &.{};
        }
    }

    fn deinit(self: *NodeTelemetry, gpa: std.mem.Allocator) void {
        self.free_dynamic(gpa);
        var dyn = self.dyn_arena.promote(gpa);
        dyn.deinit();
        self.dyn_arena = .{};
        var inv = self.inv_arena.promote(gpa);
        inv.deinit();
        self.inv_arena = .{};
    }
};

pub const PendingReg = struct {
    auth_id: []const u8,
    name: []const u8,
    pub_key: [32]u8,
    pub_hex: [64]u8,
    seen_at_ms: i64,
    expires_at_ms: i64,
    addrs: []const []const u8,
};

pub const JobMeta = struct {
    target: schema.JobTarget,
    argv: []const []const u8,
    cwd: ?[]const u8,
    decl_artifacts: []const []const u8,
    artifacts: []schema.JobArtifact = &.{},
    log_path: []const u8,
    log_bytes: u64 = 0,
    queued_at_ms: i64 = 0,
    started_at_ms: ?i64 = null,
    ended_at_ms: ?i64 = null,
    held_reason: ?[]const u8 = null,
    approval_id: ?[]const u8 = null,
    timeout_secs: ?u64 = null,
    exclusive: bool = false,
    slots: u32 = 1,
    long_slots: u32 = 0,
    mem_bytes: u64 = 0,
    wait_ms: ?i64 = null,
    lease_ttl_ms: ?i64 = null,
    parent_epoch: ?u64 = null,
    boot_id: ?[]const u8 = null,
    epoch: ?u64 = null,
    lease_id: ?[]const u8 = null,
    requested_by: ?[]const u8 = null,
    status_failures: u8 = 0,

    fn free_str_slice(gpa: std.mem.Allocator, s: []const []const u8) void {
        for (s) |item| gpa.free(item);
        if (s.len > 0) gpa.free(s);
    }

    fn free_artifacts(gpa: std.mem.Allocator, arts: []schema.JobArtifact) void {
        for (arts) |ar| {
            gpa.free(ar.path);
            if (ar.sha256) |sh| gpa.free(sh);
        }
        if (arts.len > 0) gpa.free(arts);
    }

    pub fn deinit(self: *JobMeta, gpa: std.mem.Allocator) void {
        switch (self.target) {
            .node => |n| gpa.free(n.node_id),
            .arch => |a| gpa.free(a.arch),
            .unknown => {},
        }
        free_str_slice(gpa, self.argv);
        if (self.cwd) |c| gpa.free(c);
        free_str_slice(gpa, self.decl_artifacts);
        free_artifacts(gpa, self.artifacts);
        if (self.log_path.len > 0) gpa.free(self.log_path);
        if (self.held_reason) |h| gpa.free(h);
        if (self.approval_id) |a| gpa.free(a);
        if (self.boot_id) |b| gpa.free(b);
        if (self.lease_id) |l| gpa.free(l);
        if (self.requested_by) |rb| gpa.free(rb);
        self.argv = &.{};
        self.decl_artifacts = &.{};
        self.artifacts = &.{};
        self.log_path = "";
        self.cwd = null;
        self.held_reason = null;
        self.approval_id = null;
        self.boot_id = null;
        self.lease_id = null;
        self.requested_by = null;
    }

    fn set_runtime_fields(
        self: *JobMeta,
        gpa: std.mem.Allocator,
        boot_id: ?[]const u8,
        epoch: ?u64,
        lease_id: ?[]const u8,
        held_reason: ?[]const u8,
    ) void {
        if (boot_id) |bid| {
            if (gpa.dupe(u8, bid)) |dup| {
                if (self.boot_id) |old| gpa.free(old);
                self.boot_id = dup;
            } else |_| {}
        }
        if (epoch) |ep| self.epoch = ep;
        if (lease_id) |lid| {
            if (gpa.dupe(u8, lid)) |dup| {
                if (self.lease_id) |old| gpa.free(old);
                self.lease_id = dup;
            } else |_| {}
        }
        if (held_reason) |hr| {
            if (gpa.dupe(u8, hr)) |dup| {
                if (self.held_reason) |old| gpa.free(old);
                self.held_reason = dup;
            } else |_| {}
        } else {
            if (self.held_reason) |old| gpa.free(old);
            self.held_reason = null;
        }
    }

    fn set_artifacts(self: *JobMeta, gpa: std.mem.Allocator, items: []const schema.JobArtifact) void {
        const slice = gpa.alloc(schema.JobArtifact, items.len) catch return;
        var init_n: usize = 0;
        errdefer {
            for (slice[0..init_n]) |ar| {
                gpa.free(ar.path);
                if (ar.sha256) |sh| gpa.free(sh);
            }
            if (slice.len > 0) gpa.free(slice);
        }
        for (items, 0..) |ar, i| {
            const pdup = gpa.dupe(u8, ar.path) catch return;
            errdefer gpa.free(pdup);
            const sdup = if (ar.sha256) |sh| (gpa.dupe(u8, sh) catch return) else null;
            slice[i] = .{
                .path = pdup,
                .size_bytes = ar.size_bytes,
                .sha256 = sdup,
            };
            init_n += 1;
        }
        free_artifacts(gpa, self.artifacts);
        self.artifacts = slice;
    }
};

const DriverExit = packed struct(u8) {
    cause: model.ExitCause,
    requested: bool = false,
    reserved: u4 = 0,
};

const DriverHandle = struct {
    g: u64,
    sleeve_id: []const u8,
    sleeve_name: []const u8,
    parent_name: ?[]const u8 = null,
    brief_text: ?[]const u8 = null,
    readonly: bool = false,
    rt: *Runtime,
    sess: *d_session.Session,
    guard: s_exec.ProcessGuard = .{},
    turn_id: u64 = 0,
    turn_status: ?model.DeclaredStatus = null,
    unknown_tool_calls: u64 = 0,
    harness: model.Harness,
    memory_max_bytes: ?u64 = null,
    context_window: std.atomic.Value(u64) = .init(0),
    oom_notice_pending: bool = false,
    include_env_context: bool = false,
    startup_context_pending: std.atomic.Value(bool) = .init(false),
    interrupt_exit: std.atomic.Value(bool) = .init(false),
    pending_exit: std.atomic.Value(u8) = .init(no_driver_exit),
    quota_exit_cause: std.atomic.Value(u8) = .init(no_driver_exit),
    handoff_pending: std.atomic.Value(bool) = .init(false),
    last_heartbeat_ms: std.atomic.Value(i64) = .init(0),
    last_error_class: d_proto.ErrorClass = .other,
    turn_had_tool_call: bool = false,
    retry_epoch: u64 = 0,
    active_request_id: ?[]u8 = null,
    active_prompt_text: ?[]u8 = null,
    retried_request_id: ?[]u8 = null,
    users: usize = 0,

    fn driver_exit(self: *const DriverHandle) ?DriverExit {
        const pending = self.pending_exit.load(.acquire);
        return if (pending == no_driver_exit) null else @bitCast(pending);
    }

    fn publish_exit(self: *DriverHandle, exit: DriverExit) void {
        _ = self.pending_exit.cmpxchgStrong(no_driver_exit, @bitCast(exit), .release, .monotonic);
    }
};

pub const RuntimeOptions = struct {
    home_override: ?[]const u8 = null,
    listen_override: ?[]const u8 = null,
    proxy_listen_override: ?[]const u8 = null,
    trusted_proxies_override: []const []const u8 = &.{},
    fleet_listen_override: ?[]const u8 = null,
    dev_token_override: ?[]const u8 = null,
    no_sandbox: bool = false,
};

const LauncherJob = struct {
    run: *const fn (*anyopaque) void,
    ctx: *anyopaque,
    done: bool = false,
};

const PtyLifecycleState = enum {
    opening,
    active,
    closing,
    restoring,
};

const SavedQueuedPrompt = struct {
    request_id: []u8,
    from: []u8,
    kind: model.MsgKind,
    mode: model.SendMode,
    text: []u8,
    queued_at_ms: i64 = 0,
    until_done: ?u64,

    fn deinit(self: *SavedQueuedPrompt, gpa: std.mem.Allocator) void {
        gpa.free(self.request_id);
        gpa.free(self.from);
        gpa.free(self.text);
    }
};

const PtyHandoffMeta = struct {
    harness: model.Harness,
    targets: [model.max_targets]model.Harness,
    target_len: u8,
    native_id: ?[]u8 = null,
    model_name: ?[]u8 = null,
    provider: ?[]u8 = null,
    effort: ?[]u8 = null,
    until_done_left: u64 = 0,
    is_shell: bool = false,
    was_running: bool = false,
    session_id: u64 = 0,
    saved_queued: []SavedQueuedPrompt = &.{},

    fn deinit(self: *PtyHandoffMeta, gpa: std.mem.Allocator) void {
        if (self.native_id) |s| gpa.free(s);
        if (self.model_name) |s| gpa.free(s);
        if (self.provider) |s| gpa.free(s);
        if (self.effort) |s| gpa.free(s);
        free_saved_queued(gpa, self.saved_queued);
        self.* = undefined;
    }
};

fn free_saved_queued(gpa: std.mem.Allocator, prompts: []SavedQueuedPrompt) void {
    for (prompts) |*q| q.deinit(gpa);
    if (prompts.len > 0) gpa.free(prompts);
}

const AtomicWriteOutcome = enum {
    synced,
    renamed_dir_unsynced,
};

const GrantsBackup = struct {
    items: std.ArrayList(inbox_policy.Grant) = .empty,

    fn clone_from(gpa: std.mem.Allocator, src: []const inbox_policy.Grant) !GrantsBackup {
        var b: GrantsBackup = .{};
        errdefer b.deinit(gpa);
        try b.items.ensureTotalCapacity(gpa, src.len);
        for (src) |g| {
            const f = try gpa.dupe(u8, g.from);
            errdefer gpa.free(f);
            const t = try gpa.dupe(u8, g.to);
            b.items.appendAssumeCapacity(.{ .from = f, .to = t });
        }
        return b;
    }

    fn deinit(self: *GrantsBackup, gpa: std.mem.Allocator) void {
        for (self.items.items) |g| {
            gpa.free(g.from);
            gpa.free(g.to);
        }
        self.items.deinit(gpa);
    }
};

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    hub_home: home.HubHome,
    started_at_ms: i64,
    no_sandbox: bool,
    bwrap_ok: bool,
    landlock_ok: bool,
    memory_warning_logged: std.atomic.Value(bool) = .init(false),

    state_mu: std.Io.Mutex = .init,
    journal: store.JournalStore,
    core_state: state.State,

    meta_mu: std.Io.Mutex = .init,
    ext_lifecycle_mu: std.Io.Mutex = .init,
    job_meta_save_mu: std.Io.Mutex = .init,
    driver_launch_mu: std.Io.Mutex = .init,
    driver_users_cond: std.Io.Condition = .init,
    workspaces: std.StringHashMapUnmanaged(schema.Workspace) = .empty,
    sessions: std.StringHashMapUnmanaged(*DriverHandle) = .empty,
    worktree_bases: std.StringHashMapUnmanaged([]const u8) = .empty,
    device_inodes: std.StringHashMapUnmanaged(?u64) = .empty,
    pending_nodes: std.StringHashMapUnmanaged(PendingReg) = .empty,
    node_tele: std.StringHashMapUnmanaged(NodeTelemetry) = .empty,
    job_meta: std.StringHashMapUnmanaged(JobMeta) = .empty,
    hub_events: std.ArrayList(schema.HubEvent) = .empty,
    next_hub_event_seq: u64 = 1,
    inbox_policy: inbox_policy.PolicyTable = .{},
    inbox_policy_dirty: bool = false,
    sleeve_extra_args: std.StringHashMapUnmanaged([][]u8) = .empty,
    sleeve_meta_dirty: bool = false,
    pty_lifecycle: std.StringHashMapUnmanaged(PtyLifecycleState) = .empty,
    pty_handoff: std.StringHashMapUnmanaged(PtyHandoffMeta) = .empty,
    driver_launching: std.StringHashMapUnmanaged(u32) = .empty,
    driver_tearing_down: std.StringHashMapUnmanaged(u32) = .empty,
    d9_turn_g: model.Gen = 0,
    d9_turn_id: u64 = 0,
    d9_turn_spawns: u32 = 0,
    next_id_seq: std.atomic.Value(u64) = .init(1),
    host_inventory: ?msg.Inventory = null,
    prev_cpu_total: u64 = 0,
    prev_cpu_idle: u64 = 0,
    meta_arena: std.heap.ArenaAllocator.State = .{},
    cached_ports_at_ms: i64 = 0,
    cached_ports_arena: std.heap.ArenaAllocator.State = .{},
    cached_ports: []schema.ListeningPort = &.{},
    cached_quotas: []const q_select.Quota = &.{},
    cached_local_model: ?q_readers.LocalModel = null,
    cached_quotas_arena: std.heap.ArenaAllocator,
    model_catalog: model_catalog.Cache = .{},
    quota_mu: std.Io.Mutex = .init,
    quota_cond: std.Io.Condition = .init,
    quotas_remote_polled: std.atomic.Value(bool) = .init(false),
    local_tok_per_sec_x10: std.atomic.Value(u64) = .init(0),
    restore_error: ?[]const u8 = null,
    /// The release this process started as (current.txt at open) and the lock that keeps an update from
    /// changing the release between the check and the write when the hub marks itself healthy.
    running_release: ?[]const u8 = null,
    staging_release_tag: ?[]u8 = null,
    release_mu: std.Io.Mutex = .init,

    transcripts: transcript.TranscriptStore,
    history: h_index.HistoryIndex,
    stream_hub: stream.StreamHub,
    previews: previews_mod.PreviewManager,
    extensions: extensions_mod.ExtensionManager,
    pty: pty_mod.PtyManager,
    fleet_srv: fleet.FleetServer,
    pool_source_lock: std.atomic.Mutex = .unlocked,
    pool_source_context: ?*const anyopaque = null,
    pool_source: ?*const fn (*const anyopaque, *std.ArrayList(gauge.Reading), std.mem.Allocator) std.mem.Allocator.Error!void = null,

    http_listen: []const u8,
    bound_http_port: std.atomic.Value(u16) = .init(0),
    proxy_listen: ?[]const u8 = null,
    trusted_proxies: []const []const u8 = &.{},
    fleet_listen: []const u8,
    stopping: std.atomic.Value(bool) = .init(false),
    tick_thread: ?std.Thread = null,
    quota_thread: ?std.Thread = null,
    history_thread: ?std.Thread = null,
    launcher_thread: ?std.Thread = null,
    launcher_mu: std.Io.Mutex = .init,
    launcher_cond: std.Io.Condition = .init,
    launcher_job: ?*LauncherJob = null,
    launcher_closed: bool = false,
    shutdown_requested: std.atomic.Value(bool) = .init(false),
    workers_mu: std.Io.Mutex = .init,
    workers_cond: std.Io.Condition = .init,
    active_workers: usize = 0,

    fn enter_worker(self: *Runtime) bool {
        self.workers_mu.lockUncancelable(self.io);
        defer self.workers_mu.unlock(self.io);
        if (self.stopping.load(.acquire)) return false;
        self.active_workers += 1;
        return true;
    }

    fn exit_worker(self: *Runtime) void {
        self.workers_mu.lockUncancelable(self.io);
        tiger.assert(self.active_workers > 0);
        self.active_workers -= 1;
        if (self.active_workers == 0) self.workers_cond.broadcast(self.io);
        self.workers_mu.unlock(self.io);
    }

    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        opts: RuntimeOptions,
    ) !*Runtime {
        const home_path = try home.HubHome.resolve_path(gpa, env, opts.home_override);
        defer gpa.free(home_path);

        var hh = try home.HubHome.open(gpa, io, home_path, opts.dev_token_override);
        errdefer hh.deinit();
        sync_guides(io, gpa, hh.guides_path);
        const envoy_dir = try std.fs.path.join(gpa, &.{ hh.root_path, "envoy" });
        defer gpa.free(envoy_dir);
        ensure_envoy_notes(io, gpa, envoy_dir);

        const running_release = u_store.current_release(gpa, io, hh.releases_path);
        errdefer if (running_release) |tag| gpa.free(tag);

        const http_listen = try gpa.dupe(u8, opts.listen_override orelse hh.config.listen_addr);
        errdefer gpa.free(http_listen);
        const proxy_listen: ?[]const u8 = if (opts.proxy_listen_override orelse hh.config.proxy_listen) |pl|
            try gpa.dupe(u8, pl)
        else
            null;
        errdefer if (proxy_listen) |pl| gpa.free(pl);
        const src_proxies = if (opts.trusted_proxies_override.len > 0) opts.trusted_proxies_override else hh.config.trusted_proxies;
        const trusted_proxies = try gpa.alloc([]const u8, src_proxies.len);
        var prox_init: usize = 0;
        errdefer {
            for (trusted_proxies[0..prox_init]) |tp| gpa.free(tp);
            gpa.free(trusted_proxies);
        }
        for (src_proxies, 0..) |tp, idx| {
            trusted_proxies[idx] = try gpa.dupe(u8, tp);
            prox_init += 1;
        }
        const fleet_listen = try gpa.dupe(u8, opts.fleet_listen_override orelse hh.config.fleet_listen);
        errdefer gpa.free(fleet_listen);

        var root_dir = try std.Io.Dir.cwd().openDir(io, hh.root_path, .{});
        defer root_dir.close(io);

        var tx_store = try transcript.TranscriptStore.init(gpa, io, hh.transcripts_path);
        var owns_tx = true;
        errdefer if (owns_tx) tx_store.deinit();

        var h_idx = try h_index.HistoryIndex.open(gpa, io, hh.history_path);
        var owns_history = true;
        errdefer if (owns_history) h_idx.deinit();

        var hub_stream = try stream.StreamHub.init(gpa, io);
        var owns_stream = true;
        errdefer if (owns_stream) hub_stream.deinit();

        var init_host_arena = std.heap.ArenaAllocator.init(gpa);
        defer init_host_arena.deinit();
        const default_preview_host = resolve_hub_lan_ip(
            init_host_arena.allocator(),
            io,
            hh.config.advertise_addrs,
            proxy_listen,
        ) orelse "127.0.0.1";
        var preview_mgr = try previews_mod.PreviewManager.init(
            gpa,
            io,
            hh.previews_path,
            hh.config.preview_port_min,
            hh.config.preview_port_max,
            default_preview_host,
        );
        var owns_previews = true;
        errdefer if (owns_previews) preview_mgr.deinit();

        var ext_mgr = try extensions_mod.ExtensionManager.init(
            gpa,
            io,
            hh.extensions_path,
            hh.root_path,
            env.get("HOME"),
            opts.no_sandbox or hh.config.no_sandbox,
        );
        var owns_ext = true;
        errdefer if (owns_ext) ext_mgr.deinit();

        var pty_mgr = pty_mod.PtyManager.init(gpa, io);
        var owns_pty = true;
        errdefer if (owns_pty) pty_mgr.deinit();

        const rt = try gpa.create(Runtime);
        errdefer gpa.destroy(rt);

        const bwrap_ok = if (opts.no_sandbox or hh.config.no_sandbox) false else s_exec.probe_bwrap(gpa, io);
        const landlock_ok = if (opts.no_sandbox or hh.config.no_sandbox) false else s_exec.probe_landlock();

        const journal = try store.JournalStore.open(gpa, io, root_dir);
        rt.* = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .hub_home = hh,
            .started_at_ms = std.Io.Clock.real.now(io).toMilliseconds(),
            .no_sandbox = opts.no_sandbox or hh.config.no_sandbox,
            .bwrap_ok = bwrap_ok,
            .landlock_ok = landlock_ok,
            .journal = journal,
            .core_state = state.State.init(gpa),
            .cached_quotas_arena = std.heap.ArenaAllocator.init(gpa),
            .running_release = running_release,
            .transcripts = tx_store,
            .history = h_idx,
            .stream_hub = hub_stream,
            .previews = preview_mgr,
            .extensions = ext_mgr,
            .pty = pty_mgr,
            .fleet_srv = undefined,
            .http_listen = http_listen,
            .proxy_listen = proxy_listen,
            .trusted_proxies = trusted_proxies,
            .fleet_listen = fleet_listen,
        };
        owns_tx = false;
        owns_history = false;
        owns_stream = false;
        owns_previews = false;
        owns_ext = false;
        owns_pty = false;

        // Transfer subsystem cleanup onto `rt` before rebuild_history or fleet startup
        // can mutate `rt.history` generations.
        errdefer rt.transcripts.deinit();
        errdefer rt.history.deinit();
        errdefer rt.stream_hub.deinit();
        errdefer rt.previews.deinit();
        errdefer rt.extensions.deinit();
        errdefer rt.pty.deinit();

        errdefer rt.journal.close();
        errdefer rt.core_state.deinit();
        errdefer rt.inbox_policy.deinit(rt.gpa);
        errdefer {
            var eait = rt.sleeve_extra_args.iterator();
            while (eait.next()) |e| {
                rt.gpa.free(e.key_ptr.*);
                free_string_slice(rt.gpa, e.value_ptr.*);
            }
            rt.sleeve_extra_args.deinit(rt.gpa);
        }

        rt.journal.replay_into(&rt.core_state, rt, replay_quota_events) catch |err| {
            rt.restore_error = @errorName(err);
        };
        rt.load_job_meta();
        rt.load_inbox_policy();
        rt.load_sleeve_meta();
        rt.reconcile_sidecars_on_boot();

        if (rt.history.needs_rebuild()) {
            if (rt.rebuild_history()) |res| {
                std.log.info(
                    "history index rebuilt on boot: removed_segments={d} new_segments={d} indexed_docs={d} bytes_freed={d}",
                    .{ res.removed_segments, res.new_segments, res.indexed_docs, res.bytes_freed },
                );
            } else |err| {
                std.log.warn("history index rebuild on boot failed: {s}", .{@errorName(err)});
            }
        }

        rt.fleet_srv = try fleet.FleetServer.init(gpa, io, hh.hub_keypair, fleet_listen, .{
            .ctx = rt,
            .get_allowed_peers = hook_allowed_peers,
            .on_connected = hook_connected,
            .on_telemetry = hook_telemetry,
            .on_disconnected = hook_disconnected,
        });
        try rt.fleet_srv.start();
        errdefer rt.fleet_srv.stop_and_deinit();

        rt.init_sleeve_devices();
        rt.load_host_info();
        rt.refresh_quotas_sync(false);
        rt.launcher_thread = try std.Thread.spawn(.{}, launcher_loop, .{rt});
        errdefer {
            rt.stopping.store(true, .release);
            rt.launcher_mu.lockUncancelable(rt.io);
            rt.launcher_cond.broadcast(rt.io);
            rt.launcher_mu.unlock(rt.io);
            rt.launcher_thread.?.join();
        }
        try rt.recover_after_replay();

        rt.tick_thread = try std.Thread.spawn(.{}, tick_loop, .{rt});
        if (env.get("PROTECTORATE_NO_REMOTE_QUOTA") == null and env.get("PROTECTORATE_NO_HOST_HISTORY") == null) {
            rt.quota_thread = std.Thread.spawn(.{}, quota_bg_loop, .{rt}) catch null;
        }
        if (env.get("PROTECTORATE_NO_HOST_HISTORY") == null) {
            rt.history_thread = std.Thread.spawn(.{}, history_bg_loop, .{rt}) catch null;
        }
        // Restore persisted static app previews after journal replay, metadata load,
        // inbox policy load, and extension manager initialization complete.
        rt.previews.restore_static_apps(env);
        return rt;
    }

    /// A child dies with the thread that forked it (PDEATHSIG), so sleeves are forked from this thread, which lives as long as the hub.
    fn launcher_loop(self: *Runtime) void {
        self.launcher_mu.lockUncancelable(self.io);
        while (true) {
            if (self.launcher_job) |job| {
                self.launcher_mu.unlock(self.io);
                job.run(job.ctx);
                self.launcher_mu.lockUncancelable(self.io);
                job.done = true;
                self.launcher_job = null;
                self.launcher_cond.broadcast(self.io);
            } else if (self.stopping.load(.acquire)) {
                break;
            } else {
                self.launcher_cond.waitUncancelable(self.io, &self.launcher_mu);
            }
        }
        self.launcher_closed = true;
        self.launcher_cond.broadcast(self.io);
        self.launcher_mu.unlock(self.io);
    }

    fn run_on_launcher(self: *Runtime, job: *LauncherJob) !void {
        self.launcher_mu.lockUncancelable(self.io);
        defer self.launcher_mu.unlock(self.io);
        while (self.launcher_job != null and !self.launcher_closed) self.launcher_cond.waitUncancelable(self.io, &self.launcher_mu);
        if (self.launcher_closed) return error.HubStopping;
        self.launcher_job = job;
        self.launcher_cond.broadcast(self.io);
        while (!job.done) self.launcher_cond.waitUncancelable(self.io, &self.launcher_mu);
    }

    fn quota_bg_loop(self: *Runtime) void {
        self.refresh_quotas_sync(true);
        while (!self.stopping.load(.acquire)) {
            self.quota_mu.lockUncancelable(self.io);
            defer self.quota_mu.unlock(self.io);
            if (self.stopping.load(.acquire)) break;
            self.quota_cond.waitTimeout(self.io, &self.quota_mu, .{
                .duration = .{ .raw = .fromSeconds(120), .clock = .awake },
            }) catch {};
            if (self.stopping.load(.acquire)) break;
            self.quota_mu.unlock(self.io);
            defer self.quota_mu.lockUncancelable(self.io);
            self.refresh_quotas_sync(true);
        }
    }

    fn history_bg_loop(self: *Runtime) void {
        self.hub_home.prune_artifacts();
        _ = self.history.ingest_roots_cancellable(
            self.env.get("HOME"),
            self.hub_home.transcripts_path,
            &self.stopping,
        );
    }

    /// Ends the release's probation. Call it only once the listeners are bound and the workers are
    /// running: a start that fails before this leaves the release unhealthy so the next start rolls it back.
    pub fn mark_healthy(self: *Runtime) void {
        if (self.restore_error != null) return;
        self.release_mu.lockUncancelable(self.io);
        defer self.release_mu.unlock(self.io);
        u_store.mark_healthy_if(self.gpa, self.io, self.hub_home.releases_path, self.running_release orelse return) catch {};
    }

    /// For a process that must end without teardown because a worker may still use runtime state: kills
    /// every sleeve's process tree, confirms it and removes its cgroup scope, as destroy_driver does, but
    /// frees and deinitializes nothing. It takes the one lock normal teardown takes (meta_mu) and gives up on
    /// it after fence_lock_wait_ms, in which case the sleeves are left to end with the parent.
    pub fn end_process_fenced(self: *Runtime) noreturn {
        self.pty.kill_all_emergency();
        const give_up = std.Io.Clock.awake.now(self.io).toMilliseconds() + fence_lock_wait_ms;
        while (!self.meta_mu.tryLock()) {
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= give_up) {
                std.debug.print("runtime: could not lock the sleeve table in {d} ms; sleeves are left to end with the process\n", .{fence_lock_wait_ms});
                std.process.exit(0);
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        var drivers = self.sessions.valueIterator();
        while (drivers.next()) |dh| {
            _ = dh.*.guard.fence_and_confirm(self.io, 500);
            dh.*.guard.remove_cgroup_scope();
        }
        std.process.exit(0);
    }

    pub fn close_and_destroy(self: *Runtime) void {
        self.stopping.store(true, .release);
        self.stream_hub.wake_all();
        self.fleet_srv.shutdown();
        self.quota_mu.lockUncancelable(self.io);
        self.quota_cond.broadcast(self.io);
        self.quota_mu.unlock(self.io);
        self.launcher_mu.lockUncancelable(self.io);
        self.launcher_cond.broadcast(self.io);
        self.launcher_mu.unlock(self.io);
        if (self.tick_thread) |t| t.join();
        if (self.launcher_thread) |t| t.join();
        if (self.quota_thread) |t| t.join();
        if (self.history_thread) |t| t.join();
        self.workers_mu.lockUncancelable(self.io);
        const give_up = std.Io.Clock.awake.now(self.io).toMilliseconds() + teardown_wait_ms;
        while (self.active_workers > 0) {
            const left = give_up - std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (left <= 0) {
                std.debug.print("runtime: {d} background worker(s) still running after {d} ms; fencing the sleeves and ending the process without tearing the runtime down (every journal commit is already synced)\n", .{ self.active_workers, teardown_wait_ms });
                self.end_process_fenced();
            }
            self.workers_cond.waitTimeout(self.io, &self.workers_mu, .{
                .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake },
            }) catch {};
        }
        self.workers_mu.unlock(self.io);
        self.fleet_srv.stop_and_deinit();

        self.meta_mu.lockUncancelable(self.io);
        var sessions = self.sessions;
        self.sessions = .empty;
        self.meta_mu.unlock(self.io);
        var drivers = sessions.valueIterator();
        while (drivers.next()) |dh| self.destroy_driver(dh.*, null);
        sessions.deinit(self.gpa);

        self.pty.deinit();
        self.model_catalog.deinit(self.gpa);
        self.extensions.deinit();
        self.previews.deinit();
        self.stream_hub.deinit();
        self.history.deinit();
        self.transcripts.deinit();

        {
            self.meta_mu.lockUncancelable(self.io);
            self.workspaces.deinit(self.gpa);
            var wbit = self.worktree_bases.iterator();
            while (wbit.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                self.gpa.free(e.value_ptr.*);
            }
            self.worktree_bases.deinit(self.gpa);
            var dit = self.device_inodes.iterator();
            while (dit.next()) |e| {
                self.gpa.free(e.key_ptr.*);
            }
            self.device_inodes.deinit(self.gpa);
            var pit = self.pending_nodes.iterator();
            while (pit.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                self.gpa.free(e.value_ptr.name);
                for (e.value_ptr.addrs) |a| self.gpa.free(a);
                self.gpa.free(e.value_ptr.addrs);
            }
            self.pending_nodes.deinit(self.gpa);
            var ntit = self.node_tele.iterator();
            while (ntit.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                e.value_ptr.deinit(self.gpa);
            }
            self.node_tele.deinit(self.gpa);
            var jit = self.job_meta.iterator();
            while (jit.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                e.value_ptr.deinit(self.gpa);
            }
            self.job_meta.deinit(self.gpa);
            for (self.hub_events.items) |ev| {
                self.gpa.free(ev.source);
                if (ev.target) |t| self.gpa.free(t);
                self.gpa.free(ev.text);
            }
            self.hub_events.deinit(self.gpa);
            self.inbox_policy.deinit(self.gpa);
            var eait = self.sleeve_extra_args.iterator();
            while (eait.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                free_string_slice(self.gpa, e.value_ptr.*);
            }
            self.sleeve_extra_args.deinit(self.gpa);
            var plcit = self.pty_lifecycle.keyIterator();
            while (plcit.next()) |k| self.gpa.free(k.*);
            self.pty_lifecycle.deinit(self.gpa);
            var phit = self.pty_handoff.iterator();
            while (phit.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                e.value_ptr.deinit(self.gpa);
            }
            self.pty_handoff.deinit(self.gpa);
            var dlit = self.driver_launching.keyIterator();
            while (dlit.next()) |k| self.gpa.free(k.*);
            self.driver_launching.deinit(self.gpa);
            var dtit = self.driver_tearing_down.keyIterator();
            while (dtit.next()) |k| self.gpa.free(k.*);
            self.driver_tearing_down.deinit(self.gpa);
            self.cached_quotas_arena.deinit();
            var ma = self.meta_arena.promote(self.gpa);
            ma.deinit();
            self.meta_arena = .{};
            var pa = self.cached_ports_arena.promote(self.gpa);
            pa.deinit();
            self.cached_ports_arena = .{};
            self.cached_ports = &.{};
            self.meta_mu.unlock(self.io);
        }

        self.state_mu.lockUncancelable(self.io);
        if (self.restore_error == null and self.journal.events_since_checkpoint > 0) {
            self.journal.checkpoint(&self.core_state) catch |err| {
                std.log.warn("journal checkpoint failed on shutdown: {s}", .{@errorName(err)});
            };
        }
        self.journal.close();
        self.core_state.deinit();
        self.state_mu.unlock(self.io);

        self.hub_home.deinit();
        self.gpa.free(self.http_listen);
        if (self.proxy_listen) |pl| self.gpa.free(pl);
        for (self.trusted_proxies) |tp| self.gpa.free(tp);
        self.gpa.free(self.trusted_proxies);
        self.gpa.free(self.fleet_listen);
        if (self.running_release) |tag| self.gpa.free(tag);
        if (self.staging_release_tag) |tag| self.gpa.free(tag);
        self.gpa.destroy(self);
    }

    pub fn gen_id(self: *Runtime, arena: std.mem.Allocator, prefix: []const u8) ![]const u8 {
        const n = self.next_id_seq.fetchAdd(1, .acq_rel);
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        return std.fmt.allocPrint(arena, "{s}-{d}-{d}", .{ prefix, now, n });
    }

    fn recover_after_replay(self: *Runtime) !void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        const PendingExit = struct { sleeve_id: []const u8, g: model.Gen, cause: model.ExitCause };
        var pending_exits: std.ArrayList(PendingExit) = .empty;
        const PendingLaunch = struct { path: []const u8, launch: intent.LaunchIncarnation };
        var pending_launches: std.ArrayList(PendingLaunch) = .empty;
        var stop_ids: std.ArrayList([]const u8) = .empty;
        var ws_entries: std.ArrayList(schema.Workspace) = .empty;
        var offline_nodes: std.ArrayList([]const u8) = .empty;
        var envoy_was_running = false;
        var envoy_sleeve_id: ?[]const u8 = null;
        var envoy_retiring_g: model.Gen = 0;
        var envoy_targets: [model.max_targets]model.Harness = undefined;
        var envoy_target_len: u8 = 0;
        var envoy_mode: model.Mode = .headless;
        var envoy_model: ?[]const u8 = null;
        var envoy_provider: ?[]const u8 = null;
        var envoy_effort: ?[]const u8 = null;

        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            var sit = self.core_state.sleeves.iterator();
            while (sit.next()) |e| {
                const sl = e.value_ptr.*;
                if (sl.lifecycle == .running and sl.inc != null and sl.inc.?.classified_exit != null) {
                    const inc = sl.inc.?;
                    try pending_exits.append(a, .{ .sleeve_id = sl.id, .g = inc.g, .cause = inc.classified_exit.?.cause });
                } else if (sl.quota_launch) |launch| {
                    try pending_launches.append(a, .{ .path = sl.path, .launch = launch });
                } else if (sl.lifecycle != .stopped and sl.lifecycle != .parked and sl.lifecycle != .removed) {
                    if ((std.mem.eql(u8, sl.id, "envoy") or sl.role == .envoy) and
                        (sl.lifecycle == .running or sl.lifecycle == .launching or sl.lifecycle == .recovering))
                    {
                        envoy_was_running = true;
                        envoy_sleeve_id = try a.dupe(u8, sl.id);
                        envoy_retiring_g = if (sl.inc) |inc| inc.g else sl.next_g;
                        envoy_mode = if (sl.inc) |inc| inc.mode else sl.preferred_mode;
                        if (sl.inc) |inc| {
                            envoy_targets[0] = inc.harness;
                            envoy_target_len = 1;
                            if (inc.model_name.len > 0) envoy_model = try a.dupe(u8, inc.model_name);
                            if (inc.provider.len > 0) envoy_provider = try a.dupe(u8, inc.provider);
                            if (inc.effort) |ie| if (ie.len > 0) {
                                envoy_effort = try a.dupe(u8, ie);
                            };
                        } else {
                            if (sl.target_len > 0) {
                                envoy_target_len = sl.target_len;
                                @memcpy(envoy_targets[0..sl.target_len], sl.targets[0..sl.target_len]);
                            } else {
                                envoy_targets[0] = .claude;
                                envoy_target_len = 1;
                            }
                            if (sl.preferred_model) |pm| if (pm.len > 0) {
                                envoy_model = try a.dupe(u8, pm);
                            };
                            if (sl.preferred_provider) |pp| if (pp.len > 0) {
                                envoy_provider = try a.dupe(u8, pp);
                            };
                            if (sl.preferred_effort) |pe| if (pe.len > 0) {
                                envoy_effort = try a.dupe(u8, pe);
                            };
                        }
                    }
                    try stop_ids.append(a, sl.id);
                }
                if (sl.lifecycle != .removed) {
                    try ws_entries.append(a, .{
                        .id = try a.dupe(u8, sl.workspace_id),
                        .name = try a.dupe(u8, std.fs.path.basename(sl.path)),
                        .path = try a.dupe(u8, sl.path),
                    });
                }
            }
            var nit = self.core_state.nodes.iterator();
            while (nit.next()) |e| {
                if (e.value_ptr.online) {
                    try offline_nodes.append(a, try a.dupe(u8, e.value_ptr.id));
                }
            }
        }

        if (envoy_was_running and self.hub_home.config.auto_start_envoy and envoy_target_len > 0) {
            self.write_sleeve_brief(a, envoy_sleeve_id orelse "envoy", envoy_retiring_g, .crash, "Hub restart handoff");
        }
        for (ws_entries.items) |ws| {
            self.register_workspace(ws.id, ws.name, ws.path) catch {};
        }
        for (stop_ids.items) |sid| {
            self.commit(.{ .stopped = .{ .sleeve_id = sid } }) catch {};
        }
        for (offline_nodes.items) |nid| {
            self.commit(.{ .node_disconnected = .{ .node_id = nid, .reason = "hub restarted" } }) catch {};
        }
        for (pending_exits.items) |pending| {
            try self.complete_driver_exit(a, pending.sleeve_id, pending.g, pending.cause, false);
        }
        for (pending_launches.items) |pending| {
            self.execute_intent(a, .{ .write_brief = .{
                .sleeve_id = pending.launch.sleeve_id,
                .path = pending.path,
                .g = pending.launch.g,
                .cause = .quota,
            } });
            self.execute_intent(a, .{ .launch_incarnation = pending.launch });
        }
        if (envoy_was_running and self.hub_home.config.auto_start_envoy and envoy_target_len > 0) {
            const eid = envoy_sleeve_id orelse "envoy";
            self.record_hub_event(.sleeve, "hub", eid, "auto-starting envoy after restart", .info);
            self.commit(.{ .start_requested = .{
                .sleeve_id = eid,
                .targets = envoy_targets,
                .target_len = envoy_target_len,
                .mode = envoy_mode,
                .model_name = envoy_model,
                .provider = envoy_provider,
                .effort = envoy_effort,
            } }) catch |err| {
                self.record_hub_event(.sleeve, "hub", eid, @errorName(err), .warn);
            };
        }
    }

    pub fn register_workspace(self: *Runtime, ws_id: []const u8, name: []const u8, path: []const u8) !void {
        const ws = blk: {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.workspaces.contains(ws_id)) return;
            var ma = self.meta_arena.promote(self.gpa);
            defer self.meta_arena = ma.state;
            const a = ma.allocator();
            const id_d = try a.dupe(u8, ws_id);
            const name_d = try a.dupe(u8, name);
            const path_d = try a.dupe(u8, path);
            const rec = schema.Workspace{ .id = id_d, .name = name_d, .path = path_d };
            try self.workspaces.put(self.gpa, id_d, rec);
            break :blk rec;
        };
        self.stream_hub.publish_raw(.{ .workspace = .{ .seq = 0, .workspace = ws } });
    }

    pub fn put_job_meta(self: *Runtime, job_id: []const u8, meta: JobMeta) !void {
        const key_d = try self.gpa.dupe(u8, job_id);
        errdefer self.gpa.free(key_d);
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        const gop = try self.job_meta.getOrPut(self.gpa, key_d);
        if (gop.found_existing) {
            self.gpa.free(key_d);
            gop.value_ptr.deinit(self.gpa);
        } else {
            gop.key_ptr.* = key_d;
        }
        gop.value_ptr.* = meta;
    }

    pub fn unregister_workspace(self: *Runtime, ws_id: []const u8) void {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        _ = self.workspaces.remove(ws_id);
    }

    pub fn remove_job_meta(self: *Runtime, job_id: []const u8) void {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        if (self.job_meta.fetchRemove(job_id)) |kv| {
            self.gpa.free(kv.key);
            var v = kv.value;
            v.deinit(self.gpa);
        }
    }

    pub fn load_host_info(self: *Runtime) void {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        var ma = self.meta_arena.promote(self.gpa);
        defer self.meta_arena = ma.state;
        const a = ma.allocator();

        var hn_buf: [256]u8 = undefined;
        const host = host_name_slice(&hn_buf, self.hub_home.config.hub_name);
        const cpu_count: u32 = @intCast(@min(std.Thread.getCpuCount() catch 1, std.math.maxInt(u32)));
        const os_ver = if (comptime builtin.os.tag == .linux)
            read_proc_trimmed(a, self.io, "/proc/sys/kernel/osrelease", 256) orelse ""
        else
            "";
        const cpu_model = if (comptime builtin.os.tag == .linux)
            read_cpu_model_linux(a, self.io) orelse ""
        else
            "";
        const ram_bytes: u64 = if (comptime builtin.os.tag == .linux)
            (read_meminfo_linux(self.io).total_bytes)
        else
            0;

        self.host_inventory = .{
            .hostname = a.dupe(u8, host) catch "",
            .os = a.dupe(u8, @tagName(builtin.os.tag)) catch "",
            .os_version = os_ver,
            .arch = a.dupe(u8, @tagName(builtin.cpu.arch)) catch "",
            .cpu_model = cpu_model,
            .cpu_count = cpu_count,
            .ram_bytes = ram_bytes,
            .collected_at_ms = self.started_at_ms,
        };
    }

    const PersistedJobMeta = struct {
        version: u32 = 1,
        job_id: []const u8,
        target_node: ?[]const u8 = null,
        target_arch: ?[]const u8 = null,
        argv: []const []const u8 = &.{},
        cwd: ?[]const u8 = null,
        decl_artifacts: []const []const u8 = &.{},
        timeout_secs: ?u64 = null,
        exclusive: bool = false,
        slots: u32 = 1,
        long_slots: u32 = 0,
        mem_bytes: u64 = 0,
        wait_ms: ?i64 = null,
        lease_ttl_ms: ?i64 = null,
        parent_epoch: ?u64 = null,
        queued_at_ms: i64 = 0,
        started_at_ms: ?i64 = null,
        ended_at_ms: ?i64 = null,
        log_path: []const u8 = "",
        log_bytes: u64 = 0,
        artifacts: []const schema.JobArtifact = &.{},
        boot_id: ?[]const u8 = null,
        epoch: ?u64 = null,
        lease_id: ?[]const u8 = null,
        held_reason: ?[]const u8 = null,
        requested_by: []const u8 = "",
    };

    fn clone_artifacts_gpa(gpa: std.mem.Allocator, items: []const schema.JobArtifact) ![]schema.JobArtifact {
        if (items.len == 0) return &.{};
        const slice = try gpa.alloc(schema.JobArtifact, items.len);
        var init_n: usize = 0;
        errdefer {
            for (slice[0..init_n]) |ar| {
                gpa.free(ar.path);
                if (ar.sha256) |sh| gpa.free(sh);
            }
            gpa.free(slice);
        }
        for (items, 0..) |ar, i| {
            const pdup = try gpa.dupe(u8, ar.path);
            errdefer gpa.free(pdup);
            const sdup = if (ar.sha256) |sh| try gpa.dupe(u8, sh) else null;
            slice[i] = .{
                .path = pdup,
                .size_bytes = ar.size_bytes,
                .sha256 = sdup,
            };
            init_n += 1;
        }
        return slice;
    }

    fn load_one_job_meta(self: *Runtime, it: PersistedJobMeta) !JobMeta {
        const target_copy: schema.JobTarget = if (it.target_node) |tn|
            .{ .node = .{ .node_id = try self.gpa.dupe(u8, tn) } }
        else
            .{ .arch = .{ .arch = try self.gpa.dupe(u8, it.target_arch orelse "x86_64") } };
        errdefer switch (target_copy) {
            .node => |n| self.gpa.free(n.node_id),
            .arch => |ar| self.gpa.free(ar.arch),
            .unknown => {},
        };
        const argv_c = try dupe_str_slice_gpa(self.gpa, it.argv);
        errdefer JobMeta.free_str_slice(self.gpa, argv_c);
        const cwd_c: ?[]const u8 = if (it.cwd) |c| try self.gpa.dupe(u8, c) else null;
        errdefer if (cwd_c) |c| self.gpa.free(c);
        const decl_c = try dupe_str_slice_gpa(self.gpa, it.decl_artifacts);
        errdefer JobMeta.free_str_slice(self.gpa, decl_c);
        const log_path_c = if (it.log_path.len > 0)
            try self.gpa.dupe(u8, it.log_path)
        else
            try std.fmt.allocPrint(self.gpa, "{s}/{s}.log", .{ self.hub_home.artifacts_path, it.job_id });
        errdefer self.gpa.free(log_path_c);
        const req_by_c: ?[]const u8 = if (it.requested_by.len > 0) try self.gpa.dupe(u8, it.requested_by) else null;
        errdefer if (req_by_c) |rb| self.gpa.free(rb);
        const boot_id_c: ?[]const u8 = if (it.boot_id) |bid| try self.gpa.dupe(u8, bid) else null;
        errdefer if (boot_id_c) |bid| self.gpa.free(bid);
        const lease_id_c: ?[]const u8 = if (it.lease_id) |lid| try self.gpa.dupe(u8, lid) else null;
        errdefer if (lease_id_c) |lid| self.gpa.free(lid);
        const held_reason_c: ?[]const u8 = if (it.held_reason) |hr| try self.gpa.dupe(u8, hr) else null;
        errdefer if (held_reason_c) |hr| self.gpa.free(hr);
        const arts_c = try clone_artifacts_gpa(self.gpa, it.artifacts);
        errdefer JobMeta.free_artifacts(self.gpa, arts_c);

        return .{
            .target = target_copy,
            .argv = argv_c,
            .cwd = cwd_c,
            .decl_artifacts = decl_c,
            .artifacts = arts_c,
            .log_path = log_path_c,
            .log_bytes = it.log_bytes,
            .queued_at_ms = it.queued_at_ms,
            .started_at_ms = it.started_at_ms,
            .ended_at_ms = it.ended_at_ms,
            .held_reason = held_reason_c,
            .timeout_secs = it.timeout_secs,
            .exclusive = it.exclusive,
            .slots = if (it.slots == 0) 1 else it.slots,
            .long_slots = it.long_slots,
            .mem_bytes = it.mem_bytes,
            .wait_ms = it.wait_ms,
            .lease_ttl_ms = it.lease_ttl_ms,
            .parent_epoch = it.parent_epoch,
            .boot_id = boot_id_c,
            .epoch = it.epoch,
            .lease_id = lease_id_c,
            .requested_by = req_by_c,
        };
    }

    fn load_job_meta(self: *Runtime) void {
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, self.hub_home.jobs_meta_path, self.gpa, .limited(16 << 20)) catch |err| blk: {
            if (err != error.FileNotFound) {
                std.log.warn("jobs-meta load failed: {s}", .{@errorName(err)});
                return;
            }
            const legacy_path = std.fs.path.join(self.gpa, &.{ self.hub_home.artifacts_path, "jobs-meta.json" }) catch return;
            defer self.gpa.free(legacy_path);
            const legacy_raw = std.Io.Dir.cwd().readFileAlloc(self.io, legacy_path, self.gpa, .limited(16 << 20)) catch |lerr| {
                if (lerr != error.FileNotFound) {
                    std.log.warn("legacy jobs-meta load failed: {s}", .{@errorName(lerr)});
                }
                return;
            };
            std.log.info("loaded legacy jobs-meta.json from artifacts/", .{});
            break :blk legacy_raw;
        };
        defer self.gpa.free(raw);

        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        const items = std.json.parseFromSliceLeaky([]const PersistedJobMeta, a, raw, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| {
            std.log.warn("jobs-meta parse failed: {s}", .{@errorName(err)});
            return;
        };

        for (items) |it| {
            if (it.job_id.len == 0) continue;
            var jm = self.load_one_job_meta(it) catch |err| {
                std.log.warn("jobs-meta skipped record {s}: {s}", .{ it.job_id, @errorName(err) });
                continue;
            };
            self.put_job_meta(it.job_id, jm) catch |err| {
                std.log.warn("jobs-meta insert failed for {s}: {s}", .{ it.job_id, @errorName(err) });
                jm.deinit(self.gpa);
            };
        }
    }

    fn clone_persisted_job_meta(a: std.mem.Allocator, job_id: []const u8, jm: JobMeta) !PersistedJobMeta {
        const tnode: ?[]const u8 = switch (jm.target) {
            .node => |n| try a.dupe(u8, n.node_id),
            else => null,
        };
        const tarch: ?[]const u8 = switch (jm.target) {
            .arch => |ar| try a.dupe(u8, ar.arch),
            else => null,
        };
        const argv_c = try a.alloc([]const u8, jm.argv.len);
        for (jm.argv, 0..) |s, i| argv_c[i] = try a.dupe(u8, s);
        const decl_c = try a.alloc([]const u8, jm.decl_artifacts.len);
        for (jm.decl_artifacts, 0..) |s, i| decl_c[i] = try a.dupe(u8, s);
        const arts_c = try a.alloc(schema.JobArtifact, jm.artifacts.len);
        for (jm.artifacts, 0..) |ar, i| {
            arts_c[i] = .{
                .path = try a.dupe(u8, ar.path),
                .size_bytes = ar.size_bytes,
                .sha256 = if (ar.sha256) |sh| try a.dupe(u8, sh) else null,
            };
        }
        return .{
            .version = 1,
            .job_id = try a.dupe(u8, job_id),
            .target_node = tnode,
            .target_arch = tarch,
            .argv = argv_c,
            .cwd = if (jm.cwd) |c| try a.dupe(u8, c) else null,
            .decl_artifacts = decl_c,
            .timeout_secs = jm.timeout_secs,
            .exclusive = jm.exclusive,
            .slots = if (jm.slots == 0) 1 else jm.slots,
            .long_slots = jm.long_slots,
            .mem_bytes = jm.mem_bytes,
            .wait_ms = jm.wait_ms,
            .lease_ttl_ms = jm.lease_ttl_ms,
            .parent_epoch = jm.parent_epoch,
            .queued_at_ms = jm.queued_at_ms,
            .started_at_ms = jm.started_at_ms,
            .ended_at_ms = jm.ended_at_ms,
            .log_path = try a.dupe(u8, jm.log_path),
            .log_bytes = jm.log_bytes,
            .artifacts = arts_c,
            .boot_id = if (jm.boot_id) |bid| try a.dupe(u8, bid) else null,
            .epoch = jm.epoch,
            .lease_id = if (jm.lease_id) |lid| try a.dupe(u8, lid) else null,
            .held_reason = if (jm.held_reason) |hr| try a.dupe(u8, hr) else null,
            .requested_by = if (jm.requested_by) |rb| try a.dupe(u8, rb) else "",
        };
    }

    pub fn save_job_meta(self: *Runtime) void {
        self.try_save_job_meta(null) catch |err| {
            std.log.warn("jobs-meta save failed: {s}", .{@errorName(err)});
        };
    }

    pub fn try_save_job_meta(self: *Runtime, pin_job_id: ?[]const u8) !void {
        self.job_meta_save_mu.lockUncancelable(self.io);
        defer self.job_meta_save_mu.unlock(self.io);

        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        var non_terminal_ids: std.StringHashMapUnmanaged(void) = .empty;
        if (pin_job_id) |pid| {
            try non_terminal_ids.put(a, try a.dupe(u8, pid), {});
        }
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            var sit = self.core_state.jobs.iterator();
            while (sit.next()) |je| {
                if (!je.value_ptr.state.is_terminal()) {
                    try non_terminal_ids.put(a, try a.dupe(u8, je.key_ptr.*), {});
                }
            }
        }

        const Ranked = struct {
            rec: PersistedJobMeta,
            sort_ts: i64,
        };
        var non_terminal_list: std.ArrayList(PersistedJobMeta) = .empty;
        var terminal_list: std.ArrayList(Ranked) = .empty;
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            var jit = self.job_meta.iterator();
            while (jit.next()) |e| {
                const jm = e.value_ptr.*;
                const rec = try clone_persisted_job_meta(a, e.key_ptr.*, jm);
                if (non_terminal_ids.contains(e.key_ptr.*)) {
                    try non_terminal_list.append(a, rec);
                } else {
                    const sort_ts = @max(jm.ended_at_ms orelse 0, @max(jm.started_at_ms orelse 0, jm.queued_at_ms));
                    try terminal_list.append(a, .{ .rec = rec, .sort_ts = sort_ts });
                }
            }
        }

        std.mem.sort(Ranked, terminal_list.items, {}, struct {
            fn less(_: void, x: Ranked, y: Ranked) bool {
                if (x.sort_ts != y.sort_ts) return x.sort_ts > y.sort_ts;
                return std.mem.lessThan(u8, x.rec.job_id, y.rec.job_id);
            }
        }.less);
        const keep_term = @min(terminal_list.items.len, 512);
        var recs = try a.alloc(PersistedJobMeta, non_terminal_list.items.len + keep_term);
        @memcpy(recs[0..non_terminal_list.items.len], non_terminal_list.items);
        for (terminal_list.items[0..keep_term], recs[non_terminal_list.items.len..]) |r, *dst| {
            dst.* = r.rec;
        }

        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.write(recs);
        const json_bytes = aw.written();
        if (json_bytes.len > (16 << 20)) {
            std.log.warn("jobs-meta exceeds 16 MiB ({d} bytes); refusing to truncate existing file", .{json_bytes.len});
            return error.JobMetaTooLarge;
        }

        var dir = try std.Io.Dir.cwd().createDirPathOpen(self.io, self.hub_home.root_path, .{});
        defer dir.close(self.io);
        var f = try dir.createFile(self.io, "jobs-meta.json.tmp", .{ .truncate = true });
        var f_open = true;
        defer if (f_open) f.close(self.io);
        if (comptime builtin.os.tag != .windows) {
            f.setPermissions(self.io, .fromMode(0o600)) catch {};
        }
        try f.writePositionalAll(self.io, json_bytes, 0);
        try f.sync(self.io);
        f.close(self.io);
        f_open = false;
        try std.Io.Dir.rename(dir, "jobs-meta.json.tmp", dir, "jobs-meta.json", self.io);
    }

    fn extra_keep_tags_locked(self: *const Runtime, arena: std.mem.Allocator) ![]const []const u8 {
        var extra: std.ArrayList([]const u8) = .empty;
        if (self.running_release) |tag| {
            if (tag.len > 0) try extra.append(arena, try arena.dupe(u8, tag));
        }
        if (version.version.len > 0) {
            try extra.append(arena, try arena.dupe(u8, version.version));
        }
        if (self.staging_release_tag) |tag| {
            if (tag.len > 0) try extra.append(arena, try arena.dupe(u8, tag));
        }
        return extra.items;
    }

    pub fn set_staging_release_tag(self: *Runtime, tag: ?[]const u8) !void {
        self.release_mu.lockUncancelable(self.io);
        defer self.release_mu.unlock(self.io);
        if (self.staging_release_tag) |old| {
            self.gpa.free(old);
            self.staging_release_tag = null;
        }
        if (tag) |t| {
            self.staging_release_tag = try self.gpa.dupe(u8, t);
        }
    }

    pub fn auto_prune_releases_best_effort(self: *Runtime, arena: std.mem.Allocator) void {
        self.release_mu.lockUncancelable(self.io);
        defer self.release_mu.unlock(self.io);
        const extra_keep = self.extra_keep_tags_locked(arena) catch |err| {
            std.log.warn("auto-prune keep list failed: {s}", .{@errorName(err)});
            return;
        };
        const keep_tags = u_store.kept_release_tags(arena, self.io, self.hub_home.releases_path, extra_keep) catch |err| {
            std.log.warn("auto-prune skipped: {s}", .{@errorName(err)});
            return;
        };
        _ = u_store.prune_releases(arena, self.io, self.hub_home.releases_path, extra_keep, false) catch |err| {
            std.log.warn("auto-prune releases failed: {s}", .{@errorName(err)});
        };
        _ = u_store.prune_clients(arena, self.io, self.hub_home.clients_path, keep_tags, false) catch |err| {
            std.log.warn("auto-prune clients failed: {s}", .{@errorName(err)});
        };
    }

    fn can_remove_run_dir(ctx: ?*anyopaque, sleeve_id: []const u8) bool {
        const self: *Runtime = @ptrCast(@alignCast(ctx orelse return false));
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const sl = self.core_state.sleeves.get(sleeve_id) orelse return true;
        return sl.lifecycle == .removed;
    }

    pub fn prune_hub(self: *Runtime, arena: std.mem.Allocator, req: schema.HubPruneRequest) !schema.HubPruneResult {
        var rel_rep: u_store.PruneReport = .{};
        var cli_rep: u_store.PruneReport = .{};
        {
            self.release_mu.lockUncancelable(self.io);
            defer self.release_mu.unlock(self.io);
            const extra_keep = try self.extra_keep_tags_locked(arena);
            if (u_store.kept_release_tags(arena, self.io, self.hub_home.releases_path, extra_keep)) |keep_tags| {
                rel_rep = u_store.prune_releases(arena, self.io, self.hub_home.releases_path, extra_keep, req.dry_run) catch |err| {
                    std.log.warn("hub prune releases failed: {s}", .{@errorName(err)});
                    return err;
                };
                cli_rep = u_store.prune_clients(arena, self.io, self.hub_home.clients_path, keep_tags, req.dry_run) catch |err| {
                    std.log.warn("hub prune clients failed: {s}", .{@errorName(err)});
                    return err;
                };
            } else |err| {
                if (err != error.RetentionMetadataUnavailable or
                    u_store.has_probation_file(self.io, self.hub_home.releases_path) or
                    u_store.has_version_dirs(self.io, self.hub_home.releases_path))
                {
                    std.log.warn("hub prune retention check failed: {s}", .{@errorName(err)});
                    return err;
                }
            }
        }

        var keep_ids: std.ArrayList([]const u8) = .empty;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            var sit = self.core_state.sleeves.iterator();
            while (sit.next()) |e| {
                if (e.value_ptr.lifecycle != .removed) {
                    try keep_ids.append(arena, try arena.dupe(u8, e.value_ptr.id));
                }
            }
        }
        const run_rep = self.hub_home.prune_stale_run_dirs(
            arena,
            keep_ids.items,
            req.dry_run,
            self,
            can_remove_run_dir,
        ) catch |err| {
            std.log.warn("hub prune run dirs failed: {s}", .{@errorName(err)});
            return err;
        };

        var merged: u64 = 0;
        if (req.compact_history and !req.dry_run) {
            merged = self.history.compact_segments() catch |err| {
                std.log.warn("hub prune history compaction failed: {s}", .{@errorName(err)});
                return err;
            };
        }

        const total = rel_rep.freed_bytes +| cli_rep.freed_bytes +| run_rep.freed_bytes;
        return .{
            .dry_run = req.dry_run,
            .releases = .{
                .removed_count = rel_rep.removed_count,
                .freed_bytes = rel_rep.freed_bytes,
                .items = rel_rep.items,
            },
            .clients = .{
                .removed_count = cli_rep.removed_count,
                .freed_bytes = cli_rep.freed_bytes,
                .items = cli_rep.items,
            },
            .run_dirs = .{
                .removed_count = run_rep.removed_count,
                .freed_bytes = run_rep.freed_bytes,
                .items = run_rep.items,
            },
            .history_segments_merged = merged,
            .total_freed_bytes = total,
        };
    }

    pub fn copy_cached_quotas(self: *Runtime, arena: std.mem.Allocator) ![]schema.Quota {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        return quotas_to_schema(arena, self.cached_quotas, self.local_tok_per_sec_x10.load(.acquire));
    }

    fn workspace_root(self: *Runtime, sleeve: state.SleeveState) state.SleeveState {
        var root = sleeve;
        while (root.parent_id) |parent| {
            root = self.core_state.sleeves.get(parent) orelse break;
        }
        return root;
    }

    fn workspace_task_size(
        self: *Runtime,
        arena: std.mem.Allocator,
        sleeve_id: ?[]const u8,
        path: []const u8,
    ) !q_select.TaskSize {
        var sleeve_ids: std.ArrayList([]const u8) = .empty;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const root = if (sleeve_id) |id| self.core_state.sleeves.get(id) else null;
            const workspace_path = if (root) |sl| self.workspace_root(sl).path else path;
            var sleeves = self.core_state.sleeves.valueIterator();
            while (sleeves.next()) |sl| {
                const other_root = self.workspace_root(sl.*);
                if (std.mem.eql(u8, workspace_path, other_root.path)) try sleeve_ids.append(arena, sl.id);
            }
        }
        var costs: transcript.RecentCosts = .{};
        for (sleeve_ids.items) |id| {
            self.transcripts.collect_costs(arena, id, &costs) catch |err| {
                if (err == error.OutOfMemory) return err;
                std.log.warn("task size: transcript {s}: {s}", .{ id, @errorName(err) });
            };
        }
        const cost = costs.median() orelse return default_task_size;
        if (cost < small_task_cost_usd) return .small;
        if (cost < medium_task_cost_usd) return .medium;
        return .large;
    }

    fn rank_guardrail_targets(self: *Runtime, arena: std.mem.Allocator, sleeve_id: []const u8, g: model.Gen) !?event.QuotaSelection {
        var targets: [model.max_targets]model.Harness = undefined;
        var target_len: usize = 0;
        var current: model.Harness = undefined;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.get(sleeve_id) orelse return null;
            const inc = sl.inc orelse return null;
            if (inc.g != g or sl.lifecycle != .running) return null;
            if (inc.classified_exit) |handoff| {
                if (handoff.selection != null) return null;
            }
            current = inc.harness;
            if (sl.target_len > 1) {
                target_len = sl.target_len - 1;
                @memcpy(targets[0..target_len], sl.targets[1..sl.target_len]);
            }
        }
        if (target_len == 0) return .{ .reason = "no configured alternatives" };
        return try self.choose_target(arena, targets[0..target_len], current, sleeve_id, "", null, false);
    }

    fn complete_driver_exit(self: *Runtime, arena: std.mem.Allocator, sleeve_id: []const u8, g: model.Gen, cause: model.ExitCause, requested: bool) !void {
        if (self.stopping.load(.acquire)) return;
        const selection: ?event.QuotaSelection = if (!requested and (cause == .quota_exhausted or cause == .auth_error))
            self.rank_guardrail_targets(arena, sleeve_id, g) catch event.QuotaSelection{ .reason = "quota selection unavailable" }
        else
            null;
        try self.commit(.{ .exited = .{
            .sleeve_id = sleeve_id,
            .g = g,
            .cause = cause,
            .requested = requested,
            .quota_selection = selection,
        } });
    }

    pub fn choose_target(
        self: *Runtime,
        arena: std.mem.Allocator,
        allowed: []const model.Harness,
        exclude: ?model.Harness,
        sleeve_id: ?[]const u8,
        path: []const u8,
        requested_size: ?schema.TaskSize,
        envoy: bool,
    ) !event.QuotaSelection {
        const requested: ?q_select.TaskSize = if (requested_size) |s|
            std.meta.stringToEnum(q_select.TaskSize, @tagName(s))
        else
            null;
        const size: q_select.TaskSize = blk: {
            if (!envoy and requested != null) break :blk requested.?;
            const measured = try self.workspace_task_size(arena, sleeve_id, path);
            const nudge = requested orelse break :blk measured;
            const baseline: i8 = @backingInt(measured);
            const clamped = std.math.clamp(@as(i8, @backingInt(nudge)), baseline - 1, baseline + 1);
            break :blk @fromBackingInt(@intCast(clamped));
        };

        const health = try doctor.check_harnesses(arena, self.io, self.env.get("HOME"));
        var candidates: [spawn_harnesses.len]q_select.Candidate = undefined;
        tiger.assert(allowed.len <= candidates.len);
        for (allowed, candidates[0..allowed.len]) |h, *candidate| {
            candidate.* = .{
                .harness = std.meta.stringToEnum(q_select.Harness, @tagName(h)).?,
                .eligible = h != exclude and h != .antigravity and doctor_eligible(health, h),
            };
        }

        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        if (self.cached_local_model == null) {
            for (candidates[0..allowed.len]) |*candidate| {
                if (candidate.harness == .pi_local) candidate.eligible = false;
            }
        }
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        var snapshot: [std.enums.values(q_select.Subscription).len]q_select.Quota = undefined;
        const quotas = snapshot[0..self.cached_quotas.len];
        for (self.cached_quotas, quotas) |q, *row| {
            row.* = q;
            if (q.reading == .ok and now -| q.fetched_at_ms >= q_select.stale_grace_ms) row.reading = .stale;
        }
        const decision = q_select.select_with_fallback(candidates[0..allowed.len], quotas, size, now) catch |err| {
            return .{ .reason = switch (err) {
                error.NoCandidates, error.AllIneligible => "no eligible harness with a runnable configuration",
                error.NoMeteredTarget => "no metered harness available",
                error.AllExhausted => "eligible harnesses are short of usable quota or have failed readings",
            } };
        };
        const harness = allowed[decision.index];
        const local = if (harness == .pi_local) self.cached_local_model else null;
        return .{
            .harness = harness,
            .model_name = if (local) |m| try arena.dupe(u8, m.id) else null,
            .provider = if (local) |m| try arena.dupe(u8, m.provider) else null,
            .reason = try std.fmt.allocPrint(arena, "{s} for a {s} task", .{ decision.reason, @tagName(size) }),
        };
    }

    fn replay_quota_events(self: *Runtime, at_ms: i64, intents: []const intent.Intent) void {
        for (intents) |it| {
            if (it == .record_quota_selection) self.record_target_selection(it.record_quota_selection, at_ms, false);
        }
    }

    fn record_target_selection(self: *Runtime, record: @FieldType(intent.Intent, "record_quota_selection"), at_ms: i64, publish: bool) void {
        const source = switch (record.source) {
            .spawn => "spawn",
            .guardrail => "guardrail resleeve",
        };
        const choice = record.choice;
        const harness = choice.harness orelse {
            self.record_hub_event_at(.sleeve, source, record.sleeve_id, choice.reason, .warn, at_ms, publish);
            return;
        };
        const model_name = choice.model_name orelse "";
        const text = std.fmt.allocPrint(self.gpa, "{s}{s}{s} ({s})", .{
            @tagName(harness),
            if (model_name.len > 0) "/" else "",
            model_name,
            choice.reason,
        }) catch return;
        defer self.gpa.free(text);
        self.record_hub_event_at(.sleeve, source, record.sleeve_id, text, .info, at_ms, publish);
    }

    fn quotas_to_schema(arena: std.mem.Allocator, src: []const q_select.Quota, local_tps_x10: u64) ![]schema.Quota {
        const out = try arena.alloc(schema.Quota, src.len);
        for (src, out) |q, *dest| {
            const windows = try arena.alloc(schema.QuotaWindow, q.windows.len);
            for (q.windows, windows) |w, *window| {
                window.* = .{
                    .label = try arena.dupe(u8, w.label),
                    .used_pct = w.used_pct,
                    .resets_at_ms = if (w.resets_at_ms) |r| .{ .ms = r } else null,
                    .length_ms = if (w.length_ms) |l| @intCast(l) else null,
                };
            }
            const note = if (q.subscription == .local and q.reading == .ok and local_tps_x10 > 0)
                try std.fmt.allocPrint(arena, "{s}; {d}.{d} tok/s", .{ q.note, local_tps_x10 / 10, local_tps_x10 % 10 })
            else
                try arena.dupe(u8, q.note);
            dest.* = .{
                .subscription = switch (q.subscription) {
                    .claude => .claude,
                    .codex => .codex,
                    .grok => .grok,
                    .antigravity => .antigravity,
                    .local => .local,
                    .api => .api,
                    .unknown => .unknown,
                },
                .plan = try arena.dupe(u8, q.plan),
                .reading = switch (q.reading) {
                    .unknown => .unknown,
                    .ok => .ok,
                    .stale => .stale,
                    .@"error" => .@"error",
                },
                .fetched_at_ms = .{ .ms = q.fetched_at_ms },
                .windows = windows,
                .credits = if (q.credits) |cr| .{
                    .allowed = cr.allowed,
                    .limit_reached = cr.limit_reached,
                    .has_credits = cr.has_credits,
                    .balance = cr.balance,
                    .overage_limit_reached = cr.overage_limit_reached,
                    .reset_available_count = if (cr.reset_available_count) |count| @as(u64, count) else null,
                    .per_hour = cr.per_hour,
                } else null,
                .note = note,
            };
        }
        return out;
    }

    pub fn refresh_quotas_sync(self: *Runtime, poll_remote: bool) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        const a = arena_st.allocator();
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        const rep = q_readers.read_all(a, self.io, self.env, self.env.get("HOME"), now, poll_remote, self.hub_home.config.quota_local_provider) catch {
            arena_st.deinit();
            return;
        };
        const out = a.dupe(q_select.Quota, rep.quotas) catch {
            arena_st.deinit();
            return;
        };

        var pub_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer pub_arena_st.deinit();

        self.meta_mu.lockUncancelable(self.io);
        const merge_now = std.Io.Clock.real.now(self.io).toMilliseconds();
        for (out) |*q| {
            if (q.reading != .stale or q.windows.len != 0) continue;
            for (self.cached_quotas) |old| {
                if (old.subscription != q.subscription or old.windows.len == 0) continue;
                if (old.fetched_at_ms <= 0 or (merge_now -| old.fetched_at_ms) >= 24 * 60 * 60 * 1000) break;
                const retained = a.alloc(q_select.Window, old.windows.len) catch break;
                var count: usize = 0;
                for (old.windows) |w| {
                    if (w.resets_at_ms) |reset| {
                        if (reset <= merge_now) continue;
                    }
                    retained[count] = w;
                    retained[count].label = a.dupe(u8, w.label) catch break;
                    count += 1;
                }
                if (count == 0) break;
                q.plan = a.dupe(u8, old.plan) catch break;
                q.windows = retained[0..count];
                q.credits = old.credits;
                q.fetched_at_ms = old.fetched_at_ms;
                break;
            }
        }
        self.cached_quotas_arena.deinit();
        self.cached_quotas_arena = arena_st;
        self.cached_quotas = out;
        self.cached_local_model = rep.local_model;
        if (poll_remote) {
            self.quotas_remote_polled.store(true, .release);
        }
        const pub_qs = quotas_to_schema(pub_arena_st.allocator(), out, self.local_tok_per_sec_x10.load(.acquire)) catch &.{};
        self.meta_mu.unlock(self.io);

        for (pub_qs) |pq| {
            self.stream_hub.publish_raw(.{ .quota = .{ .seq = 0, .quota = pq } });
        }
    }

    pub fn commit(self: *Runtime, ev: event.Event) !void {
        _ = try self.commit_with_handoff_generation(ev, null);
    }

    /// Requires caller to hold `self.state_mu`.
    fn commit_locked(
        self: *Runtime,
        ev: event.Event,
        handoff_g: ?model.Gen,
        now_ms: i64,
        intents: *std.ArrayList(intent.Intent),
    ) !bool {
        if (handoff_g) |g| {
            const sl = self.core_state.sleeves.get(ev.resleeve_requested.sleeve_id) orelse return false;
            const inc = sl.inc orelse return false;
            if (sl.lifecycle != .running or inc.g != g or inc.classified_exit != null) return false;
        }
        if (ev == .launched) {
            const sl = self.core_state.sleeves.get(ev.launched.sleeve_id) orelse return error.NotFound;
            switch (sl.lifecycle) {
                .launching, .recovering, .resleeving => {},
                else => return error.InvalidState,
            }
        }
        const seq = self.core_state.event_seq + 1;
        const se: event.StampedEvent = .{
            .seq = seq,
            .ts_ms = now_ms,
            .event = ev,
        };

        const changed = try apply.apply(self.gpa, &self.core_state, se, intents);
        if (!changed) return false;
        self.journal.append(se) catch |err| {
            std.debug.panic("journal append failed at seq {d}: {s}", .{ seq, @errorName(err) });
        };
        if (self.journal.should_checkpoint()) {
            self.journal.checkpoint(&self.core_state) catch |err| {
                std.log.warn("journal checkpoint failed at seq {d}: {s}", .{ seq, @errorName(err) });
            };
        }
        return true;
    }

    fn finish_commit(
        self: *Runtime,
        ia: std.mem.Allocator,
        ev: event.Event,
        now_ms: i64,
        intents: []const intent.Intent,
    ) void {
        self.finish_commit_opts(ia, ev, now_ms, intents, false);
    }

    fn finish_commit_opts(
        self: *Runtime,
        ia: std.mem.Allocator,
        ev: event.Event,
        now_ms: i64,
        intents: []const intent.Intent,
        async_kill: bool,
    ) void {
        for (intents) |it| {
            if (it == .record_quota_selection) {
                self.record_target_selection(it.record_quota_selection, now_ms, true);
            } else if (async_kill and it == .kill_incarnation) {
                const ki = it.kill_incarnation;
                self.spawn_stop_driver_async(ki.sleeve_id, ki.g, .{
                    .cause = .killed,
                    .requested = !ki.recover,
                });
            } else {
                self.execute_intent(ia, it);
            }
        }

        switch (ev) {
            .node_approved, .node_removed, .node_renamed => self.fleet_srv.publish_peers(),
            .removed => |r| {
                self.hub_home.revoke_sleeve_token(r.sleeve_id);
                self.hub_home.cleanup_sleeve_run_dir(r.sleeve_id);
                self.remove_sleeve_meta(r.sleeve_id);
            },
            else => {},
        }
        self.publish_event_updates(ia, ev);
    }

    fn recompute_handoff_until_done(h: *PtyHandoffMeta) void {
        var next_until_done: u64 = 0;
        for (h.saved_queued) |q| {
            if (q.until_done) |ud| {
                if (ud > 0) next_until_done = ud;
            }
        }
        h.until_done_left = next_until_done;
    }

    fn clear_handoff_saved_queued_locked(self: *Runtime, sleeve_id: []const u8, prompts_only: bool) void {
        const h = self.pty_handoff.getPtr(sleeve_id) orelse return;
        if (h.saved_queued.len == 0) return;
        if (!prompts_only) {
            free_saved_queued(self.gpa, h.saved_queued);
            h.saved_queued = &.{};
            h.until_done_left = 0;
            return;
        }
        var keep_count: usize = 0;
        for (h.saved_queued) |q| {
            if (q.kind != .prompt) keep_count += 1;
        }
        if (keep_count == h.saved_queued.len) return;
        if (keep_count == 0) {
            free_saved_queued(self.gpa, h.saved_queued);
            h.saved_queued = &.{};
            h.until_done_left = 0;
            return;
        }
        const kept = self.gpa.alloc(SavedQueuedPrompt, keep_count) catch |err| {
            std.log.warn("pty_handoff saved_queued filter OOM for {s}: {s}", .{ sleeve_id, @errorName(err) });
            return;
        };
        var dst: usize = 0;
        for (h.saved_queued) |*q| {
            if (q.kind == .prompt) {
                q.deinit(self.gpa);
            } else {
                kept[dst] = q.*;
                dst += 1;
            }
        }
        tiger.assert(dst == keep_count);
        self.gpa.free(h.saved_queued);
        h.saved_queued = kept;
        recompute_handoff_until_done(h);
    }

    fn collect_handoff_withdrawn_locked(
        self: *Runtime,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        prompts_only: bool,
        withdrawn: *std.ArrayList(schema.QueuedMessage),
    ) !usize {
        const h = self.pty_handoff.get(sleeve_id) orelse return 0;
        var matched: usize = 0;
        for (h.saved_queued) |q| {
            if (prompts_only and q.kind != .prompt) continue;
            try withdrawn.append(arena, .{
                .sender = try arena.dupe(u8, q.from),
                .queued_at_ms = .{ .ms = q.queued_at_ms },
                .text = try arena.dupe(u8, q.text),
            });
            matched += 1;
        }
        return matched;
    }

    fn prealloc_handoff_kept_locked(self: *Runtime, sleeve_id: []const u8, prompts_only: bool) !?[]SavedQueuedPrompt {
        if (!prompts_only) return null;
        const h = self.pty_handoff.get(sleeve_id) orelse return null;
        if (h.saved_queued.len == 0) return null;
        var keep_count: usize = 0;
        for (h.saved_queued) |q| {
            if (q.kind != .prompt) keep_count += 1;
        }
        if (keep_count == 0 or keep_count == h.saved_queued.len) return null;
        return try self.gpa.alloc(SavedQueuedPrompt, keep_count);
    }

    fn apply_handoff_withdrawn_locked(
        self: *Runtime,
        sleeve_id: []const u8,
        prompts_only: bool,
        prealloc_kept: ?[]SavedQueuedPrompt,
    ) void {
        const h = self.pty_handoff.getPtr(sleeve_id) orelse {
            if (prealloc_kept) |k| self.gpa.free(k);
            return;
        };
        if (h.saved_queued.len == 0) {
            if (prealloc_kept) |k| self.gpa.free(k);
            return;
        }
        if (!prompts_only) {
            if (prealloc_kept) |k| self.gpa.free(k);
            free_saved_queued(self.gpa, h.saved_queued);
            h.saved_queued = &.{};
            h.until_done_left = 0;
            return;
        }
        var keep_count: usize = 0;
        for (h.saved_queued) |q| {
            if (q.kind != .prompt) keep_count += 1;
        }
        if (keep_count == h.saved_queued.len) {
            if (prealloc_kept) |k| self.gpa.free(k);
            return;
        }
        if (keep_count == 0) {
            if (prealloc_kept) |k| self.gpa.free(k);
            free_saved_queued(self.gpa, h.saved_queued);
            h.saved_queued = &.{};
            h.until_done_left = 0;
            return;
        }
        const kept = prealloc_kept orelse (self.gpa.alloc(SavedQueuedPrompt, keep_count) catch |err| {
            std.log.warn("pty_handoff saved_queued filter OOM for {s}: {s}", .{ sleeve_id, @errorName(err) });
            return;
        });
        tiger.assert(kept.len == keep_count);
        var dst: usize = 0;
        for (h.saved_queued) |*q| {
            if (q.kind == .prompt) {
                q.deinit(self.gpa);
            } else {
                kept[dst] = q.*;
                dst += 1;
            }
        }
        tiger.assert(dst == keep_count);
        self.gpa.free(h.saved_queued);
        h.saved_queued = kept;
        recompute_handoff_until_done(h);
    }

    fn clear_handoff_saved_queued_for_event_locked(self: *Runtime, ev: event.Event) void {
        switch (ev) {
            .prompt_enqueued => |pe| if (pe.supersede) {
                self.clear_handoff_saved_queued_locked(pe.sleeve_id, false);
            },
            .drop_queued => |dq| self.clear_handoff_saved_queued_locked(dq.sleeve_id, false),
            .withdraw_prompts => |wp| self.clear_handoff_saved_queued_locked(wp.sleeve_id, true),
            else => {},
        }
    }

    /// Requires caller to hold `self.state_mu` and `self.meta_mu`.
    fn reenq_saved_queued_locked(
        self: *Runtime,
        sleeve_id: []const u8,
        prompts: []const SavedQueuedPrompt,
        now_ms: i64,
        intents: *std.ArrayList(intent.Intent),
        out_last_ev: ?*?event.Event,
    ) void {
        if (prompts.len == 0) return;
        const sl = self.core_state.sleeves.get(sleeve_id) orelse return;
        if (sl.lifecycle == .removed) return;
        for (prompts) |q| {
            const qev: event.Event = .{ .prompt_enqueued = .{
                .sleeve_id = sleeve_id,
                .request_id = q.request_id,
                .from = q.from,
                .kind = q.kind,
                .mode = q.mode,
                .text = q.text,
                .until_done = q.until_done,
            } };
            if (self.commit_locked(qev, null, now_ms, intents)) |ok| {
                if (ok) {
                    if (out_last_ev) |ol| ol.* = qev;
                }
            } else |err| switch (err) {
                error.NotFound, error.InvalidState => break,
                else => std.log.warn("pty handoff failed to re-enqueue {s} on {s}: {s}", .{ q.request_id, sleeve_id, @errorName(err) }),
            }
        }
    }

    fn pop_and_reenq_handoff_atomic(
        self: *Runtime,
        sleeve_id: []const u8,
        require_lc: ?PtyLifecycleState,
        require_sid: ?u64,
    ) void {
        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();
        var popped_handoff: ?PtyHandoffMeta = null;
        defer if (popped_handoff) |*ph| ph.deinit(self.gpa);
        var finish_ev_opt: ?event.Event = null;

        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);

            var ok = true;
            if (self.pty_lifecycle.get(sleeve_id)) |lc| {
                if (require_lc) |rlc| {
                    if (lc != rlc) ok = false;
                }
            } else if (require_lc != null or require_sid != null) {
                ok = false;
            }
            if (ok) {
                if (require_sid) |rsid| {
                    if (self.pty_handoff.getPtr(sleeve_id)) |h_ptr| {
                        if (h_ptr.session_id != rsid) ok = false;
                    } else {
                        ok = false;
                    }
                }
            }
            if (ok) {
                if (self.pty_lifecycle.fetchRemove(sleeve_id)) |kv| {
                    self.gpa.free(kv.key);
                }
                if (self.pty_handoff.fetchRemove(sleeve_id)) |kv| {
                    self.gpa.free(kv.key);
                    popped_handoff = kv.value;
                }
                if (popped_handoff) |*ph| {
                    self.reenq_saved_queued_locked(sleeve_id, ph.saved_queued, now_ms, &intents, &finish_ev_opt);
                }
            }
        }
        if (finish_ev_opt) |fev| {
            self.finish_commit(ia, fev, now_ms, intents.items);
        }
    }

    fn commit_with_handoff_generation(self: *Runtime, ev: event.Event, handoff_g: ?model.Gen) !bool {
        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();

        const changed = blk: {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            switch (ev) {
                .start_requested => |s| {
                    self.meta_mu.lockUncancelable(self.io);
                    const has_pty = self.pty_lifecycle.contains(s.sleeve_id);
                    self.meta_mu.unlock(self.io);
                    if (has_pty) return error.Conflict;
                },
                .resleeve_requested => |r| {
                    self.meta_mu.lockUncancelable(self.io);
                    const has_pty = self.pty_lifecycle.contains(r.sleeve_id);
                    self.meta_mu.unlock(self.io);
                    if (has_pty) return error.Conflict;
                },
                else => {},
            }
            const applied = try self.commit_locked(ev, handoff_g, now_ms, &intents);
            if (applied) {
                switch (ev) {
                    .prompt_enqueued => |pe| if (pe.supersede) {
                        self.meta_mu.lockUncancelable(self.io);
                        self.clear_handoff_saved_queued_locked(pe.sleeve_id, false);
                        self.meta_mu.unlock(self.io);
                    },
                    .drop_queued => |dq| {
                        self.meta_mu.lockUncancelable(self.io);
                        self.clear_handoff_saved_queued_locked(dq.sleeve_id, false);
                        self.meta_mu.unlock(self.io);
                    },
                    .withdraw_prompts => |wp| {
                        self.meta_mu.lockUncancelable(self.io);
                        self.clear_handoff_saved_queued_locked(wp.sleeve_id, true);
                        self.meta_mu.unlock(self.io);
                    },
                    else => {},
                }
            }
            break :blk applied;
        };
        if (!changed) return false;

        self.finish_commit(ia, ev, now_ms, intents.items);
        return true;
    }

    pub fn withdraw_queued(
        self: *Runtime,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        prompts_only: bool,
    ) ![]schema.QueuedMessage {
        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();
        const ev: event.Event = if (prompts_only)
            .{ .withdraw_prompts = .{ .sleeve_id = sleeve_id } }
        else
            .{ .drop_queued = .{ .sleeve_id = sleeve_id } };

        var withdrawn: std.ArrayList(schema.QueuedMessage) = .empty;
        var core_count: usize = 0;
        var handoff_count: usize = 0;
        var handoff_applied = false;
        const changed = blk: {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.get(sleeve_id) orelse return error.NotFound;
            for (sl.queued.items) |m| {
                if (prompts_only and m.kind != .prompt) continue;
                try withdrawn.append(arena, .{
                    .sender = try arena.dupe(u8, m.from),
                    .queued_at_ms = .{ .ms = m.queued_at_ms },
                    .text = try arena.dupe(u8, m.text),
                });
                core_count += 1;
            }

            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            handoff_count = try self.collect_handoff_withdrawn_locked(arena, sleeve_id, prompts_only, &withdrawn);
            if (core_count == 0 and handoff_count == 0) break :blk false;
            var prealloc_kept = try self.prealloc_handoff_kept_locked(sleeve_id, prompts_only);
            errdefer if (prealloc_kept) |k| self.gpa.free(k);

            const core_changed = if (core_count > 0)
                try self.commit_locked(ev, null, now_ms, &intents)
            else
                false;
            if (handoff_count > 0 and (core_count == 0 or core_changed)) {
                self.apply_handoff_withdrawn_locked(sleeve_id, prompts_only, prealloc_kept);
                prealloc_kept = null;
                handoff_applied = true;
            } else if (prealloc_kept) |k| {
                self.gpa.free(k);
                prealloc_kept = null;
            }
            break :blk core_changed;
        };
        if (changed) {
            self.finish_commit(ia, ev, now_ms, intents.items);
        }
        return if (changed or handoff_applied) withdrawn.items else &.{};
    }

    pub fn interrupt_and_withdraw(
        self: *Runtime,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        withdraw_prompts: bool,
    ) !schema.InterruptResult {
        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var withdraw_intents: std.ArrayList(intent.Intent) = .empty;
        defer withdraw_intents.deinit(self.gpa);
        var interrupt_intents: std.ArrayList(intent.Intent) = .empty;
        defer interrupt_intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();
        var withdrawn: std.ArrayList(schema.QueuedMessage) = .empty;
        var withdraw_ev: ?event.Event = null;
        var interrupt_ev: ?event.Event = null;
        var withdraw_changed = false;
        var handoff_applied = false;
        var interrupt_changed = false;

        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);

            const sl = self.core_state.sleeves.get(sleeve_id) orelse return error.NotFound;
            const inc_g: ?model.Gen = if (sl.inc) |inc|
                if (inc.activity == .working or inc.activity == .delivering) inc.g else null
            else
                null;

            if (withdraw_prompts) {
                var core_count: usize = 0;
                for (sl.queued.items) |m| {
                    if (m.kind != .prompt) continue;
                    try withdrawn.append(arena, .{
                        .sender = try arena.dupe(u8, m.from),
                        .queued_at_ms = .{ .ms = m.queued_at_ms },
                        .text = try arena.dupe(u8, m.text),
                    });
                    core_count += 1;
                }
                self.meta_mu.lockUncancelable(self.io);
                defer self.meta_mu.unlock(self.io);
                const handoff_count = try self.collect_handoff_withdrawn_locked(arena, sleeve_id, true, &withdrawn);
                var prealloc_kept = try self.prealloc_handoff_kept_locked(sleeve_id, true);
                errdefer if (prealloc_kept) |k| self.gpa.free(k);
                if (core_count > 0) {
                    const wev: event.Event = .{ .withdraw_prompts = .{ .sleeve_id = sleeve_id } };
                    withdraw_changed = try self.commit_locked(wev, null, now_ms, &withdraw_intents);
                    if (withdraw_changed) withdraw_ev = wev;
                }
                if (handoff_count > 0 and (core_count == 0 or withdraw_changed)) {
                    self.apply_handoff_withdrawn_locked(sleeve_id, true, prealloc_kept);
                    prealloc_kept = null;
                    handoff_applied = true;
                } else if (prealloc_kept) |k| {
                    self.gpa.free(k);
                    prealloc_kept = null;
                }
            }

            if (inc_g) |g| {
                const iev: event.Event = .{ .interrupted = .{ .sleeve_id = sleeve_id, .g = g, .by = .owner } };
                interrupt_changed = try self.commit_locked(iev, null, now_ms, &interrupt_intents);
                if (interrupt_changed) interrupt_ev = iev;
            }
        }

        if (withdraw_changed) {
            self.finish_commit(ia, withdraw_ev.?, now_ms, withdraw_intents.items);
        }
        if (interrupt_changed) {
            self.finish_commit(ia, interrupt_ev.?, now_ms, interrupt_intents.items);
        }
        return .{ .withdrawn = if (withdraw_changed or handoff_applied) withdrawn.items else &.{} };
    }

    /// Commits a sleeve-originated `.prompt_enqueued` event atomically with
    /// inbox reply-grant checks and mutations under `state_mu` -> `meta_mu`.
    pub fn send_sleeve_mail(
        self: *Runtime,
        caller_sleeve_id: ?[]const u8,
        target_sleeve_id: []const u8,
        ev: event.Event,
        is_spawn_message: bool,
    ) !void {
        tiger.assert(ev == .prompt_enqueued);
        tiger.assert(std.mem.eql(u8, ev.prompt_enqueued.sleeve_id, target_sleeve_id));

        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();

        var grant_from: ?[]u8 = null;
        var grant_to: ?[]u8 = null;
        defer {
            if (grant_from) |f| self.gpa.free(f);
            if (grant_to) |t| self.gpa.free(t);
        }

        const changed = blk: {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);

            const sl = self.core_state.sleeves.get(target_sleeve_id) orelse return error.NotFound;
            if (sl.lifecycle == .removed or sl.lifecycle == .parked) return error.InvalidState;

            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);

            const enforce_grant = if (caller_sleeve_id) |csid|
                !std.mem.eql(u8, csid, target_sleeve_id) and sl.role != .envoy and !std.mem.eql(u8, target_sleeve_id, "envoy")
            else
                false;

            var record_open_grant = false;
            var consume_reply_grant = false;
            if (enforce_grant) {
                const caller_id = caller_sleeve_id.?;
                const mode = self.inbox_policy.get_mode(target_sleeve_id);
                if (!is_spawn_message and mode == .replies) {
                    var has_grant = false;
                    for (self.inbox_policy.grants.items) |g| {
                        if (std.mem.eql(u8, g.from, caller_id) and std.mem.eql(u8, g.to, target_sleeve_id)) {
                            has_grant = true;
                            break;
                        }
                    }
                    if (!has_grant) return error.ReplyGrantRequired;
                    consume_reply_grant = true;
                } else {
                    grant_from = try self.gpa.dupe(u8, target_sleeve_id);
                    grant_to = try self.gpa.dupe(u8, caller_id);
                    if (self.inbox_policy.grants.items.len < inbox_policy.max_grants) {
                        try self.inbox_policy.grants.ensureUnusedCapacity(self.gpa, 1);
                    }
                    record_open_grant = true;
                }
            }

            var grants_backup: ?GrantsBackup = null;
            defer if (grants_backup) |*gb| gb.deinit(self.gpa);

            const will_mutate = consume_reply_grant or record_open_grant;
            if (will_mutate) {
                grants_backup = try GrantsBackup.clone_from(self.gpa, self.inbox_policy.grants.items);
                if (consume_reply_grant) {
                    const ok = self.inbox_policy.check_and_record_send(self.gpa, caller_sleeve_id.?, target_sleeve_id) catch unreachable;
                    tiger.assert(ok);
                } else if (record_open_grant) {
                    const caller_id = caller_sleeve_id.?;
                    var existing_idx: ?usize = null;
                    for (self.inbox_policy.grants.items, 0..) |g, i| {
                        if (std.mem.eql(u8, g.from, target_sleeve_id) and std.mem.eql(u8, g.to, caller_id)) {
                            existing_idx = i;
                            break;
                        }
                    }
                    if (existing_idx) |idx| {
                        const g = self.inbox_policy.grants.items[idx];
                        var i = idx;
                        while (i + 1 < self.inbox_policy.grants.items.len) : (i += 1) {
                            self.inbox_policy.grants.items[i] = self.inbox_policy.grants.items[i + 1];
                        }
                        self.inbox_policy.grants.items[self.inbox_policy.grants.items.len - 1] = g;
                    } else {
                        if (self.inbox_policy.grants.items.len >= inbox_policy.max_grants) {
                            const oldest = self.inbox_policy.grants.orderedRemove(0);
                            self.gpa.free(oldest.from);
                            self.gpa.free(oldest.to);
                        }
                        self.inbox_policy.grants.appendAssumeCapacity(.{ .from = grant_from.?, .to = grant_to.? });
                        grant_from = null;
                        grant_to = null;
                    }
                    tiger.assert(self.inbox_policy.grants.items.len <= inbox_policy.max_grants);
                }

                // Persist inbox-policy.json before committing prompt_enqueued so a pre-rename
                // failure rolls back the grant mutation without journaling the message.
                self.save_inbox_policy_locked() catch |err| {
                    var mutated = self.inbox_policy.grants;
                    self.inbox_policy.grants = grants_backup.?.items;
                    grants_backup.?.items = .empty;
                    for (mutated.items) |g| {
                        self.gpa.free(g.from);
                        self.gpa.free(g.to);
                    }
                    mutated.deinit(self.gpa);
                    return err;
                };
            }

            const applied = self.commit_locked(ev, null, now_ms, &intents) catch |err| {
                if (will_mutate) {
                    var mutated = self.inbox_policy.grants;
                    self.inbox_policy.grants = grants_backup.?.items;
                    grants_backup.?.items = .empty;
                    for (mutated.items) |g| {
                        self.gpa.free(g.from);
                        self.gpa.free(g.to);
                    }
                    mutated.deinit(self.gpa);
                    self.save_inbox_policy_locked() catch |save_err| {
                        self.inbox_policy_dirty = true;
                        std.log.warn("inbox-policy rollback save failed: {s}", .{@errorName(save_err)});
                    };
                }
                return err;
            };
            if (!applied) {
                if (will_mutate) {
                    var mutated = self.inbox_policy.grants;
                    self.inbox_policy.grants = grants_backup.?.items;
                    grants_backup.?.items = .empty;
                    for (mutated.items) |g| {
                        self.gpa.free(g.from);
                        self.gpa.free(g.to);
                    }
                    mutated.deinit(self.gpa);
                    self.save_inbox_policy_locked() catch |save_err| {
                        self.inbox_policy_dirty = true;
                        std.log.warn("inbox-policy rollback save failed: {s}", .{@errorName(save_err)});
                    };
                }
                break :blk false;
            }
            self.clear_handoff_saved_queued_for_event_locked(ev);
            break :blk true;
        };
        if (!changed) return;

        self.finish_commit(ia, ev, now_ms, intents.items);
    }

    /// Commits `start_requested`, updating `sleeve_extra_args` only after the event
    /// is accepted and journaled, and before `finish_commit` spawns the driver.
    pub fn commit_start_with_extra_args(
        self: *Runtime,
        sleeve_id: []const u8,
        ev: event.Event,
        extra_args: []const []const u8,
    ) !bool {
        tiger.assert(ev == .start_requested);

        var copy: ?[][]u8 = null;
        var filled: usize = 0;
        var copy_owned = false;
        errdefer if (copy_owned) {
            if (copy) |c| {
                for (c[0..filled]) |s| self.gpa.free(s);
                self.gpa.free(c);
            }
        };
        var key_dup: ?[]u8 = null;
        var key_owned = false;
        errdefer if (key_owned) {
            if (key_dup) |k| self.gpa.free(k);
        };

        if (extra_args.len > 0) {
            const c = try self.gpa.alloc([]u8, extra_args.len);
            copy = c;
            copy_owned = true;
            for (extra_args, 0..) |arg, i| {
                c[i] = try self.gpa.dupe(u8, arg);
                filled += 1;
            }
            key_dup = try self.gpa.dupe(u8, sleeve_id);
            key_owned = true;
        }

        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();
        const changed = blk: {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);

            const sl = self.core_state.sleeves.get(sleeve_id) orelse return error.NotFound;
            if (sl.lifecycle == .removed) return error.InvalidState;

            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);

            if (self.pty_lifecycle.contains(sleeve_id)) return error.Conflict;

            var had_prev = false;
            var prev_key: ?[]const u8 = null;
            var prev_extra: ?[][]u8 = null;
            var meta_mutated = false;

            const target0 = if (ev.start_requested.target_len > 0) ev.start_requested.targets[0] else model.Harness.claude;
            const is_pi_target = (target0 == .pi_local or target0 == .pi_vendor);
            if (extra_args.len == 0) {
                if (!is_pi_target and self.sleeve_extra_args.contains(sleeve_id)) {
                    try self.sleeve_extra_args.ensureUnusedCapacity(self.gpa, 1);
                    const kv = self.sleeve_extra_args.fetchRemove(sleeve_id).?;
                    had_prev = true;
                    prev_key = kv.key;
                    prev_extra = kv.value;
                    meta_mutated = true;
                }
            } else if (self.sleeve_extra_args.getPtr(sleeve_id)) |ptr| {
                had_prev = true;
                prev_extra = ptr.*;
                ptr.* = copy.?;
                copy_owned = false;
                meta_mutated = true;
            } else {
                try self.sleeve_extra_args.put(self.gpa, key_dup.?, copy.?);
                key_owned = false;
                copy_owned = false;
                meta_mutated = true;
            }

            if (meta_mutated) {
                // Persist sleeve-meta.json (including the 1 MiB limit) before committing start_requested.
                self.save_sleeve_meta_locked() catch |err| {
                    if (extra_args.len == 0) {
                        self.sleeve_extra_args.putAssumeCapacityNoClobber(prev_key.?, prev_extra.?);
                    } else if (had_prev) {
                        const ptr = self.sleeve_extra_args.getPtr(sleeve_id).?;
                        const reverted = ptr.*;
                        ptr.* = prev_extra.?;
                        free_string_slice(self.gpa, reverted);
                    } else if (self.sleeve_extra_args.fetchRemove(sleeve_id)) |kv| {
                        self.gpa.free(kv.key);
                        free_string_slice(self.gpa, kv.value);
                    }
                    return err;
                };
            }

            const applied = self.commit_locked(ev, null, now_ms, &intents) catch |err| {
                if (meta_mutated) {
                    if (extra_args.len == 0) {
                        self.sleeve_extra_args.putAssumeCapacityNoClobber(prev_key.?, prev_extra.?);
                    } else if (had_prev) {
                        const ptr = self.sleeve_extra_args.getPtr(sleeve_id).?;
                        const reverted = ptr.*;
                        ptr.* = prev_extra.?;
                        free_string_slice(self.gpa, reverted);
                    } else if (self.sleeve_extra_args.fetchRemove(sleeve_id)) |kv| {
                        self.gpa.free(kv.key);
                        free_string_slice(self.gpa, kv.value);
                    }
                    self.save_sleeve_meta_locked() catch |save_err| {
                        self.sleeve_meta_dirty = true;
                        std.log.warn("sleeve-meta rollback save failed: {s}", .{@errorName(save_err)});
                    };
                }
                return err;
            };
            if (!applied) {
                if (meta_mutated) {
                    if (extra_args.len == 0) {
                        self.sleeve_extra_args.putAssumeCapacityNoClobber(prev_key.?, prev_extra.?);
                    } else if (had_prev) {
                        const ptr = self.sleeve_extra_args.getPtr(sleeve_id).?;
                        const reverted = ptr.*;
                        ptr.* = prev_extra.?;
                        free_string_slice(self.gpa, reverted);
                    } else if (self.sleeve_extra_args.fetchRemove(sleeve_id)) |kv| {
                        self.gpa.free(kv.key);
                        free_string_slice(self.gpa, kv.value);
                    }
                    self.save_sleeve_meta_locked() catch |save_err| {
                        self.sleeve_meta_dirty = true;
                        std.log.warn("sleeve-meta rollback save failed: {s}", .{@errorName(save_err)});
                    };
                }
                break :blk false;
            }
            if (prev_key) |pk| self.gpa.free(pk);
            if (prev_extra) |old| free_string_slice(self.gpa, old);
            break :blk true;
        };
        if (copy_owned) {
            if (copy) |c| {
                for (c[0..filled]) |s| self.gpa.free(s);
                self.gpa.free(c);
            }
            copy_owned = false;
        }
        if (key_owned) {
            if (key_dup) |k| self.gpa.free(k);
            key_owned = false;
        }
        if (!changed) return false;

        self.finish_commit(ia, ev, now_ms, intents.items);
        return true;
    }

    pub fn set_sleeve_extra_args(self: *Runtime, sleeve_id: []const u8, args: []const []const u8) !void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const sl = self.core_state.sleeves.get(sleeve_id) orelse return error.NotFound;
        if (sl.lifecycle == .removed) return error.InvalidState;

        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        if (args.len == 0) {
            if (self.sleeve_extra_args.fetchRemove(sleeve_id)) |kv| {
                self.save_sleeve_meta_locked() catch |err| {
                    self.sleeve_extra_args.put(self.gpa, kv.key, kv.value) catch {
                        self.gpa.free(kv.key);
                        free_string_slice(self.gpa, kv.value);
                        self.sleeve_meta_dirty = true;
                    };
                    return err;
                };
                self.gpa.free(kv.key);
                free_string_slice(self.gpa, kv.value);
            }
            return;
        }
        const copy = try self.gpa.alloc([]u8, args.len);
        var filled: usize = 0;
        var copy_owned = true;
        errdefer if (copy_owned) {
            for (copy[0..filled]) |s| self.gpa.free(s);
            self.gpa.free(copy);
        };
        for (args, 0..) |arg, i| {
            copy[i] = try self.gpa.dupe(u8, arg);
            filled += 1;
        }
        if (self.sleeve_extra_args.getPtr(sleeve_id)) |ptr| {
            const old = ptr.*;
            ptr.* = copy;
            copy_owned = false;
            self.save_sleeve_meta_locked() catch |err| {
                ptr.* = old;
                free_string_slice(self.gpa, copy);
                return err;
            };
            free_string_slice(self.gpa, old);
            return;
        }
        const key_dup = try self.gpa.dupe(u8, sleeve_id);
        var key_owned = true;
        errdefer if (key_owned) self.gpa.free(key_dup);
        try self.sleeve_extra_args.put(self.gpa, key_dup, copy);
        key_owned = false;
        copy_owned = false;
        self.save_sleeve_meta_locked() catch |err| {
            if (self.sleeve_extra_args.fetchRemove(sleeve_id)) |kv| {
                self.gpa.free(kv.key);
                free_string_slice(self.gpa, kv.value);
            }
            return err;
        };
    }

    pub fn check_inbox_send(self: *Runtime, from_sleeve_id: []const u8, to_sleeve_id: []const u8) !bool {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        return self.inbox_policy.check_and_record_send(self.gpa, from_sleeve_id, to_sleeve_id);
    }

    pub fn set_inbox_mode(self: *Runtime, sleeve_id: []const u8, mode: inbox_policy.Mode) !void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const sl = self.core_state.sleeves.get(sleeve_id) orelse return error.NotFound;
        if (sl.lifecycle == .removed) return error.InvalidState;

        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        const had_prev = self.inbox_policy.modes.contains(sleeve_id);
        const prev_mode = self.inbox_policy.get_mode(sleeve_id);
        try self.inbox_policy.set_mode(self.gpa, sleeve_id, mode);
        self.save_inbox_policy_locked() catch |err| {
            if (had_prev) {
                self.inbox_policy.set_mode(self.gpa, sleeve_id, prev_mode) catch {};
            } else if (self.inbox_policy.modes.fetchRemove(sleeve_id)) |kv| {
                self.gpa.free(kv.key);
            }
            return err;
        };
    }

    pub fn get_inbox_mode(self: *Runtime, sleeve_id: []const u8) schema.InboxMode {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        return inbox_mode_to_schema(self.inbox_policy.get_mode(sleeve_id));
    }

    fn load_inbox_policy(self: *Runtime) void {
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, self.hub_home.inbox_policy_path, self.gpa, .limited(1 << 20)) catch |err| {
            if (err != error.FileNotFound) {
                std.log.warn("inbox-policy.json unreadable: {s}", .{@errorName(err)});
            }
            return;
        };
        defer self.gpa.free(raw);
        self.inbox_policy.load_modes_json(self.gpa, raw) catch |err| {
            std.log.warn("inbox-policy.json ignored: {s}", .{@errorName(err)});
        };
    }

    fn save_inbox_policy_locked(self: *Runtime) !void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const bytes = try self.inbox_policy.encode_modes_json(arena_st.allocator());
        if (bytes.len > (1 << 20)) return error.PolicyTooLarge;
        const outcome = try self.write_file_atomic_private(self.hub_home.inbox_policy_path, bytes);
        self.inbox_policy_dirty = (outcome == .renamed_dir_unsynced);
    }

    fn load_sleeve_meta(self: *Runtime) void {
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, self.hub_home.sleeve_meta_path, self.gpa, .limited(1 << 20)) catch |err| {
            if (err != error.FileNotFound) {
                std.log.warn("sleeve-meta.json unreadable: {s}", .{@errorName(err)});
            }
            return;
        };
        defer self.gpa.free(raw);

        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch |err| {
            std.log.warn("sleeve-meta.json ignored: {s}", .{@errorName(err)});
            return;
        };
        if (val != .object) {
            std.log.warn("sleeve-meta.json ignored: root is not an object", .{});
            return;
        }
        if (val.object.get("version")) |ver| {
            if (ver != .integer or ver.integer != 1) {
                std.log.warn("sleeve-meta.json ignored: unsupported version", .{});
                return;
            }
        }
        const ea_val = val.object.get("extra_args") orelse return;
        if (ea_val != .object) {
            std.log.warn("sleeve-meta.json ignored: extra_args is not an object", .{});
            return;
        }

        var it = ea_val.object.iterator();
        while (it.next()) |entry| {
            const sid = entry.key_ptr.*;
            if (sid.len == 0) {
                std.log.warn("sleeve-meta.json: skipping empty sleeve id", .{});
                continue;
            }
            if (entry.value_ptr.* != .array) {
                std.log.warn("sleeve-meta.json: skipping non-array extra_args for {s}", .{sid});
                continue;
            }
            const items = entry.value_ptr.*.array.items;
            if (items.len == 0) continue;
            var parsed_args = a.alloc([]const u8, items.len) catch return;
            var valid_strings = true;
            for (items, 0..) |item, idx| {
                if (item != .string) {
                    valid_strings = false;
                    break;
                }
                parsed_args[idx] = item.string;
            }
            if (!valid_strings) {
                std.log.warn("sleeve-meta.json: skipping non-string extra_args for {s}", .{sid});
                continue;
            }
            if (!drv_pi.Pi.validate_extra_args(parsed_args)) {
                std.log.warn("sleeve-meta.json: skipping invalid extra_args for {s}", .{sid});
                continue;
            }
            const copy = self.gpa.alloc([]u8, parsed_args.len) catch return;
            var filled: usize = 0;
            for (parsed_args, 0..) |arg, idx| {
                copy[idx] = self.gpa.dupe(u8, arg) catch {
                    for (copy[0..filled]) |s| self.gpa.free(s);
                    self.gpa.free(copy);
                    return;
                };
                filled += 1;
            }
            if (self.sleeve_extra_args.getPtr(sid)) |ptr| {
                free_string_slice(self.gpa, ptr.*);
                ptr.* = copy;
                continue;
            }
            const key_dup = self.gpa.dupe(u8, sid) catch {
                free_string_slice(self.gpa, copy);
                return;
            };
            self.sleeve_extra_args.put(self.gpa, key_dup, copy) catch {
                self.gpa.free(key_dup);
                free_string_slice(self.gpa, copy);
                return;
            };
        }
    }

    fn save_sleeve_meta_locked(self: *Runtime) !void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        var keys: std.ArrayList([]const u8) = .empty;
        try keys.ensureTotalCapacity(a, self.sleeve_extra_args.count());
        var it = self.sleeve_extra_args.keyIterator();
        while (it.next()) |k| {
            keys.appendAssumeCapacity(k.*);
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.less);

        var buf: std.Io.Writer.Allocating = .init(a);
        var jw: std.json.Stringify = .{ .writer = &buf.writer };
        try jw.beginObject();
        try jw.objectField("version");
        try jw.write(@as(u32, 1));
        try jw.objectField("extra_args");
        try jw.beginObject();
        for (keys.items) |k| {
            const args = self.sleeve_extra_args.get(k).?;
            try jw.objectField(k);
            try jw.beginArray();
            for (args) |arg| try jw.write(arg);
            try jw.endArray();
        }
        try jw.endObject();
        try jw.endObject();

        const bytes = buf.written();
        if (bytes.len > (1 << 20)) return error.SleeveMetaTooLarge;
        const outcome = try self.write_file_atomic_private(self.hub_home.sleeve_meta_path, bytes);
        self.sleeve_meta_dirty = (outcome == .renamed_dir_unsynced);
    }

    fn is_live_sleeve_locked(self: *const Runtime, sleeve_id: []const u8) bool {
        const sl = self.core_state.sleeves.get(sleeve_id) orelse return false;
        return sl.lifecycle != .removed;
    }

    fn reconcile_sidecars_on_boot(self: *Runtime) void {
        if (self.restore_error != null) return;
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);

        var policy_changed = false;
        var dead_modes: std.ArrayList([]const u8) = .empty;
        defer dead_modes.deinit(self.gpa);
        var mit = self.inbox_policy.modes.keyIterator();
        while (mit.next()) |kp| {
            if (!self.is_live_sleeve_locked(kp.*)) {
                dead_modes.append(self.gpa, kp.*) catch continue;
            }
        }
        for (dead_modes.items) |sid| {
            if (self.inbox_policy.modes.fetchRemove(sid)) |kv| {
                self.gpa.free(kv.key);
                policy_changed = true;
            }
        }

        var write_idx: usize = 0;
        for (self.inbox_policy.grants.items) |g| {
            const from_ok = std.mem.startsWith(u8, g.from, "ext:") or self.is_live_sleeve_locked(g.from);
            const to_ok = std.mem.startsWith(u8, g.to, "ext:") or self.is_live_sleeve_locked(g.to);
            if (!from_ok or !to_ok) {
                self.gpa.free(g.from);
                self.gpa.free(g.to);
                policy_changed = true;
            } else {
                self.inbox_policy.grants.items[write_idx] = g;
                write_idx += 1;
            }
        }
        self.inbox_policy.grants.items.len = write_idx;

        var meta_changed = false;
        var dead_extras: std.ArrayList([]const u8) = .empty;
        defer dead_extras.deinit(self.gpa);
        var eit = self.sleeve_extra_args.keyIterator();
        while (eit.next()) |kp| {
            if (!self.is_live_sleeve_locked(kp.*)) {
                dead_extras.append(self.gpa, kp.*) catch continue;
            }
        }
        for (dead_extras.items) |sid| {
            if (self.sleeve_extra_args.fetchRemove(sid)) |kv| {
                self.gpa.free(kv.key);
                free_string_slice(self.gpa, kv.value);
                meta_changed = true;
            }
        }

        if (policy_changed) {
            self.save_inbox_policy_locked() catch |err| {
                self.inbox_policy_dirty = true;
                std.log.warn("inbox-policy boot reconcile save failed: {s}", .{@errorName(err)});
            };
        }
        if (meta_changed) {
            self.save_sleeve_meta_locked() catch |err| {
                self.sleeve_meta_dirty = true;
                std.log.warn("sleeve-meta boot reconcile save failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn flush_dirty_sidecars(self: *Runtime) void {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        if (self.inbox_policy_dirty) {
            self.save_inbox_policy_locked() catch |err| {
                std.log.warn("inbox-policy dirty flush failed: {s}", .{@errorName(err)});
            };
        }
        if (self.sleeve_meta_dirty) {
            self.save_sleeve_meta_locked() catch |err| {
                std.log.warn("sleeve-meta dirty flush failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn write_file_atomic_private(self: *Runtime, path: []const u8, bytes: []const u8) !AtomicWriteOutcome {
        const dir_path = std.fs.path.dirname(path) orelse self.hub_home.root_path;
        const final_name = std.fs.path.basename(path);
        var tmp_buf: [128]u8 = undefined;
        const tmp_name = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{final_name});
        try std.Io.Dir.cwd().createDirPath(self.io, dir_path);
        var dir = try std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true });
        defer dir.close(self.io);
        var f = try dir.createFile(self.io, tmp_name, .{ .read = true, .truncate = true });
        var f_open = true;
        errdefer {
            if (f_open) f.close(self.io);
            dir.deleteFile(self.io, tmp_name) catch {};
        }
        if (comptime builtin.os.tag != .windows) {
            f.setPermissions(self.io, .fromMode(0o600)) catch {};
        }
        try f.writePositionalAll(self.io, bytes, 0);
        try f.sync(self.io);
        f.close(self.io);
        f_open = false;
        try std.Io.Dir.rename(dir, tmp_name, dir, final_name, self.io);
        if (comptime builtin.os.tag != .windows) {
            while (true) {
                switch (std.posix.errno(std.posix.system.fsync(dir.handle))) {
                    .SUCCESS => return .synced,
                    .INTR => continue,
                    .INVAL, .ROFS, .OPNOTSUPP => return .synced,
                    else => |err| {
                        std.log.warn("dir fsync failed after atomic rename of {s}: {s}", .{ path, @tagName(err) });
                        return .renamed_dir_unsynced;
                    },
                }
            }
        }
        return .synced;
    }

    fn remove_sleeve_meta(self: *Runtime, sleeve_id: []const u8) void {
        var need_pty_close = false;
        {
            self.meta_mu.lockUncancelable(self.io);
            if (self.pty_lifecycle.getPtr(sleeve_id)) |lc| {
                if (lc.* == .active) {
                    lc.* = .closing;
                    need_pty_close = true;
                }
            }
            self.meta_mu.unlock(self.io);
        }
        if (need_pty_close) {
            _ = self.pty.close(sleeve_id);
        }

        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        if (need_pty_close) {
            if (self.pty_lifecycle.fetchRemove(sleeve_id)) |kv| {
                self.gpa.free(kv.key);
            }
        } else if (self.pty_lifecycle.get(sleeve_id)) |lc| {
            if (lc == .restoring) {
                if (self.pty_lifecycle.fetchRemove(sleeve_id)) |kv| {
                    self.gpa.free(kv.key);
                }
            }
        }
        if (self.pty_handoff.fetchRemove(sleeve_id)) |kv| {
            self.gpa.free(kv.key);
            var h = kv.value;
            h.deinit(self.gpa);
        }
        const had_mode = self.inbox_policy.modes.contains(sleeve_id);
        const grants_before = self.inbox_policy.grants.items.len;
        self.inbox_policy.remove_sleeve(self.gpa, sleeve_id);
        const had_extra = if (self.sleeve_extra_args.fetchRemove(sleeve_id)) |kv| blk: {
            self.gpa.free(kv.key);
            free_string_slice(self.gpa, kv.value);
            break :blk true;
        } else false;
        if (had_mode or self.inbox_policy.grants.items.len != grants_before) {
            self.save_inbox_policy_locked() catch |err| {
                self.inbox_policy_dirty = true;
                std.log.warn("inbox-policy save failed: {s}", .{@errorName(err)});
            };
        }
        if (had_extra) {
            self.save_sleeve_meta_locked() catch |err| {
                self.sleeve_meta_dirty = true;
                std.log.warn("sleeve-meta save failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn free_string_slice(gpa: std.mem.Allocator, items: [][]u8) void {
        for (items) |s| gpa.free(s);
        if (items.len > 0) gpa.free(items);
    }

    fn inbox_mode_to_schema(mode: inbox_policy.Mode) schema.InboxMode {
        return switch (mode) {
            .open => .open,
            .replies => .replies,
        };
    }

    fn execute_intent(self: *Runtime, ia: std.mem.Allocator, it: intent.Intent) void {
        switch (it) {
            .record_quota_selection => unreachable,
            .provision_worktree => |p| {
                var base_repo: []const u8 = p.path;
                {
                    self.meta_mu.lockUncancelable(self.io);
                    if (self.worktree_bases.get(p.sleeve_id)) |b| {
                        base_repo = ia.dupe(u8, b) catch p.path;
                    }
                    self.meta_mu.unlock(self.io);
                }
                var branch_name: []const u8 = "main";
                {
                    self.state_mu.lockUncancelable(self.io);
                    if (self.core_state.sleeves.get(p.sleeve_id)) |sl| {
                        if (sl.branch) |br| branch_name = ia.dupe(u8, br) catch "main";
                    }
                    self.state_mu.unlock(self.io);
                }
                git.provision_worktree(self.gpa, self.io, base_repo, p.path, branch_name) catch |err| {
                    self.commit(.{ .provision_failed = .{ .sleeve_id = p.sleeve_id, .reason = @errorName(err) } }) catch {};
                    return;
                };
                const br = git.current_branch(ia, self.io, p.path) catch |err| {
                    self.commit(.{ .provision_failed = .{ .sleeve_id = p.sleeve_id, .reason = @errorName(err) } }) catch {};
                    return;
                };
                self.commit(.{ .provisioned = .{ .sleeve_id = p.sleeve_id, .branch = br } }) catch {};
            },
            .remove_worktree => |rw| {
                self.stop_driver_for(rw.sleeve_id);
                git.remove_worktree(self.gpa, self.io, rw.path) catch |err| {
                    self.record_hub_event(.sleeve, "git", rw.sleeve_id, @errorName(err), .warn);
                };
                self.hub_home.cleanup_sleeve_run_dir(rw.sleeve_id);
            },
            .launch_incarnation => |li| {
                self.launch_driver(li) catch |err| {
                    self.record_hub_event(.sleeve, "hub", li.sleeve_id, @errorName(err), .alarm);
                    if (!self.stopping.load(.acquire)) {
                        self.commit(.{ .exited = .{
                            .sleeve_id = li.sleeve_id,
                            .g = li.g,
                            .cause = .crash,
                            .requested = false,
                        } }) catch {};
                    }
                };
            },
            .deliver_prompt => |dp| {
                const dh = self.get_driver(dp.sleeve_id);
                if (dh) |h| {
                    defer self.release_driver(h);
                    if (h.g == dp.g) {
                        const with_startup_ctx = h.startup_context_pending.swap(false, .acq_rel);
                        const text = if (with_startup_ctx) startup_context_prompt(ia, h, dp.text) catch dp.text else dp.text;
                        if (!dp.steer) {
                            self.meta_mu.lockUncancelable(self.io);
                            h.last_error_class = .other;
                            h.turn_had_tool_call = false;
                            h.retry_epoch +%= 1;
                            if (h.active_request_id) |old| self.gpa.free(old);
                            h.active_request_id = self.gpa.dupe(u8, dp.request_id) catch null;
                            if (h.active_prompt_text) |old| self.gpa.free(old);
                            h.active_prompt_text = if (text.len <= 64 * 1024) (self.gpa.dupe(u8, text) catch null) else null;
                            self.meta_mu.unlock(self.io);
                        }
                        h.sess.send_user(dp.request_id, text, if (dp.steer) "" else null) catch |err| {
                            if (with_startup_ctx) h.startup_context_pending.store(true, .release);
                            if (!dp.steer) {
                                self.meta_mu.lockUncancelable(self.io);
                                if (h.active_request_id) |cur| {
                                    if (std.mem.eql(u8, cur, dp.request_id)) {
                                        self.gpa.free(cur);
                                        h.active_request_id = null;
                                        if (h.active_prompt_text) |pt| {
                                            self.gpa.free(pt);
                                            h.active_prompt_text = null;
                                        }
                                    }
                                }
                                self.meta_mu.unlock(self.io);
                            }
                            self.record_hub_event(.sleeve, "driver", dp.sleeve_id, @errorName(err), .warn);
                            if (dp.steer) {
                                if (err == error.TurnEnded or err == error.Busy or err == error.Unsupported) {
                                    self.commit(.{ .prompt_enqueued = .{
                                        .sleeve_id = dp.sleeve_id,
                                        .request_id = dp.request_id,
                                        .from = dp.from,
                                        .kind = if (std.mem.eql(u8, dp.from, "owner")) .prompt else .mail,
                                        .mode = .queue,
                                        .text = dp.text,
                                    } }) catch {};
                                }
                            } else {
                                self.commit(.{ .prompt_acked = .{
                                    .sleeve_id = dp.sleeve_id,
                                    .g = dp.g,
                                    .request_id = dp.request_id,
                                    .confirmed = false,
                                    .detail = @errorName(err),
                                } }) catch {};
                            }
                            return;
                        };
                        const at_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
                        const ce = self.transcripts.append(dp.sleeve_id, dp.g, h.turn_id, at_ms, .{
                            .user_message = .{
                                .request_id = dp.request_id,
                                .from = dp.from,
                                .text = dp.text,
                                .steer = dp.steer,
                            },
                        }) catch null;
                        if (ce) |c| {
                            self.stream_hub.publish_raw(.{ .entry = .{
                                .seq = 0,
                                .sleeve_id = dp.sleeve_id,
                                .entry = c,
                            } });
                        }
                        self.commit(.{ .prompt_delivered = .{
                            .sleeve_id = dp.sleeve_id,
                            .g = dp.g,
                            .request_id = dp.request_id,
                        } }) catch {};
                    }
                }
            },
            .interrupt_incarnation => |ii| {
                if (self.get_driver(ii.sleeve_id)) |dh| {
                    defer self.release_driver(dh);
                    if (dh.g == ii.g) {
                        self.meta_mu.lockUncancelable(self.io);
                        dh.turn_had_tool_call = false;
                        dh.retry_epoch +%= 1;
                        self.meta_mu.unlock(self.io);
                        if (dh.harness == .antigravity) dh.interrupt_exit.store(true, .release);
                        dh.sess.interrupt() catch {};
                        if (dh.harness == .antigravity) _ = dh.guard.fence_and_confirm(self.io, 500);
                    }
                }
            },
            .kill_incarnation => |ki| {
                _ = self.stop_driver_generation(ki.sleeve_id, ki.g, .{
                    .cause = .killed,
                    .requested = !ki.recover,
                });
            },
            .respond_approval => |ra| {
                if (self.get_driver(ra.sleeve_id)) |dh| {
                    defer self.release_driver(dh);
                    if (dh.g == ra.g) {
                        const dec: d_proto.Decision = switch (ra.verdict) {
                            .allow_once => .allow_once,
                            .allow_session => .allow_session,
                            .deny => .deny,
                        };
                        dh.sess.respond_approval(ra.approval_id, dec) catch {};
                    }
                }
            },
            .write_brief => |wb| {
                const summary = if (wb.cause == .handoff) "Context ceiling reached; auto-handoff" else "Auto handoff";
                self.write_sleeve_brief(ia, wb.sleeve_id, wb.g, wb.cause, summary);
            },
            .dispatch_job => |dj| {
                self.dispatch_job_async(dj.job_id, dj.node_id);
            },
            .verify_job => |vj| {
                self.verify_job_async(vj.job_id, vj.node_id);
            },
            .cancel_job => |cj| {
                self.cancel_job_async(cj.job_id, cj.node_id, true) catch |err|
                    self.log_cancel_failure(cj.job_id, cj.node_id, err);
            },
            .emit_notice => |en| {
                self.record_hub_event(.guardrail, en.code, en.sleeve_id, en.text, .warn);
                if (en.sleeve_id) |sid| {
                    if (self.get_driver(sid)) |dh| {
                        defer self.release_driver(dh);
                        const ce = self.transcripts.append(sid, dh.g, dh.turn_id, std.Io.Clock.real.now(self.io).toMilliseconds(), .{
                            .notice = .{ .level = .warn, .code = en.code, .text = en.text },
                        }) catch null;
                        if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = sid, .entry = c } });
                    }
                }
            },
            .notify_parent => |np| {
                var deliver = false;
                var child_name: []const u8 = np.child_id;
                {
                    self.state_mu.lockUncancelable(self.io);
                    if (self.core_state.sleeves.get(np.parent_id)) |psl| {
                        if (psl.lifecycle != .removed and psl.lifecycle != .parked) deliver = true;
                    }
                    if (self.core_state.sleeves.get(np.child_id)) |csl| {
                        child_name = ia.dupe(u8, csl.name) catch np.child_id;
                    }
                    self.state_mu.unlock(self.io);
                }
                if (deliver) {
                    const rid = self.gen_id(ia, "rep") catch "";
                    const st_str: []const u8 = if (np.status) |s| s.to_wire() else "settled";
                    const txt = std.fmt.allocPrint(ia, "[child report from {s}] turn={d} status={s}", .{
                        child_name,
                        np.turn,
                        st_str,
                    }) catch "[child report]";
                    self.commit(.{ .prompt_enqueued = .{
                        .sleeve_id = np.parent_id,
                        .request_id = rid,
                        .from = child_name,
                        .kind = .report,
                        .mode = .queue,
                        .text = txt,
                    } }) catch {};
                }
            },
            .notify_envoy => |ne| {
                var deliver = false;
                var sl_name: []const u8 = ne.sleeve_id;
                {
                    self.state_mu.lockUncancelable(self.io);
                    if (self.core_state.sleeves.get(ne.envoy_id)) |esl| {
                        if (esl.lifecycle != .removed and esl.lifecycle != .parked) deliver = true;
                    }
                    if (self.core_state.sleeves.get(ne.sleeve_id)) |rsl| {
                        sl_name = ia.dupe(u8, rsl.name) catch ne.sleeve_id;
                    }
                    self.state_mu.unlock(self.io);
                }
                if (deliver) {
                    const rid = self.gen_id(ia, "rep") catch "";
                    const header = if (ne.park_reason) |pr|
                        std.fmt.allocPrint(ia, "[sleeve report from {s} ({s})] parked reason={s} turn={d}", .{
                            sl_name,
                            ne.sleeve_id,
                            @tagName(pr),
                            ne.turn,
                        }) catch "[sleeve report]"
                    else blk: {
                        const st_str: []const u8 = if (ne.status) |s| s.to_wire() else "settled";
                        break :blk std.fmt.allocPrint(ia, "[sleeve report from {s} ({s})] turn={d} stop={s} status={s}", .{
                            sl_name,
                            ne.sleeve_id,
                            ne.turn,
                            @tagName(ne.turn_end),
                            st_str,
                        }) catch "[sleeve report]";
                    };
                    const raw_reply = self.transcripts.extract_reply(ia, ne.sleeve_id, null) catch "";
                    const trimmed = std.mem.trim(u8, raw_reply, " \t\r\n");
                    const txt = if (trimmed.len > 0) blk: {
                        const clip = clip_utf8(trimmed, 2000);
                        if (clip.len < trimmed.len) {
                            break :blk std.fmt.allocPrint(ia, "{s}\n\n{s}\n... (truncated; run `protectorate sleeve transcript {s}` for full output)", .{
                                header,
                                clip,
                                ne.sleeve_id,
                            }) catch header;
                        }
                        break :blk std.fmt.allocPrint(ia, "{s}\n\n{s}", .{ header, clip }) catch header;
                    } else header;
                    const from = std.fmt.allocPrint(ia, "sleeve:{s}", .{sl_name}) catch sl_name;
                    self.commit(.{ .prompt_enqueued = .{
                        .sleeve_id = ne.envoy_id,
                        .request_id = rid,
                        .from = from,
                        .kind = if (ne.is_d9) .agent_mail else .report,
                        .mode = .queue,
                        .text = txt,
                    } }) catch {};
                }
            },
            .compact_incarnation => |ci| {
                var dispatched = false;
                if (self.get_driver(ci.sleeve_id)) |dh| {
                    defer self.release_driver(dh);
                    if (dh.g == ci.g) {
                        if (dh.sess.compact()) |_| {
                            dispatched = true;
                        } else |err| {
                            if (err == error.Unsupported) {
                                dh.handoff_pending.store(true, .release);
                            } else {
                                self.record_hub_event(.sleeve, "compact", ci.sleeve_id, @errorName(err), .warn);
                            }
                        }
                    }
                }
                if (!dispatched) {
                    self.commit(.{ .compacted = .{
                        .sleeve_id = ci.sleeve_id,
                        .g = ci.g,
                        .tokens_after = 0,
                    } }) catch {};
                }
            },
            .send_node_update => |snu| {
                self.send_node_update_async(snu.rollout_id, snu.node_id, snu.version);
            },
        }
    }

    fn startup_context_prompt(arena: std.mem.Allocator, h: *const DriverHandle, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "[protectorate]");
        if (h.include_env_context) {
            try out.appendSlice(arena, " sleeve=");
            try out.appendSlice(arena, h.sleeve_name);
            if (h.parent_name) |pn| {
                try out.appendSlice(arena, " parent=");
                try out.appendSlice(arena, pn);
            }
            if (h.readonly) {
                try out.appendSlice(arena, " | writable: $TMPDIR, build caches (workspace is read-only)");
            } else {
                try out.appendSlice(arena, " | writable: workspace, $TMPDIR, build caches");
            }
            try out.appendSlice(arena, " | guides: $PROTECTORATE_GUIDES (see protectorate.md & pt-browse.mjs) | mail: `protectorate mail envoy \"<msg>\"` | preview: `protectorate preview start` | end `--until-done` with `Status: done` or `Status: blocked`");
        }
        if (h.memory_max_bytes) |limit| {
            const mib = limit / (1024 * 1024);
            const seg = try std.fmt.allocPrint(arena, "{s}mem_limit={d} MiB", .{
                if (h.include_env_context) " | " else " ",
                mib,
            });
            try out.appendSlice(arena, seg);
        }
        if (h.oom_notice_pending) {
            try out.appendSlice(arena, if (h.include_env_context or h.memory_max_bytes != null) " | " else " ");
            try out.appendSlice(arena, "Previous incarnation was OOM-killed; mail Envoy if you need more memory.");
        }
        if (h.brief_text) |bt| {
            try out.appendSlice(arena, "\n\n[handoff brief]\n");
            try out.appendSlice(arena, bt);
        }
        try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, text);
        return out.items;
    }

    fn launch_driver(self: *Runtime, li: anytype) !void {
        const effort = if (li.effort) |e| if (e.len == 0) null else e else null;
        const dh = blk: {
            self.driver_launch_mu.lockUncancelable(self.io);
            defer self.driver_launch_mu.unlock(self.io);
            var launching_key: ?[]const u8 = null;
            defer if (launching_key) |lk| {
                self.meta_mu.lockUncancelable(self.io);
                self.dec_count_locked(&self.driver_launching, lk);
                self.meta_mu.unlock(self.io);
            };
            {
                self.meta_mu.lockUncancelable(self.io);
                defer self.meta_mu.unlock(self.io);
                if (self.stopping.load(.acquire) or self.sessions.contains(li.sleeve_id) or self.pty_lifecycle.contains(li.sleeve_id)) return;
                try self.sessions.ensureUnusedCapacity(self.gpa, 1);
                launching_key = try self.inc_count_locked(&self.driver_launching, li.sleeve_id);
            }
            const effective_resume_id: ?[]const u8 = li.resume_id;
            const Spawn = struct {
                rt: *Runtime,
                li: @TypeOf(li),
                effort: ?[]const u8,
                resume_id: ?[]const u8,
                result: anyerror!*DriverHandle = error.HubStopping,

                fn run(ctx: *anyopaque) void {
                    const s: *@This() = @ptrCast(@alignCast(ctx));
                    s.result = s.rt.spawn_driver(s.li, s.effort, s.resume_id);
                }
            };
            var spawn: Spawn = .{ .rt = self, .li = li, .effort = effort, .resume_id = effective_resume_id };
            var job: LauncherJob = .{ .run = Spawn.run, .ctx = &spawn };
            try self.run_on_launcher(&job);
            const dh = try spawn.result;
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            dh.users = 1;
            self.sessions.putAssumeCapacityNoClobber(dh.sleeve_id, dh);
            if (launching_key) |lk| {
                self.dec_count_locked(&self.driver_launching, lk);
                launching_key = null;
            }
            break :blk dh;
        };
        const launched = self.commit(.{ .launched = .{
            .sleeve_id = li.sleeve_id,
            .g = li.g,
            .harness = li.harness,
            .mode = li.mode,
            .model_name = li.model_name,
            .provider = li.provider,
            .effort = effort,
        } });
        const started = if (launched) |_| dh.sess.begin() else |err| err;
        self.release_driver(dh);
        started catch |err| {
            self.record_hub_event(.sleeve, "hub", li.sleeve_id, @errorName(err), .alarm);
            _ = self.stop_driver_generation(li.sleeve_id, li.g, .{ .cause = .crash });
        };
    }

    pub fn sync_guides(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8) void {
        tiger.assert(dir_path.len > 0);
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch return;
        const md_stamp = std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ guide_stamp_prefix, version.version, guide_stamp_suffix }) catch return;
        defer gpa.free(md_stamp);
        const js_prefix = "// protectorate-guide-version: ";
        const js_stamp = std.fmt.allocPrint(gpa, "{s}{s}\n", .{ js_prefix, version.version }) catch return;
        defer gpa.free(js_stamp);

        for (guides_assets.all) |guide| {
            const p = std.fs.path.join(gpa, &.{ dir_path, guide.name }) catch continue;
            defer gpa.free(p);
            const is_js = std.mem.endsWith(u8, guide.name, ".mjs") or std.mem.endsWith(u8, guide.name, ".js");
            const stamp = if (is_js) js_stamp else md_stamp;
            const prefix = if (is_js) js_prefix else guide_stamp_prefix;
            const stamped = std.mem.concat(gpa, u8, &.{ stamp, guide.body }) catch continue;
            defer gpa.free(stamped);
            const should_write = blk: {
                const existing = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(256 * 1024)) catch break :blk true;
                defer gpa.free(existing);
                if (std.mem.eql(u8, existing, stamped)) break :blk false;
                if (std.mem.startsWith(u8, existing, prefix)) break :blk true;
                break :blk false;
            };
            if (should_write) {
                std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = stamped }) catch {};
            }
        }
    }

    pub fn sync_envoy_docs(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8) void {
        tiger.assert(dir_path.len > 0);
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch return;
        const stamp = std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ envoy_stamp_prefix, version.version, envoy_stamp_suffix }) catch return;
        defer gpa.free(stamp);
        const stamped = std.mem.concat(gpa, u8, &.{ stamp, envoy_md }) catch return;
        defer gpa.free(stamped);

        for ([_][]const u8{ "CLAUDE.md", "AGENTS.md" }) |fname| {
            const instr_p = std.fs.path.join(gpa, &.{ dir_path, fname }) catch continue;
            defer gpa.free(instr_p);
            const should_write = blk: {
                const existing = std.Io.Dir.cwd().readFileAlloc(io, instr_p, gpa, .limited(256 * 1024)) catch break :blk true;
                defer gpa.free(existing);
                if (std.mem.eql(u8, existing, stamped)) break :blk false;
                if (std.mem.startsWith(u8, existing, envoy_stamp_prefix)) break :blk true;
                // Upgrade legacy hub-written unstamped envoy.md files without clobbering custom user docs.
                if (std.mem.startsWith(u8, existing, "# Envoy\n")) break :blk true;
                break :blk false;
            };
            if (should_write) {
                std.Io.Dir.cwd().writeFile(io, .{ .sub_path = instr_p, .data = stamped }) catch {};
            }
        }
    }

    fn spawn_driver(self: *Runtime, li: anytype, effort: ?[]const u8, resume_id: ?[]const u8) !*DriverHandle {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        const process_tag = try std.fmt.allocPrint(a, "sleeve-{d}-{s}-{d}", .{ self.started_at_ms, li.sleeve_id, li.g });

        var sl_path: []const u8 = "";
        var sl_name: []const u8 = li.sleeve_id;
        var sl_layout: model.Layout = .shared;
        var is_envoy = false;
        var parent_id: ?[]const u8 = null;
        var parent_name: ?[]const u8 = null;
        var configured_limit: ?u64 = null;
        var oom_notice_pending = false;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.get(li.sleeve_id) orelse return error.NotFound;
            if (li.g <= sl.next_g) return error.InvalidState;
            sl_path = try a.dupe(u8, sl.path);
            sl_name = try a.dupe(u8, sl.name);
            sl_layout = sl.layout;
            is_envoy = (sl.role == .envoy);
            if (sl.parent_id) |pid| {
                parent_id = try a.dupe(u8, pid);
                if (self.core_state.sleeves.get(pid)) |psl| {
                    parent_name = try a.dupe(u8, psl.name);
                }
            }
            configured_limit = self.hub_home.config.sleeve_memory_limit(sl.name);
            oom_notice_pending = sl.oom_notice_pending;
        }
        if (is_envoy) {
            sync_envoy_docs(self.io, self.gpa, sl_path);
        }

        var applied_limit: ?u64 = null;
        var guard = fenced: {
            if (self.hub_home.config.scopes) {
                if (configured_limit) |limit| {
                    if (s_exec.ProcessGuard.init_sleeve(self.gpa, self.io, process_tag, limit)) |limited| {
                        applied_limit = limit;
                        break :fenced limited;
                    } else |err| {
                        if (!self.memory_warning_logged.swap(true, .acq_rel)) {
                            std.log.warn("sleeve memory limits unavailable ({s}); using process fencing without a memory limit", .{@errorName(err)});
                        }
                    }
                }
            }
            break :fenced s_exec.ProcessGuard.init_fenced(self.gpa, self.io, process_tag, null);
        };
        errdefer guard.deinit();
        const cgroup_path = if (applied_limit != null) guard.sleeve_cgroup() else null;

        const prog = harness_program(li.harness);
        const p_harness: d_proto.Harness = switch (li.harness) {
            .claude => .claude,
            .codex => .codex,
            .grok => .grok,
            .pi_vendor => .pi_vendor,
            .pi_local => .pi_local,
            .antigravity => .antigravity,
        };

        const hub_url = try normalize_connect_url(a, self.http_listen, self.bound_http_port.load(.acquire));
        var guard_mode: s_spec.GuardMode = .none;
        var guard_exe: ?[]const u8 = if (cgroup_path != null) try std.process.executablePathAlloc(self.io, a) else null;
        var sb_spec: ?s_spec.SandboxSpec = null;
        var child_env = try self.env.clone(a);
        const claude_effort = if (li.harness == .claude) effort else null;
        if (claude_effort) |level| try child_env.put("CLAUDE_CODE_EFFORT_LEVEL", level);
        _ = child_env.swapRemove("PROTECTORATE_MEMORY_MAX");
        const memory_env = if (configured_limit) |limit| try std.fmt.allocPrint(a, "{d}", .{limit}) else null;
        if (memory_env) |value| try child_env.put("PROTECTORATE_MEMORY_MAX", value);
        const sleeve_token = if (is_envoy)
            self.hub_home.envoy_token
        else
            try self.hub_home.ensure_sleeve_token(a, li.sleeve_id);
        const guides_path = std.Io.Dir.cwd().realPathFileAlloc(self.io, self.hub_home.guides_path, a) catch self.hub_home.guides_path;
        try child_env.put("PROTECTORATE_SLEEVE", li.sleeve_id);
        try child_env.put("PROTECTORATE_WORKSPACE", sl_path);
        try child_env.put("PROTECTORATE_ENVOY", "envoy");
        try child_env.put("PROTECTORATE_GUIDES", guides_path);
        if (parent_id) |pid| try child_env.put("PROTECTORATE_PARENT", pid);
        try child_env.put("PROTECTORATE_JOB_ID", process_tag);
        try child_env.put("PROTECTORATE_URL", hub_url);
        try child_env.put("PROTECTORATE_TOKEN", sleeve_token);
        if (!self.no_sandbox) {
            const sleeve_tmp_raw = try std.fs.path.join(a, &.{ self.hub_home.root_path, "run", li.sleeve_id, "tmp" });
            try std.Io.Dir.cwd().createDirPath(self.io, sleeve_tmp_raw);
            const sleeve_tmp = std.Io.Dir.cwd().realPathFileAlloc(self.io, sleeve_tmp_raw, a) catch sleeve_tmp_raw;
            const xdg_cache = try std.fs.path.join(a, &.{ sleeve_tmp, "cache" });
            try std.Io.Dir.cwd().createDirPath(self.io, xdg_cache);
            const xdg_config = try std.fs.path.join(a, &.{ sleeve_tmp, "config" });
            try std.Io.Dir.cwd().createDirPath(self.io, xdg_config);
            const cargo_target: ?[]const u8 = if (sl_layout == .readonly) blk: {
                const ct = try std.fs.path.join(a, &.{ sleeve_tmp, "target" });
                try std.Io.Dir.cwd().createDirPath(self.io, ct);
                break :blk ct;
            } else null;
            const cache_root = std.Io.Dir.cwd().realPathFileAlloc(self.io, self.hub_home.cache_path, a) catch self.hub_home.cache_path;
            const zig_cache = try std.fs.path.join(a, &.{ cache_root, "zig" });
            const cargo_home = try std.fs.path.join(a, &.{ cache_root, "cargo" });
            const rustup_home_cand = try std.fs.path.join(a, &.{ cache_root, "rustup" });
            const rustup_tc_cand = try std.fs.path.join(a, &.{ rustup_home_cand, "toolchains" });
            const rustup_home: ?[]const u8 = if (std.Io.Dir.cwd().openDir(self.io, rustup_tc_cand, .{})) |dval| blk_r: {
                var d = dval;
                d.close(self.io);
                break :blk_r rustup_home_cand;
            } else |_| null;
            const go_cache = try std.fs.path.join(a, &.{ cache_root, "go-build" });
            const go_mod_cache = try std.fs.path.join(a, &.{ cache_root, "go-mod" });
            const go_path = try std.fs.path.join(a, &.{ cache_root, "gopath" });
            const go_bin = try std.fs.path.join(a, &.{ go_path, "bin" });
            const go_env_file = try std.fs.path.join(a, &.{ sleeve_tmp, "go-env" });
            const pub_cache = try std.fs.path.join(a, &.{ cache_root, "pub" });
            const sleeve_path = if (self.env.get("PATH")) |p|
                try std.fmt.allocPrint(a, "{s}:{s}", .{ p, go_bin })
            else
                go_bin;

            for (s_spec.stripped_nested_env_keys) |k| {
                _ = child_env.swapRemove(k);
            }
            try child_env.put("PATH", sleeve_path);
            try child_env.put("TMPDIR", sleeve_tmp);
            try child_env.put("TEMP", sleeve_tmp);
            try child_env.put("TMP", sleeve_tmp);
            try child_env.put("XDG_CACHE_HOME", xdg_cache);
            try child_env.put("XDG_CONFIG_HOME", xdg_config);
            try child_env.put("ZIG_GLOBAL_CACHE_DIR", zig_cache);
            try child_env.put("CARGO_HOME", cargo_home);
            if (rustup_home) |rh| try child_env.put("RUSTUP_HOME", rh);
            try child_env.put("GOPATH", go_path);
            try child_env.put("GOCACHE", go_cache);
            try child_env.put("GOMODCACHE", go_mod_cache);
            try child_env.put("GOTMPDIR", sleeve_tmp);
            try child_env.put("GOENV", go_env_file);
            try child_env.put("PUB_CACHE", pub_cache);
            if (cargo_target) |ct| try child_env.put("CARGO_TARGET_DIR", ct);

            if (builtin.os.tag == .linux) {
                guard_mode = if (self.bwrap_ok) .bwrap else if (self.landlock_ok) .landlock else .none;
                const workspace = try std.Io.Dir.cwd().realPathFileAlloc(self.io, sl_path, a);
                const git_dirs = try s_exec.resolve_git_dirs(a, self.io, workspace);
                if (git_dirs != null and guard_mode != .bwrap) {
                    return error.GitMetadataProtectionRequiresBubblewrap;
                }
                if (guard_mode != .none) {
                    sl_path = workspace;
                    try child_env.put("PROTECTORATE_WORKSPACE", sl_path);
                    if (guard_mode == .landlock and guard_exe == null) {
                        guard_exe = try std.process.executablePathAlloc(self.io, a);
                    }
                    const git_mounts = if (git_dirs) |dirs|
                        try s_exec.prepare_git_mounts(a, self.io, dirs, sl_layout == .readonly)
                    else
                        &.{};
                    const host_home = self.env.get("HOME");

                    var masks: std.ArrayList(s_spec.Mount) = .empty;
                    var always_rw: std.ArrayList([]const u8) = .empty;
                    try always_rw.append(a, cache_root);
                    if (host_home) |hh| {
                        const def_masks = try s_spec.default_masks(a, hh);
                        const keep_rel: []const u8 = switch (li.harness) {
                            .claude => ".claude",
                            .codex => ".codex",
                            .grok => ".grok",
                            .pi_vendor, .pi_local => ".pi",
                            .antigravity => ".gemini",
                        };
                        for (def_masks) |m| {
                            const tail = std.fs.path.basename(m.path);
                            if (std.mem.eql(u8, tail, keep_rel)) {
                                try always_rw.append(a, m.path);
                                continue;
                            }
                            if (std.Io.Dir.cwd().statFile(self.io, m.path, .{})) |_| {
                                try masks.append(a, m);
                            } else |_| {
                                if (std.Io.Dir.cwd().openDir(self.io, m.path, .{})) |dval| {
                                    var d = dval;
                                    d.close(self.io);
                                    try masks.append(a, m);
                                } else |_| {}
                            }
                        }
                    }
                    {
                        var auth_cands: [3]?[]const u8 = .{ self.hub_home.auth_path, null, null };
                        const auth_real = std.Io.Dir.cwd().realPathFileAlloc(self.io, self.hub_home.auth_path, a) catch null;
                        if (auth_real) |ar| {
                            if (!std.mem.eql(u8, ar, self.hub_home.auth_path)) auth_cands[1] = ar;
                        }
                        auth_cands[2] = std.fmt.allocPrint(a, "{s}.tmp", .{self.hub_home.auth_path}) catch null;
                        for (auth_cands) |maybe_ap| {
                            const ap = maybe_ap orelse continue;
                            if (!s_spec.is_clean_abs(ap)) continue;
                            if (std.Io.Dir.cwd().statFile(self.io, ap, .{})) |_| {
                                try masks.append(a, .{ .path = ap, .kind = .mask_file });
                            } else |_| {}
                        }
                    }

                    var env_set: std.ArrayList(s_spec.EnvVar) = .empty;
                    for (s_spec.default_env_allow_keys) |ek| {
                        if (std.mem.eql(u8, ek, "PATH")) {
                            try env_set.append(a, .{ .key = "PATH", .value = sleeve_path });
                        } else if (self.env.get(ek)) |ev| {
                            try env_set.append(a, .{ .key = ek, .value = ev });
                        }
                    }
                    if (host_home) |hh| {
                        try env_set.append(a, .{ .key = "HOME", .value = hh });
                    }
                    for ([_][]const u8{ "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS", "XDG_DATA_HOME" }) |ek| {
                        if (self.env.get(ek)) |ev| {
                            try env_set.append(a, .{ .key = ek, .value = ev });
                        }
                    }
                    try env_set.appendSlice(a, &.{
                        .{ .key = "TMPDIR", .value = sleeve_tmp },
                        .{ .key = "TEMP", .value = sleeve_tmp },
                        .{ .key = "TMP", .value = sleeve_tmp },
                        .{ .key = "XDG_CACHE_HOME", .value = xdg_cache },
                        .{ .key = "XDG_CONFIG_HOME", .value = xdg_config },
                        .{ .key = "ZIG_GLOBAL_CACHE_DIR", .value = zig_cache },
                        .{ .key = "CARGO_HOME", .value = cargo_home },
                        .{ .key = "GOPATH", .value = go_path },
                        .{ .key = "GOCACHE", .value = go_cache },
                        .{ .key = "GOMODCACHE", .value = go_mod_cache },
                        .{ .key = "GOTMPDIR", .value = sleeve_tmp },
                        .{ .key = "GOENV", .value = go_env_file },
                        .{ .key = "PUB_CACHE", .value = pub_cache },
                        .{ .key = "PROTECTORATE_SLEEVE", .value = li.sleeve_id },
                        .{ .key = "PROTECTORATE_WORKSPACE", .value = sl_path },
                        .{ .key = "PROTECTORATE_ENVOY", .value = "envoy" },
                        .{ .key = "PROTECTORATE_GUIDES", .value = guides_path },
                        .{ .key = "PROTECTORATE_URL", .value = hub_url },
                        .{ .key = "PROTECTORATE_JOB_ID", .value = process_tag },
                        .{ .key = "PROTECTORATE_TOKEN", .value = sleeve_token },
                    });
                    if (rustup_home) |rh| try env_set.append(a, .{ .key = "RUSTUP_HOME", .value = rh });
                    if (cargo_target) |ct| try env_set.append(a, .{ .key = "CARGO_TARGET_DIR", .value = ct });
                    if (parent_id) |pid| try env_set.append(a, .{ .key = "PROTECTORATE_PARENT", .value = pid });
                    if (claude_effort) |level| try env_set.append(a, .{ .key = "CLAUDE_CODE_EFFORT_LEVEL", .value = level });
                    if (memory_env) |value| try env_set.append(a, .{ .key = "PROTECTORATE_MEMORY_MAX", .value = value });

                    sb_spec = .{
                        .workspace = sl_path,
                        .readonly = (sl_layout == .readonly),
                        .host_home = null,
                        .runtime_dir = sleeve_tmp,
                        .git_mounts = git_mounts,
                        .always_rw = always_rw.items,
                        .masks = masks.items,
                        .env_set = env_set.items,
                    };
                }
            }
        }

        const dh = try self.gpa.create(DriverHandle);
        errdefer self.gpa.destroy(dh);
        const sid_dup = try self.gpa.dupe(u8, li.sleeve_id);
        errdefer self.gpa.free(sid_dup);
        const sname_dup = try self.gpa.dupe(u8, sl_name);
        errdefer self.gpa.free(sname_dup);
        const pname_dup: ?[]const u8 = if (parent_name) |pn| try self.gpa.dupe(u8, pn) else null;
        errdefer if (pname_dup) |pn| self.gpa.free(pn);

        const raw_brief: ?[]const u8 = if (li.g > 1 and resume_id == null)
            brief.read_brief(a, self.io, self.hub_home.briefs_path, li.sleeve_id)
        else
            null;
        const brief_dup: ?[]const u8 = if (raw_brief) |rb| blk_b: {
            const trimmed_b = std.mem.trim(u8, rb, " \t\r\n");
            if (trimmed_b.len == 0) break :blk_b null;
            break :blk_b try self.gpa.dupe(u8, clip_utf8(trimmed_b, 8192));
        } else null;
        errdefer if (brief_dup) |bd| self.gpa.free(bd);

        const include_env_context = !is_envoy and resume_id == null;
        dh.* = .{
            .g = li.g,
            .sleeve_id = sid_dup,
            .sleeve_name = sname_dup,
            .parent_name = pname_dup,
            .brief_text = brief_dup,
            .readonly = (sl_layout == .readonly),
            .rt = self,
            .harness = li.harness,
            .sess = undefined,
            .guard = guard,
            .memory_max_bytes = applied_limit,
            .oom_notice_pending = oom_notice_pending,
            .include_env_context = include_env_context,
            .startup_context_pending = .init(include_env_context or (!is_envoy and oom_notice_pending) or brief_dup != null),
        };
        guard = .{};
        errdefer dh.guard.deinit();

        const sess_id = try std.fmt.allocPrint(a, "{s}-{d}", .{ li.sleeve_id, li.g });
        const mod_opt: ?[]const u8 = if (li.model_name.len > 0) li.model_name else null;
        const prov_opt: ?[]const u8 = if (li.provider.len > 0) li.provider else null;
        const extra_args: []const []const u8 = if (li.harness == .pi_local or li.harness == .pi_vendor) blk_ea: {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            const stored = self.sleeve_extra_args.get(li.sleeve_id) orelse break :blk_ea &.{};
            const duped = try a.alloc([]const u8, stored.len);
            for (stored, 0..) |arg, idx| {
                duped[idx] = try a.dupe(u8, arg);
            }
            break :blk_ea duped;
        } else blk_ea: {
            self.meta_mu.lockUncancelable(self.io);
            if (self.sleeve_extra_args.fetchRemove(li.sleeve_id)) |kv| {
                self.gpa.free(kv.key);
                free_string_slice(self.gpa, kv.value);
                self.save_sleeve_meta_locked() catch |err| {
                    self.sleeve_meta_dirty = true;
                    std.log.warn("sleeve-meta save failed: {s}", .{@errorName(err)});
                };
            }
            self.meta_mu.unlock(self.io);
            break :blk_ea &.{};
        };

        dh.sess = try d_session.Session.spawn(self.gpa, self.io, .{
            .harness = p_harness,
            .g = li.g,
            .program = prog,
            .cwd = sl_path,
            .model = mod_opt,
            .provider = prov_opt,
            .effort = effort,
            .resume_id = resume_id,
            .session_id = sess_id,
            .extra_args = extra_args,
            .sandbox_mode = guard_mode,
            .guard_exe = guard_exe,
            .sandbox = sb_spec,
            .cgroup_path = cgroup_path,
            .environ_map = &child_env,
            .on_event = on_driver_event,
            .on_exit = on_driver_exit,
            .ctx = dh,
        });
        if (cgroup_path != null) {
            dh.guard.attach_sleeve(dh.sess.child_id());
        } else {
            dh.guard.attach_with_io(self.io, dh.sess.child_id());
        }

        return dh;
    }

    fn get_driver(self: *Runtime, sleeve_id: []const u8) ?*DriverHandle {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        const dh = self.sessions.get(sleeve_id) orelse return null;
        dh.users += 1;
        return dh;
    }

    fn release_driver(self: *Runtime, dh: *DriverHandle) void {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        tiger.assert(dh.users > 0);
        dh.users -= 1;
        if (dh.users == 0) self.driver_users_cond.broadcast(self.io);
    }

    fn inc_count_locked(self: *Runtime, map: *std.StringHashMapUnmanaged(u32), sleeve_id: []const u8) ![]const u8 {
        if (map.getEntry(sleeve_id)) |entry| {
            entry.value_ptr.* += 1;
            return entry.key_ptr.*;
        }
        const k = try self.gpa.dupe(u8, sleeve_id);
        errdefer self.gpa.free(k);
        try map.put(self.gpa, k, 1);
        return k;
    }

    fn dec_count_locked(self: *Runtime, map: *std.StringHashMapUnmanaged(u32), sleeve_id: []const u8) void {
        const cnt = map.getPtr(sleeve_id) orelse return;
        tiger.assert(cnt.* > 0);
        if (cnt.* <= 1) {
            if (map.fetchRemove(sleeve_id)) |kv| {
                self.gpa.free(kv.key);
            }
        } else {
            cnt.* -= 1;
        }
    }

    fn stop_driver_for(self: *Runtime, sleeve_id: []const u8) void {
        _ = self.stop_driver_generation(sleeve_id, null, null);
    }

    fn request_stop_driver_fallback_locked(self: *Runtime, sleeve_id: []const u8, g: u64) void {
        if (self.sessions.get(sleeve_id)) |dh| {
            if (dh.g == g) dh.sess.request_stop();
        }
    }

    fn spawn_stop_driver_async(self: *Runtime, sleeve_id: []const u8, g: u64, report: DriverExit) void {
        if (!self.enter_worker()) {
            self.meta_mu.lockUncancelable(self.io);
            self.request_stop_driver_fallback_locked(sleeve_id, g);
            self.meta_mu.unlock(self.io);
            return;
        }
        const Arg = struct {
            rt: *Runtime,
            sleeve_id: []u8,
            g: u64,
            report: DriverExit,
            tearing_key: []const u8,
        };
        const sid_dup = self.gpa.dupe(u8, sleeve_id) catch {
            self.meta_mu.lockUncancelable(self.io);
            self.request_stop_driver_fallback_locked(sleeve_id, g);
            self.meta_mu.unlock(self.io);
            self.exit_worker();
            return;
        };
        const arg = self.gpa.create(Arg) catch {
            self.gpa.free(sid_dup);
            self.meta_mu.lockUncancelable(self.io);
            self.request_stop_driver_fallback_locked(sleeve_id, g);
            self.meta_mu.unlock(self.io);
            self.exit_worker();
            return;
        };
        var inc_ok = true;
        var tearing_key: []const u8 = "";
        {
            self.meta_mu.lockUncancelable(self.io);
            if (self.inc_count_locked(&self.driver_tearing_down, sleeve_id)) |tk| {
                tearing_key = tk;
            } else |err| {
                std.log.warn("driver_tearing_down tracking OOM for async stop {s}: {s}", .{ sleeve_id, @errorName(err) });
                self.request_stop_driver_fallback_locked(sleeve_id, g);
                inc_ok = false;
            }
            self.meta_mu.unlock(self.io);
        }
        if (!inc_ok) {
            self.gpa.free(sid_dup);
            self.gpa.destroy(arg);
            self.exit_worker();
            return;
        }
        arg.* = .{
            .rt = self,
            .sleeve_id = sid_dup,
            .g = g,
            .report = report,
            .tearing_key = tearing_key,
        };
        const t = std.Thread.spawn(.{}, struct {
            fn run(a_ptr: *Arg) void {
                const rt = a_ptr.rt;
                const sid = a_ptr.sleeve_id;
                const gen = a_ptr.g;
                const rep = a_ptr.report;
                const tkey = a_ptr.tearing_key;
                rt.gpa.destroy(a_ptr);
                defer {
                    rt.meta_mu.lockUncancelable(rt.io);
                    rt.dec_count_locked(&rt.driver_tearing_down, tkey);
                    rt.meta_mu.unlock(rt.io);
                    rt.gpa.free(sid);
                    rt.exit_worker();
                }
                _ = rt.stop_driver_generation(sid, gen, rep);
            }
        }.run, .{arg}) catch |err| {
            std.log.warn("async stop thread spawn failed for {s}: {s}", .{ sleeve_id, @errorName(err) });
            self.meta_mu.lockUncancelable(self.io);
            self.dec_count_locked(&self.driver_tearing_down, tearing_key);
            self.request_stop_driver_fallback_locked(sleeve_id, g);
            self.meta_mu.unlock(self.io);
            self.gpa.free(sid_dup);
            self.gpa.destroy(arg);
            self.exit_worker();
            return;
        };
        t.detach();
    }

    fn stop_driver_generation(self: *Runtime, sleeve_id: []const u8, expected_g: ?u64, report: ?DriverExit) bool {
        const info = blk: {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            const dh = self.sessions.get(sleeve_id) orelse return false;
            if (expected_g) |g| if (dh.g != g) return false;
            const tearing_key: ?[]const u8 = self.inc_count_locked(&self.driver_tearing_down, sleeve_id) catch |err| key_blk: {
                std.log.warn("driver_tearing_down tracking OOM for {s}: {s}", .{ sleeve_id, @errorName(err) });
                break :key_blk null;
            };
            const removed = self.sessions.remove(sleeve_id);
            tiger.assert(removed);
            dh.turn_had_tool_call = false;
            dh.retry_epoch +%= 1;
            break :blk .{ .dh = dh, .tearing_key = tearing_key };
        };
        defer if (info.tearing_key) |tk| {
            self.meta_mu.lockUncancelable(self.io);
            self.dec_count_locked(&self.driver_tearing_down, tk);
            self.meta_mu.unlock(self.io);
        };
        self.destroy_driver(info.dh, report);
        return true;
    }

    fn destroy_driver(self: *Runtime, dh: *DriverHandle, report: ?DriverExit) void {
        dh.sess.request_stop();
        _ = dh.guard.fence_and_confirm(self.io, 500);
        self.meta_mu.lockUncancelable(self.io);
        dh.turn_had_tool_call = false;
        dh.retry_epoch +%= 1;
        while (dh.users > 0) self.driver_users_cond.waitUncancelable(self.io, &self.meta_mu);
        self.meta_mu.unlock(self.io);
        dh.sess.kill_and_destroy();
        if (report) |fallback| {
            if (!self.stopping.load(.acquire)) {
                const observed = dh.driver_exit() orelse fallback;
                const requested = fallback.requested or observed.requested;
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                self.complete_driver_exit(arena.allocator(), dh.sleeve_id, dh.g, observed.cause, requested) catch |err| {
                    std.log.warn("reporting exit for {s} generation {d}: {s}", .{ dh.sleeve_id, dh.g, @errorName(err) });
                };
                if (observed.cause == .oom and !requested) self.record_sleeve_oom(dh);
            }
        }
        dh.guard.deinit();
        if (dh.active_request_id) |ar| self.gpa.free(ar);
        if (dh.active_prompt_text) |ap| self.gpa.free(ap);
        if (dh.retried_request_id) |rr| self.gpa.free(rr);
        if (dh.brief_text) |bt| self.gpa.free(bt);
        if (dh.parent_name) |pn| self.gpa.free(pn);
        self.gpa.free(dh.sleeve_name);
        self.gpa.free(dh.sleeve_id);
        self.gpa.destroy(dh);
    }

    fn on_driver_event(ctx: ?*anyopaque, ev: d_proto.DriverEvent) void {
        const dh: *DriverHandle = @ptrCast(@alignCast(ctx orelse return));
        const self = dh.rt;

        switch (ev.entry) {
            .session_info => |si| {
                if (si.context_window) |cw| {
                    if (cw > 0) dh.context_window.store(cw, .release);
                }
                const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                    .session_info = .{
                        .harness = map_proto_harness(si.harness),
                        .mode = .headless,
                        .native_id = si.native_id,
                        .model = si.model,
                        .provider = si.provider,
                        .effort = si.effort,
                        .effort_notice = si.effort_notice,
                    },
                }) catch null;
                self.commit(.{ .session_bound = .{
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .native_id = si.native_id,
                } }) catch {};
                if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
            },
            .prompt_ack => |pa| {
                self.commit(.{ .prompt_acked = .{
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .request_id = pa.request_id,
                    .confirmed = (pa.ack == .confirmed),
                    .detail = pa.detail,
                } }) catch {};
            },
            .turn_started => |ts| {
                {
                    self.meta_mu.lockUncancelable(self.io);
                    dh.turn_had_tool_call = false;
                    dh.retry_epoch +%= 1;
                    self.meta_mu.unlock(self.io);
                }
                dh.turn_id += 1;
                dh.turn_status = null;
                self.commit(.{ .turn_started = .{
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .request_id = ts.request_id,
                } }) catch {};
                dh.last_heartbeat_ms.store(ev.time_ms, .release);
                const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                    .turn_started = .{ .request_id = ts.request_id },
                }) catch null;
                if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
            },
            .assistant_text => |at| {
                const entry: schema.Entry = .{
                    .assistant_text = .{
                        .id = at.id,
                        .text = at.text,
                        .delta = at.delta,
                    },
                };
                if (at.delta) {
                    // Stream deltas live at the seq of the closing non-delta block without writing
                    // thousands of single-token fragments to disk.
                    if (self.transcripts.peek_seq(dh.sleeve_id)) |seq| {
                        self.stream_hub.publish_raw(.{ .entry = .{
                            .seq = 0,
                            .sleeve_id = dh.sleeve_id,
                            .entry = .{
                                .seq = seq,
                                .g = dh.g,
                                .turn = dh.turn_id,
                                .at_ms = .{ .ms = ev.time_ms },
                                .entry = entry,
                            },
                        } });
                    } else |_| {}
                } else {
                    if (model.DeclaredStatus.parse_from_text(at.text)) |ds| {
                        dh.turn_status = ds;
                    }
                    const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, entry) catch null;
                    if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
                }
            },
            .reasoning => |rs| {
                const entry: schema.Entry = .{
                    .reasoning = .{ .id = rs.id, .text = rs.text, .delta = rs.delta },
                };
                if (rs.delta) {
                    if (self.transcripts.peek_seq(dh.sleeve_id)) |seq| {
                        self.stream_hub.publish_raw(.{ .entry = .{
                            .seq = 0,
                            .sleeve_id = dh.sleeve_id,
                            .entry = .{
                                .seq = seq,
                                .g = dh.g,
                                .turn = dh.turn_id,
                                .at_ms = .{ .ms = ev.time_ms },
                                .entry = entry,
                            },
                        } });
                    } else |_| {}
                } else {
                    const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, entry) catch null;
                    if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
                }
            },
            .tool_call => |tc| {
                {
                    self.meta_mu.lockUncancelable(self.io);
                    dh.turn_had_tool_call = true;
                    self.meta_mu.unlock(self.io);
                }
                var input_arena = std.heap.ArenaAllocator.init(self.gpa);
                defer input_arena.deinit();
                dh.unknown_tool_calls += 1;
                const unknown_sig = std.fmt.allocPrint(input_arena.allocator(), "unknown:{d}", .{dh.unknown_tool_calls}) catch return;
                self.commit(.{ .tool_activity = .{
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .tool_sig = tc.signature orelse unknown_sig,
                } }) catch {};
                dh.last_heartbeat_ms.store(ev.time_ms, .release);
                const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                    .tool_call = .{
                        .id = tc.id,
                        .tool = map_tool_kind(tc.tool),
                        .name = tc.name,
                        .summary = tc.summary,
                        .input = .{ .val = if (tc.input_json) |raw| (std.json.parseFromSliceLeaky(std.json.Value, input_arena.allocator(), raw, .{}) catch .null) else .null },
                        .truncated = tc.truncated,
                    },
                }) catch null;
                if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
            },
            .tool_result => |tr| {
                const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                    .tool_result = .{
                        .id = tr.id,
                        .status = switch (tr.status) {
                            .completed => .completed,
                            .failed => .failed,
                            .declined => .declined,
                            .cancelled => .cancelled,
                        },
                        .output = tr.output,
                        .truncated = tr.truncated,
                        .duration_ms = tr.duration_ms,
                    },
                }) catch null;
                if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
            },
            .turn_settled => |ts| {
                if (dh.interrupt_exit.load(.acquire) or dh.driver_exit() != null) return;
                var retry_req_id: ?[]u8 = null;
                var retry_prompt: ?[]u8 = null;
                var expected_epoch: u64 = 0;
                {
                    self.meta_mu.lockUncancelable(self.io);
                    defer self.meta_mu.unlock(self.io);
                    const is_transient = ts.stop == .@"error" and dh.last_error_class == .transient and !dh.turn_had_tool_call;
                    expected_epoch = dh.retry_epoch;
                    dh.last_error_class = .other;
                    dh.turn_had_tool_call = false;
                    if (is_transient and !self.stopping.load(.acquire) and !dh.interrupt_exit.load(.acquire)) {
                        if (dh.active_request_id) |rid| {
                            if (dh.active_prompt_text) |ptxt| {
                                const already_retried = if (dh.retried_request_id) |rr| std.mem.eql(u8, rr, rid) else false;
                                if (!already_retried and ptxt.len <= 64 * 1024) {
                                    const rid_dup = self.gpa.dupe(u8, rid) catch null;
                                    const ptxt_dup = if (rid_dup != null) (self.gpa.dupe(u8, ptxt) catch null) else null;
                                    const rmark_dup = if (ptxt_dup != null) (self.gpa.dupe(u8, rid) catch null) else null;
                                    if (rid_dup != null and ptxt_dup != null and rmark_dup != null) {
                                        if (dh.retried_request_id) |old| self.gpa.free(old);
                                        dh.retried_request_id = rmark_dup;
                                        retry_req_id = rid_dup;
                                        retry_prompt = ptxt_dup;
                                    } else {
                                        if (rid_dup) |x| self.gpa.free(x);
                                        if (ptxt_dup) |x| self.gpa.free(x);
                                        if (rmark_dup) |x| self.gpa.free(x);
                                    }
                                }
                            }
                        }
                    }
                }
                if (retry_req_id != null and retry_prompt != null) {
                    if (self.spawn_transient_retry(dh.sleeve_id, dh.g, expected_epoch, retry_req_id.?, retry_prompt.?)) {
                        const msg_txt = "transient upstream error; retrying turn once after 5s backoff";
                        self.record_hub_event(.sleeve, "driver", dh.sleeve_id, msg_txt, .warn);
                        const ce_note = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                            .notice = .{ .level = .warn, .code = "transient_retry", .text = msg_txt },
                        }) catch null;
                        if (ce_note) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
                        return;
                    }
                    self.gpa.free(retry_req_id.?);
                    self.gpa.free(retry_prompt.?);
                }
                const handoff: ?model.ExitCause = blk: {
                    if (ts.stop == .@"error") {
                        const cause = dh.quota_exit_cause.load(.acquire);
                        if (cause != no_driver_exit) break :blk @fromBackingInt(@intCast(cause));
                    }
                    dh.quota_exit_cause.store(no_driver_exit, .release);
                    break :blk null;
                };
                const end_m: model.TurnEnd = switch (ts.stop) {
                    .end_turn => .end_turn,
                    .cancelled => .cancelled,
                    .@"error" => .@"error",
                    .max_turns => .max_turns,
                    .other => .other,
                };
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                const pending: ?event.ClassifiedExit = if (handoff) |cause| .{
                    .cause = cause,
                    .selection = self.rank_guardrail_targets(arena.allocator(), dh.sleeve_id, dh.g) catch
                        event.QuotaSelection{ .reason = "quota selection unavailable" },
                } else null;
                const declared_status = dh.turn_status;
                dh.turn_status = null;
                dh.last_heartbeat_ms.store(ev.time_ms, .release);
                const turn_status_schema: ?schema.TurnStatus = if (declared_status) |ds| .{
                    .turn = dh.turn_id,
                    .state = switch (ds) {
                        .done => .done,
                        .continuing => .continuing,
                        .blocked => .blocked,
                    },
                } else null;
                // Record turn_settled in the transcript before commit so any auto-delivered
                // next turn (`--until-done` or queued mail) always lands strictly after it.
                const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                    .turn_settled = .{
                        .stop = switch (ts.stop) {
                            .end_turn => .end_turn,
                            .cancelled => .cancelled,
                            .@"error" => .@"error",
                            .max_turns => .max_turns,
                            .other => .other,
                        },
                        .native_stop = ts.native_stop,
                        .usage = .{
                            .input = ts.usage.input,
                            .output = ts.usage.output,
                            .cache_read = ts.usage.cache_read,
                            .cache_write = ts.usage.cache_write,
                            .cost_usd = ts.usage.cost_usd,
                            .context_tokens = ts.usage.context_tokens,
                            .context_window = ts.usage.context_window,
                        },
                        .duration_ms = ts.duration_ms,
                        .status = turn_status_schema,
                    },
                }) catch null;
                if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });

                self.commit(.{ .turn_settled = .{
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .turn_end = end_m,
                    .declared_status = declared_status,
                    .context_tokens = ts.usage.context_tokens orelse 0,
                    .context_window = ts.usage.context_window orelse 0,
                    .quota_handoff = pending,
                } }) catch |err| {
                    std.log.warn("settling turn for {s}: {s}", .{ dh.sleeve_id, @errorName(err) });
                    return;
                };
                if (dh.harness == .pi_local and ts.usage.output > 0) {
                    if (ts.duration_ms) |dur_ms| {
                        if (dur_ms > 0) {
                            const tps_x10 = (ts.usage.output *| 10_000) / dur_ms;
                            if (tps_x10 > 0) self.local_tok_per_sec_x10.store(tps_x10, .release);
                        }
                    }
                }
                if (handoff) |cause| dh.publish_exit(.{ .cause = cause });
            },
            .approval_request => |ar| {
                self.commit(.{ .approval_requested = .{
                    .approval_id = ar.id,
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .kind = .tool,
                    .title = ar.name,
                    .summary = ar.summary,
                } }) catch {};
            },
            .@"error" => |er| {
                {
                    self.meta_mu.lockUncancelable(self.io);
                    dh.last_error_class = er.kind;
                    self.meta_mu.unlock(self.io);
                }
                if (quota_exit_cause(er.kind)) |cause| dh.quota_exit_cause.store(@backingInt(cause), .release);
                const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                    .@"error" = .{
                        .kind = switch (er.kind) {
                            .auth => .auth,
                            .quota => .quota,
                            .rate_limit => .rate_limit,
                            .protocol => .protocol,
                            .crash => .crash,
                            .transient => .transient,
                            .other => .other,
                        },
                        .text = er.text,
                    },
                }) catch null;
                if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
            },
            .compaction => |cp| {
                self.commit(.{ .compacted = .{
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .tokens_after = cp.tokens_after orelse 0,
                } }) catch {};
                const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, ev.time_ms, .{
                    .compaction = .{
                        .trigger = cp.trigger,
                        .tokens_before = cp.tokens_before,
                        .tokens_after = cp.tokens_after,
                        .summary = cp.summary,
                    },
                }) catch null;
                if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
            },
            else => {},
        }
    }

    fn on_driver_exit(ctx: ?*anyopaque, g: u64, exit_code: ?u8, stderr_tail: []const u8) void {
        const dh: *DriverHandle = @ptrCast(@alignCast(ctx orelse return));
        tiger.assert(g == dh.g);
        const self = dh.rt;
        const at_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const pending = dh.driver_exit();
        const exit = pending orelse self.classify_driver_exit(dh, exit_code, stderr_tail);
        if (self.stopping.load(.acquire)) {
            dh.publish_exit(exit);
            return;
        }
        if (pending == null and !exit.requested) {
            switch (exit.cause) {
                .quota_exhausted, .auth_error, .oom => self.commit(.{ .exit_classified = .{
                    .sleeve_id = dh.sleeve_id,
                    .g = dh.g,
                    .cause = exit.cause,
                } }) catch |err| std.log.warn("classifying exit for {s}: {s}", .{ dh.sleeve_id, @errorName(err) }),
                else => {},
            }
        }
        if (exit.requested) {
            self.commit(.{ .turn_settled = .{
                .sleeve_id = dh.sleeve_id,
                .g = dh.g,
                .turn_end = .cancelled,
                .context_tokens = 0,
                .context_window = 0,
            } }) catch {};
            const settled = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, at_ms, .{
                .turn_settled = .{ .stop = .cancelled, .native_stop = "interrupted" },
            }) catch null;
            if (settled) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });
        }
        const ce = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, at_ms, .{
            .exited = .{
                .code = if (exit_code) |c| @intCast(c) else null,
                .requested = exit.requested,
                .stderr_tail = stderr_tail,
            },
        }) catch null;
        if (ce) |c| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = c } });

        dh.publish_exit(exit);
    }

    fn classify_driver_exit(self: *Runtime, dh: *const DriverHandle, exit_code: ?u8, stderr_tail: []const u8) DriverExit {
        const requested = dh.interrupt_exit.load(.acquire);
        const quota_cause = dh.quota_exit_cause.load(.acquire);
        var cause: model.ExitCause = if (quota_cause != no_driver_exit)
            @fromBackingInt(@intCast(quota_cause))
        else if (exit_code == 0)
            .clean
        else
            quota_exit_cause(d_proto.classify_error(stderr_tail)) orelse .crash;
        if (!requested and exit_code == 137 and dh.memory_max_bytes != null) {
            const killed = dh.guard.sleeve_oom_killed(self.io) catch |err| blk: {
                std.log.warn("read sleeve {s} memory.events after exit: {s}", .{ dh.sleeve_id, @errorName(err) });
                break :blk false;
            };
            if (killed) cause = .oom;
        }
        return .{ .cause = cause, .requested = requested };
    }

    fn record_sleeve_oom(self: *Runtime, dh: *const DriverHandle) void {
        var buf: [256]u8 = undefined;
        const notice = std.fmt.bufPrint(&buf, "Scope OOM at the {d} byte memory limit. Ask Envoy if you need more memory. The owner can raise sleeve_memory_max_overrides for this sleeve.", .{dh.memory_max_bytes.?}) catch unreachable;
        self.record_hub_event(.guardrail, "oom", dh.sleeve_id, notice, .warn);
        const at_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const entry = self.transcripts.append(dh.sleeve_id, dh.g, dh.turn_id, at_ms, .{
            .notice = .{ .level = .warn, .code = "oom", .text = notice },
        }) catch null;
        if (entry) |e| self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = dh.sleeve_id, .entry = e } });
    }

    fn spawn_transient_retry(self: *Runtime, sleeve_id: []const u8, g: u64, expected_epoch: u64, req_id: []u8, prompt_text: []u8) bool {
        if (!self.enter_worker()) return false;
        const Arg = struct { rt: *Runtime, sleeve_id: []u8, g: u64, expected_epoch: u64, req_id: []u8, prompt_text: []u8 };
        const arg = self.gpa.create(Arg) catch {
            self.exit_worker();
            return false;
        };
        const sid_dup = self.gpa.dupe(u8, sleeve_id) catch {
            self.gpa.destroy(arg);
            self.exit_worker();
            return false;
        };
        arg.* = .{
            .rt = self,
            .sleeve_id = sid_dup,
            .g = g,
            .expected_epoch = expected_epoch,
            .req_id = req_id,
            .prompt_text = prompt_text,
        };
        const t = std.Thread.spawn(.{}, struct {
            fn run(a_ptr: *Arg) void {
                defer {
                    const rt = a_ptr.rt;
                    rt.gpa.free(a_ptr.sleeve_id);
                    rt.gpa.free(a_ptr.req_id);
                    rt.gpa.free(a_ptr.prompt_text);
                    rt.gpa.destroy(a_ptr);
                    rt.exit_worker();
                }
                const rt = a_ptr.rt;
                var waited_ms: u32 = 0;
                while (waited_ms < 5_000) : (waited_ms += 200) {
                    if (rt.stopping.load(.acquire)) return;
                    rt.io.sleep(.fromMilliseconds(200), .awake) catch return;
                }
                if (rt.stopping.load(.acquire)) return;
                const dh = blk: {
                    rt.meta_mu.lockUncancelable(rt.io);
                    defer rt.meta_mu.unlock(rt.io);
                    const cur = rt.sessions.get(a_ptr.sleeve_id) orelse return;
                    if (cur.g != a_ptr.g or cur.driver_exit() != null or cur.interrupt_exit.load(.acquire)) return;
                    if (cur.retry_epoch != a_ptr.expected_epoch) return;
                    cur.users += 1;
                    break :blk cur;
                };
                defer rt.release_driver(dh);
                dh.sess.send_user(a_ptr.req_id, a_ptr.prompt_text, null) catch |err| {
                    rt.record_hub_event(.sleeve, "driver", a_ptr.sleeve_id, @errorName(err), .warn);
                    const still_current = blk: {
                        rt.meta_mu.lockUncancelable(rt.io);
                        defer rt.meta_mu.unlock(rt.io);
                        if (rt.stopping.load(.acquire)) break :blk false;
                        const cur = rt.sessions.get(a_ptr.sleeve_id) orelse break :blk false;
                        break :blk cur == dh and cur.g == a_ptr.g and cur.driver_exit() == null and !cur.interrupt_exit.load(.acquire);
                    };
                    if (!still_current) return;
                    const at_ms = std.Io.Clock.real.now(rt.io).toMilliseconds();
                    const ce = rt.transcripts.append(a_ptr.sleeve_id, a_ptr.g, dh.turn_id, at_ms, .{
                        .turn_settled = .{ .stop = .@"error", .native_stop = @errorName(err) },
                    }) catch null;
                    if (ce) |c| rt.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = a_ptr.sleeve_id, .entry = c } });
                    rt.commit(.{ .turn_settled = .{
                        .sleeve_id = a_ptr.sleeve_id,
                        .g = a_ptr.g,
                        .turn_end = .@"error",
                    } }) catch {};
                };
            }
        }.run, .{arg}) catch {
            self.gpa.free(sid_dup);
            self.gpa.destroy(arg);
            self.exit_worker();
            return false;
        };
        t.detach();
        return true;
    }

    fn reap_driver_exits(self: *Runtime) void {
        if (self.stopping.load(.acquire)) return;
        while (true) {
            if (self.stopping.load(.acquire)) return;
            const pending = blk: {
                self.meta_mu.lockUncancelable(self.io);
                defer self.meta_mu.unlock(self.io);
                var it = self.sessions.valueIterator();
                while (it.next()) |entry| {
                    const dh = entry.*;
                    if (dh.driver_exit()) |exit| {
                        const tearing_key = self.inc_count_locked(&self.driver_tearing_down, dh.sleeve_id) catch |err| {
                            std.log.warn("driver_tearing_down tracking OOM in reap for {s}: {s}", .{ dh.sleeve_id, @errorName(err) });
                            return;
                        };
                        const removed = self.sessions.remove(dh.sleeve_id);
                        tiger.assert(removed);
                        break :blk .{ .dh = dh, .exit = exit, .tearing_key = tearing_key };
                    }
                    dh.guard.drain_sleeve_after_exit(self.io);
                }
                return;
            };
            defer {
                self.meta_mu.lockUncancelable(self.io);
                self.dec_count_locked(&self.driver_tearing_down, pending.tearing_key);
                self.meta_mu.unlock(self.io);
            }
            self.destroy_driver(pending.dh, pending.exit);
        }
    }

    fn process_pty_restores(self: *Runtime) void {
        if (self.stopping.load(.acquire)) return;
        var ready: std.ArrayList([]u8) = .empty;
        defer {
            for (ready.items) |sid| self.gpa.free(sid);
            ready.deinit(self.gpa);
        }
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            var it = self.pty_lifecycle.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .restoring) continue;
                const sid = e.key_ptr.*;
                if (self.sessions.contains(sid) or
                    self.driver_launching.contains(sid) or
                    self.driver_tearing_down.contains(sid))
                {
                    continue;
                }
                const sid_dup = self.gpa.dupe(u8, sid) catch break;
                ready.append(self.gpa, sid_dup) catch {
                    self.gpa.free(sid_dup);
                    break;
                };
            }
        }
        for (ready.items) |sid| {
            if (self.stopping.load(.acquire)) return;
            _ = self.restore_headless_from_stored_handoff(sid) catch |err| {
                std.log.warn("pty deferred restore failed for {s}: {s}", .{ sid, @errorName(err) });
            };
        }
    }

    fn process_driver_handoffs(self: *Runtime) void {
        while (true) {
            const handoff = blk: {
                self.meta_mu.lockUncancelable(self.io);
                defer self.meta_mu.unlock(self.io);
                var it = self.sessions.valueIterator();
                while (it.next()) |entry| {
                    const dh = entry.*;
                    if (!dh.handoff_pending.load(.acquire)) continue;
                    const sid = self.gpa.dupe(u8, dh.sleeve_id) catch return;
                    dh.handoff_pending.store(false, .release);
                    break :blk .{ .sid = sid, .g = dh.g, .harness = dh.harness };
                }
                return;
            };
            defer self.gpa.free(handoff.sid);
            _ = self.commit_with_handoff_generation(.{ .resleeve_requested = .{
                .sleeve_id = handoff.sid,
                .harness = handoff.harness,
                .by = .system,
                .cause = .handoff,
            } }, handoff.g) catch {};
        }
    }

    fn dispatch_job_async(self: *Runtime, job_id: []const u8, node_id: []const u8) void {
        if (!self.enter_worker()) return;
        var spawned = false;
        defer if (!spawned) self.exit_worker();
        const Arg = struct { rt: *Runtime, job_id: []const u8, node_id: []const u8 };
        const arg = self.gpa.create(Arg) catch return;
        arg.* = .{
            .rt = self,
            .job_id = self.gpa.dupe(u8, job_id) catch {
                self.gpa.destroy(arg);
                return;
            },
            .node_id = self.gpa.dupe(u8, node_id) catch {
                self.gpa.free(arg.job_id);
                self.gpa.destroy(arg);
                return;
            },
        };
        const t = std.Thread.spawn(.{}, struct {
            fn run(a_ptr: *Arg) void {
                defer {
                    const rt = a_ptr.rt;
                    rt.gpa.free(a_ptr.job_id);
                    rt.gpa.free(a_ptr.node_id);
                    rt.gpa.destroy(a_ptr);
                    rt.exit_worker();
                }
                var arena_st = std.heap.ArenaAllocator.init(a_ptr.rt.gpa);
                defer arena_st.deinit();
                const arena = arena_st.allocator();

                var sj: msg.SubmitJob = undefined;
                var found = false;
                {
                    a_ptr.rt.meta_mu.lockUncancelable(a_ptr.rt.io);
                    if (a_ptr.rt.job_meta.get(a_ptr.job_id)) |jm| {
                        sj = .{
                            .job_id = try_dupe(arena, a_ptr.job_id),
                            .argv = dupe_str_slice(arena, jm.argv),
                            .cwd = if (jm.cwd) |c| try_dupe(arena, c) else null,
                            .artifacts = dupe_str_slice(arena, jm.decl_artifacts),
                            .timeout_secs = jm.timeout_secs,
                            .exclusive = jm.exclusive,
                            .slots = jm.slots,
                            .long_slots = jm.long_slots,
                            .mem_bytes = jm.mem_bytes,
                            .wait_ms = jm.wait_ms,
                            .lease_ttl_ms = jm.lease_ttl_ms,
                            .parent_epoch = jm.parent_epoch,
                        };
                        found = true;
                    }
                    a_ptr.rt.meta_mu.unlock(a_ptr.rt.io);
                }
                if (!found) {
                    a_ptr.rt.record_hub_event(.node, a_ptr.node_id, a_ptr.job_id, "job metadata missing after restart", .warn);
                    var should_abandon = false;
                    {
                        a_ptr.rt.state_mu.lockUncancelable(a_ptr.rt.io);
                        if (a_ptr.rt.core_state.jobs.get(a_ptr.job_id)) |j| {
                            should_abandon = !j.state.is_terminal();
                        }
                        a_ptr.rt.state_mu.unlock(a_ptr.rt.io);
                    }
                    if (should_abandon) {
                        a_ptr.rt.commit(.{ .job_abandoned = .{
                            .job_id = a_ptr.job_id,
                            .reason = "legacy job metadata unavailable after restart",
                        } }) catch {};
                    }
                    return;
                }

                const rep = a_ptr.rt.fleet_srv.submit_job(arena, a_ptr.node_id, sj) catch |err| {
                    a_ptr.rt.commit(.{ .job_failed = .{
                        .job_id = a_ptr.job_id,
                        .attempt = 1,
                        .err = @errorName(err),
                    } }) catch {};
                    return;
                };
                {
                    a_ptr.rt.meta_mu.lockUncancelable(a_ptr.rt.io);
                    if (a_ptr.rt.job_meta.getPtr(a_ptr.job_id)) |jm| {
                        jm.set_runtime_fields(a_ptr.rt.gpa, rep.boot_id, rep.epoch, rep.lease_id, rep.held_reason);
                    }
                    a_ptr.rt.meta_mu.unlock(a_ptr.rt.io);
                }
                a_ptr.rt.save_job_meta();
                a_ptr.rt.commit(.{ .job_submitted = .{
                    .job_id = a_ptr.job_id,
                    .node_id = a_ptr.node_id,
                    .attempt = 1,
                } }) catch {};
            }
        }.run, .{arg}) catch {
            self.gpa.free(arg.job_id);
            self.gpa.free(arg.node_id);
            self.gpa.destroy(arg);
            return;
        };
        spawned = true;
        t.detach();
    }

    fn verify_job_async(self: *Runtime, job_id: []const u8, node_id: []const u8) void {
        if (!self.enter_worker()) return;
        var spawned = false;
        defer if (!spawned) self.exit_worker();
        const Arg = struct { rt: *Runtime, job_id: []const u8, node_id: []const u8 };
        const arg = self.gpa.create(Arg) catch return;
        arg.* = .{
            .rt = self,
            .job_id = self.gpa.dupe(u8, job_id) catch {
                self.gpa.destroy(arg);
                return;
            },
            .node_id = self.gpa.dupe(u8, node_id) catch {
                self.gpa.free(arg.job_id);
                self.gpa.destroy(arg);
                return;
            },
        };
        const t = std.Thread.spawn(.{}, struct {
            fn run(a_ptr: *Arg) void {
                defer {
                    const rt = a_ptr.rt;
                    rt.gpa.free(a_ptr.job_id);
                    rt.gpa.free(a_ptr.node_id);
                    rt.gpa.destroy(a_ptr);
                    rt.exit_worker();
                }
                var arena_st = std.heap.ArenaAllocator.init(a_ptr.rt.gpa);
                defer arena_st.deinit();
                const arena = arena_st.allocator();
                const info = a_ptr.rt.fleet_srv.job_status(arena, a_ptr.node_id, a_ptr.job_id) catch return;
                switch (info.state) {
                    .succeeded, .failed, .cancelled, .interrupted => {
                        // Let poll_inflight_jobs collect logs and artifacts before committing terminal event.
                    },
                    .lost => {
                        a_ptr.rt.commit(.{ .job_verified = .{
                            .job_id = a_ptr.job_id,
                            .still_running = false,
                            .exit_code = null,
                        } }) catch {};
                    },
                    else => {
                        a_ptr.rt.commit(.{ .job_verified = .{
                            .job_id = a_ptr.job_id,
                            .still_running = true,
                        } }) catch {};
                    },
                }
            }
        }.run, .{arg}) catch {
            self.gpa.free(arg.job_id);
            self.gpa.free(arg.node_id);
            self.gpa.destroy(arg);
            return;
        };
        spawned = true;
        t.detach();
    }

    fn log_cancel_failure(self: *Runtime, job_id: []const u8, node_id: []const u8, err: anyerror) void {
        var buf: [256]u8 = undefined;
        const reason = std.fmt.bufPrint(&buf, "job cancel failed: {s}", .{@errorName(err)}) catch "job cancel failed";
        self.record_hub_event(.node, node_id, job_id, reason, .warn);
    }

    fn cancel_job_async(self: *Runtime, job_id: []const u8, node_id: []const u8, settle_on_error: bool) !void {
        if (!self.enter_worker()) return error.ShuttingDown;
        errdefer self.exit_worker();
        const Arg = struct { rt: *Runtime, job_id: []const u8, node_id: []const u8, settle_on_error: bool };
        const arg = try self.gpa.create(Arg);
        errdefer self.gpa.destroy(arg);
        const job_id_dup = try self.gpa.dupe(u8, job_id);
        errdefer self.gpa.free(job_id_dup);
        const node_id_dup = try self.gpa.dupe(u8, node_id);
        errdefer self.gpa.free(node_id_dup);
        arg.* = .{
            .rt = self,
            .job_id = job_id_dup,
            .node_id = node_id_dup,
            .settle_on_error = settle_on_error,
        };
        const t = try std.Thread.spawn(.{}, struct {
            fn run(a_ptr: *Arg) void {
                defer {
                    const rt = a_ptr.rt;
                    rt.gpa.free(a_ptr.job_id);
                    rt.gpa.free(a_ptr.node_id);
                    rt.gpa.destroy(a_ptr);
                    rt.exit_worker();
                }
                var arena_st = std.heap.ArenaAllocator.init(a_ptr.rt.gpa);
                defer arena_st.deinit();
                _ = a_ptr.rt.fleet_srv.cancel_job(arena_st.allocator(), a_ptr.node_id, a_ptr.job_id) catch |err| {
                    a_ptr.rt.log_cancel_failure(a_ptr.job_id, a_ptr.node_id, err);
                    if (a_ptr.settle_on_error) a_ptr.rt.commit(.{ .job_cancelled = .{ .job_id = a_ptr.job_id } }) catch {};
                    return;
                };
            }
        }.run, .{arg});
        t.detach();
    }

    /// Pulls up to `budget` bytes of a node job log from `start_off` (capped at `log_mirror_max`).
    fn fetch_log_mirror(
        self: *Runtime,
        arena: std.mem.Allocator,
        node_id: []const u8,
        job_id: []const u8,
        start_off: u64,
        budget: u64,
    ) !struct { data: []const u8, next_offset: u64 } {
        var data: std.ArrayList(u8) = .empty;
        var off: u64 = start_off;
        const limit: u64 = @min(log_mirror_max, start_off +| budget);
        while (off < limit) {
            const want: usize = @intCast(@min(@as(u64, limits.piece_max), limit - off));
            const res = try self.fleet_srv.fetch_log(arena, node_id, job_id, off, want);
            try data.appendSlice(arena, res.data);
            if (res.next_offset <= off) break;
            off = res.next_offset;
            if (res.data.len < want or res.eof) break;
        }
        return .{ .data = data.items, .next_offset = off };
    }

    fn poll_inflight_jobs(self: *Runtime) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        const Pair = struct { id: []const u8, node_id: []const u8, attempt: u32, state_at_ms: i64 };
        var pairs: std.ArrayList(Pair) = .empty;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            var jit = self.core_state.jobs.iterator();
            while (jit.next()) |je| {
                const j = je.value_ptr.*;
                if ((j.state == .running or j.state == .cancelling) and j.assigned_node != null) {
                    pairs.append(a, .{
                        .id = a.dupe(u8, j.id) catch continue,
                        .node_id = a.dupe(u8, j.assigned_node.?) catch continue,
                        .attempt = j.attempt,
                        .state_at_ms = j.state_at_ms,
                    }) catch continue;
                }
            }
        }

        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        for (pairs.items) |pr| {
            const info = self.fleet_srv.job_status(a, pr.node_id, pr.id) catch |err| {
                self.note_status_failure(a, pr.node_id, pr.id, err);
                continue;
            };
            {
                self.meta_mu.lockUncancelable(self.io);
                if (self.job_meta.getPtr(pr.id)) |jm| {
                    jm.status_failures = 0;
                    jm.set_runtime_fields(self.gpa, info.boot_id, info.epoch, info.lease_id, info.held_reason);
                }
                self.meta_mu.unlock(self.io);
            }
            const is_terminal = info.state == .succeeded or info.state == .failed or info.state == .cancelled or info.state == .interrupted or info.state == .lost;
            var cur_off: u64 = 0;
            var lp_opt: ?[]const u8 = null;
            {
                self.meta_mu.lockUncancelable(self.io);
                if (self.job_meta.getPtr(pr.id)) |jm| {
                    if (info.log_bytes < jm.log_bytes) jm.log_bytes = 0;
                    cur_off = jm.log_bytes;
                    lp_opt = a.dupe(u8, jm.log_path) catch null;
                }
                self.meta_mu.unlock(self.io);
            }
            if (info.log_bytes > cur_off and cur_off < log_mirror_max) {
                const budget: u64 = if (is_terminal) (log_mirror_max - cur_off) else log_mirror_poll_budget;
                if (self.fetch_log_mirror(a, pr.node_id, pr.id, cur_off, budget)) |lres| {
                    if (lp_opt) |lp| {
                        if (cur_off == 0 or lres.data.len > 0) {
                            var wrote_ok = false;
                            if (std.Io.Dir.cwd().createFile(self.io, lp, .{ .truncate = (cur_off == 0) })) |f_val| {
                                var f = f_val;
                                defer f.close(self.io);
                                if (f.writePositionalAll(self.io, lres.data, cur_off)) |_| {
                                    wrote_ok = true;
                                } else |_| {}
                            } else |_| {}
                            if (wrote_ok) {
                                self.meta_mu.lockUncancelable(self.io);
                                if (self.job_meta.getPtr(pr.id)) |jm| {
                                    jm.log_bytes = lres.next_offset;
                                }
                                self.meta_mu.unlock(self.io);
                            }
                        }
                    }
                } else |_| {}
            }

            if (is_terminal) {
                var arts_list: std.ArrayList(schema.JobArtifact) = .empty;
                var collection_ok = true;
                var collection_err: ?[]const u8 = null;
                for (info.artifacts) |ar| {
                    const declared = ar.size_bytes orelse {
                        collection_ok = false;
                        if (collection_err == null) collection_err = std.fmt.allocPrint(a, "artifact {s} has no declared size", .{ar.path}) catch null;
                        continue;
                    };
                    if (self.fleet_srv.fetch_artifact(a, pr.node_id, pr.id, ar.path, self.hub_home.artifacts_path, declared)) |verified| {
                        arts_list.append(a, .{
                            .path = verified.path,
                            .size_bytes = verified.size_bytes,
                            .sha256 = verified.sha256,
                        }) catch {};
                    } else |err| {
                        collection_ok = false;
                        if (collection_err == null) collection_err = switch (err) {
                            error.ArtifactTooLarge => std.fmt.allocPrint(
                                a,
                                "artifact {s} ({d} bytes) exceeds the {d} byte artifact cap",
                                .{ ar.path, declared, limits.artifact_max_bytes },
                            ) catch null,
                            else => std.fmt.allocPrint(a, "artifact {s} collection failed: {s}", .{ ar.path, @errorName(err) }) catch null,
                        };
                    }
                }
                var jm_log_bytes: u64 = 0;
                {
                    self.meta_mu.lockUncancelable(self.io);
                    if (self.job_meta.getPtr(pr.id)) |jm| {
                        jm.set_artifacts(self.gpa, arts_list.items);
                        jm.ended_at_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
                        jm_log_bytes = jm.log_bytes;
                    }
                    self.meta_mu.unlock(self.io);
                }
                self.save_job_meta();
                _ = self.fleet_srv.ack_job(a, pr.node_id, pr.id) catch {};
                if (arts_list.items.len > 0 or jm_log_bytes > 0) self.hub_home.prune_artifacts();
                if (info.state == .cancelled) {
                    self.commit(.{ .job_cancelled = .{ .job_id = pr.id } }) catch {};
                } else if (info.state == .interrupted) {
                    self.commit(.{ .job_interrupted = .{ .job_id = pr.id, .attempt = pr.attempt } }) catch {};
                } else if (info.state == .lost) {
                    if (self.current_pollable_job_attempt(pr.id)) |attempt| {
                        self.record_hub_event(.node, pr.node_id, pr.id, info.@"error" orelse "lost on node", .warn);
                        self.commit(.{ .job_lost = .{ .job_id = pr.id, .attempt = attempt } }) catch {};
                    }
                } else if (info.state == .succeeded and !collection_ok) {
                    self.commit(.{ .job_failed = .{ .job_id = pr.id, .attempt = pr.attempt, .err = collection_err orelse "artifact collection failed" } }) catch {};
                } else if (info.exit_code) |ec| {
                    self.commit(.{ .job_completed = .{ .job_id = pr.id, .attempt = pr.attempt, .exit_code = ec } }) catch {};
                } else {
                    self.commit(.{ .job_failed = .{ .job_id = pr.id, .attempt = pr.attempt, .err = info.@"error" orelse "failed" } }) catch {};
                }
            } else if (now_ms - pr.state_at_ms >= @divFloor(model.job_lease_ms, 2)) {
                self.commit(.{ .job_verified = .{
                    .job_id = pr.id,
                    .still_running = true,
                } }) catch {};
            }
        }
    }

    fn send_active_heartbeats(self: *Runtime) void {
        const Candidate = struct {
            sleeve_id: []const u8,
            g: u64,
            io_ms: i64,
        };
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        var cands: std.ArrayList(Candidate) = .empty;
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            var it = self.sessions.valueIterator();
            while (it.next()) |entry| {
                const dh = entry.*;
                if (dh.driver_exit() != null) continue;
                const io_ms = dh.sess.last_io_ms.load(.acquire);
                const hb_ms = dh.last_heartbeat_ms.load(.acquire);
                if (io_ms <= hb_ms or now_ms - hb_ms < activity_heartbeat_ms) continue;
                const sid = a.dupe(u8, dh.sleeve_id) catch continue;
                cands.append(a, .{ .sleeve_id = sid, .g = dh.g, .io_ms = io_ms }) catch continue;
            }
        }

        for (cands.items) |cand| {
            const committed = self.commit_with_handoff_generation(.{ .incarnation_activity = .{
                .sleeve_id = cand.sleeve_id,
                .g = cand.g,
            } }, null) catch false;
            self.meta_mu.lockUncancelable(self.io);
            if (self.sessions.get(cand.sleeve_id)) |dh| {
                if (dh.g == cand.g) {
                    const next_hb = if (committed) @max(now_ms, cand.io_ms) else cand.io_ms;
                    dh.last_heartbeat_ms.store(next_hb, .release);
                }
            }
            self.meta_mu.unlock(self.io);
        }
    }

    fn tick_loop(self: *Runtime) void {
        var ticks: u64 = 0;
        while (!self.stopping.load(.acquire)) {
            self.io.sleep(.fromMilliseconds(1_000), .awake) catch break;
            if (self.stopping.load(.acquire)) break;
            ticks += 1;
            self.reap_driver_exits();
            self.process_pty_restores();
            self.process_driver_handoffs();
            self.poll_inflight_jobs();
            if (ticks % 5 == 0) {
                self.poll_sleeve_devices();
            }
            if (ticks % 10 == 0) {
                self.flush_dirty_sidecars();
                self.send_active_heartbeats();
                self.commit(.{ .tick = .{} }) catch {};
            }
        }
    }

    fn job_attempt_for(self: *Runtime, job_id: []const u8) u32 {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        if (self.core_state.jobs.get(job_id)) |j| return j.attempt;
        return 1;
    }

    fn current_pollable_job_attempt(self: *Runtime, job_id: []const u8) ?u32 {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const j = self.core_state.jobs.get(job_id) orelse return null;
        if (j.state != .running and j.state != .cancelling) return null;
        return j.attempt;
    }

    /// A node that cannot answer a job's status (too large to encode, undecodable) would otherwise be retried forever.
    fn note_status_failure(self: *Runtime, arena: std.mem.Allocator, node_id: []const u8, job_id: []const u8, err: anyerror) void {
        switch (err) {
            error.NodeOffline, error.Timeout, error.Busy, error.RemoteBusy => return,
            error.RemoteNotFound => {
                const attempt = self.current_pollable_job_attempt(job_id) orelse return;
                self.record_hub_event(.node, node_id, job_id, "job unknown on node (node restarted or evicted)", .warn);
                self.commit(.{ .job_lost = .{ .job_id = job_id, .attempt = attempt } }) catch {};
                return;
            },
            else => {},
        }
        var failures: u8 = 0;
        self.meta_mu.lockUncancelable(self.io);
        if (self.job_meta.getPtr(job_id)) |jm| {
            jm.status_failures +|= 1;
            failures = jm.status_failures;
        }
        self.meta_mu.unlock(self.io);
        if (failures != status_failures_max) return;
        const attempt = self.job_attempt_for(job_id);
        const reason = std.fmt.allocPrint(arena, "job status unreadable: {s}", .{@errorName(err)}) catch "job status unreadable";
        self.record_hub_event(.node, node_id, job_id, reason, .warn);
        self.commit(.{ .job_failed = .{ .job_id = job_id, .attempt = attempt, .err = reason } }) catch {};
        self.cancel_job_async(job_id, node_id, false) catch |cancel_err| self.log_cancel_failure(job_id, node_id, cancel_err);
    }

    fn hook_allowed_peers(ctx: ?*anyopaque, arena: std.mem.Allocator) ?[]fleet.AllowedPeer {
        const self: *Runtime = @ptrCast(@alignCast(ctx orelse return null));
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);

        var out: std.ArrayList(fleet.AllowedPeer) = .empty;
        var it = self.core_state.nodes.iterator();
        while (it.next()) |e| {
            const n = e.value_ptr.*;
            if (n.approved and !n.removed) {
                out.append(arena, .{
                    .node_id = arena.dupe(u8, n.id) catch return null,
                    .name = arena.dupe(u8, n.name) catch return null,
                    .pub_key = n.pub_key,
                }) catch return null;
            }
        }
        return out.items;
    }

    fn hook_connected(ctx: ?*anyopaque, node_id: []const u8, hello: msg.Hello) void {
        const self: *Runtime = @ptrCast(@alignCast(ctx orelse return));
        self.store_telemetry(node_id, hello);
        const arch = if (hello.inventory) |inv| inv.arch else "unknown";
        self.commit(.{ .node_connected = .{
            .node_id = node_id,
            .arch = arch,
            .version = hello.node_version,
        } }) catch {};
    }

    fn hook_telemetry(ctx: ?*anyopaque, node_id: []const u8, hello: msg.Hello) void {
        const self: *Runtime = @ptrCast(@alignCast(ctx orelse return));
        self.store_telemetry(node_id, hello);
        const p: model.ProbeResult = switch (hello.presence.state) {
            .present => .present,
            .away => .away,
            .unknown => .unknown,
        };
        const changed = self.commit_with_handoff_generation(.{ .node_presence_updated = .{
            .node_id = node_id,
            .presence = p,
        } }, null) catch false;
        if (!changed) {
            var arena_st = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_st.deinit();
            if (self.view_node(arena_st.allocator(), node_id) catch null) |nv| {
                self.stream_hub.publish_raw(.{ .node = .{ .seq = 0, .node = nv } });
            }
        }
    }

    fn hook_disconnected(ctx: ?*anyopaque, node_id: []const u8, reason: []const u8) void {
        const self: *Runtime = @ptrCast(@alignCast(ctx orelse return));
        self.commit(.{ .node_disconnected = .{
            .node_id = node_id,
            .reason = reason,
        } }) catch {};
    }

    fn copy_inventory(ia: std.mem.Allocator, inv: msg.Inventory) !msg.Inventory {
        const tc = try ia.alloc(msg.Toolchain, inv.toolchains.len);
        for (inv.toolchains, 0..) |t, i| {
            tc[i] = .{
                .name = try ia.dupe(u8, t.name),
                .version = try ia.dupe(u8, t.version),
            };
        }
        const gpus = try ia.alloc(msg.Gpu, inv.gpus.len);
        for (inv.gpus, 0..) |g, i| {
            gpus[i] = .{
                .name = try ia.dupe(u8, g.name),
                .driver = try ia.dupe(u8, g.driver),
                .vram_bytes = g.vram_bytes,
                .util_pct = g.util_pct,
            };
        }
        const disks = try ia.alloc(msg.Disk, inv.disks.len);
        for (inv.disks, 0..) |d, i| {
            disks[i] = .{
                .mount = try ia.dupe(u8, d.mount),
                .size_bytes = d.size_bytes,
                .free_bytes = d.free_bytes,
            };
        }
        return .{
            .hostname = try ia.dupe(u8, inv.hostname),
            .os = try ia.dupe(u8, inv.os),
            .os_version = try ia.dupe(u8, inv.os_version),
            .arch = try ia.dupe(u8, inv.arch),
            .cpu_model = try ia.dupe(u8, inv.cpu_model),
            .cpu_count = inv.cpu_count,
            .ram_bytes = inv.ram_bytes,
            .gpus = gpus,
            .disks = disks,
            .toolchains = tc,
            .collected_at_ms = inv.collected_at_ms,
        };
    }

    fn store_telemetry(self: *Runtime, node_id: []const u8, hello: msg.Hello) void {
        var rebooted = false;
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);

            const key_dup = self.gpa.dupe(u8, node_id) catch return;
            const gop = self.node_tele.getOrPut(self.gpa, key_dup) catch {
                self.gpa.free(key_dup);
                return;
            };
            if (gop.found_existing) {
                self.gpa.free(key_dup);
            } else {
                gop.key_ptr.* = key_dup;
                gop.value_ptr.* = NodeTelemetry{};
            }
            var tel = gop.value_ptr.*;
            defer gop.value_ptr.* = tel;

            if (hello.inventory) |inv| {
                var next_arena = std.heap.ArenaAllocator.init(self.gpa);
                if (copy_inventory(next_arena.allocator(), inv)) |copied| {
                    var old_arena = tel.inv_arena.promote(self.gpa);
                    old_arena.deinit();
                    tel.inv_arena = next_arena.state;
                    tel.inventory = copied;
                } else |err| {
                    next_arena.deinit();
                    std.log.warn("node {s} inventory copy failed: {s}", .{ node_id, @errorName(err) });
                }
            }
            if (hello.sample) |smp| {
                tel.free_dynamic(self.gpa);
                var clean_smp = smp;
                clean_smp.lan_ip = null;
                clean_smp.listening_ports = &.{};
                tel.sample = clean_smp;
                if (smp.lan_ip) |ip| {
                    if (listening_ports.is_non_loopback_host(ip)) {
                        tel.lan_ip = self.gpa.dupe(u8, ip) catch null;
                    }
                }
                if (smp.listening_ports.len > 0) {
                    const cap = @min(smp.listening_ports.len, 48);
                    if (self.gpa.alloc(msg.ListeningPort, cap)) |dst| {
                        var filled: usize = 0;
                        for (smp.listening_ports[0..cap]) |lp| {
                            const bind_dup = self.gpa.dupe(u8, lp.bind) catch break;
                            const proc_dup = self.gpa.dupe(u8, lp.process) catch {
                                self.gpa.free(bind_dup);
                                break;
                            };
                            dst[filled] = .{ .port = lp.port, .bind = bind_dup, .process = proc_dup };
                            filled += 1;
                        }
                        if (filled == cap) {
                            tel.listening_ports = dst;
                        } else {
                            for (dst[0..filled]) |lp| {
                                self.gpa.free(lp.bind);
                                self.gpa.free(lp.process);
                            }
                            self.gpa.free(dst);
                        }
                    } else |_| {}
                }
            }
            var dyn = tel.dyn_arena.promote(self.gpa);
            const prev_boot_len = tel.boot_id.len;
            var prev_boot_buf: [128]u8 = undefined;
            if (prev_boot_len > 0 and prev_boot_len <= prev_boot_buf.len) {
                @memcpy(prev_boot_buf[0..prev_boot_len], tel.boot_id);
                if (hello.boot_id.len > 0 and !std.mem.eql(u8, prev_boot_buf[0..prev_boot_len], hello.boot_id)) {
                    rebooted = true;
                }
            }
            _ = dyn.reset(.{ .retain_with_limit = 64 * 1024 });
            const da = dyn.allocator();
            if (hello.boot_id.len > 0) {
                tel.boot_id = da.dupe(u8, hello.boot_id) catch "";
            } else if (prev_boot_len > 0 and prev_boot_len <= prev_boot_buf.len) {
                tel.boot_id = da.dupe(u8, prev_boot_buf[0..prev_boot_len]) catch "";
            } else {
                tel.boot_id = "";
            }
            tel.quarantined = if (hello.quarantined) |q| (da.dupe(u8, q) catch null) else null;
            tel.last_error = null;
            tel.pending_update = null;
            tel.presence = .{
                .state = hello.presence.state,
                .idle_secs = hello.presence.idle_secs,
                .locked = hello.presence.locked,
                .source = da.dupe(u8, hello.presence.source) catch "",
                .sampled_at_ms = hello.presence.sampled_at_ms,
            };
            tel.dyn_arena = dyn.state;
        }
        if (rebooted) {
            self.mark_reboot_lost_jobs(node_id, hello.boot_id);
        }
    }

    fn mark_reboot_lost_jobs(self: *Runtime, node_id: []const u8, new_boot_id: []const u8) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        const Cand = struct { job_id: []const u8, attempt: u32 };
        var cands: std.ArrayList(Cand) = .empty;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            var jit = self.core_state.jobs.iterator();
            while (jit.next()) |e| {
                const j = e.value_ptr.*;
                if (!j.state.is_in_flight()) continue;
                const an = j.assigned_node orelse continue;
                if (!std.mem.eql(u8, an, node_id)) continue;
                cands.append(a, .{
                    .job_id = a.dupe(u8, j.id) catch continue,
                    .attempt = j.attempt,
                }) catch continue;
            }
        }
        var lost: std.ArrayList(Cand) = .empty;
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            for (cands.items) |cand| {
                const jm = self.job_meta.get(cand.job_id) orelse continue;
                const jboot = jm.boot_id orelse continue;
                if (jboot.len > 0 and !std.mem.eql(u8, jboot, new_boot_id)) {
                    lost.append(a, cand) catch continue;
                }
            }
        }
        for (lost.items) |cand| {
            self.record_hub_event(.node, node_id, cand.job_id, "node rebooted (boot_id changed)", .warn);
            self.commit(.{ .job_lost = .{ .job_id = cand.job_id, .attempt = cand.attempt } }) catch {};
        }
    }

    pub fn resolve_node_id(self: *Runtime, arena: std.mem.Allocator, id_or_name: []const u8) ?[]const u8 {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        if (self.core_state.nodes.contains(id_or_name)) {
            return arena.dupe(u8, id_or_name) catch null;
        }
        var it = self.core_state.nodes.iterator();
        while (it.next()) |e| {
            const n = e.value_ptr.*;
            if (std.mem.eql(u8, n.name, id_or_name)) {
                return arena.dupe(u8, n.id) catch null;
            }
        }
        return null;
    }

    pub fn resolve_sleeve_id(self: *Runtime, arena: std.mem.Allocator, id_or_name: []const u8) ?[]const u8 {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        if (self.core_state.sleeves.contains(id_or_name)) {
            return arena.dupe(u8, id_or_name) catch null;
        }
        var fallback: ?[]const u8 = null;
        var it = self.core_state.sleeves.iterator();
        while (it.next()) |e| {
            const sl = e.value_ptr.*;
            if (std.mem.eql(u8, sl.name, id_or_name)) {
                if (sl.lifecycle != .removed) {
                    return arena.dupe(u8, sl.id) catch null;
                }
                if (fallback == null) fallback = sl.id;
            }
        }
        if (fallback) |fb| return arena.dupe(u8, fb) catch null;
        return null;
    }

    pub fn record_hub_event(
        self: *Runtime,
        kind: schema.EventKind,
        source: []const u8,
        target: ?[]const u8,
        text: []const u8,
        level: schema.Level,
    ) void {
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        self.record_hub_event_at(kind, source, target, text, level, now, true);
    }

    fn record_hub_event_at(
        self: *Runtime,
        kind: schema.EventKind,
        source: []const u8,
        target: ?[]const u8,
        text: []const u8,
        level: schema.Level,
        at_ms: i64,
        publish: bool,
    ) void {
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            const seq = self.next_hub_event_seq;
            self.next_hub_event_seq += 1;
            const e: schema.HubEvent = .{
                .seq = seq,
                .at_ms = .{ .ms = at_ms },
                .kind = kind,
                .source = self.gpa.dupe(u8, source) catch "",
                .target = if (target) |t| (self.gpa.dupe(u8, t) catch null) else null,
                .text = self.gpa.dupe(u8, text) catch "",
                .level = level,
            };
            if (self.hub_events.items.len >= 512) {
                const old = self.hub_events.orderedRemove(0);
                self.gpa.free(old.source);
                if (old.target) |t| self.gpa.free(t);
                self.gpa.free(old.text);
            }
            self.hub_events.append(self.gpa, e) catch {};
            if (publish) self.stream_hub.publish_raw(.{ .event = .{ .seq = 0, .event = e } });
        }
        if (publish and (level == .warn or level == .alarm)) {
            std.debug.print("hub [{s}] {s}/{s} {s}: {s}\n", .{ @tagName(level), @tagName(kind), source, target orelse "-", text });
        }
    }

    fn publish_event_updates(self: *Runtime, arena: std.mem.Allocator, ev: event.Event) void {
        switch (ev) {
            inline .sleeve_created, .provisioned, .provision_failed, .start_requested, .launched, .session_bound, .prompt_enqueued, .prompt_delivered, .turn_started, .turn_settled, .exit_classified, .stop_requested, .stopped, .resleeve_requested, .parked, .exited, .drop_queued, .withdraw_prompts => |s| {
                if (self.view_sleeve(arena, s.sleeve_id) catch null) |sv| {
                    self.stream_hub.publish_raw(.{ .sleeve = .{ .seq = 0, .sleeve = sv } });
                }
            },
            .removed => |r| {
                self.stream_hub.publish_raw(.{ .sleeve_removed = .{ .seq = 0, .id = r.sleeve_id } });
            },
            inline .node_approved, .node_connected, .node_disconnected, .node_renamed, .node_jobs_updated, .node_presence_updated => |n| {
                if (self.view_node(arena, n.node_id) catch null) |nv| {
                    self.stream_hub.publish_raw(.{ .node = .{ .seq = 0, .node = nv } });
                }
            },
            .node_removed => |n| {
                self.stream_hub.publish_raw(.{ .node_removed = .{ .seq = 0, .id = n.node_id } });
            },
            inline .job_queued, .job_submitted, .job_completed, .job_failed, .job_interrupted, .job_lost, .job_cancel_requested, .job_cancelled, .job_abandoned => |j| {
                if (self.view_job(arena, j.job_id) catch null) |jv| {
                    self.stream_hub.publish_raw(.{ .job = .{ .seq = 0, .job = jv } });
                }
            },
            inline .approval_requested, .approval_decided => |a| {
                if (self.view_approval(arena, a.approval_id) catch null) |av| {
                    self.stream_hub.publish_raw(.{ .approval = .{ .seq = 0, .approval = av } });
                }
            },
            .approval_expired => |a| {
                if (self.view_approval(arena, a.approval_id) catch null) |av| {
                    self.stream_hub.publish_raw(.{ .approval = .{ .seq = 0, .approval = av } });
                }
            },
            .rollout_started => |r| {
                self.record_hub_event(.node, "rollout", r.rollout_id, r.version, .info);
            },
            .rollout_node_result => |r| {
                self.record_hub_event(.node, r.node_id, r.rollout_id, r.detail, if (r.ok) .info else .warn);
            },
            .rollout_cancelled => |r| {
                self.record_hub_event(.node, "rollout", r.rollout_id, "cancelled", .warn);
            },
            else => {},
        }
    }

    pub fn view_hub_info(self: *Runtime, arena: std.mem.Allocator) !schema.HubInfo {
        var hn_buf: [256]u8 = undefined;
        const name = host_name_slice(&hn_buf, self.hub_home.config.hub_name);
        const lan_ip = resolve_hub_lan_ip(arena, self.io, self.hub_home.config.advertise_addrs, self.proxy_listen);
        const hub_ports = try self.collect_hub_listening_ports(arena);
        var inv_out: ?schema.Inventory = null;
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.host_inventory) |inv| {
                inv_out = .{
                    .hostname = try arena.dupe(u8, inv.hostname),
                    .os = try arena.dupe(u8, inv.os),
                    .os_version = try arena.dupe(u8, inv.os_version),
                    .arch = try arena.dupe(u8, inv.arch),
                    .cpu_model = try arena.dupe(u8, inv.cpu_model),
                    .cpu_count = inv.cpu_count,
                    .ram_bytes = inv.ram_bytes,
                    .collected_at_ms = .{ .ms = inv.collected_at_ms },
                };
            }
        }
        const smp_out = self.collect_hub_sample(arena, lan_ip, hub_ports);
        const history_capped = self.history.capped_summary(arena) catch &.{};
        return .{
            .name = try arena.dupe(u8, name),
            .version = version.version,
            .started_at_ms = .{ .ms = self.started_at_ms },
            .inventory = inv_out,
            .sample = smp_out,
            .lan_ip = lan_ip,
            .listening_ports = hub_ports,
            .history_capped = history_capped,
            .restore_error = self.restore_error,
            .clients = try self.list_client_assets(arena),
            .job_artifact_max_bytes = limits.artifact_max_bytes,
            .pools = try self.view_pools(arena),
        };
    }

    fn collect_hub_sample(
        self: *Runtime,
        arena: std.mem.Allocator,
        lan_ip: ?[]const u8,
        hub_ports: []const schema.ListeningPort,
    ) ?schema.Sample {
        _ = arena;
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        var cpu_pct: ?f64 = null;
        var load1: ?f64 = null;
        var mem_avail: ?u64 = null;
        var swap_used: ?u64 = null;
        if (comptime builtin.os.tag == .linux) {
            if (read_cpu_times_linux(self.io)) |ct| {
                self.meta_mu.lockUncancelable(self.io);
                if (self.prev_cpu_total > 0 and ct.total > self.prev_cpu_total) {
                    const dt = ct.total - self.prev_cpu_total;
                    const di = ct.idle -| self.prev_cpu_idle;
                    if (dt > 0) {
                        const busy = @as(f64, @floatFromInt(dt -| di));
                        cpu_pct = std.math.clamp((busy * 100.0) / @as(f64, @floatFromInt(dt)), 0.0, 100.0);
                    }
                }
                self.prev_cpu_total = ct.total;
                self.prev_cpu_idle = ct.idle;
                self.meta_mu.unlock(self.io);
            }
            load1 = read_loadavg1_linux(self.io);
            const mem = read_meminfo_linux(self.io);
            mem_avail = mem.avail_bytes;
            swap_used = mem.swap_used_bytes;
        }
        return .{
            .sampled_at_ms = .{ .ms = now_ms },
            .cpu_pct = cpu_pct,
            .load1 = load1,
            .mem_avail_bytes = mem_avail,
            .swap_used_bytes = swap_used,
            .lan_ip = lan_ip,
            .listening_ports = hub_ports,
        };
    }

    fn collect_hub_listening_ports(self: *Runtime, arena: std.mem.Allocator) ![]schema.ListeningPort {
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.cached_ports_at_ms > 0 and now_ms - self.cached_ports_at_ms < 3_000) {
                const out = try arena.alloc(schema.ListeningPort, self.cached_ports.len);
                for (self.cached_ports, 0..) |p, i| {
                    out[i] = .{
                        .port = p.port,
                        .bind = try arena.dupe(u8, p.bind),
                        .process = try arena.dupe(u8, p.process),
                    };
                }
                return out;
            }
        }
        const raw_ports = listening_ports.collect(arena, self.io, 48);
        const out = try arena.alloc(schema.ListeningPort, raw_ports.len);
        for (raw_ports, 0..) |p, i| {
            out[i] = .{ .port = p.port, .bind = p.bind, .process = p.process };
        }
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            var pa = self.cached_ports_arena.promote(self.gpa);
            _ = pa.reset(.{ .retain_with_limit = 16 * 1024 });
            const ca = pa.allocator();
            if (ca.alloc(schema.ListeningPort, raw_ports.len)) |cached| {
                for (raw_ports, 0..) |p, i| {
                    cached[i] = .{
                        .port = p.port,
                        .bind = ca.dupe(u8, p.bind) catch "",
                        .process = ca.dupe(u8, p.process) catch "",
                    };
                }
                self.cached_ports = cached;
                self.cached_ports_at_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
            } else |_| {
                self.cached_ports = &.{};
                self.cached_ports_at_ms = 0;
            }
            self.cached_ports_arena = pa.state;
        }
        return out;
    }

    /// The HTTP server hands its pool gauges to hub info through this; detach (null) before freeing them.
    pub fn set_pool_source(self: *Runtime, context: ?*const anyopaque, source: ?*const fn (*const anyopaque, *std.ArrayList(gauge.Reading), std.mem.Allocator) std.mem.Allocator.Error!void) void {
        while (!self.pool_source_lock.tryLock()) std.atomic.spinLoopHint();
        defer self.pool_source_lock.unlock();
        self.pool_source_context = context;
        self.pool_source = source;
    }

    /// Publishes the resolved HTTP listener port (notably when listening on :0) for sleeve PROTECTORATE_URL.
    pub fn set_bound_http_port(self: *Runtime, port: u16) void {
        self.bound_http_port.store(port, .release);
    }

    pub fn set_http_port(self: *Runtime, port: u16) void {
        self.set_bound_http_port(port);
    }

    pub fn hub_loopback_url(self: *Runtime, arena: std.mem.Allocator) !?[]const u8 {
        const port = self.bound_http_port.load(.acquire);
        if (port == 0) return null;
        return try normalize_connect_url(arena, self.http_listen, port);
    }

    fn view_pools(self: *Runtime, arena: std.mem.Allocator) ![]const schema.PoolStat {
        var readings: std.ArrayList(gauge.Reading) = .empty;
        try self.fleet_srv.pools(&readings, arena);
        {
            while (!self.pool_source_lock.tryLock()) std.atomic.spinLoopHint();
            defer self.pool_source_lock.unlock();
            if (self.pool_source) |source| try source(self.pool_source_context.?, &readings, arena);
        }
        const out = try arena.alloc(schema.PoolStat, readings.items.len);
        for (readings.items, out) |r, *o| o.* = .{
            .name = r.name,
            .size = r.size,
            .reserved = r.reserved,
            .used = r.used,
            .high_water = r.high_water,
            .refused = r.refused,
        };
        return out;
    }

    /// Return known client bundles staged under `<clients>/<version>/` or `<clients>/current/`.
    pub fn list_client_assets(self: *Runtime, arena: std.mem.Allocator) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (u_store.known_client_assets) |asset_name| {
            if (try self.resolve_client_asset_path(arena, asset_name) != null) {
                try found.append(arena, asset_name);
            }
        }
        return found.items;
    }

    /// Resolve a client download filename safely under `<clients>/<version>/` or `<clients>/current/`.
    pub fn resolve_client_asset_path(self: *Runtime, arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
        if (name.len == 0 or name[0] == '.') return null;
        if (std.mem.findScalar(u8, name, '/') != null or std.mem.findScalar(u8, name, '\\') != null) return null;
        if (std.mem.find(u8, name, "..") != null) return null;

        const ver_p = try std.fs.path.join(arena, &.{ self.hub_home.clients_path, version.version, name });
        if (std.Io.Dir.cwd().statFile(self.io, ver_p, .{})) |st| {
            if (st.kind == .file) return ver_p;
        } else |_| {}

        const cur_p = try std.fs.path.join(arena, &.{ self.hub_home.clients_path, "current", name });
        if (std.Io.Dir.cwd().statFile(self.io, cur_p, .{})) |st| {
            if (st.kind == .file) return cur_p;
        } else |_| {}

        return null;
    }

    const LiveIncMeta = struct {
        memory_max_bytes: ?u64 = null,
        context_window: u64 = 0,
    };

    pub fn view_sleeve(self: *Runtime, arena: std.mem.Allocator, sleeve_id: []const u8) !?schema.Sleeve {
        var sv: schema.Sleeve = undefined;
        var is_envoy_d9 = false;
        var is_envoy = false;
        var cur_g: model.Gen = 0;
        var cur_turn: u64 = 0;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.get(sleeve_id) orelse return null;
            sv = try sleeve_to_schema(arena, sl, self.sleeve_live_meta(sl));
            is_envoy = sl.role == .envoy;
            is_envoy_d9 = is_envoy and sl.d9;
            if (sl.inc) |inc| {
                cur_g = inc.g;
                cur_turn = inc.turn;
            }
        }
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            sv.inbox_mode = inbox_mode_to_schema(self.inbox_policy.get_mode(sv.id));
            if (is_envoy) {
                sv.d9_spawn_limit = self.hub_home.config.d9_spawn_limit;
                if (is_envoy_d9 and cur_g == self.d9_turn_g and cur_turn == self.d9_turn_id) {
                    sv.d9_spawns_used = self.d9_turn_spawns;
                }
            }
        }
        return sv;
    }

    fn sleeve_live_meta(self: *Runtime, sl: state.SleeveState) LiveIncMeta {
        const inc = sl.inc orelse return .{};
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        const dh = self.sessions.get(sl.id) orelse return .{};
        if (dh.g != inc.g) return .{};
        return .{
            .memory_max_bytes = dh.memory_max_bytes,
            .context_window = dh.context_window.load(.acquire),
        };
    }

    pub fn view_state(self: *Runtime, arena: std.mem.Allocator) !schema.HubState {
        const seq = self.stream_hub.current_seq();
        var sleeves_list: std.ArrayList(schema.Sleeve) = .empty;
        var approvals_list: std.ArrayList(schema.Approval) = .empty;
        var nodes_list: std.ArrayList(schema.Node) = .empty;
        var jobs_list: std.ArrayList(schema.Job) = .empty;

        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);

            var sit = self.core_state.sleeves.iterator();
            while (sit.next()) |e| {
                if (e.value_ptr.lifecycle == .removed) continue;
                const sl = e.value_ptr.*;
                try sleeves_list.append(arena, try sleeve_to_schema(arena, sl, self.sleeve_live_meta(sl)));
            }
            var ait = self.core_state.approvals.iterator();
            while (ait.next()) |e| {
                try approvals_list.append(arena, try approval_to_schema(arena, e.value_ptr.*));
            }
            var nit = self.core_state.nodes.iterator();
            while (nit.next()) |e| {
                if (e.value_ptr.removed or !e.value_ptr.approved) continue;
                try nodes_list.append(arena, try self.node_to_schema_unlocked(arena, e.value_ptr.*));
            }
            var jit = self.core_state.jobs.iterator();
            while (jit.next()) |e| {
                try jobs_list.append(arena, try self.job_to_schema_unlocked(arena, e.value_ptr.*));
            }
        }

        var ws_list: std.ArrayList(schema.Workspace) = .empty;
        var ev_list: std.ArrayList(schema.HubEvent) = .empty;
        var q_list: []schema.Quota = &.{};
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            for (sleeves_list.items) |*sv| {
                sv.inbox_mode = inbox_mode_to_schema(self.inbox_policy.get_mode(sv.id));
                if (sv.role == .envoy) {
                    sv.d9_spawn_limit = self.hub_home.config.d9_spawn_limit;
                    if (sv.d9) {
                        if (sv.incarnation) |inc| {
                            if (inc.g == self.d9_turn_g and inc.turn == self.d9_turn_id) {
                                sv.d9_spawns_used = self.d9_turn_spawns;
                            }
                        }
                    }
                }
            }
            var wit = self.workspaces.iterator();
            while (wit.next()) |e| {
                try ws_list.append(arena, .{
                    .id = try arena.dupe(u8, e.value_ptr.id),
                    .name = try arena.dupe(u8, e.value_ptr.name),
                    .path = try arena.dupe(u8, e.value_ptr.path),
                });
            }
            for (self.hub_events.items) |ev| {
                try ev_list.append(arena, .{
                    .seq = ev.seq,
                    .at_ms = ev.at_ms,
                    .kind = ev.kind,
                    .source = try arena.dupe(u8, ev.source),
                    .target = if (ev.target) |t| try arena.dupe(u8, t) else null,
                    .text = try arena.dupe(u8, ev.text),
                    .level = ev.level,
                });
            }
            q_list = try quotas_to_schema(arena, self.cached_quotas, self.local_tok_per_sec_x10.load(.acquire));
        }

        const hub_info = try self.view_hub_info(arena);
        const prev_list = try self.view_previews_with_hub(arena, hub_info, nodes_list.items);
        return .{
            .seq = seq,
            .hub = hub_info,
            .workspaces = ws_list.items,
            .sleeves = sleeves_list.items,
            .approvals = approvals_list.items,
            .nodes = nodes_list.items,
            .jobs = jobs_list.items,
            .quotas = q_list,
            .events = ev_list.items,
            .previews = prev_list.previews,
            .discovered_ports = prev_list.discovered,
        };
    }

    pub fn view_previews(self: *Runtime, arena: std.mem.Allocator) !schema.PreviewList {
        const hub_info = try self.view_hub_info(arena);
        var nodes_list: std.ArrayList(schema.Node) = .empty;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            var nit = self.core_state.nodes.iterator();
            while (nit.next()) |e| {
                if (e.value_ptr.removed or !e.value_ptr.approved) continue;
                try nodes_list.append(arena, try self.node_to_schema_unlocked(arena, e.value_ptr.*));
            }
        }
        return try self.view_previews_with_hub(arena, hub_info, nodes_list.items);
    }

    fn view_previews_with_hub(
        self: *Runtime,
        arena: std.mem.Allocator,
        hub_info: schema.HubInfo,
        nodes: []const schema.Node,
    ) !schema.PreviewList {
        const prevs = try self.previews.list(arena);
        var discovered: std.ArrayList(schema.DiscoveredPort) = .empty;

        const hub_host = hub_info.lan_ip orelse "127.0.0.1";
        for (hub_info.listening_ports) |lp| {
            if (is_port_covered(prevs, null, lp.port)) continue;
            const host = if (is_wildcard_bind(lp.bind)) hub_host else lp.bind;
            const scheme: []const u8 = if (lp.port == 443 or lp.port == 8443) "https" else "http";
            const url = try std.fmt.allocPrint(arena, "{s}://{s}:{d}/", .{ scheme, host, lp.port });
            try discovered.append(arena, .{
                .node_id = null,
                .node_name = hub_info.name,
                .host = host,
                .port = lp.port,
                .bind = lp.bind,
                .process = lp.process,
                .url = url,
            });
        }

        for (nodes) |n| {
            if (!n.online) continue;
            const smp = n.sample orelse continue;
            const node_host = smp.lan_ip orelse if (n.inventory) |inv| inv.hostname else n.name;
            for (smp.listening_ports) |lp| {
                if (is_port_covered(prevs, n.id, lp.port)) continue;
                const host = if (is_wildcard_bind(lp.bind)) node_host else lp.bind;
                const scheme: []const u8 = if (lp.port == 443 or lp.port == 8443) "https" else "http";
                const url = try std.fmt.allocPrint(arena, "{s}://{s}:{d}/", .{ scheme, host, lp.port });
                try discovered.append(arena, .{
                    .node_id = n.id,
                    .node_name = n.name,
                    .host = host,
                    .port = lp.port,
                    .bind = lp.bind,
                    .process = lp.process,
                    .url = url,
                });
            }
        }

        const has_ca = (self.previews.ca_cert_path(arena) catch null) != null;
        return .{
            .previews = prevs,
            .discovered = discovered.items,
            .ca_cert_available = has_ca,
        };
    }

    pub fn view_node(self: *Runtime, arena: std.mem.Allocator, node_id: []const u8) !?schema.Node {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const nr = self.core_state.nodes.get(node_id) orelse return null;
        if (nr.removed or !nr.approved) return null;
        return try self.node_to_schema_unlocked(arena, nr);
    }

    pub fn view_job(self: *Runtime, arena: std.mem.Allocator, job_id: []const u8) !?schema.Job {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const jr = self.core_state.jobs.get(job_id) orelse return null;
        return try self.job_to_schema_unlocked(arena, jr);
    }

    pub fn view_approval(self: *Runtime, arena: std.mem.Allocator, approval_id: []const u8) !?schema.Approval {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const ar = self.core_state.approvals.get(approval_id) orelse return null;
        return try approval_to_schema(arena, ar);
    }

    fn node_to_schema_unlocked(self: *Runtime, arena: std.mem.Allocator, n: state.NodeRecord) !schema.Node {
        var inv_s: ?schema.Inventory = null;
        var smp_s: ?schema.Sample = null;
        var pres_s: schema.Presence = .{
            .state = switch (n.presence) {
                .present => .present,
                .away => .away,
                .unknown => .unknown,
            },
        };
        var boot_id: []const u8 = "";
        var quarantined: ?[]const u8 = null;
        var last_seen_ms: i64 = n.last_seen_ms;

        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.node_tele.get(n.id)) |t| {
                boot_id = try arena.dupe(u8, t.boot_id);
                quarantined = if (t.quarantined) |q| try arena.dupe(u8, q) else null;
                if (t.sample) |smp| {
                    if (smp.sampled_at_ms > last_seen_ms) last_seen_ms = smp.sampled_at_ms;
                }
                if (t.presence.sampled_at_ms) |pm| {
                    if (pm > last_seen_ms) last_seen_ms = pm;
                }
                if (t.inventory) |inv| {
                    const tcs = try arena.alloc(schema.Toolchain, inv.toolchains.len);
                    for (inv.toolchains, 0..) |tc, i| tcs[i] = .{
                        .name = try arena.dupe(u8, tc.name),
                        .version = try arena.dupe(u8, tc.version),
                    };
                    const gpus = try arena.alloc(schema.Gpu, inv.gpus.len);
                    for (inv.gpus, 0..) |g, i| gpus[i] = .{
                        .name = try arena.dupe(u8, g.name),
                        .driver = try arena.dupe(u8, g.driver),
                        .vram_bytes = g.vram_bytes,
                        .util_pct = g.util_pct,
                    };
                    const disks = try arena.alloc(schema.Disk, inv.disks.len);
                    for (inv.disks, 0..) |d, i| disks[i] = .{
                        .mount = try arena.dupe(u8, d.mount),
                        .size_bytes = d.size_bytes,
                        .free_bytes = d.free_bytes,
                    };
                    inv_s = .{
                        .hostname = try arena.dupe(u8, inv.hostname),
                        .os = try arena.dupe(u8, inv.os),
                        .os_version = try arena.dupe(u8, inv.os_version),
                        .arch = try arena.dupe(u8, inv.arch),
                        .cpu_model = try arena.dupe(u8, inv.cpu_model),
                        .cpu_count = inv.cpu_count,
                        .ram_bytes = inv.ram_bytes,
                        .gpus = gpus,
                        .disks = disks,
                        .toolchains = tcs,
                        .collected_at_ms = .{ .ms = inv.collected_at_ms },
                    };
                }
                if (t.sample) |smp| {
                    const lports = try arena.alloc(schema.ListeningPort, t.listening_ports.len);
                    for (t.listening_ports, 0..) |lp, i| {
                        lports[i] = .{
                            .port = lp.port,
                            .bind = try arena.dupe(u8, lp.bind),
                            .process = try arena.dupe(u8, lp.process),
                        };
                    }
                    smp_s = .{
                        .sampled_at_ms = .{ .ms = smp.sampled_at_ms },
                        .cpu_pct = smp.cpu_pct,
                        .load1 = smp.load1,
                        .mem_avail_bytes = smp.mem_avail_bytes,
                        .swap_used_bytes = smp.swap_used_bytes,
                        .lan_ip = if (t.lan_ip) |ip| try arena.dupe(u8, ip) else null,
                        .listening_ports = lports,
                    };
                }
                pres_s = .{
                    .state = switch (t.presence.state) {
                        .present => .present,
                        .away => .away,
                        .unknown => .unknown,
                    },
                    .idle_secs = t.presence.idle_secs,
                    .locked = t.presence.locked,
                    .source = try arena.dupe(u8, t.presence.source),
                    .sampled_at_ms = if (t.presence.sampled_at_ms) |m| .{ .ms = m } else null,
                };
            }
        }

        return .{
            .id = try arena.dupe(u8, n.id),
            .name = try arena.dupe(u8, n.name),
            .online = n.online,
            .last_seen_ms = .{ .ms = last_seen_ms },
            .node_version = try arena.dupe(u8, n.version),
            .boot_id = boot_id,
            .quarantined = quarantined,
            .inventory = inv_s,
            .sample = smp_s,
            .presence = pres_s,
            .jobs = switch (n.jobs_policy) {
                .any => .any,
                .owner => .owner,
                .none => .none,
            },
        };
    }

    fn job_to_schema_unlocked(self: *Runtime, arena: std.mem.Allocator, j: state.JobRecord) !schema.Job {
        var target: schema.JobTarget = if (j.target_node) |nid|
            .{ .node = .{ .node_id = try arena.dupe(u8, nid) } }
        else
            .{ .arch = .{ .arch = try arena.dupe(u8, j.target_arch orelse "x86_64") } };
        var argv_out: []const []const u8 = &.{};
        var approval_id: ?[]const u8 = null;
        var started_at_ms: ?schema.TimeMs = null;
        var ended_at_ms: ?schema.TimeMs = null;
        var held_reason: ?[]const u8 = null;
        var log_bytes: u64 = 0;
        var cwd: ?[]const u8 = null;
        var arts_out: []schema.JobArtifact = &.{};
        var boot_id: ?[]const u8 = null;
        var epoch: ?u64 = null;
        var lease_id: ?[]const u8 = null;

        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.job_meta.get(j.id)) |m| {
                target = switch (m.target) {
                    .node => |nd| .{ .node = .{ .node_id = try arena.dupe(u8, nd.node_id) } },
                    .arch => |ar| .{ .arch = .{ .arch = try arena.dupe(u8, ar.arch) } },
                    .unknown => .{ .unknown = .{} },
                };
                argv_out = dupe_str_slice(arena, m.argv);
                approval_id = if (m.approval_id) |aid| try arena.dupe(u8, aid) else null;
                started_at_ms = if (m.started_at_ms) |s| .{ .ms = s } else null;
                ended_at_ms = if (m.ended_at_ms) |e| .{ .ms = e } else null;
                held_reason = if (m.held_reason) |h| try arena.dupe(u8, h) else null;
                log_bytes = m.log_bytes;
                cwd = if (m.cwd) |c| try arena.dupe(u8, c) else null;
                const copy_arts = try arena.alloc(schema.JobArtifact, m.artifacts.len);
                for (m.artifacts, 0..) |ar, i| {
                    copy_arts[i] = .{
                        .path = try arena.dupe(u8, ar.path),
                        .size_bytes = ar.size_bytes,
                        .sha256 = if (ar.sha256) |sh| try arena.dupe(u8, sh) else null,
                    };
                }
                arts_out = copy_arts;
                boot_id = if (m.boot_id) |b| try arena.dupe(u8, b) else null;
                epoch = m.epoch;
                lease_id = if (m.lease_id) |l| try arena.dupe(u8, l) else null;
            }
        }

        return .{
            .id = try arena.dupe(u8, j.id),
            .node_id = if (j.assigned_node) |an| try arena.dupe(u8, an) else null,
            .target = target,
            .argv = argv_out,
            .state = switch (j.state) {
                .queued => .queued,
                .submitting => .submitting,
                .submit_uncertain => .submit_uncertain,
                .running => .running,
                .collecting => .collecting,
                .succeeded => .succeeded,
                .failed => .failed,
                .interrupted => .interrupted,
                .lost => .lost,
                .cancelling => .cancelling,
                .cancelled => .cancelled,
                .abandoned => .abandoned,
            },
            .requested_by = try arena.dupe(u8, j.requested_by),
            .attempt = j.attempt,
            .even_if_present = j.even_if_present,
            .on_present = switch (j.on_present) {
                .idle => .idle,
                .kill => .kill,
            },
            .approval_id = approval_id,
            .queued_at_ms = .{ .ms = j.queued_at_ms },
            .started_at_ms = started_at_ms,
            .ended_at_ms = ended_at_ms,
            .exit_code = j.exit_code,
            .@"error" = if (j.err) |e| try arena.dupe(u8, e) else null,
            .held_reason = held_reason,
            .log_bytes = log_bytes,
            .cwd = cwd,
            .artifacts = arts_out,
            .boot_id = boot_id,
            .epoch = epoch,
            .lease_id = lease_id,
        };
    }

    pub fn register_worktree_base(self: *Runtime, sleeve_id: []const u8, base_repo: []const u8) !void {
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        const v_dup = try self.gpa.dupe(u8, base_repo);
        errdefer self.gpa.free(v_dup);
        const gop = try self.worktree_bases.getOrPut(self.gpa, sleeve_id);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.*);
            gop.value_ptr.* = v_dup;
        } else {
            errdefer _ = self.worktree_bases.remove(sleeve_id);
            gop.key_ptr.* = try self.gpa.dupe(u8, sleeve_id);
            gop.value_ptr.* = v_dup;
        }
    }

    pub fn takeover_sleeve(self: *Runtime, arena: std.mem.Allocator, sleeve_id: []const u8) !void {
        _ = arena;
        var cur_g: model.Gen = 0;
        var need_stop = false;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.get(sleeve_id) orelse return error.NotFound;
            if (sl.lifecycle == .removed) return error.InvalidState;
            cur_g = if (sl.inc) |inc| inc.g else sl.next_g;
            need_stop = sl.lifecycle != .stopped and sl.lifecycle != .parked;
        }

        const at_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const ce = self.transcripts.append(sleeve_id, cur_g, 0, at_ms, .{
            .notice = .{
                .level = .info,
                .code = "takeover",
                .text = "terminal takeover initiated; releasing managed driver",
            },
        }) catch null;
        if (ce) |c| {
            self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = sleeve_id, .entry = c } });
        }
        self.record_hub_event(.sleeve, "takeover", sleeve_id, "terminal takeover handoff", .info);

        if (need_stop) {
            var brief_arena = std.heap.ArenaAllocator.init(self.gpa);
            defer brief_arena.deinit();
            self.write_sleeve_brief(brief_arena.allocator(), sleeve_id, cur_g, .manual, "Terminal takeover handoff");
            try self.commit(.{ .stop_requested = .{ .sleeve_id = sleeve_id, .by = .owner } });
        }
    }

    const TakeoverStopResult = struct {
        stopped: bool,
        harness: model.Harness,
        native_id: ?[]const u8,
    };

    fn takeover_stop_and_snapshot(
        self: *Runtime,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        req_shell: bool,
        emit_notice: bool,
        handoff_key: *?[]u8,
    ) !TakeoverStopResult {
        if (emit_notice) {
            var cur_g: model.Gen = 0;
            var need_brief = false;
            {
                self.state_mu.lockUncancelable(self.io);
                defer self.state_mu.unlock(self.io);
                const sl = self.core_state.sleeves.get(sleeve_id) orelse return error.NotFound;
                if (sl.lifecycle == .removed) return error.InvalidState;
                cur_g = if (sl.inc) |inc| inc.g else sl.next_g;
                need_brief = sl.lifecycle != .stopped and sl.lifecycle != .parked;
            }

            const at_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
            const ce = self.transcripts.append(sleeve_id, cur_g, 0, at_ms, .{
                .notice = .{
                    .level = .info,
                    .code = "takeover",
                    .text = "terminal takeover initiated; releasing managed driver",
                },
            }) catch null;
            if (ce) |c| {
                self.stream_hub.publish_raw(.{ .entry = .{ .seq = 0, .sleeve_id = sleeve_id, .entry = c } });
            }
            self.record_hub_event(.sleeve, "takeover", sleeve_id, "terminal takeover handoff", .info);

            if (need_brief) {
                var brief_arena = std.heap.ArenaAllocator.init(self.gpa);
                defer brief_arena.deinit();
                self.write_sleeve_brief(brief_arena.allocator(), sleeve_id, cur_g, .manual, "Terminal takeover handoff");
            }
        }

        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();
        const stop_ev: event.Event = .{ .stop_requested = .{ .sleeve_id = sleeve_id, .by = .owner } };

        var stopped = false;
        var out_harness: model.Harness = .claude;
        var out_native_id: ?[]const u8 = null;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.getPtr(sleeve_id) orelse return error.NotFound;
            if (sl.lifecycle == .removed) return error.InvalidState;

            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);

            const has_existing = self.pty_handoff.contains(sleeve_id);
            const still_need_stop = sl.lifecycle != .stopped and sl.lifecycle != .parked;
            var existing_native_id_copy: ?[]const u8 = null;
            if (self.pty_handoff.get(sleeve_id)) |cur_h| {
                if (cur_h.native_id) |nid| {
                    if (nid.len > 0) existing_native_id_copy = try arena.dupe(u8, nid);
                }
            }
            if (still_need_stop) {
                const eff_shell = req_shell or ((if (sl.inc) |inc| inc.harness else if (sl.target_len > 0) sl.targets[0] else .claude) == .antigravity);
                var snap = try snapshot_pty_handoff(self.gpa, sl, true, eff_shell);
                errdefer snap.deinit(self.gpa);
                const snap_nid_copy: ?[]const u8 = if (snap.native_id) |nid|
                    if (nid.len > 0) try arena.dupe(u8, nid) else null
                else
                    null;
                if (!has_existing) {
                    if (handoff_key.* == null) {
                        handoff_key.* = try self.gpa.dupe(u8, sleeve_id);
                    }
                    try self.pty_handoff.ensureUnusedCapacity(self.gpa, 1);
                }
                stopped = try self.commit_locked(stop_ev, null, now_ms, &intents);
                if (!stopped) {
                    if (!has_existing) {
                        free_saved_queued(self.gpa, snap.saved_queued);
                        snap.saved_queued = &.{};
                        snap.was_running = false;
                        self.pty_handoff.putAssumeCapacityNoClobber(handoff_key.*.?, snap);
                        handoff_key.* = null;
                        out_native_id = snap_nid_copy;
                    } else {
                        snap.deinit(self.gpa);
                        if (self.pty_handoff.getPtr(sleeve_id)) |existing_h| {
                            existing_h.is_shell = req_shell or (existing_h.harness == .antigravity);
                        }
                        out_native_id = existing_native_id_copy;
                    }
                } else {
                    if (self.pty_handoff.getPtr(sleeve_id)) |existing_h| {
                        existing_h.deinit(self.gpa);
                        existing_h.* = snap;
                    } else {
                        self.pty_handoff.putAssumeCapacityNoClobber(handoff_key.*.?, snap);
                        handoff_key.* = null;
                    }
                    out_native_id = snap_nid_copy;
                }
            } else if (!has_existing) {
                const eff_shell = req_shell or ((if (sl.inc) |inc| inc.harness else if (sl.target_len > 0) sl.targets[0] else .claude) == .antigravity);
                var snap = try snapshot_pty_handoff(self.gpa, sl, false, eff_shell);
                errdefer snap.deinit(self.gpa);
                out_native_id = if (snap.native_id) |nid|
                    if (nid.len > 0) try arena.dupe(u8, nid) else null
                else
                    null;
                if (handoff_key.* == null) {
                    handoff_key.* = try self.gpa.dupe(u8, sleeve_id);
                }
                try self.pty_handoff.ensureUnusedCapacity(self.gpa, 1);
                self.pty_handoff.putAssumeCapacityNoClobber(handoff_key.*.?, snap);
                handoff_key.* = null;
            } else {
                if (self.pty_handoff.getPtr(sleeve_id)) |existing_h| {
                    existing_h.is_shell = req_shell or (existing_h.harness == .antigravity);
                }
                out_native_id = existing_native_id_copy;
            }

            if (self.pty_handoff.get(sleeve_id)) |cur_h| {
                out_harness = cur_h.harness;
            }
        }

        if (stopped) {
            self.finish_commit_opts(ia, stop_ev, now_ms, intents.items, true);
        }
        return .{
            .stopped = stopped,
            .harness = out_harness,
            .native_id = out_native_id,
        };
    }

    fn snapshot_pty_handoff(
        gpa: std.mem.Allocator,
        sl: *const state.SleeveState,
        was_running: bool,
        is_shell: bool,
    ) !PtyHandoffMeta {
        const harness: model.Harness = if (sl.inc) |inc| inc.harness else if (sl.target_len > 0) sl.targets[0] else .claude;
        var targets: [model.max_targets]model.Harness = sl.targets;
        var target_len: u8 = if (sl.target_len > 0) @min(sl.target_len, model.max_targets) else 1;
        if (sl.target_len == 0) targets[0] = harness;
        if (sl.inc) |inc| {
            var found_idx: ?usize = null;
            for (targets[0..target_len], 0..) |t, i| {
                if (t == inc.harness) {
                    found_idx = i;
                    break;
                }
            }
            if (found_idx) |idx| {
                if (idx > 0) {
                    var i = idx;
                    while (i > 0) : (i -= 1) {
                        targets[i] = targets[i - 1];
                    }
                    targets[0] = inc.harness;
                }
            } else {
                const new_len: usize = @min(@as(usize, target_len) + 1, model.max_targets);
                var i: usize = new_len - 1;
                while (i > 0) : (i -= 1) {
                    targets[i] = targets[i - 1];
                }
                targets[0] = inc.harness;
                target_len = @intCast(new_len);
            }
        }

        var out: PtyHandoffMeta = .{
            .harness = harness,
            .targets = targets,
            .target_len = target_len,
            .until_done_left = sl.until_done_left,
            .is_shell = is_shell,
            .was_running = was_running,
        };
        errdefer out.deinit(gpa);

        const matches_primary = if (sl.inc) |inc|
            (sl.target_len > 0 and inc.harness == sl.targets[0])
        else
            true;
        if (sl.inc) |inc| {
            if (inc.native_id) |nid| {
                if (nid.len > 0) out.native_id = try gpa.dupe(u8, nid);
            }
        }
        const raw_model: ?[]const u8 = if (sl.inc) |inc|
            if (inc.model_name.len > 0)
                inc.model_name
            else if (matches_primary)
                sl.preferred_model
            else
                null
        else
            sl.preferred_model;
        if (raw_model) |m| {
            if (m.len > 0) out.model_name = try gpa.dupe(u8, m);
        }
        const raw_provider: ?[]const u8 = if (sl.inc) |inc|
            if (inc.provider.len > 0)
                inc.provider
            else if (matches_primary)
                sl.preferred_provider
            else
                null
        else
            sl.preferred_provider;
        if (raw_provider) |p| {
            if (p.len > 0) out.provider = try gpa.dupe(u8, p);
        }
        const raw_effort: ?[]const u8 = if (sl.inc) |inc|
            if (inc.effort) |ie|
                (if (ie.len > 0) ie else if (matches_primary) sl.preferred_effort else null)
            else if (matches_primary)
                sl.preferred_effort
            else
                null
        else
            sl.preferred_effort;
        if (raw_effort) |e| {
            if (e.len > 0) out.effort = try gpa.dupe(u8, e);
        }

        if (was_running and sl.queued.items.len > 0) {
            const qs = try gpa.alloc(SavedQueuedPrompt, sl.queued.items.len);
            var n: usize = 0;
            errdefer {
                for (qs[0..n]) |*q| q.deinit(gpa);
                gpa.free(qs);
            }
            for (sl.queued.items, 0..) |m, i| {
                const rid = try gpa.dupe(u8, m.request_id);
                errdefer gpa.free(rid);
                const frm = try gpa.dupe(u8, m.from);
                errdefer gpa.free(frm);
                const txt = try gpa.dupe(u8, m.text);
                qs[i] = .{
                    .request_id = rid,
                    .from = frm,
                    .kind = m.kind,
                    .mode = m.mode,
                    .text = txt,
                    .queued_at_ms = m.queued_at_ms,
                    .until_done = m.until_done,
                };
                n += 1;
            }
            out.saved_queued = qs;
        }
        return out;
    }

    const RestoreOutcome = enum {
        restored,
        deferred,
        skipped,
    };

    fn commit_handback_start(
        self: *Runtime,
        ia: std.mem.Allocator,
        sleeve_id: []const u8,
        now_ms: i64,
        intents: *std.ArrayList(intent.Intent),
        out_handoff: *?PtyHandoffMeta,
        out_finish_ev: *?event.Event,
    ) !RestoreOutcome {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);

        const sl_opt = self.core_state.sleeves.get(sleeve_id);
        if (sl_opt == null or sl_opt.?.lifecycle == .removed) {
            if (self.pty_lifecycle.fetchRemove(sleeve_id)) |kv| self.gpa.free(kv.key);
            if (self.pty_handoff.fetchRemove(sleeve_id)) |kv| {
                self.gpa.free(kv.key);
                var h = kv.value;
                h.deinit(self.gpa);
            }
            return .skipped;
        }

        if (self.sessions.contains(sleeve_id) or
            self.driver_launching.contains(sleeve_id) or
            self.driver_tearing_down.contains(sleeve_id))
        {
            if (self.pty_lifecycle.getPtr(sleeve_id)) |lc| {
                lc.* = .restoring;
            }
            return .deferred;
        }

        const h_ptr = self.pty_handoff.getPtr(sleeve_id) orelse {
            if (self.pty_lifecycle.fetchRemove(sleeve_id)) |kv| self.gpa.free(kv.key);
            return .skipped;
        };

        if (!h_ptr.was_running) {
            const kv = self.pty_handoff.fetchRemove(sleeve_id).?;
            self.gpa.free(kv.key);
            out_handoff.* = kv.value;
            if (self.pty_lifecycle.fetchRemove(sleeve_id)) |lkv| self.gpa.free(lkv.key);
            self.reenq_saved_queued_locked(sleeve_id, out_handoff.*.?.saved_queued, now_ms, intents, out_finish_ev);
            return .skipped;
        }

        const resume_id_copy: ?[]const u8 = if (h_ptr.native_id) |nid|
            if (nid.len > 0) try ia.dupe(u8, nid) else null
        else
            null;

        const start_ev: event.Event = .{ .start_requested = .{
            .sleeve_id = sleeve_id,
            .targets = h_ptr.targets,
            .target_len = h_ptr.target_len,
            .mode = .headless,
            .model_name = h_ptr.model_name,
            .provider = h_ptr.provider,
            .effort = h_ptr.effort,
            .until_done = if (h_ptr.until_done_left > 0) h_ptr.until_done_left else null,
        } };

        const changed = self.commit_locked(start_ev, null, now_ms, intents) catch |err| {
            // Keep pty_handoff intact and mark .restoring so tick_loop can retry.
            if (self.pty_lifecycle.getPtr(sleeve_id)) |lc| {
                lc.* = .restoring;
            }
            return err;
        };

        if (self.pty_lifecycle.fetchRemove(sleeve_id)) |lkv| {
            self.gpa.free(lkv.key);
        }
        const kv = self.pty_handoff.fetchRemove(sleeve_id).?;
        self.gpa.free(kv.key);
        out_handoff.* = kv.value;

        if (!changed) {
            self.reenq_saved_queued_locked(sleeve_id, out_handoff.*.?.saved_queued, now_ms, intents, out_finish_ev);
            return .skipped;
        }

        if (resume_id_copy) |rid| {
            for (intents.items) |*it| {
                if (it.* == .launch_incarnation) {
                    it.launch_incarnation.resume_id = rid;
                    break;
                }
            }
        }
        out_finish_ev.* = start_ev;

        self.reenq_saved_queued_locked(sleeve_id, out_handoff.*.?.saved_queued, now_ms, intents, null);
        return .restored;
    }

    fn restore_headless_from_stored_handoff(self: *Runtime, sleeve_id: []const u8) !RestoreOutcome {
        var intent_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer intent_arena_st.deinit();
        const ia = intent_arena_st.allocator();

        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        const now_ms: i64 = std.Io.Clock.real.now(self.io).toMilliseconds();
        var popped_handoff: ?PtyHandoffMeta = null;
        defer if (popped_handoff) |*ph| ph.deinit(self.gpa);
        var finish_ev_opt: ?event.Event = null;

        const outcome = try self.commit_handback_start(
            ia,
            sleeve_id,
            now_ms,
            &intents,
            &popped_handoff,
            &finish_ev_opt,
        );
        if (finish_ev_opt) |fev| {
            self.finish_commit(ia, fev, now_ms, intents.items);
        }
        return outcome;
    }

    pub fn takeover_terminal(
        self: *Runtime,
        arena: std.mem.Allocator,
        req: schema.TakeoverRequest,
    ) !schema.TerminalStatus {
        if (comptime builtin.os.tag != .linux) return error.PtyUnsupported;

        var need_status_check = false;
        var orig_sid: ?u64 = null;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.getPtr(req.sleeve_id) orelse return error.NotFound;
            if (sl.lifecycle == .removed) return error.InvalidState;

            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.pty_lifecycle.get(req.sleeve_id)) |lc| {
                switch (lc) {
                    .opening, .closing, .restoring => return error.Conflict,
                    .active => {
                        need_status_check = true;
                        if (self.pty_handoff.get(req.sleeve_id)) |h| {
                            if (h.session_id != 0) orig_sid = h.session_id;
                        }
                    },
                }
            }
        }

        var holding_closing = false;
        var replaced_was_active = false;
        errdefer {
            if (holding_closing) {
                var need_restore = false;
                self.meta_mu.lockUncancelable(self.io);
                if (self.pty_handoff.get(req.sleeve_id)) |h| {
                    need_restore = h.was_running or h.saved_queued.len > 0;
                }
                if (!need_restore) {
                    if (self.pty_lifecycle.fetchRemove(req.sleeve_id)) |kv| {
                        self.gpa.free(kv.key);
                    }
                    if (self.pty_handoff.fetchRemove(req.sleeve_id)) |kv| {
                        self.gpa.free(kv.key);
                        var h = kv.value;
                        h.deinit(self.gpa);
                    }
                }
                self.meta_mu.unlock(self.io);
                if (need_restore) {
                    _ = self.restore_headless_from_stored_handoff(req.sleeve_id) catch |restore_err| {
                        std.log.warn("pty replacement rollback failed for {s}: {s}", .{ req.sleeve_id, @errorName(restore_err) });
                    };
                }
                holding_closing = false;
            }
        }

        if (need_status_check) {
            var existing_sid: ?u64 = null;
            if (try self.pty.status(arena, req.sleeve_id)) |existing| {
                existing_sid = existing.session_id;
                if (!existing.exited) {
                    if (!req.replace or req.shell == existing.shell) return existing;
                }
            }
            const expected_sid = existing_sid orelse orig_sid orelse return error.Conflict;
            {
                self.meta_mu.lockUncancelable(self.io);
                defer self.meta_mu.unlock(self.io);
                const lc = self.pty_lifecycle.getPtr(req.sleeve_id) orelse return error.Conflict;
                if (lc.* != .active) return error.Conflict;
                const cur_h = self.pty_handoff.get(req.sleeve_id) orelse return error.Conflict;
                if (cur_h.session_id != expected_sid) return error.Conflict;
                lc.* = .closing;
                holding_closing = true;
                replaced_was_active = true;
            }
            _ = self.pty.close(req.sleeve_id);
        }

        // Reserve capacity before stopping any managed driver or mutating sleeve state.
        const evicted_sessions = try self.pty.reserve_slot(arena, req.sleeve_id);
        for (evicted_sessions) |ev| {
            self.pop_and_reenq_handoff_atomic(ev.sleeve_id, .active, ev.session_id);
        }

        var holding_reservation = true;
        var holding_opening = false;
        var handoff_key: ?[]u8 = null;
        var stopped_driver = false;
        var sleeve_removed = false;

        // Single unified rollback for every failure path after reservation.
        errdefer {
            if (holding_reservation) {
                self.pty.release_reservation(req.sleeve_id);
                holding_reservation = false;
            }
            if (handoff_key) |hk| {
                self.gpa.free(hk);
                handoff_key = null;
            }
            if (holding_opening) {
                var need_restore = false;
                var keep_restoring = false;
                self.meta_mu.lockUncancelable(self.io);
                const lc_cur = self.pty_lifecycle.get(req.sleeve_id);
                if (lc_cur != null and lc_cur.? == .restoring) {
                    keep_restoring = true;
                } else if (!sleeve_removed) {
                    if (self.pty_handoff.get(req.sleeve_id)) |h| {
                        need_restore = (stopped_driver or replaced_was_active) and (h.was_running or h.saved_queued.len > 0);
                    }
                }
                if (!keep_restoring and !need_restore) {
                    if (self.pty_lifecycle.fetchRemove(req.sleeve_id)) |kv| {
                        self.gpa.free(kv.key);
                    }
                    if (self.pty_handoff.fetchRemove(req.sleeve_id)) |kv| {
                        self.gpa.free(kv.key);
                        var h = kv.value;
                        h.deinit(self.gpa);
                    }
                }
                self.meta_mu.unlock(self.io);
                if (need_restore) {
                    _ = self.restore_headless_from_stored_handoff(req.sleeve_id) catch |restore_err| {
                        std.log.warn("pty takeover rollback failed for {s}: {s}", .{ req.sleeve_id, @errorName(restore_err) });
                    };
                }
                holding_opening = false;
            }
        }

        var cwd: []const u8 = "";
        var need_stop = false;
        var preview_harness: model.Harness = .claude;
        var preview_native_id: ?[]const u8 = null;

        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.getPtr(req.sleeve_id) orelse {
                sleeve_removed = true;
                return error.NotFound;
            };
            if (sl.lifecycle == .removed) {
                sleeve_removed = true;
                return error.InvalidState;
            }

            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            var carried_lc_ptr: ?*PtyLifecycleState = null;
            if (holding_closing) {
                const lc_ptr = self.pty_lifecycle.getPtr(req.sleeve_id) orelse {
                    holding_closing = false;
                    return error.Conflict;
                };
                if (lc_ptr.* != .closing) {
                    holding_closing = false;
                    return error.Conflict;
                }
                carried_lc_ptr = lc_ptr;
            } else if (self.pty_lifecycle.contains(req.sleeve_id)) {
                return error.Conflict;
            }

            cwd = try arena.dupe(u8, sl.path);
            need_stop = sl.lifecycle != .stopped and sl.lifecycle != .parked;
            if (!need_stop) {
                if (self.pty_handoff.get(req.sleeve_id)) |cur_h| {
                    preview_harness = cur_h.harness;
                    if (cur_h.native_id) |nid| {
                        if (nid.len > 0) preview_native_id = try arena.dupe(u8, nid);
                    }
                } else {
                    preview_harness = if (sl.inc) |inc| inc.harness else if (sl.target_len > 0) sl.targets[0] else .claude;
                    if (sl.inc) |inc| {
                        if (inc.native_id) |nid| {
                            if (nid.len > 0) preview_native_id = try arena.dupe(u8, nid);
                        }
                    }
                }
            } else {
                preview_harness = if (sl.inc) |inc| inc.harness else if (sl.target_len > 0) sl.targets[0] else .claude;
                if (sl.inc) |inc| {
                    if (inc.native_id) |nid| {
                        if (nid.len > 0) preview_native_id = try arena.dupe(u8, nid);
                    }
                }
            }

            // Pre-allocate handoff storage and reserve enough capacity for all live/opening
            // entries before stopping the managed driver so post-open storage cannot fail.
            if (!self.pty_handoff.contains(req.sleeve_id)) {
                handoff_key = try self.gpa.dupe(u8, req.sleeve_id);
            }
            try self.pty_handoff.ensureTotalCapacity(self.gpa, self.pty_handoff.count() + self.pty_lifecycle.count() + 1);

            if (carried_lc_ptr) |lc_ptr| {
                lc_ptr.* = .opening;
                holding_closing = false;
                holding_opening = true;
            } else {
                const lc_key = try self.gpa.dupe(u8, req.sleeve_id);
                errdefer self.gpa.free(lc_key);
                try self.pty_lifecycle.put(self.gpa, lc_key, .opening);
                holding_opening = true;
            }
        }

        // Prepare all fallible spawn inputs before stopping the managed driver.
        const argv = try takeover_argv(arena, self.env, preview_harness, preview_native_id, req.shell);
        const guard_exe = try std.process.executablePathAlloc(self.io, arena);
        var child_env = try self.env.clone(arena);
        for (s_spec.stripped_nested_env_keys) |k| {
            _ = child_env.swapRemove(k);
        }
        try child_env.put("TERM", "xterm-256color");
        try child_env.put("PROTECTORATE_SLEEVE", req.sleeve_id);

        const stop_res = try self.takeover_stop_and_snapshot(
            arena,
            req.sleeve_id,
            req.shell,
            need_stop,
            &handoff_key,
        );
        stopped_driver = stop_res.stopped;

        const deadline_ms = std.Io.Clock.awake.now(self.io).toMilliseconds() + 5000;
        var stopped_cleanly = false;
        while (std.Io.Clock.awake.now(self.io).toMilliseconds() < deadline_ms) {
            self.meta_mu.lockUncancelable(self.io);
            const busy = self.sessions.contains(req.sleeve_id) or
                self.driver_launching.contains(req.sleeve_id) or
                self.driver_tearing_down.contains(req.sleeve_id);
            self.meta_mu.unlock(self.io);
            if (!busy) {
                stopped_cleanly = true;
                break;
            }
            self.io.sleep(.fromMilliseconds(50), .awake) catch break;
        }
        if (!stopped_cleanly) {
            self.pty.release_reservation(req.sleeve_id);
            holding_reservation = false;
            if (handoff_key) |hk| {
                self.gpa.free(hk);
                handoff_key = null;
            }
            self.state_mu.lockUncancelable(self.io);
            const sl_opt = self.core_state.sleeves.get(req.sleeve_id);
            const is_removed = (sl_opt == null or sl_opt.?.lifecycle == .removed);
            self.meta_mu.lockUncancelable(self.io);
            const h_opt = self.pty_handoff.get(req.sleeve_id);
            const need_restore = !is_removed and h_opt != null and (h_opt.?.was_running or h_opt.?.saved_queued.len > 0);
            if (need_restore) {
                if (self.pty_lifecycle.getPtr(req.sleeve_id)) |lc| {
                    lc.* = .restoring;
                }
            } else {
                if (self.pty_lifecycle.fetchRemove(req.sleeve_id)) |kv| {
                    self.gpa.free(kv.key);
                }
                if (self.pty_handoff.fetchRemove(req.sleeve_id)) |kv| {
                    self.gpa.free(kv.key);
                    var h = kv.value;
                    h.deinit(self.gpa);
                }
            }
            self.meta_mu.unlock(self.io);
            self.state_mu.unlock(self.io);
            holding_opening = false;
            return error.DriverStopTimeout;
        }

        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.get(req.sleeve_id) orelse {
                sleeve_removed = true;
                return error.InvalidState;
            };
            if (sl.lifecycle == .removed) {
                sleeve_removed = true;
                return error.InvalidState;
            }
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.sessions.contains(req.sleeve_id) or
                self.driver_launching.contains(req.sleeve_id) or
                self.driver_tearing_down.contains(req.sleeve_id))
            {
                return error.Conflict;
            }
        }

        const effective_shell = req.shell or (stop_res.harness == .antigravity);
        const same_harness = (stop_res.harness == preview_harness);
        const same_nid = if (stop_res.native_id) |hn|
            (if (preview_native_id) |pn| std.mem.eql(u8, hn, pn) else false)
        else
            (preview_native_id == null);
        const final_argv = if (req.shell or (same_harness and same_nid))
            argv
        else
            try takeover_argv(arena, self.env, stop_res.harness, stop_res.native_id, effective_shell);

        const term_status = try self.pty.open_reserved(arena, .{
            .sleeve_id = req.sleeve_id,
            .cwd = cwd,
            .argv = final_argv,
            .env = &child_env,
            .cols = req.cols,
            .rows = req.rows,
            .guard_exe = guard_exe,
            .is_shell = effective_shell,
        });
        holding_reservation = false;

        // Revalidate sleeve was not removed and PTY was not evicted while open_reserved ran.
        var removed_during_open = false;
        var evicted_during_open = false;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            const sl = self.core_state.sleeves.get(req.sleeve_id);
            removed_during_open = (sl == null or sl.?.lifecycle == .removed);
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (removed_during_open) {
                if (self.pty_lifecycle.fetchRemove(req.sleeve_id)) |kv| {
                    self.gpa.free(kv.key);
                }
                if (self.pty_handoff.fetchRemove(req.sleeve_id)) |kv| {
                    self.gpa.free(kv.key);
                    var h = kv.value;
                    h.deinit(self.gpa);
                }
                holding_opening = false;
                sleeve_removed = true;
            } else {
                const still_present = (self.pty.current_session_id(req.sleeve_id) == term_status.session_id);
                if (!still_present) {
                    holding_opening = false;
                    evicted_during_open = true;
                } else {
                    if (self.pty_lifecycle.getPtr(req.sleeve_id)) |lc| {
                        lc.* = .active;
                    }
                    if (self.pty_handoff.getPtr(req.sleeve_id)) |h| {
                        h.session_id = term_status.session_id;
                        h.is_shell = effective_shell;
                    }
                    holding_opening = false;
                }
            }
        }
        if (handoff_key) |hk| {
            self.gpa.free(hk);
            handoff_key = null;
        }
        if (removed_during_open) {
            _ = self.pty.close(req.sleeve_id);
            return error.InvalidState;
        }
        if (evicted_during_open) {
            self.pop_and_reenq_handoff_atomic(req.sleeve_id, .opening, null);
            return .{
                .sleeve_id = term_status.sleeve_id,
                .active = false,
                .session_id = term_status.session_id,
                .shell = term_status.shell,
                .cols = term_status.cols,
                .rows = term_status.rows,
                .head_offset = term_status.head_offset,
                .tail_offset = term_status.tail_offset,
                .exited = true,
                .exit_code = term_status.exit_code,
                .command = term_status.command,
            };
        }
        return term_status;
    }

    pub fn read_terminal(
        self: *Runtime,
        arena: std.mem.Allocator,
        req: schema.ReadTerminalRequest,
    ) !schema.TerminalChunk {
        const max_bytes: u32 = @min(req.max_bytes, @as(u32, pty_mod.max_read_bytes));
        const wait_ms: u32 = @min(req.wait_ms, @as(u32, pty_mod.max_wait_ms));
        return self.pty.read(arena, req.sleeve_id, req.offset, max_bytes, wait_ms);
    }

    pub fn write_terminal(self: *Runtime, sleeve_id: []const u8, data_b64: []const u8) !void {
        const max_encoded = std.base64.standard.Encoder.calcSize(pty_mod.max_write_bytes);
        if (data_b64.len > max_encoded) return error.InvalidData;
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data_b64) catch return error.InvalidData;
        if (decoded_len > pty_mod.max_write_bytes) return error.InvalidData;
        var raw_buf: [pty_mod.max_write_bytes]u8 = undefined;
        std.base64.standard.Decoder.decode(raw_buf[0..decoded_len], data_b64) catch return error.InvalidData;
        return self.pty.write(sleeve_id, raw_buf[0..decoded_len]);
    }

    pub fn resize_terminal(self: *Runtime, req: schema.ResizeTerminalRequest) !void {
        return self.pty.resize(req.sleeve_id, req.cols, req.rows);
    }

    pub fn close_terminal(
        self: *Runtime,
        arena: std.mem.Allocator,
        req: schema.CloseTerminalRequest,
    ) !void {
        _ = arena;
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            const lc = self.pty_lifecycle.getPtr(req.sleeve_id) orelse {
                if (req.resume_headless) return error.NotFound;
                return;
            };
            switch (lc.*) {
                .opening, .closing, .restoring => return error.Conflict,
                .active => {
                    lc.* = .closing;
                },
            }
        }

        const closed = self.pty.close(req.sleeve_id);
        if (closed and req.resume_headless) {
            // Keep .closing in pty_lifecycle and handoff in pty_handoff until
            // commit_handback_start atomically removes/pops them.
            _ = try self.restore_headless_from_stored_handoff(req.sleeve_id);
            return;
        }

        self.pop_and_reenq_handoff_atomic(req.sleeve_id, .closing, null);
        if (!closed and req.resume_headless) return error.NotFound;
    }

    pub fn rebuild_history(self: *Runtime) !schema.RebuildHistoryResult {
        const user_home = if (self.env.get("PROTECTORATE_NO_HOST_HISTORY") == null) self.env.get("HOME") else null;
        const res = try self.history.rebuild_with_roots(user_home, self.hub_home.transcripts_path);
        return .{
            .removed_segments = res.removed_segments,
            .new_segments = res.new_segments,
            .indexed_docs = res.indexed_docs,
            .bytes_freed = res.bytes_freed,
        };
    }

    fn brief_history_query(arena: std.mem.Allocator, seed_text: ?[]const u8) []const u8 {
        const fallback = "error blocked decision todo";
        const src = seed_text orelse return fallback;
        var out: std.ArrayList(u8) = .empty;
        var seen: [8][]const u8 = undefined;
        var n_seen: usize = 0;
        var i: usize = 0;
        while (i < src.len and n_seen < seen.len) {
            while (i < src.len and !std.ascii.isAlphanumeric(src[i])) : (i += 1) {}
            const start = i;
            while (i < src.len and std.ascii.isAlphanumeric(src[i])) : (i += 1) {}
            const tok = src[start..i];
            if (tok.len < 4) continue;
            var dup = false;
            for (seen[0..n_seen]) |prev| {
                if (std.ascii.eqlIgnoreCase(prev, tok)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            seen[n_seen] = tok;
            n_seen += 1;
            if (out.items.len > 0) out.append(arena, ' ') catch break;
            out.appendSlice(arena, tok) catch break;
        }
        return if (out.items.len > 0) out.items else fallback;
    }

    fn write_sleeve_brief(
        self: *Runtime,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        g: model.Gen,
        cause: model.Cause,
        summary: []const u8,
    ) void {
        var sl_name: ?[]const u8 = null;
        var sl_path: ?[]const u8 = null;
        var sl_branch: ?[]const u8 = null;
        var retiring_harness: ?[]const u8 = null;
        var retiring_model: ?[]const u8 = null;
        var turn: u64 = 0;
        var context_tokens: u64 = 0;
        var context_window: u64 = 0;
        var last_status: ?[]const u8 = null;
        var budget_used: u64 = 0;
        var budget_limit: ?u64 = null;
        var mail_buf: std.ArrayList(u8) = .empty;
        var child_buf: std.ArrayList(u8) = .empty;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            if (self.core_state.sleeves.get(sleeve_id)) |sl| {
                sl_name = arena.dupe(u8, sl.name) catch null;
                sl_path = arena.dupe(u8, sl.path) catch null;
                if (sl.branch) |b| sl_branch = arena.dupe(u8, b) catch null;
                if (sl.last_status) |ls| last_status = @tagName(ls);
                budget_used = sl.budget_used;
                budget_limit = sl.budget_limit;
                if (sl.inc) |inc| {
                    retiring_harness = @tagName(inc.harness);
                    const raw_m = if (inc.model_name.len > 0) inc.model_name else (sl.preferred_model orelse "");
                    if (raw_m.len > 0) retiring_model = arena.dupe(u8, raw_m) catch null;
                    turn = inc.turn;
                    context_tokens = inc.context_tokens;
                    context_window = inc.context_window;
                } else {
                    if (sl.target_len > 0) retiring_harness = @tagName(sl.targets[0]);
                    if (sl.preferred_model) |pm| if (pm.len > 0) {
                        retiring_model = arena.dupe(u8, pm) catch null;
                    };
                }
                const max_mail = @min(sl.queued.items.len, 6);
                for (sl.queued.items[0..max_mail]) |mi| {
                    const msg_txt = clip_utf8(std.mem.trim(u8, mi.text, " \t\r\n"), 200);
                    if (std.fmt.allocPrint(arena, "- [from={s} mode={s}] {s}\n", .{ mi.from, @tagName(mi.mode), msg_txt })) |line| {
                        mail_buf.appendSlice(arena, line) catch {};
                    } else |_| {}
                }
                if (sl.queued.items.len > max_mail) {
                    if (std.fmt.allocPrint(arena, "- ... ({d} more queued)\n", .{sl.queued.items.len - max_mail})) |line| {
                        mail_buf.appendSlice(arena, line) catch {};
                    } else |_| {}
                }
                var child_count: usize = 0;
                var cit = self.core_state.sleeves.iterator();
                while (cit.next()) |ce| {
                    if (child_count >= 12) break;
                    const child = ce.value_ptr.*;
                    const pid = child.parent_id orelse continue;
                    if (!std.mem.eql(u8, pid, sleeve_id) or child.lifecycle == .removed) continue;
                    const st_str = if (child.last_status) |cls| @tagName(cls) else "none";
                    if (std.fmt.allocPrint(arena, "- {s} ({s}, status={s})\n", .{ child.name, @tagName(child.lifecycle), st_str })) |line| {
                        child_buf.appendSlice(arena, line) catch {};
                        child_count += 1;
                    } else |_| {}
                }
            }
        }
        var commits: ?[]const u8 = null;
        var status_txt: ?[]const u8 = null;
        if (sl_path) |ws| {
            if (sl_branch == null) {
                sl_branch = git.current_branch(arena, self.io, ws) catch null;
            }
            commits = git.recent_log(arena, self.io, ws) catch null;
            if (git.status_short(arena, self.io, ws) catch null) |raw_st| {
                status_txt = clip_utf8(raw_st, 2000);
            }
        }
        var last_reply: ?[]const u8 = null;
        if (self.transcripts.extract_reply(arena, sleeve_id, null) catch null) |raw_rep| {
            const trimmed = std.mem.trim(u8, raw_rep, " \t\r\n");
            if (trimmed.len > 0) last_reply = clip_utf8(trimmed, 1500);
        }
        var hist_buf: std.ArrayList(u8) = .empty;
        const hq = brief_history_query(arena, last_reply);
        if (self.history.search(
            arena,
            hq,
            h_seg.QueryMode.any,
            h_seg.Filters{ .sleeves = &.{sleeve_id} },
            4,
        )) |hres| {
            for (hres.hits) |hit| {
                const snip = clip_utf8(std.mem.trim(u8, hit.snippet, " \t\r\n"), 240);
                if (snip.len == 0) continue;
                if (std.fmt.allocPrint(arena, "- [turn={d} role={s}] {s}\n", .{ hit.turn, @tagName(hit.role), snip })) |line| {
                    if (hist_buf.items.len + line.len > 1200) break;
                    hist_buf.appendSlice(arena, line) catch {};
                } else |_| {}
            }
        } else |_| {}
        var notes_opt: ?[]const u8 = null;
        if (std.mem.eql(u8, sleeve_id, "envoy")) {
            if (std.fs.path.join(arena, &.{ self.hub_home.root_path, "envoy", "NOTES.md" })) |np| {
                if (std.Io.Dir.cwd().readFileAlloc(self.io, np, arena, .limited(64 * 1024))) |raw_notes| {
                    const trimmed_n = std.mem.trim(u8, raw_notes, " \t\r\n");
                    if (trimmed_n.len > 0) notes_opt = clip_utf8(trimmed_n, 4096);
                } else |_| {}
            } else |_| {}
        }
        brief.write_handoff(self.gpa, self.io, self.hub_home.briefs_path, sleeve_id, g, cause, summary, .{
            .sleeve_name = sl_name,
            .workspace = sl_path,
            .branch = sl_branch,
            .retiring_harness = retiring_harness,
            .retiring_model = retiring_model,
            .turn = turn,
            .context_tokens = context_tokens,
            .context_window = context_window,
            .last_status = last_status,
            .budget_used = budget_used,
            .budget_limit = budget_limit,
            .notes = notes_opt,
            .pending_mail = if (mail_buf.items.len > 0) mail_buf.items else null,
            .active_children = if (child_buf.items.len > 0) child_buf.items else null,
            .history_hits = if (hist_buf.items.len > 0) hist_buf.items else null,
            .recent_commits = commits,
            .git_status = status_txt,
            .last_reply = last_reply,
        }) catch {};
    }

    pub const D9Action = enum {
        spawn_sleeve,
        remove_sleeve,
        run_job,
        git_push,
        start_preview,
        install_extension,
        remove_extension,
    };

    pub fn gate_d9(
        self: *Runtime,
        arena: std.mem.Allocator,
        principal: ?home.Principal,
        action: D9Action,
        summary: []const u8,
    ) !?[]const u8 {
        if (principal == null or principal.? != .envoy) return null;

        var envoy_d9 = false;
        var cur_g: model.Gen = 0;
        var cur_turn: u64 = 0;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            if (self.core_state.sleeves.get("envoy")) |sl| {
                envoy_d9 = sl.d9;
                if (sl.inc) |inc| {
                    cur_g = inc.g;
                    cur_turn = inc.turn;
                }
            }
        }
        if (!envoy_d9) return null;

        if (action == .spawn_sleeve) {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.d9_turn_g != cur_g or self.d9_turn_id != cur_turn) {
                self.d9_turn_g = cur_g;
                self.d9_turn_id = cur_turn;
                self.d9_turn_spawns = 0;
            }
            if (self.d9_turn_spawns < self.hub_home.config.d9_spawn_limit) {
                self.d9_turn_spawns += 1;
                return null;
            }
        }

        const app_id = try self.gen_id(arena, "d9");
        const title: []const u8 = switch (action) {
            .spawn_sleeve => "Envoy spawn over D9 limit",
            .remove_sleeve => "Envoy remove sleeve (D9)",
            .run_job => "Envoy run job (D9)",
            .git_push => "Envoy git push (D9)",
            .start_preview => "Envoy start command preview (D9)",
            .install_extension => "Envoy install extension (D9)",
            .remove_extension => "Envoy remove extension (D9)",
        };
        const wait_secs = std.math.clamp(self.hub_home.config.d9_approval_timeout_secs, 1, 600);
        try self.commit(.{ .approval_requested = .{
            .approval_id = app_id,
            .sleeve_id = "envoy",
            .g = cur_g,
            .kind = .action,
            .title = title,
            .summary = summary,
            .is_d9 = true,
            .timeout_ms = @intCast(wait_secs * 1_000),
        } });
        const ev_text = std.fmt.allocPrint(arena, "{s}: {s}", .{ app_id, summary }) catch summary;
        self.record_hub_event(.approval, "d9", "envoy", ev_text, .warn);

        var cursor: u64 = 0;
        while (true) {
            const deadline = blk: {
                self.state_mu.lockUncancelable(self.io);
                defer self.state_mu.unlock(self.io);
                const ap = self.core_state.approvals.get(app_id) orelse return error.ApprovalDenied;
                break :blk switch (ap.state) {
                    .approved => return try arena.dupe(u8, app_id),
                    .denied, .cancelled, .fenced, .abandoned => return error.ApprovalDenied,
                    .pending, .expired => ap.timeout_at_ms,
                };
            };
            const now = std.Io.Clock.real.now(self.io).toMilliseconds();
            if (now >= deadline) {
                self.commit(.{ .approval_expired = .{ .approval_id = app_id } }) catch {};
                return error.ApprovalTimeout;
            }
            cursor = try self.stream_hub.wait_change(cursor, @min(500, deadline - now));
        }
    }

    pub fn update_harnesses(
        self: *Runtime,
        arena: std.mem.Allocator,
        programs: []const []const u8,
    ) ![]schema.HarnessUpdate {
        const rep = try doctor.run_checks(arena, self.io, self.env.get("HOME"));
        var list: std.ArrayList(schema.HarnessUpdate) = .empty;
        for (rep.harnesses) |h| {
            if (programs.len > 0) {
                var matched = false;
                for (programs) |want| {
                    if (std.mem.eql(u8, want, h.name) or (h.path.len > 0 and std.mem.eql(u8, want, h.path))) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) continue;
            }
            if (!h.present) {
                try list.append(arena, .{ .program = h.name, .state = .skipped, .detail = "not installed" });
                continue;
            }
            if (h.update.len == 0) {
                try list.append(arena, .{ .program = h.name, .state = .skipped, .detail = "no update command" });
                continue;
            }
            var in_use = false;
            {
                self.state_mu.lockUncancelable(self.io);
                defer self.state_mu.unlock(self.io);
                var sit = self.core_state.sleeves.iterator();
                while (sit.next()) |se| {
                    const sl = se.value_ptr.*;
                    if (sl.lifecycle == .running or sl.lifecycle == .launching or sl.lifecycle == .recovering) {
                        if (sl.inc) |inc| {
                            const match_h = switch (inc.harness) {
                                .claude => std.mem.eql(u8, h.name, "claude"),
                                .codex => std.mem.eql(u8, h.name, "codex"),
                                .grok => std.mem.eql(u8, h.name, "grok"),
                                .antigravity => std.mem.eql(u8, h.name, "antigravity"),
                                .pi_vendor, .pi_local => std.mem.eql(u8, h.name, "pi"),
                            };
                            if (match_h) {
                                in_use = true;
                                break;
                            }
                        }
                    }
                }
            }
            if (in_use) {
                try list.append(arena, .{ .program = h.name, .state = .deferred, .detail = "active sleeve using harness" });
                continue;
            }
            const res = std.process.run(arena, self.io, .{
                .argv = h.update,
                .stdout_limit = .limited(64 * 1024),
                .stderr_limit = .limited(64 * 1024),
            }) catch |err| {
                const detail = @errorName(err);
                try list.append(arena, .{ .program = h.name, .state = .skipped, .detail = detail });
                self.record_hub_event(.hub, "harness", h.name, detail, .warn);
                continue;
            };
            const raw = if (res.stdout.len > 0) res.stdout else res.stderr;
            const first_line = std.mem.trim(u8, std.mem.sliceTo(raw, '\n'), " \t\r");
            if (res.term.success()) {
                const detail = if (std.mem.find(u8, raw, "up to date") != null or
                    std.mem.find(u8, raw, "already") != null or
                    std.mem.find(u8, raw, "latest") != null)
                    "up to date"
                else if (first_line.len > 0)
                    try arena.dupe(u8, first_line)
                else
                    "updated";
                try list.append(arena, .{ .program = h.name, .state = .started, .detail = detail });
                self.record_hub_event(.hub, "harness", h.name, detail, .info);
            } else {
                const base = if (first_line.len > 0) first_line else "update command failed";
                const detail = try std.fmt.allocPrint(arena, "failed: {s}", .{base});
                try list.append(arena, .{ .program = h.name, .state = .skipped, .detail = detail });
                self.record_hub_event(.hub, "harness", h.name, detail, .warn);
            }
        }
        return list.items;
    }

    pub fn start_and_wait_node_rollout(
        self: *Runtime,
        arena: std.mem.Allocator,
        req: schema.UpdateNodesRequest,
    ) !schema.NodeUpdates {
        const target_ver = req.version orelse version.version;
        var targets: std.ArrayList([]const u8) = .empty;
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            if (req.all or req.nodes.len == 0) {
                var nit = self.core_state.nodes.iterator();
                while (nit.next()) |e| {
                    const n = e.value_ptr.*;
                    if (n.approved and !n.removed) {
                        try targets.append(arena, try arena.dupe(u8, n.id));
                    }
                }
            } else {
                for (req.nodes) |want| {
                    var nit = self.core_state.nodes.iterator();
                    while (nit.next()) |e| {
                        const n = e.value_ptr.*;
                        if (!n.approved or n.removed) continue;
                        if (std.mem.eql(u8, n.id, want) or std.mem.eql(u8, n.name, want)) {
                            try targets.append(arena, try arena.dupe(u8, n.id));
                            break;
                        }
                    }
                }
            }
        }
        if (targets.items.len == 0) {
            return .{ .version = target_ver, .nodes = &.{} };
        }

        const rid = req.rollout_id orelse try self.gen_id(arena, "ro");
        const cursor_start = self.stream_hub.current_seq();
        try self.commit(.{ .rollout_started = .{
            .rollout_id = rid,
            .version = target_ver,
            .node_ids = targets.items,
        } });

        if (!req.no_wait) {
            const deadline = std.Io.Clock.real.now(self.io).toMilliseconds() + 90_000;
            var cursor = cursor_start;
            while (true) {
                var all_done = true;
                {
                    self.state_mu.lockUncancelable(self.io);
                    defer self.state_mu.unlock(self.io);
                    if (self.core_state.rollouts.get(rid)) |ro| {
                        if (!ro.cancelled) {
                            for (ro.nodes.items) |rn| {
                                if (!rn.done) {
                                    all_done = false;
                                    break;
                                }
                            }
                        }
                    }
                }
                if (all_done) break;
                const now = std.Io.Clock.real.now(self.io).toMilliseconds();
                if (now >= deadline) break;
                cursor = try self.stream_hub.wait_change(cursor, @min(500, deadline - now));
            }
        }

        const nodes_out = try self.collect_rollout_updates(arena, rid);
        return .{
            .version = target_ver,
            .nodes = nodes_out,
            .rollout_id = rid,
        };
    }

    pub fn collect_rollout_updates(
        self: *Runtime,
        arena: std.mem.Allocator,
        rollout_id: []const u8,
    ) ![]schema.NodeUpdate {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const ro = self.core_state.rollouts.get(rollout_id) orelse return &.{};
        var out: std.ArrayList(schema.NodeUpdate) = .empty;
        for (ro.nodes.items) |rn| {
            const nr = self.core_state.nodes.get(rn.node_id);
            const nname = if (nr) |n| n.name else rn.node_id;
            const nver = if (nr) |n| n.version else "";
            const detail = if (!rn.done)
                (if (ro.cancelled) "cancelled" else "in_progress")
            else
                rn.detail;
            try out.append(arena, .{
                .node_id = try arena.dupe(u8, rn.node_id),
                .name = try arena.dupe(u8, nname),
                .from = try arena.dupe(u8, nver),
                .to = try arena.dupe(u8, ro.version),
                .ok = rn.ok,
                .detail = try arena.dupe(u8, detail),
            });
        }
        return out.items;
    }

    fn send_node_update_async(self: *Runtime, rollout_id: []const u8, node_id: []const u8, target_ver: []const u8) void {
        if (!self.enter_worker()) return;
        var spawned = false;
        defer if (!spawned) self.exit_worker();
        const Arg = struct { rt: *Runtime, rollout_id: []const u8, node_id: []const u8, target_ver: []const u8 };
        const arg = self.gpa.create(Arg) catch return;
        arg.* = .{
            .rt = self,
            .rollout_id = self.gpa.dupe(u8, rollout_id) catch {
                self.gpa.destroy(arg);
                return;
            },
            .node_id = self.gpa.dupe(u8, node_id) catch {
                self.gpa.free(arg.rollout_id);
                self.gpa.destroy(arg);
                return;
            },
            .target_ver = self.gpa.dupe(u8, target_ver) catch {
                self.gpa.free(arg.rollout_id);
                self.gpa.free(arg.node_id);
                self.gpa.destroy(arg);
                return;
            },
        };
        const t = std.Thread.spawn(.{}, struct {
            fn run(a_ptr: *Arg) void {
                defer {
                    const rt = a_ptr.rt;
                    rt.gpa.free(a_ptr.rollout_id);
                    rt.gpa.free(a_ptr.node_id);
                    rt.gpa.free(a_ptr.target_ver);
                    rt.gpa.destroy(a_ptr);
                    rt.exit_worker();
                }
                var arena_st = std.heap.ArenaAllocator.init(a_ptr.rt.gpa);
                defer arena_st.deinit();
                const arena = arena_st.allocator();

                const ch_str: []const u8 = if (std.mem.findScalar(u8, a_ptr.target_ver, '-') != null)
                    "dev"
                else
                    a_ptr.rt.hub_home.config.update_channel;
                const rep = a_ptr.rt.fleet_srv.send_update(arena, a_ptr.node_id, .{
                    .version = a_ptr.target_ver,
                    .channel = ch_str,
                    .rollout_id = a_ptr.rollout_id,
                }) catch |err| {
                    a_ptr.rt.commit(.{ .rollout_node_result = .{
                        .rollout_id = a_ptr.rollout_id,
                        .node_id = a_ptr.node_id,
                        .ok = false,
                        .detail = @errorName(err),
                    } }) catch {};
                    return;
                };
                if (!rep.ok) {
                    if (a_ptr.rt.push_node_update_from_hub(arena, a_ptr.rollout_id, a_ptr.node_id, a_ptr.target_ver, ch_str)) |_| {
                        a_ptr.rt.commit(.{ .rollout_node_result = .{
                            .rollout_id = a_ptr.rollout_id,
                            .node_id = a_ptr.node_id,
                            .ok = true,
                            .detail = "uploaded from hub",
                        } }) catch {};
                        return;
                    } else |_| {}
                }
                a_ptr.rt.commit(.{ .rollout_node_result = .{
                    .rollout_id = a_ptr.rollout_id,
                    .node_id = a_ptr.node_id,
                    .ok = rep.ok,
                    .detail = rep.detail,
                } }) catch {};
            }
        }.run, .{arg}) catch {
            self.gpa.free(arg.rollout_id);
            self.gpa.free(arg.node_id);
            self.gpa.free(arg.target_ver);
            self.gpa.destroy(arg);
            return;
        };
        spawned = true;
        t.detach();
    }

    fn push_node_update_from_hub(
        self: *Runtime,
        arena: std.mem.Allocator,
        rollout_id: []const u8,
        node_id: []const u8,
        target_ver: []const u8,
        ch_str: []const u8,
    ) !void {
        var node_os: []const u8 = "linux";
        var node_arch: []const u8 = "";
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            if (self.node_tele.get(node_id)) |nt| {
                if (nt.inventory) |inv| {
                    if (inv.os.len > 0) node_os = try arena.dupe(u8, inv.os);
                    if (inv.arch.len > 0) node_arch = try arena.dupe(u8, inv.arch);
                }
            }
        }
        var node_ver: []const u8 = "0.0.0";
        {
            self.state_mu.lockUncancelable(self.io);
            defer self.state_mu.unlock(self.io);
            if (self.core_state.nodes.get(node_id)) |nr| {
                if (node_arch.len == 0 and nr.arch.len > 0) node_arch = try arena.dupe(u8, nr.arch);
                if (nr.version.len > 0) node_ver = try arena.dupe(u8, nr.version);
            }
        }
        const want_asset = u_store.asset_name_for(.node, node_os, node_arch) orelse return error.UnsupportedTarget;
        const ch_enum: u_ver.Channel = if (std.mem.eql(u8, ch_str, "dev")) .dev else .stable;
        const rel = (try u_store.check_latest_for_asset(
            arena,
            self.io,
            self.hub_home.config.update_repo,
            ch_enum,
            node_ver,
            want_asset,
            target_ver,
        )) orelse return error.ReleaseNotFound;

        const dl = try u_store.download_release_asset(self.gpa, self.io, rel);
        defer self.gpa.free(dl.bytes);

        const hex_chars = "0123456789abcdef";
        const chunk_max: usize = 128 * 1024;
        const hex_buf = try arena.alloc(u8, chunk_max * 2);
        var off: usize = 0;
        var ready = false;
        while (off < dl.bytes.len or dl.bytes.len == 0) {
            const end = @min(off + chunk_max, dl.bytes.len);
            const slice = dl.bytes[off..end];
            for (slice, 0..) |b, i| {
                hex_buf[i * 2] = hex_chars[b >> 4];
                hex_buf[i * 2 + 1] = hex_chars[b & 0x0f];
            }
            const up_rep = try self.fleet_srv.upload_update(arena, node_id, .{
                .rollout_id = rollout_id,
                .version = rel.tag,
                .sha256 = &dl.sha256_hex,
                .offset = off,
                .total_bytes = dl.bytes.len,
                .hex = hex_buf[0 .. slice.len * 2],
                .eof = (end == dl.bytes.len),
            });
            off = end;
            ready = up_rep.ready;
            if (dl.bytes.len == 0) break;
        }
        if (!ready) return error.UploadIncomplete;

        const act = try self.fleet_srv.send_update(arena, node_id, .{
            .version = rel.tag,
            .channel = ch_str,
            .rollout_id = rollout_id,
        });
        if (!act.ok) return error.ActivateFailed;
    }

    fn init_sleeve_devices(self: *Runtime) void {
        if (self.hub_home.config.sleeve_devices.len == 0) return;
        self.meta_mu.lockUncancelable(self.io);
        defer self.meta_mu.unlock(self.io);
        for (self.hub_home.config.sleeve_devices) |dp| {
            const k = self.gpa.dupe(u8, dp) catch continue;
            self.device_inodes.put(self.gpa, k, stat_device_inode(self.io, dp)) catch {
                self.gpa.free(k);
            };
        }
    }

    fn poll_sleeve_devices(self: *Runtime) void {
        if (self.hub_home.config.sleeve_devices.len == 0) return;
        var ev_msgs: [16]struct { path: []const u8, code: []const u8, level: schema.Level } = undefined;
        var ev_n: usize = 0;
        {
            self.meta_mu.lockUncancelable(self.io);
            defer self.meta_mu.unlock(self.io);
            for (self.hub_home.config.sleeve_devices) |dp| {
                const cur = stat_device_inode(self.io, dp);
                const gop = self.device_inodes.getOrPut(self.gpa, dp) catch continue;
                if (!gop.found_existing) {
                    gop.key_ptr.* = self.gpa.dupe(u8, dp) catch dp;
                    gop.value_ptr.* = cur;
                    continue;
                }
                const prev = gop.value_ptr.*;
                if (prev != cur) {
                    gop.value_ptr.* = cur;
                    if (ev_n < ev_msgs.len) {
                        if (prev == null and cur != null) {
                            ev_msgs[ev_n] = .{ .path = dp, .code = "device_attached", .level = .info };
                            ev_n += 1;
                        } else if (prev != null and cur == null) {
                            ev_msgs[ev_n] = .{ .path = dp, .code = "device_detached", .level = .warn };
                            ev_n += 1;
                        } else if (prev != null and cur != null) {
                            ev_msgs[ev_n] = .{ .path = dp, .code = "device_reattached", .level = .info };
                            ev_n += 1;
                        }
                    }
                }
            }
        }
        for (ev_msgs[0..ev_n]) |em| {
            self.record_hub_event(.guardrail, em.code, em.path, em.code, em.level);
        }
    }

    pub fn stat_device_inode(io: std.Io, path: []const u8) ?u64 {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        return @intCast(st.inode);
    }

    pub fn advertise_addrs(self: *Runtime, arena: std.mem.Allocator) ![]const []const u8 {
        if (self.hub_home.config.advertise_addrs.len > 0) {
            return dupe_str_slice(arena, self.hub_home.config.advertise_addrs);
        }
        const port = self.fleet_srv.listen_port();
        const a1 = try std.fmt.allocPrint(arena, "127.0.0.1:{d}", .{port});
        const slice = try arena.alloc([]const u8, 1);
        slice[0] = a1;
        return slice;
    }
};

fn try_dupe(a: std.mem.Allocator, s: []const u8) []const u8 {
    return a.dupe(u8, s) catch s;
}

fn dupe_str_slice(a: std.mem.Allocator, items: []const []const u8) []const []const u8 {
    const out = a.alloc([]const u8, items.len) catch return &.{};
    for (items, 0..) |it, i| out[i] = a.dupe(u8, it) catch it;
    return out;
}

fn map_proto_harness(h: d_proto.Harness) schema.Harness {
    return switch (h) {
        .claude => .claude,
        .codex => .codex,
        .grok => .grok,
        .pi_vendor => .pi_vendor,
        .pi_local => .pi_local,
        .antigravity => .antigravity,
    };
}

fn harness_program(harness: model.Harness) []const u8 {
    return switch (harness) {
        .claude => "claude",
        .codex => "codex",
        .grok => "grok",
        .pi_vendor, .pi_local => "pi",
        .antigravity => "agy",
    };
}

fn doctor_eligible(health: []const schema.DoctorHarness, harness: model.Harness) bool {
    for (health) |check| {
        if (std.mem.eql(u8, check.name, harness_program(harness))) return check.eligible;
    }
    return false;
}

fn quota_exit_cause(kind: d_proto.ErrorClass) ?model.ExitCause {
    return switch (kind) {
        .quota => .quota_exhausted,
        .auth => .auth_error,
        else => null,
    };
}

pub fn schema_to_model_harness(h: schema.Harness) model.Harness {
    return switch (h) {
        .claude => .claude,
        .codex => .codex,
        .grok => .grok,
        .pi_vendor => .pi_vendor,
        .pi_local => .pi_local,
        .antigravity => .antigravity,
        .unknown => .pi_local,
    };
}

pub fn model_to_schema_harness(h: model.Harness) schema.Harness {
    return switch (h) {
        .claude => .claude,
        .codex => .codex,
        .grok => .grok,
        .pi_vendor => .pi_vendor,
        .pi_local => .pi_local,
        .antigravity => .antigravity,
    };
}

fn map_tool_kind(t: d_proto.ToolKind) schema.ToolKind {
    return switch (t) {
        .command => .command,
        .read => .read,
        .edit => .edit,
        .search => .search,
        .web => .web,
        .mcp => .mcp,
        .subagent => .subagent,
        .other => .other,
    };
}

fn sleeve_to_schema(arena: std.mem.Allocator, sl: state.SleeveState, live: Runtime.LiveIncMeta) !schema.Sleeve {
    var targets = try arena.alloc(schema.Harness, sl.target_len);
    for (0..sl.target_len) |i| targets[i] = model_to_schema_harness(sl.targets[i]);

    const inc_s: ?schema.Incarnation = if (sl.inc) |inc| .{
        .g = inc.g,
        .mode = switch (inc.mode) {
            .headless => .headless,
            .pane => .pane,
        },
        .harness = model_to_schema_harness(inc.harness),
        .subscription = switch (inc.harness) {
            .claude => .claude,
            .codex => .codex,
            .grok => .grok,
            .pi_local => .local,
            .pi_vendor => .api,
            .antigravity => .antigravity,
        },
        .provider = try arena.dupe(u8, inc.provider),
        .model = try arena.dupe(u8, inc.model_name),
        .effort = if (inc.effort) |e| try arena.dupe(u8, e) else null,
        .native_id = if (inc.native_id) |n| try arena.dupe(u8, n) else null,
        .activity = .{
            .state = switch (inc.activity) {
                .booting => .booting,
                .idle => .idle,
                .delivering => .delivering,
                .working => .working,
                .blocked => .blocked,
                .interrupting => .interrupting,
                .compacting => .compacting,
                .ended => .ended,
                .unknown => .unknown,
            },
            .since_ms = .{ .ms = inc.last_event_ms },
            .request_id = if (inc.delivered_request_id) |r| try arena.dupe(u8, r) else null,
        },
        .started_at_ms = .{ .ms = inc.started_at_ms },
        .turn = inc.turn,
        .context_tokens = inc.context_tokens,
        .context_window = if (inc.context_window > 0) inc.context_window else live.context_window,
        .memory_max_bytes = live.memory_max_bytes,
    } else null;

    return .{
        .id = try arena.dupe(u8, sl.id),
        .name = try arena.dupe(u8, sl.name),
        .workspace_id = try arena.dupe(u8, sl.workspace_id),
        .parent_id = if (sl.parent_id) |p| try arena.dupe(u8, p) else null,
        .role = switch (sl.role) {
            .envoy => .envoy,
            .root => .root,
            .child => .child,
        },
        .lifecycle = switch (sl.lifecycle) {
            .provisioning => .provisioning,
            .launching => .launching,
            .running => .running,
            .recovering => .recovering,
            .resleeving => .resleeving,
            .stopping => .stopping,
            .stopped => .stopped,
            .parked => .parked,
            .removed => .removed,
        },
        .park_reason = if (sl.park_reason) |pr| @tagName(pr) else null,
        .path = try arena.dupe(u8, sl.path),
        .resleeve_to = targets,
        .branch = if (sl.branch) |b| try arena.dupe(u8, b) else null,
        .view = switch (sl.layout) {
            .worktree => .worktree,
            .readonly => .readonly,
            .shared => null,
        },
        .incarnation = inc_s,
        .queued = sl.queued.items.len,
        .oldest_queued_at_ms = if (sl.queued.items.len > 0) .{ .ms = sl.queued.items[0].queued_at_ms } else null,
        .budget_used = sl.budget_used,
        .budget_limit = sl.budget_limit,
        .d9 = sl.d9,
    };
}

fn approval_to_schema(arena: std.mem.Allocator, ar: state.ApprovalRecord) !schema.Approval {
    const opts = if (ar.kind == .tool) blk: {
        const s = try arena.alloc(schema.Decision, 3);
        s[0] = .allow_once;
        s[1] = .allow_session;
        s[2] = .deny;
        break :blk s;
    } else blk: {
        const s = try arena.alloc(schema.Decision, 2);
        s[0] = .allow_once;
        s[1] = .deny;
        break :blk s;
    };
    return .{
        .id = try arena.dupe(u8, ar.id),
        .sleeve_id = try arena.dupe(u8, ar.sleeve_id),
        .kind = switch (ar.kind) {
            .tool => .tool,
            .action => .action,
        },
        .title = try arena.dupe(u8, ar.title),
        .summary = try arena.dupe(u8, ar.summary),
        .options = opts,
        .requested_at_ms = .{ .ms = ar.requested_at_ms },
        .timeout_at_ms = .{ .ms = ar.timeout_at_ms },
        .state = switch (ar.state) {
            .pending => .pending,
            .approved => .approved,
            .denied => .denied,
            .expired => .expired,
            .cancelled => .cancelled,
            .fenced => .fenced,
            .abandoned => .abandoned,
        },
        .decision = if (ar.verdict) |v| switch (v) {
            .allow_once => .allow_once,
            .allow_session => .allow_session,
            .deny => .deny,
        } else null,
        .decided_by = if (ar.decided_by) |p| switch (p) {
            .owner => .owner,
            .envoy => .envoy,
            .rule => .rule,
            .system, .sleeve => .autonomous,
        } else null,
        .decided_at_ms = if (ar.decided_at_ms) |m| .{ .ms = m } else null,
    };
}

fn clip_utf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

fn resolve_hub_lan_ip(
    arena: std.mem.Allocator,
    io: std.Io,
    advertise_addrs: []const []const u8,
    proxy_listen: ?[]const u8,
) ?[]const u8 {
    for (advertise_addrs) |addr| {
        const h = listening_ports.extract_host(addr);
        if (listening_ports.is_non_loopback_host(h)) return arena.dupe(u8, h) catch null;
    }
    if (proxy_listen) |pl| {
        const h = listening_ports.extract_host(pl);
        if (listening_ports.is_non_loopback_host(h)) return arena.dupe(u8, h) catch null;
    }
    return listening_ports.primary_lan_ip(arena, io);
}

fn normalize_connect_url(arena: std.mem.Allocator, listen_addr: []const u8, bound_port: u16) ![]const u8 {
    var host: []const u8 = listen_addr;
    var port_str: ?[]const u8 = null;
    if (std.mem.startsWith(u8, listen_addr, "[")) {
        if (std.mem.findScalar(u8, listen_addr, ']')) |close| {
            host = listen_addr[1..close];
            if (close + 1 < listen_addr.len and listen_addr[close + 1] == ':') {
                port_str = listen_addr[close + 2 ..];
            }
        }
    } else if (std.mem.startsWith(u8, listen_addr, ":::")) {
        host = "::";
        port_str = listen_addr[":::".len..];
    } else if (std.mem.eql(u8, listen_addr, "::")) {
        host = "::";
    } else if (std.mem.findScalarLast(u8, listen_addr, ':')) |colon| {
        if (std.mem.findScalar(u8, listen_addr[0..colon], ':') == null) {
            host = listen_addr[0..colon];
            port_str = listen_addr[colon + 1 ..];
        }
    }

    const connect_host: []const u8 = if (host.len == 0 or std.mem.eql(u8, host, "0.0.0.0") or std.mem.eql(u8, host, "*"))
        "127.0.0.1"
    else if (std.mem.eql(u8, host, "::"))
        "::1"
    else
        host;
    const bracket_host = std.mem.findScalar(u8, connect_host, ':') != null;

    if (bound_port != 0) {
        return if (bracket_host)
            std.fmt.allocPrint(arena, "http://[{s}]:{d}", .{ connect_host, bound_port })
        else
            std.fmt.allocPrint(arena, "http://{s}:{d}", .{ connect_host, bound_port });
    }
    if (port_str) |p| {
        if (p.len > 0) {
            return if (bracket_host)
                std.fmt.allocPrint(arena, "http://[{s}]:{s}", .{ connect_host, p })
            else
                std.fmt.allocPrint(arena, "http://{s}:{s}", .{ connect_host, p });
        }
    }
    return if (bracket_host)
        std.fmt.allocPrint(arena, "http://[{s}]", .{connect_host})
    else
        std.fmt.allocPrint(arena, "http://{s}", .{connect_host});
}

fn takeover_argv(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    harness: model.Harness,
    native_id: ?[]const u8,
    shell: bool,
) ![]const []const u8 {
    const raw_shell = env.get("SHELL") orelse "/bin/sh";
    const shell_path = if (raw_shell.len > 0) raw_shell else "/bin/sh";
    if (shell or harness == .antigravity) {
        const argv = try arena.alloc([]const u8, 1);
        argv[0] = try arena.dupe(u8, shell_path);
        return argv;
    }
    const clean_id: ?[]const u8 = if (native_id) |id| (if (id.len > 0) id else null) else null;
    if (clean_id) |id| {
        const argv = try arena.alloc([]const u8, 3);
        switch (harness) {
            .claude => {
                argv[0] = "claude";
                argv[1] = "--resume";
            },
            .codex => {
                argv[0] = "codex";
                argv[1] = "resume";
            },
            .pi_local, .pi_vendor => {
                argv[0] = "pi";
                argv[1] = "--session";
            },
            .grok => {
                argv[0] = "grok";
                argv[1] = "--resume";
            },
            .antigravity => unreachable,
        }
        argv[2] = try arena.dupe(u8, id);
        return argv;
    }
    const argv = try arena.alloc([]const u8, 1);
    argv[0] = switch (harness) {
        .claude => "claude",
        .codex => "codex",
        .pi_local, .pi_vendor => "pi",
        .grok => "grok",
        .antigravity => unreachable,
    };
    return argv;
}

fn is_wildcard_bind(bind: []const u8) bool {
    return bind.len == 0 or
        std.mem.eql(u8, bind, "0.0.0.0") or
        std.mem.eql(u8, bind, "::") or
        std.mem.eql(u8, bind, "*");
}

fn is_port_covered(previews: []const schema.Preview, node_id: ?[]const u8, port: u32) bool {
    for (previews) |p| {
        if (p.port != port) continue;
        if (node_id == null and p.node_id == null) return true;
        if (node_id != null and p.node_id != null and std.mem.eql(u8, node_id.?, p.node_id.?)) return true;
    }
    return false;
}

const default_envoy_notes = "# Envoy Notes\n\nPersistent notes preserved across compactions and handoffs.\n";

fn ensure_envoy_notes(io: std.Io, gpa: std.mem.Allocator, envoy_dir: []const u8) void {
    std.Io.Dir.cwd().createDirPath(io, envoy_dir) catch return;
    const notes_path = std.fs.path.join(gpa, &.{ envoy_dir, "NOTES.md" }) catch return;
    defer gpa.free(notes_path);
    if (std.Io.Dir.cwd().statFile(io, notes_path, .{})) |_| {
        return;
    } else |err| {
        if (err != error.FileNotFound) return;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = notes_path, .data = default_envoy_notes }) catch {};
}

fn dupe_str_slice_gpa(gpa: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| gpa.free(s);
        if (out.len > 0) gpa.free(out);
    }
    for (items, 0..) |it, i| {
        out[i] = try gpa.dupe(u8, it);
        filled += 1;
    }
    return out;
}

fn host_name_slice(buf: *[256]u8, fallback: []const u8) []const u8 {
    if (comptime builtin.os.tag != .windows) {
        var pbuf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        if (std.posix.gethostname(&pbuf)) |hn| {
            @memcpy(buf[0..hn.len], hn);
            return buf[0..hn.len];
        } else |_| {}
    }
    return fallback;
}

const MemInfoLinux = struct {
    total_bytes: u64 = 0,
    avail_bytes: ?u64 = null,
    swap_used_bytes: ?u64 = null,
};

fn read_proc_trimmed(arena: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) ?[]const u8 {
    if (comptime builtin.os.tag != .linux) return null;
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var out: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    var bufs = [_][]u8{&tmp};
    while (out.items.len < max_bytes) {
        const n = f.readStreaming(io, &bufs) catch break;
        if (n == 0) break;
        out.appendSlice(arena, tmp[0..n]) catch break;
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

fn read_cpu_model_linux(arena: std.mem.Allocator, io: std.Io) ?[]const u8 {
    if (comptime builtin.os.tag != .linux) return null;
    const raw = read_proc_trimmed(arena, io, "/proc/cpuinfo", 16 * 1024) orelse return null;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (std.mem.eql(u8, key, "model name") or std.mem.eql(u8, key, "Hardware") or std.mem.eql(u8, key, "Processor")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
            if (val.len > 0) return arena.dupe(u8, val) catch null;
        }
    }
    return null;
}

fn parse_proc_kb(line: []const u8) ?u64 {
    const colon = std.mem.findScalar(u8, line, ':') orelse return null;
    const rest = std.mem.trimStart(u8, line[colon + 1 ..], " \t");
    var it = std.mem.tokenizeAny(u8, rest, " \t\r");
    const num = it.next() orelse return null;
    return std.fmt.parseInt(u64, num, 10) catch null;
}

fn read_meminfo_linux(io: std.Io) MemInfoLinux {
    if (comptime builtin.os.tag != .linux) return .{};
    var f = std.Io.Dir.cwd().openFile(io, "/proc/meminfo", .{}) catch return .{};
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var total_read: usize = 0;
    while (total_read < buf.len) {
        var slice_arr = [_][]u8{buf[total_read..]};
        const n = f.readStreaming(io, &slice_arr) catch break;
        if (n == 0) break;
        total_read += n;
    }
    var out: MemInfoLinux = .{};
    var swap_total: ?u64 = null;
    var swap_free: ?u64 = null;
    var lines = std.mem.splitScalar(u8, buf[0..total_read], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "MemTotal:")) {
            if (parse_proc_kb(line)) |kb| out.total_bytes = kb *| 1024;
        } else if (std.mem.startsWith(u8, line, "MemAvailable:")) {
            if (parse_proc_kb(line)) |kb| out.avail_bytes = kb *| 1024;
        } else if (std.mem.startsWith(u8, line, "SwapTotal:")) {
            if (parse_proc_kb(line)) |kb| swap_total = kb *| 1024;
        } else if (std.mem.startsWith(u8, line, "SwapFree:")) {
            if (parse_proc_kb(line)) |kb| swap_free = kb *| 1024;
        }
    }
    if (swap_total) |st| {
        if (swap_free) |sf| out.swap_used_bytes = st -| sf;
    }
    return out;
}

fn read_loadavg1_linux(io: std.Io) ?f64 {
    if (comptime builtin.os.tag != .linux) return null;
    var f = std.Io.Dir.cwd().openFile(io, "/proc/loadavg", .{}) catch return null;
    defer f.close(io);
    var buf: [128]u8 = undefined;
    var bufs = [_][]u8{&buf};
    const n = f.readStreaming(io, &bufs) catch return null;
    if (n == 0) return null;
    var it = std.mem.tokenizeAny(u8, buf[0..n], " \t\r\n");
    const first = it.next() orelse return null;
    return std.fmt.parseFloat(f64, first) catch null;
}

fn read_cpu_times_linux(io: std.Io) ?struct { total: u64, idle: u64 } {
    if (comptime builtin.os.tag != .linux) return null;
    var f = std.Io.Dir.cwd().openFile(io, "/proc/stat", .{}) catch return null;
    defer f.close(io);
    var buf: [512]u8 = undefined;
    var bufs = [_][]u8{&buf};
    const n = f.readStreaming(io, &bufs) catch return null;
    if (n == 0) return null;
    const first_line = std.mem.sliceTo(buf[0..n], '\n');
    var it = std.mem.tokenizeAny(u8, first_line, " \t\r");
    const label = it.next() orelse return null;
    if (!std.mem.eql(u8, label, "cpu")) return null;
    var total: u64 = 0;
    var idle: u64 = 0;
    var idx: usize = 0;
    while (it.next()) |tok| : (idx += 1) {
        const v = std.fmt.parseInt(u64, tok, 10) catch break;
        total +|= v;
        if (idx == 3 or idx == 4) idle +|= v;
    }
    if (total == 0) return null;
    return .{ .total = total, .idle = idle };
}
