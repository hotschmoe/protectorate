const std = @import("std");
const tiger = @import("../tiger.zig");
const model = @import("../core/model.zig");
const event = @import("../core/event.zig");
const intent = @import("../core/intent.zig");
const state = @import("../core/state.zig");
const snapshot = @import("../core/snapshot.zig");
const apply = @import("../core/apply.zig");
const ccodec = @import("../core/codec.zig");
const extract = @import("../history/extract.zig");
const drv_proto = @import("../drivers/protocol.zig");
const drv_claude = @import("../drivers/claude.zig");
const drv_codex = @import("../drivers/codex.zig");
const drv_grok = @import("../drivers/grok.zig");
const drv_pi = @import("../drivers/pi.zig");
const drv_agy = @import("../drivers/antigravity.zig");
const sbox = @import("../sandbox/spec.zig");
const upd_ver = @import("../update/version.zig");
const qr = @import("../qr.zig");
const schema = @import("../api/schema.zig");
const admission = @import("../core/admission.zig");
const ext_manifest = @import("../core/extension_manifest.zig");
const inbox_policy = @import("../core/inbox_policy.zig");
const byte_ring = @import("../net/byte_ring.zig");
const q_select = @import("../quota/select.zig");
const lports = @import("../listening_ports.zig");

const CoreWorld = struct {
    gpa: std.mem.Allocator,
    st: state.State,
    rng: std.Random,
    now_ms: i64 = 1_700_000_000_000,
    next_seq: u64 = 1,
    next_id: u64 = 1,
    log_blobs: std.ArrayList([]u8) = .empty,
    sleeve_ids: std.ArrayList([]const u8) = .empty,
    approval_ids: std.ArrayList([]const u8) = .empty,
    node_ids: std.ArrayList([]const u8) = .empty,
    job_ids: std.ArrayList([]const u8) = .empty,
    rollout_ids: std.ArrayList([]const u8) = .empty,
    envoy_created: bool = false,

    fn init(gpa: std.mem.Allocator, rng: std.Random) CoreWorld {
        return .{
            .gpa = gpa,
            .st = state.State.init(gpa),
            .rng = rng,
        };
    }

    fn deinit(self: *CoreWorld) void {
        for (self.log_blobs.items) |b| self.gpa.free(b);
        self.log_blobs.deinit(self.gpa);
        for (self.sleeve_ids.items) |s| self.gpa.free(s);
        self.sleeve_ids.deinit(self.gpa);
        for (self.approval_ids.items) |s| self.gpa.free(s);
        self.approval_ids.deinit(self.gpa);
        for (self.node_ids.items) |s| self.gpa.free(s);
        self.node_ids.deinit(self.gpa);
        for (self.job_ids.items) |s| self.gpa.free(s);
        self.job_ids.deinit(self.gpa);
        for (self.rollout_ids.items) |s| self.gpa.free(s);
        self.rollout_ids.deinit(self.gpa);
        self.st.deinit();
    }

    fn apply_checked(self: *CoreWorld, ev: event.Event, intents: *std.ArrayList(intent.Intent)) !bool {
        const se = event.StampedEvent{
            .seq = self.next_seq,
            .ts_ms = self.now_ms,
            .event = ev,
        };
        var blob: std.ArrayList(u8) = .empty;
        errdefer blob.deinit(self.gpa);
        try ccodec.encode_stamped(self.gpa, se, &blob);

        var dec_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer dec_arena.deinit();
        const decoded = try ccodec.decode_stamped(dec_arena.allocator(), blob.items);
        tiger.assert(decoded.seq == se.seq and decoded.ts_ms == se.ts_ms);
        tiger.assert(std.meta.activeTag(decoded.event) == std.meta.activeTag(se.event));

        const changed = apply.apply(self.gpa, &self.st, se, intents) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                blob.deinit(self.gpa);
                return false;
            },
        };
        if (!changed) {
            blob.deinit(self.gpa);
            return false;
        }
        try self.log_blobs.append(self.gpa, try blob.toOwnedSlice(self.gpa));
        self.next_seq += 1;
        check_invariants(self.gpa, &self.st);
        return true;
    }

    fn drive_intents(self: *CoreWorld, intents: []const intent.Intent) !void {
        var depth: usize = 0;
        var queue: std.ArrayList(intent.Intent) = .empty;
        defer queue.deinit(self.gpa);
        try queue.appendSlice(self.gpa, intents);

        while (queue.items.len > 0 and depth < 16) : (depth += 1) {
            const it = queue.orderedRemove(0);
            var sub_intents: std.ArrayList(intent.Intent) = .empty;
            defer sub_intents.deinit(self.gpa);
            self.now_ms += 10;

            switch (it) {
                .provision_worktree => |p| {
                    if (self.rng.uintLessThan(u8, 12) == 0) {
                        _ = try self.apply_checked(.{ .provision_failed = .{ .sleeve_id = p.sleeve_id, .reason = "sim disk full" } }, &sub_intents);
                    } else {
                        _ = try self.apply_checked(.{ .provisioned = .{ .sleeve_id = p.sleeve_id, .branch = "pt/sim" } }, &sub_intents);
                    }
                },
                .launch_incarnation => |l| {
                    if (try self.apply_checked(.{ .launched = .{
                        .sleeve_id = l.sleeve_id,
                        .g = l.g,
                        .harness = l.harness,
                        .mode = l.mode,
                        .model_name = l.model_name,
                        .provider = l.provider,
                        .effort = l.effort,
                    } }, &sub_intents)) {
                        _ = try self.apply_checked(.{ .session_bound = .{
                            .sleeve_id = l.sleeve_id,
                            .g = l.g,
                            .native_id = "sim-native-1",
                        } }, &sub_intents);
                    }
                },
                .deliver_prompt => |dp| {
                    _ = try self.apply_checked(.{ .prompt_delivered = .{ .sleeve_id = dp.sleeve_id, .g = dp.g, .request_id = dp.request_id } }, &sub_intents);
                    _ = try self.apply_checked(.{ .prompt_acked = .{ .sleeve_id = dp.sleeve_id, .g = dp.g, .request_id = dp.request_id, .confirmed = true } }, &sub_intents);
                    const is_mail = std.mem.startsWith(u8, dp.request_id, "mail-");
                    _ = try self.apply_checked(.{ .turn_started = .{ .sleeve_id = dp.sleeve_id, .g = dp.g, .request_id = dp.request_id, .from_agent_mail = is_mail } }, &sub_intents);
                },
                .kill_incarnation => |k| {
                    _ = try self.apply_checked(.{ .exited = .{
                        .sleeve_id = k.sleeve_id,
                        .g = k.g,
                        .cause = .killed,
                        .requested = !k.recover,
                    } }, &sub_intents);
                },
                .interrupt_incarnation => |k| {
                    const sl = self.st.sleeves.get(k.sleeve_id) orelse continue;
                    const inc = sl.inc orelse continue;
                    if (inc.harness == .antigravity) {
                        _ = try self.apply_checked(.{ .turn_settled = .{
                            .sleeve_id = k.sleeve_id,
                            .g = k.g,
                            .turn_end = .cancelled,
                            .context_tokens = 0,
                            .context_window = 0,
                        } }, &sub_intents);
                        _ = try self.apply_checked(.{ .exited = .{
                            .sleeve_id = k.sleeve_id,
                            .g = k.g,
                            .cause = .killed,
                            .requested = true,
                        } }, &sub_intents);
                    } else {
                        _ = try self.apply_checked(.{ .turn_settled = .{
                            .sleeve_id = k.sleeve_id,
                            .g = k.g,
                            .turn_end = .cancelled,
                            .context_tokens = 0,
                            .context_window = 0,
                        } }, &sub_intents);
                    }
                },
                .dispatch_job => |dj| {
                    const attempt: u32 = if (self.st.jobs.get(dj.job_id)) |j| j.attempt else 1;
                    _ = try self.apply_checked(.{ .job_submitted = .{ .job_id = dj.job_id, .node_id = dj.node_id, .attempt = attempt } }, &sub_intents);
                },
                .verify_job => |vj| {
                    const still = self.rng.boolean();
                    _ = try self.apply_checked(.{ .job_verified = .{ .job_id = vj.job_id, .still_running = still, .exit_code = if (still) null else @as(i32, 0) } }, &sub_intents);
                },
                .notify_parent => |np| {
                    if (self.st.sleeves.get(np.child_id)) |csl| {
                        tiger.assert(csl.parent_id != null and std.mem.eql(u8, csl.parent_id.?, np.parent_id));
                    }
                    if (self.st.sleeves.get(np.parent_id)) |psl| {
                        if (psl.lifecycle != .removed and psl.lifecycle != .parked) {
                            const req_id = try std.fmt.allocPrint(self.gpa, "mail-rep-{d}", .{self.next_id});
                            defer self.gpa.free(req_id);
                            self.next_id += 1;
                            _ = try self.apply_checked(.{ .prompt_enqueued = .{
                                .sleeve_id = np.parent_id,
                                .request_id = req_id,
                                .from = np.child_id,
                                .kind = .report,
                                .mode = .queue,
                                .text = "child report",
                            } }, &sub_intents);
                        }
                    }
                },
                .notify_envoy => |ne| {
                    if (self.st.sleeves.get(ne.sleeve_id)) |rsl| {
                        tiger.assert(rsl.role == .root);
                    }
                    if (self.st.sleeves.get(ne.envoy_id)) |esl| {
                        tiger.assert(esl.role == .envoy);
                        if (esl.lifecycle != .removed and esl.lifecycle != .parked) {
                            const prefix = if (ne.is_d9) "mail-erep" else "rep-envoy";
                            const req_id = try std.fmt.allocPrint(self.gpa, "{s}-{d}", .{ prefix, self.next_id });
                            defer self.gpa.free(req_id);
                            self.next_id += 1;
                            _ = try self.apply_checked(.{ .prompt_enqueued = .{
                                .sleeve_id = ne.envoy_id,
                                .request_id = req_id,
                                .from = ne.sleeve_id,
                                .kind = if (ne.is_d9) .agent_mail else .report,
                                .mode = .queue,
                                .text = "sleeve report",
                            } }, &sub_intents);
                        }
                    }
                },
                .compact_incarnation => |ci| {
                    if (self.rng.boolean()) {
                        _ = try self.apply_checked(.{ .compacted = .{
                            .sleeve_id = ci.sleeve_id,
                            .g = ci.g,
                            .tokens_after = 50_000,
                        } }, &sub_intents);
                    } else {
                        _ = try self.apply_checked(.{ .resleeve_requested = .{
                            .sleeve_id = ci.sleeve_id,
                            .harness = .claude,
                            .by = .system,
                            .cause = .handoff,
                        } }, &sub_intents);
                    }
                },
                .send_node_update => |snu| {
                    if (self.rng.uintLessThan(u8, 4) != 0) {
                        _ = try self.apply_checked(.{ .rollout_node_result = .{
                            .rollout_id = snu.rollout_id,
                            .node_id = snu.node_id,
                            .ok = self.rng.uintLessThan(u8, 4) != 0,
                            .detail = "ok",
                        } }, &sub_intents);
                    }
                },
                else => {},
            }
            try queue.appendSlice(self.gpa, sub_intents.items);
        }
    }

    fn step(self: *CoreWorld) !void {
        var intents: std.ArrayList(intent.Intent) = .empty;
        defer intents.deinit(self.gpa);

        self.now_ms += 100 + @as(i64, self.rng.uintLessThan(u32, 40_000));
        const op = self.rng.uintLessThan(u8, 17);

        switch (op) {
            0, 1 => {
                if (self.sleeve_ids.items.len >= 24) {
                    const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                    if (self.st.sleeves.get(sid)) |sl| {
                        if (sl.lifecycle == .stopped or sl.lifecycle == .parked) {
                            const t: [model.max_targets]model.Harness = .{ .pi_local, .claude, .codex };
                            _ = try self.apply_checked(.{ .start_requested = .{
                                .sleeve_id = sid,
                                .targets = t,
                                .target_len = 3,
                                .mode = .headless,
                                .model_name = "hotschmoe-dd",
                                .provider = "hotschmoe-local",
                            } }, &intents);
                        }
                    }
                    try self.drive_intents(intents.items);
                    return;
                }
                // Create envoy once, then roots & children; occasionally test overlap & child limits.
                const id = try std.fmt.allocPrint(self.gpa, "sl-{d}", .{self.next_id});
                self.next_id += 1;
                const role: model.SleeveRole = if (!self.envoy_created) .envoy else if (self.rng.boolean() and self.sleeve_ids.items.len > 0) .child else .root;
                const parent: ?[]const u8 = if (role == .child) self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)] else null;
                const layout: model.Layout = switch (self.rng.uintLessThan(u8, 3)) {
                    0 => .worktree,
                    1 => .readonly,
                    else => .shared,
                };
                const path = if (self.rng.uintLessThan(u8, 6) == 0 and self.sleeve_ids.items.len > 0)
                    try self.gpa.dupe(u8, "/tmp/ws-shared")
                else
                    try std.fmt.allocPrint(self.gpa, "/tmp/ws-{s}", .{id});
                defer self.gpa.free(path);

                const ok = try self.apply_checked(.{ .sleeve_created = .{
                    .sleeve_id = id,
                    .name = id,
                    .role = role,
                    .path = path,
                    .workspace_id = "ws-1",
                    .parent_id = parent,
                    .layout = layout,
                    .budget_limit = if (role == .child) 4 else null,
                    .until_done = if (role == .child and self.rng.boolean()) 2 else 0,
                } }, &intents);
                if (ok) {
                    if (role == .envoy) self.envoy_created = true;
                    try self.sleeve_ids.append(self.gpa, id);
                    // Start newly created sleeve immediately.
                    const t: [model.max_targets]model.Harness = .{ .pi_local, .claude, .codex };
                    _ = try self.apply_checked(.{ .start_requested = .{
                        .sleeve_id = id,
                        .targets = t,
                        .target_len = 3,
                        .mode = .headless,
                        .model_name = "hotschmoe-dd",
                        .provider = "hotschmoe-local",
                    } }, &intents);
                } else {
                    self.gpa.free(id);
                }
            },
            2, 3 => {
                if (self.sleeve_ids.items.len == 0) return;
                const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                const is_mail = self.rng.boolean();
                const from_envoy = is_mail and self.rng.boolean();
                const req = try std.fmt.allocPrint(self.gpa, "{s}-{d}", .{ if (is_mail) "mail" else "own", self.next_id });
                defer self.gpa.free(req);
                self.next_id += 1;
                _ = try self.apply_checked(.{ .prompt_enqueued = .{
                    .sleeve_id = sid,
                    .request_id = req,
                    .from = if (from_envoy) "envoy" else if (is_mail) "sl-worker" else "owner",
                    .kind = if (is_mail) .mail else .prompt,
                    .mode = if (self.rng.uintLessThan(u8, 4) == 0) .steer else .queue,
                    .text = "do step work",
                    .supersede = self.rng.uintLessThan(u8, 8) == 0,
                    .until_done = if (self.rng.uintLessThan(u8, 5) == 0) 2 else null,
                } }, &intents);
            },
            4 => {
                if (self.sleeve_ids.items.len == 0) return;
                const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                if (self.st.sleeves.get(sid)) |sl| {
                    if (sl.inc) |inc| {
                        const ctx: u64 = if (sl.role == .envoy and self.rng.uintLessThan(u8, 3) == 0) model.envoy_context_ceiling + 100 else 1200;
                        _ = try self.apply_checked(.{ .turn_settled = .{
                            .sleeve_id = sid,
                            .g = inc.g,
                            .turn_end = .end_turn,
                            .declared_status = if (self.rng.boolean()) .done else .continuing,
                            .context_tokens = ctx,
                            .context_window = 200_000,
                        } }, &intents);
                    }
                }
            },
            5 => {
                // Loop detection exercise (G6) and streaming heartbeat exercise.
                if (self.sleeve_ids.items.len == 0) return;
                const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                if (self.st.sleeves.get(sid)) |sl| {
                    if (sl.inc) |inc| {
                        if (self.rng.boolean()) {
                            if (self.rng.uintLessThan(u8, 4) != 0) self.now_ms += 60_000;
                            _ = try self.apply_checked(.{ .incarnation_activity = .{
                                .sleeve_id = sid,
                                .g = inc.g,
                            } }, &intents);
                        } else {
                            _ = try self.apply_checked(.{ .tool_activity = .{
                                .sleeve_id = sid,
                                .g = inc.g,
                                .tool_sig = "bash:repeat_same",
                            } }, &intents);
                        }
                    }
                }
            },
            6 => {
                // Request or decide approval (including D9 non-owner denial test).
                if (self.sleeve_ids.items.len == 0) return;
                const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                if (self.approval_ids.items.len > 0 and self.rng.boolean()) {
                    const aid = self.approval_ids.items[self.rng.uintLessThan(usize, self.approval_ids.items.len)];
                    // Try invalid envoy approve on D9 sometimes: oracle verifies state rejects!
                    if (self.rng.uintLessThan(u8, 4) == 0) {
                        _ = try self.apply_checked(.{ .approval_decided = .{
                            .approval_id = aid,
                            .verdict = .allow_once,
                            .by = .envoy,
                        } }, &intents);
                    } else {
                        _ = try self.apply_checked(.{ .approval_decided = .{
                            .approval_id = aid,
                            .verdict = if (self.rng.boolean()) .allow_once else .deny,
                            .by = .owner,
                        } }, &intents);
                    }
                } else if (self.st.sleeves.get(sid)) |sl| {
                    if (sl.inc) |inc| {
                        const aid = try std.fmt.allocPrint(self.gpa, "ap-{d}", .{self.next_id});
                        self.next_id += 1;
                        if (try self.apply_checked(.{ .approval_requested = .{
                            .approval_id = aid,
                            .sleeve_id = sid,
                            .g = inc.g,
                            .kind = if (sl.d9 and self.rng.boolean()) .action else .tool,
                            .title = "bash",
                            .summary = "run command",
                            .is_d9 = sl.d9,
                        } }, &intents)) {
                            try self.approval_ids.append(self.gpa, aid);
                        } else {
                            self.gpa.free(aid);
                        }
                    }
                }
            },
            7 => {
                // Resleeve or crash exit (G2/G3/G4).
                if (self.sleeve_ids.items.len == 0) return;
                const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                if (self.rng.boolean()) {
                    _ = try self.apply_checked(.{ .resleeve_requested = .{
                        .sleeve_id = sid,
                        .harness = .claude,
                        .by = if (self.rng.boolean()) .rule else .owner,
                        .cause = .quota,
                        .inherit_preferences = self.rng.boolean(),
                    } }, &intents);
                } else if (self.st.sleeves.get(sid)) |sl| {
                    if (sl.inc) |inc| {
                        const causes = [_]model.ExitCause{ .crash, .oom, .quota_exhausted, .auth_error };
                        const cause = causes[self.rng.uintLessThan(usize, causes.len)];
                        const quota_reviewed = (cause == .quota_exhausted or cause == .auth_error) and self.rng.boolean();
                        const target = if (inc.harness == .pi_local) model.Harness.codex else .pi_local;
                        const selection: ?event.QuotaSelection = if (quota_reviewed) .{
                            .harness = if (self.rng.boolean()) target else null,
                            .reason = "quota reviewed",
                        } else null;
                        const settled = quota_reviewed and inc.activity == .working;
                        if (settled) {
                            _ = try self.apply_checked(.{ .turn_settled = .{
                                .sleeve_id = sid,
                                .g = inc.g,
                                .turn_end = .@"error",
                                .quota_handoff = .{ .cause = cause, .selection = selection },
                            } }, &intents);
                        }
                        _ = try self.apply_checked(.{ .exited = .{
                            .sleeve_id = sid,
                            .g = inc.g,
                            .cause = cause,
                            .requested = false,
                            .quota_selection = if (settled) null else selection,
                        } }, &intents);
                    }
                }
            },
            8 => {
                // Node registration, approval, connection, presence update.
                if (self.node_ids.items.len < 4 or self.rng.uintLessThan(u8, 3) == 0) {
                    const nid = try std.fmt.allocPrint(self.gpa, "nd-{d}", .{self.next_id});
                    self.next_id += 1;
                    var pk: [32]u8 = undefined;
                    self.rng.bytes(&pk);
                    if (try self.apply_checked(.{ .node_registered = .{ .node_id = nid, .name = nid, .pub_key = pk } }, &intents)) {
                        try self.node_ids.append(self.gpa, nid);
                        _ = try self.apply_checked(.{ .node_approved = .{ .node_id = nid, .name = nid } }, &intents);
                        _ = try self.apply_checked(.{ .node_connected = .{ .node_id = nid, .arch = "x86_64", .version = "v0.7.0" } }, &intents);
                    } else {
                        self.gpa.free(nid);
                    }
                } else {
                    const nid = self.node_ids.items[self.rng.uintLessThan(usize, self.node_ids.items.len)];
                    _ = try self.apply_checked(.{ .node_presence_updated = .{
                        .node_id = nid,
                        .presence = if (self.rng.boolean()) .away else .present,
                    } }, &intents);
                }
            },
            9, 10 => {
                // Queue or settle jobs.
                if (self.job_ids.items.len > 0 and self.rng.boolean()) {
                    const jid = self.job_ids.items[self.rng.uintLessThan(usize, self.job_ids.items.len)];
                    if (self.st.jobs.get(jid)) |job| {
                        if (job.state == .running or job.state == .submitting) {
                            if (self.rng.boolean()) {
                                _ = try self.apply_checked(.{ .job_completed = .{ .job_id = jid, .attempt = job.attempt, .exit_code = 0 } }, &intents);
                            } else {
                                _ = try self.apply_checked(.{ .job_failed = .{ .job_id = jid, .attempt = job.attempt, .err = "exit 1" } }, &intents);
                            }
                        }
                    }
                } else {
                    const jid = try std.fmt.allocPrint(self.gpa, "job-{d}", .{self.next_id});
                    self.next_id += 1;
                    if (try self.apply_checked(.{ .job_queued = .{
                        .job_id = jid,
                        .requested_by = "owner",
                        .on_present = if (self.rng.boolean()) .kill else .idle,
                        .even_if_present = self.rng.boolean(),
                    } }, &intents)) {
                        try self.job_ids.append(self.gpa, jid);
                    } else {
                        self.gpa.free(jid);
                    }
                }
            },
            11 => {
                // Advance time enough to occasionally hit job leases (5m) or silence (15m).
                self.now_ms += if (self.rng.boolean()) model.job_lease_ms + 100 else model.silent_ms + 100;
                _ = try self.apply_checked(.{ .tick = .{} }, &intents);
            },
            12 => {
                if (self.sleeve_ids.items.len > 0) {
                    const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                    _ = try self.apply_checked(.{ .stop_requested = .{ .sleeve_id = sid, .by = .owner } }, &intents);
                }
            },
            13 => {
                if (self.sleeve_ids.items.len > 1) {
                    const sid = self.sleeve_ids.items[1 + self.rng.uintLessThan(usize, self.sleeve_ids.items.len - 1)];
                    _ = try self.apply_checked(.{ .removed = .{ .sleeve_id = sid } }, &intents);
                }
            },
            14 => {
                // Rollout exercise: start rollout across approved nodes or cancel an existing rollout.
                if (self.rollout_ids.items.len > 0 and self.rng.boolean()) {
                    const rid = self.rollout_ids.items[self.rng.uintLessThan(usize, self.rollout_ids.items.len)];
                    _ = try self.apply_checked(.{ .rollout_cancelled = .{ .rollout_id = rid } }, &intents);
                } else if (self.node_ids.items.len > 0) {
                    const max_pick = @min(self.node_ids.items.len, 3);
                    const count = 1 + self.rng.uintLessThan(usize, max_pick);
                    const off = self.rng.uintLessThan(usize, self.node_ids.items.len);
                    var nbuf: [3][]const u8 = undefined;
                    for (0..count) |i| {
                        nbuf[i] = self.node_ids.items[(off + i) % self.node_ids.items.len];
                    }
                    const rid = try std.fmt.allocPrint(self.gpa, "ro-{d}", .{self.next_id});
                    self.next_id += 1;
                    if (try self.apply_checked(.{ .rollout_started = .{
                        .rollout_id = rid,
                        .version = "v0.8.0",
                        .node_ids = nbuf[0..count],
                    } }, &intents)) {
                        try self.rollout_ids.append(self.gpa, rid);
                    } else {
                        self.gpa.free(rid);
                    }
                }
            },
            15 => {
                // Seeded withdraw_prompts check against independent reference list of non-prompt queue items.
                if (self.sleeve_ids.items.len == 0) return;
                const sid = self.sleeve_ids.items[self.rng.uintLessThan(usize, self.sleeve_ids.items.len)];
                var ref_ids: std.ArrayList([]u8) = .empty;
                defer {
                    for (ref_ids.items) |rid| self.gpa.free(rid);
                    ref_ids.deinit(self.gpa);
                }
                var ref_kinds: std.ArrayList(model.MsgKind) = .empty;
                defer ref_kinds.deinit(self.gpa);
                var had_prompt = false;
                if (self.st.sleeves.get(sid)) |sl| {
                    for (sl.queued.items) |item| {
                        if (item.kind == .prompt) {
                            had_prompt = true;
                        } else {
                            try ref_ids.append(self.gpa, try self.gpa.dupe(u8, item.request_id));
                            try ref_kinds.append(self.gpa, item.kind);
                        }
                    }
                }
                const changed = try self.apply_checked(.{ .withdraw_prompts = .{ .sleeve_id = sid } }, &intents);
                tiger.assert(changed == had_prompt);
                if (self.st.sleeves.get(sid)) |sl_after| {
                    tiger.assert(sl_after.queued.items.len == ref_ids.items.len);
                    for (sl_after.queued.items, ref_ids.items, ref_kinds.items) |got, want_id, want_kind| {
                        tiger.assert(std.mem.eql(u8, got.request_id, want_id));
                        tiger.assert(got.kind == want_kind);
                        tiger.assert(got.kind != .prompt);
                    }
                }
            },
            else => {
                if (self.rng.uintLessThan(u8, 3) == 0) {
                    self.now_ms += model.approval_timeout_ms + 100;
                }
                _ = try self.apply_checked(.{ .tick = .{} }, &intents);
            },
        }

        try self.drive_intents(intents.items);
    }

    fn verify_replay_equals_live(self: *const CoreWorld) !void {
        var replayed = state.State.init(self.gpa);
        defer replayed.deinit();

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();

        var dummy_intents: std.ArrayList(intent.Intent) = .empty;
        defer dummy_intents.deinit(self.gpa);

        const mid_idx = self.log_blobs.items.len / 2;
        var mid_snap_bytes: ?[]u8 = null;
        defer if (mid_snap_bytes) |b| self.gpa.free(b);

        for (self.log_blobs.items, 0..) |blob, idx| {
            _ = arena.reset(.retain_capacity);
            const se = try ccodec.decode_stamped(arena.allocator(), blob);
            dummy_intents.clearRetainingCapacity();
            const changed = try apply.apply(self.gpa, &replayed, se, &dummy_intents);
            tiger.assert(changed);
            if (idx + 1 == mid_idx) {
                mid_snap_bytes = try snapshot.encode_state(self.gpa, &replayed);
            }
        }

        const h_live = try self.st.state_hash(self.gpa);
        const h_replay = try replayed.state_hash(self.gpa);
        tiger.assert_fmt(h_live == h_replay, "replay divergence: live=0x{x} replay=0x{x}", .{ h_live, h_replay });

        // Verify full state snapshot roundtrip hash equivalence.
        const full_snap = try snapshot.encode_state(self.gpa, &self.st);
        defer self.gpa.free(full_snap);
        var decoded_full = try snapshot.decode_state(self.gpa, full_snap);
        defer decoded_full.deinit();
        const h_snap = try decoded_full.state_hash(self.gpa);
        tiger.assert_fmt(h_live == h_snap, "snapshot divergence: live=0x{x} snap=0x{x}", .{ h_live, h_snap });

        // Verify mid-log snapshot + tail replay equals live state.
        if (mid_snap_bytes) |mid_bytes| {
            var from_mid = try snapshot.decode_state(self.gpa, mid_bytes);
            defer from_mid.deinit();
            for (self.log_blobs.items[mid_idx..]) |blob| {
                _ = arena.reset(.retain_capacity);
                const se = try ccodec.decode_stamped(arena.allocator(), blob);
                dummy_intents.clearRetainingCapacity();
                const changed = try apply.apply(self.gpa, &from_mid, se, &dummy_intents);
                tiger.assert(changed);
            }
            const h_mid = try from_mid.state_hash(self.gpa);
            tiger.assert_fmt(h_live == h_mid, "mid-snapshot tail replay divergence: live=0x{x} mid=0x{x}", .{ h_live, h_mid });
        }
    }
};

fn check_invariants(gpa: std.mem.Allocator, st: *const state.State) void {
    // I1 + I2: Generation monotonicity, single active writable workspace claim, D9 invariant.
    var active_writable: std.ArrayList([]const u8) = .empty;
    defer active_writable.deinit(gpa);

    var sit = st.sleeves.iterator();
    while (sit.next()) |e| {
        const sl = e.value_ptr.*;
        if (sl.inc) |inc| {
            tiger.assert(inc.g > 0 and inc.g <= sl.next_g);
            if (sl.role == .envoy and inc.activity == .working and inc.turn_is_agent_mail) {
                tiger.assert(sl.d9);
            }
        }
        if (sl.role == .envoy and (sl.inc == null or sl.inc.?.activity == .idle)) {
            tiger.assert(!sl.d9);
        }
        if (sl.lifecycle != .removed and sl.lifecycle != .stopped and sl.lifecycle != .parked and sl.layout == .worktree) {
            for (active_writable.items) |prev_p| {
                tiger.assert(!model.paths_overlap(prev_p, sl.path));
            }
            active_writable.append(gpa, sl.path) catch unreachable;
        }
    }

    // I3 + D9: No pending tool approval for superseded generation; D9 approval requires owner.
    var ait = st.approvals.iterator();
    while (ait.next()) |e| {
        const app = e.value_ptr.*;
        if (app.is_d9 and app.state == .approved) {
            tiger.assert(app.decided_by == .owner);
        }
        if (app.state == .pending) {
            if (st.sleeves.get(app.sleeve_id)) |sl| {
                if (sl.inc) |inc| {
                    tiger.assert(app.g <= inc.g);
                }
            }
        }
    }

    // I5: Child counts match actual non-removed children (O(N) single pass).
    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    defer counts.deinit(gpa);
    var cit = st.sleeves.iterator();
    while (cit.next()) |ce| {
        const ch = ce.value_ptr.*;
        if (ch.lifecycle != .removed) {
            if (ch.parent_id) |pid| {
                const gop = counts.getOrPut(gpa, pid) catch unreachable;
                if (gop.found_existing) {
                    gop.value_ptr.* += 1;
                } else {
                    gop.value_ptr.* = 1;
                }
            }
        }
    }
    var sit2 = st.sleeves.iterator();
    while (sit2.next()) |e| {
        const parent = e.value_ptr.*;
        const actual = counts.get(parent.id) orelse 0;
        tiger.assert(actual == parent.children_active);
        tiger.assert(actual <= model.max_children);
    }

    // I6: Rollouts reference known nodes.
    var rit = st.rollouts.iterator();
    while (rit.next()) |re| {
        const ro = re.value_ptr.*;
        tiger.assert(ro.id.len > 0);
        for (ro.nodes.items) |rn| {
            tiger.assert(st.nodes.contains(rn.node_id));
        }
    }
}

fn run_drivers_oracle(gpa: std.mem.Allocator, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var arena_st = std.heap.ArenaAllocator.init(gpa);
    defer arena_st.deinit();
    const a = arena_st.allocator();

    // 1. Claude handshake + delta coalescing + approval + settlement.
    {
        var cl = drv_claude.Claude{ .session_id = "s1", .uuid_base = "u-", .supervised = true };
        var out = drv_proto.Out.init(a, 1);
        try cl.start(&out);
        try cl.on_line(a, "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"cs-1\",\"model\":\"claude-opus\"}", &out);
        try cl.send_user("req-1", "hi", null, &out);
        const sent_uuid = cl.unechoed.items[0].uuid;
        const echo = try std.fmt.allocPrint(a, "{{\"type\":\"user\",\"isReplay\":true,\"uuid\":\"{s}\",\"message\":{{\"role\":\"user\",\"content\":\"hi\"}}}}", .{sent_uuid});
        try cl.on_line(a, echo, &out);
        try cl.on_line(a, "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hel\"}}}", &out);
        try cl.on_line(a, "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"lo\"}}}", &out);
        try cl.on_line(a, "{\"type\":\"control_request\",\"request_id\":\"cr-1\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\",\"input\":{\"command\":\"ls\"}}}", &out);
        try cl.respond_approval("cr-1", .allow_once, &out);
        try cl.on_line(a, "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"usage\":{\"input_tokens\":10,\"output_tokens\":2},\"duration_ms\":42}", &out);

        var saw_final_hello = false;
        var final_text_count: usize = 0;
        for (out.events.items) |ev| {
            switch (ev.entry) {
                .assistant_text => |at| {
                    if (!at.delta) {
                        final_text_count += 1;
                        if (std.mem.eql(u8, at.text, "Hello")) saw_final_hello = true;
                    }
                },
                else => {},
            }
        }
        tiger.assert(saw_final_hello and final_text_count == 1);

        // 1b. Claude stream deduplication when full assistant message repeats streamed block + /compact fallback.
        var cl_dedup = drv_claude.Claude{ .session_id = "s-d", .uuid_base = "ud-" };
        var out_d = drv_proto.Out.init(a, 10);
        try cl_dedup.on_line(a, "{\"type\":\"stream_event\",\"event\":{\"type\":\"message_start\",\"message\":{\"id\":\"m1\"}}}", &out_d);
        try cl_dedup.on_line(a, "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Streamed\"}}}", &out_d);
        try cl_dedup.on_line(a, "{\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"content\":[{\"type\":\"text\",\"text\":\"Streamed\"}]}}", &out_d);
        var dedup_finals: usize = 0;
        for (out_d.events.items) |ev| {
            if (ev.entry == .assistant_text and !ev.entry.assistant_text.delta) dedup_finals += 1;
        }
        tiger.assert(dedup_finals == 1);
        try cl_dedup.on_line(a, "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false}", &out_d);
        tiger.assert(!cl_dedup.running);

        // /compact followed by result without compact_boundary must emit .compaction and NO turn_settled.
        const ev_before_cmp = out_d.events.items.len;
        try cl_dedup.compact(&out_d);
        try cl_dedup.on_line(a, "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false}", &out_d);
        tiger.assert(!cl_dedup.compacting);
        var saw_cmp = false;
        for (out_d.events.items[ev_before_cmp..]) |ev| {
            tiger.assert(ev.entry != .turn_settled);
            if (ev.entry == .compaction) saw_cmp = true;
        }
        tiger.assert(saw_cmp);
    }

    // 2. Codex initialize -> initialized -> thread -> turn -> deltas -> settle + steer & error recovery.
    {
        var cx = drv_codex.Codex{ .cwd = "/tmp/ws" };
        var out = drv_proto.Out.init(a, 2);
        try cx.start(&out);
        try cx.on_line(a, "{\"id\":1,\"result\":{}}", &out);
        var saw_danger_sandbox = false;
        var saw_initialized = false;
        for (out.writes.items) |wr| {
            if (std.mem.findPos(u8, wr.json_line, 0, "\"sandbox\":\"danger-full-access\"") != null) {
                saw_danger_sandbox = true;
            }
            if (std.mem.findPos(u8, wr.json_line, 0, "\"method\":\"initialized\"") != null) {
                saw_initialized = true;
            }
        }
        tiger.assert(saw_danger_sandbox and saw_initialized);
        try cx.on_line(a, "{\"id\":2,\"result\":{\"thread\":{\"id\":\"th-1\"}}}", &out);
        try cx.send_user("r-1", "test", null, &out);
        try cx.on_line(a, "{\"id\":3,\"result\":{\"turn\":{\"id\":\"tu-1\"}}}", &out);
        try cx.on_line(a, "{\"method\":\"turn/started\",\"params\":{}}", &out);
        // Empty steer "" must target the currently active turn.
        try cx.send_user("r-steer", "nudge", "", &out);
        try cx.on_line(a, "{\"method\":\"item/agentMessage/delta\",\"params\":{\"itemId\":\"m1\",\"delta\":\"ok\"}}", &out);
        try cx.on_line(a, "{\"method\":\"thread/tokenUsage/updated\",\"params\":{\"tokenUsage\":{\"total\":{\"totalTokens\":14857,\"inputTokens\":14852,\"cachedInputTokens\":12288,\"cacheWriteInputTokens\":0,\"outputTokens\":5},\"last\":{\"totalTokens\":14857},\"modelContextWindow\":272000}}}", &out);
        try cx.on_line(a, "{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"completed\",\"durationMs\":412}}}", &out);
        tiger.assert(!cx.turn_active);
        var saw_cx_usage = false;
        for (out.events.items) |ev| {
            if (ev.entry == .turn_settled) {
                const ts = ev.entry.turn_settled;
                if (ts.usage.input == 14852 and ts.usage.output == 5 and ts.usage.cache_read == 12288 and
                    ts.usage.context_tokens == 14857 and ts.usage.context_window == 272000 and ts.duration_ms == 412)
                {
                    saw_cx_usage = true;
                }
            }
        }
        tiger.assert(saw_cx_usage);

        // Turn 2: full `last` block uses last-turn counts instead of cumulative `total`, and missing turn.id rejects cleanly.
        const ev_t2 = out.events.items.len;
        try cx.send_user("r-2", "second", null, &out);
        try cx.on_line(a, "{\"id\":5,\"result\":{\"turn\":{\"id\":\"tu-2\"}}}", &out);
        try cx.on_line(a, "{\"method\":\"turn/started\",\"params\":{}}", &out);
        try cx.on_line(a, "{\"method\":\"thread/tokenUsage/updated\",\"params\":{\"tokenUsage\":{\"total\":{\"totalTokens\":50000,\"inputTokens\":40000,\"outputTokens\":900,\"cachedInputTokens\":5000},\"last\":{\"totalTokens\":12000,\"inputTokens\":120,\"outputTokens\":30,\"cachedInputTokens\":40}}}}", &out);
        try cx.on_line(a, "{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"status\":\"failed\",\"error\":{\"message\":\"boom\"}}}}", &out);
        var saw_last_usage = false;
        var saw_cx_err = false;
        for (out.events.items[ev_t2..]) |ev| {
            if (ev.entry == .@"error") saw_cx_err = true;
            if (ev.entry == .turn_settled) {
                const ts = ev.entry.turn_settled;
                if (ts.usage.input == 120 and ts.usage.output == 30 and ts.usage.cache_read == 40 and ts.usage.context_tokens == 12000 and ts.stop == .@"error") {
                    saw_last_usage = true;
                }
            }
        }
        tiger.assert(saw_last_usage and saw_cx_err and !cx.turn_active);

        const ev_t3 = out.events.items.len;
        try cx.send_user("r-3", "missing-id", null, &out);
        try cx.on_line(a, "{\"id\":6,\"result\":{\"turn\":{}}}", &out);
        tiger.assert(!cx.turn_active);
        var saw_rej_ack = false;
        for (out.events.items[ev_t3..]) |ev| {
            if (ev.entry == .prompt_ack and ev.entry.prompt_ack.ack == .rejected) saw_rej_ack = true;
        }
        tiger.assert(saw_rej_ack);
    }

    // 3. Pi RPC initialize -> prompt -> settle, abort via agent_end, willRetry, provider-without-model.
    {
        const pi_no_model_argv = try drv_pi.Pi.build_argv(a, .{
            .harness = .pi_local,
            .program = "pi",
            .cwd = "/tmp/ws",
            .provider = "hotschmoe-local",
            .model = null,
        });
        for (pi_no_model_argv) |arg| tiger.assert(!std.mem.eql(u8, arg, "--provider"));

        var pi = drv_pi.Pi{ .harness = .pi_local, .session_id = "pi-1", .provider = "hotschmoe-local" };
        var out = drv_proto.Out.init(a, 3);
        try pi.start(&out);
        try pi.on_line(a, "{\"type\":\"response\",\"id\":\"pi-1\",\"success\":true,\"data\":{\"sessionId\":\"pi-real\",\"model\":{\"id\":\"hotschmoe-dd\",\"provider\":\"hotschmoe-local\",\"contextWindow\":200000}}}", &out);
        try pi.send_user("pr-1", "ping", null, &out);
        try pi.on_line(a, "{\"type\":\"response\",\"id\":\"pi-2\",\"success\":true}", &out);
        try pi.on_line(a, "{\"type\":\"agent_start\"}", &out);
        // Empty steer "" must target the active Pi turn.
        try pi.send_user("pr-steer", "nudge", "", &out);
        try pi.on_line(a, "{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", &out);
        try pi.on_line(a, "{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"contentIndex\":0,\"delta\":\"pong\"}}", &out);
        try pi.on_line(a, "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"stop\",\"durationMs\":250,\"usage\":{\"input\":5,\"output\":10,\"totalTokens\":15}}}", &out);
        try pi.on_line(a, "{\"type\":\"agent_end\",\"willRetry\":true}", &out);
        tiger.assert(pi.turn != null);
        try pi.on_line(a, "{\"type\":\"agent_settled\",\"aborted\":false}", &out);
        tiger.assert(pi.turn == null);

        // Failed compact RPC must emit fallback .compaction so core unblocks .compacting.
        const ev_pi_cmp = out.events.items.len;
        try pi.compact(&out);
        try pi.on_line(a, "{\"type\":\"response\",\"id\":\"pi-4\",\"command\":\"compact\",\"success\":false,\"error\":\"nothing to compact\"}", &out);
        var saw_pi_cmp = false;
        for (out.events.items[ev_pi_cmp..]) |ev| {
            if (ev.entry == .compaction) saw_pi_cmp = true;
        }
        tiger.assert(saw_pi_cmp);

        // Second turn: aborted via message_end + agent_end followed by agent_settled must settle once as cancelled.
        const ev_before = out.events.items.len;
        try pi.send_user("pr-2", "abort me", null, &out);
        try pi.on_line(a, "{\"type\":\"response\",\"id\":\"pi-5\",\"success\":true}", &out);
        try pi.on_line(a, "{\"type\":\"agent_start\"}", &out);
        try pi.on_line(a, "{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", &out);
        try pi.on_line(a, "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"aborted\",\"usage\":{\"input\":0,\"output\":0,\"totalTokens\":0}}}", &out);
        try pi.on_line(a, "{\"type\":\"agent_end\",\"messages\":[{\"role\":\"assistant\",\"stopReason\":\"aborted\"}]}", &out);
        try pi.on_line(a, "{\"type\":\"agent_settled\",\"aborted\":true}", &out);
        tiger.assert(pi.turn == null);
        var settled_count: usize = 0;
        var saw_cancelled = false;
        for (out.events.items[ev_before..]) |ev| {
            if (ev.entry == .turn_settled) {
                settled_count += 1;
                if (ev.entry.turn_settled.stop == .cancelled) saw_cancelled = true;
            }
        }
        tiger.assert(settled_count == 1);
        tiger.assert(saw_cancelled);

        // 3b. Pi extra_args allowlist validation.
        tiger.assert(drv_pi.Pi.validate_extra_args(&.{}));
        tiger.assert(drv_pi.Pi.validate_extra_args(&.{ "--tools", "+codemode", "--skill", "/tmp/s/SKILL.md" }));
        tiger.assert(!drv_pi.Pi.validate_extra_args(&.{ "--session", "x" }));
        tiger.assert(!drv_pi.Pi.validate_extra_args(&.{ "--mode", "cli" }));
        tiger.assert(!drv_pi.Pi.validate_extra_args(&.{ "--eval", "1" }));
        tiger.assert(!drv_pi.Pi.validate_extra_args(&.{"--tools"}));
        tiger.assert(!drv_pi.Pi.validate_extra_args(&.{ "--tools", "a\x00b" }));
        tiger.assert(!drv_pi.Pi.validate_extra_args(&.{ "--skill", "/tmp/a\nb" }));
        tiger.assert(!drv_pi.Pi.validate_extra_args(&.{ "--skill", "/tmp/a\rb" }));

        // 3c. agent_end with willRetry:false MUST NOT settle while waiting for agent_settled.
        const ev_wr_false = out.events.items.len;
        try pi.send_user("pr-wrf", "wait settled", null, &out);
        try pi.on_line(a, "{\"type\":\"response\",\"id\":\"pi-6\",\"success\":true}", &out);
        try pi.on_line(a, "{\"type\":\"agent_start\"}", &out);
        try pi.on_line(a, "{\"type\":\"agent_end\",\"willRetry\":false}", &out);
        tiger.assert(pi.turn != null);
        for (out.events.items[ev_wr_false..]) |ev| {
            tiger.assert(ev.entry != .turn_settled);
        }
        try pi.on_line(a, "{\"type\":\"agent_settled\",\"aborted\":false}", &out);
        tiger.assert(pi.turn == null);
        var wrf_settled: usize = 0;
        for (out.events.items[ev_wr_false..]) |ev| {
            if (ev.entry == .turn_settled) wrf_settled += 1;
        }
        tiger.assert(wrf_settled == 1);

        // 3d. auto_retry_start + agent_end (even without willRetry) MUST NOT settle until auto_retry_end + agent_settled.
        var pi_retry = drv_pi.Pi{ .harness = .pi_local, .session_id = "pi-retry" };
        var out_r = drv_proto.Out.init(a, 31);
        try pi_retry.start(&out_r);
        try pi_retry.on_line(a, "{\"type\":\"response\",\"id\":\"pi-1\",\"success\":true,\"data\":{\"sessionId\":\"pi-retry-s\"}}", &out_r);
        try pi_retry.send_user("rr-1", "retry turn", null, &out_r);
        try pi_retry.on_line(a, "{\"type\":\"response\",\"id\":\"pi-2\",\"success\":true}", &out_r);
        try pi_retry.on_line(a, "{\"type\":\"agent_start\"}", &out_r);
        try pi_retry.on_line(a, "{\"type\":\"auto_retry_start\",\"errorMessage\":\"transient\"}", &out_r);
        try pi_retry.on_line(a, "{\"type\":\"agent_end\"}", &out_r);
        tiger.assert(pi_retry.turn != null);
        try pi_retry.on_line(a, "{\"type\":\"auto_retry_end\",\"success\":true}", &out_r);
        tiger.assert(pi_retry.turn != null);
        try pi_retry.on_line(a, "{\"type\":\"agent_settled\",\"aborted\":false}", &out_r);
        tiger.assert(pi_retry.turn == null);
        var retry_settled: usize = 0;
        for (out_r.events.items) |ev| {
            if (ev.entry == .turn_settled) retry_settled += 1;
        }
        tiger.assert(retry_settled == 1);

        // 3d-bis. H6 regression: failed attempt -> auto_retry_start -> auto_retry_end{success:true} -> agent_settled
        // must settle as .end_turn, NOT .@"error".
        var pi_h6 = drv_pi.Pi{ .harness = .pi_local, .session_id = "pi-h6" };
        var out_h6 = drv_proto.Out.init(a, 32);
        try pi_h6.start(&out_h6);
        try pi_h6.on_line(a, "{\"type\":\"response\",\"id\":\"pi-1\",\"success\":true,\"data\":{\"sessionId\":\"pi-h6-s\"}}", &out_h6);
        try pi_h6.send_user("rr-h6", "recover after transient error", null, &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"response\",\"id\":\"pi-2\",\"success\":true}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"agent_start\"}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"error\",\"errorMessage\":\"transient 503\",\"usage\":{\"input\":1,\"output\":0,\"totalTokens\":1}}}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"agent_end\",\"willRetry\":true,\"messages\":[{\"role\":\"assistant\",\"stopReason\":\"error\"}]}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"auto_retry_start\",\"errorMessage\":\"transient 503\"}", &out_h6);
        tiger.assert(pi_h6.turn != null);
        try pi_h6.on_line(a, "{\"type\":\"auto_retry_end\",\"success\":true}", &out_h6);
        tiger.assert(pi_h6.turn != null);
        try pi_h6.on_line(a, "{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\",\"stopReason\":\"stop\",\"usage\":{\"input\":2,\"output\":4,\"totalTokens\":6}}}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"agent_end\",\"willRetry\":false,\"messages\":[{\"role\":\"assistant\",\"stopReason\":\"stop\"}]}", &out_h6);
        try pi_h6.on_line(a, "{\"type\":\"agent_settled\",\"aborted\":false}", &out_h6);
        tiger.assert(pi_h6.turn == null);
        var h6_settled: usize = 0;
        for (out_h6.events.items) |ev| {
            if (ev.entry == .turn_settled) {
                h6_settled += 1;
                tiger.assert(ev.entry.turn_settled.stop == .end_turn);
            }
        }
        tiger.assert(h6_settled == 1);

        // 3e. compaction_start + compaction_end forwards result.summary and truncates >16 KiB on UTF-8 boundary.
        const ev_csum = out_r.events.items.len;
        try pi_retry.on_line(a, "{\"type\":\"compaction_start\"}", &out_r);
        try pi_retry.on_line(a, "{\"type\":\"compaction_end\",\"reason\":\"auto\",\"result\":{\"summary\":\"kept key facts\",\"tokensBefore\":9000,\"estimatedTokensAfter\":1200}}", &out_r);
        var saw_short_sum = false;
        for (out_r.events.items[ev_csum..]) |ev| {
            if (ev.entry == .compaction) {
                if (ev.entry.compaction.summary) |sum| {
                    if (std.mem.eql(u8, sum, "kept key facts")) saw_short_sum = true;
                }
            }
        }
        tiger.assert(saw_short_sum);

        const prefix_len = drv_proto.max_compaction_summary - 1;
        const big_sum = try a.alloc(u8, prefix_len + 6);
        @memset(big_sum[0..prefix_len], 'a');
        // 3-byte UTF-8 sequence '€' (0xE2 0x82 0xAC) straddling the 16 KiB boundary.
        @memcpy(big_sum[prefix_len .. prefix_len + 3], "\xe2\x82\xac");
        @memcpy(big_sum[prefix_len + 3 .. prefix_len + 6], "\xe2\x82\xac");
        const big_cmp_line = try std.fmt.allocPrint(
            a,
            "{{\"type\":\"compaction_end\",\"reason\":\"auto\",\"result\":{{\"summary\":\"{s}\",\"tokensBefore\":20000,\"estimatedTokensAfter\":2000}}}}",
            .{big_sum},
        );
        const ev_cbig = out_r.events.items.len;
        try pi_retry.on_line(a, big_cmp_line, &out_r);
        var saw_trunc_sum = false;
        for (out_r.events.items[ev_cbig..]) |ev| {
            if (ev.entry == .compaction) {
                if (ev.entry.compaction.summary) |sum| {
                    tiger.assert(sum.len == prefix_len);
                    tiger.assert(sum.len <= drv_proto.max_compaction_summary);
                    tiger.assert(std.unicode.utf8ValidateSlice(sum));
                    saw_trunc_sum = true;
                }
            }
        }
        tiger.assert(saw_trunc_sum);

        // 3f. prompt response with data.disposition == "handled" settles cleanly.
        const ev_disp = out_r.events.items.len;
        try pi_retry.send_user("rr-disp", "/help", null, &out_r);
        try pi_retry.on_line(a, "{\"type\":\"response\",\"id\":\"pi-3\",\"success\":true,\"data\":{\"disposition\":\"handled\"}}", &out_r);
        tiger.assert(pi_retry.turn == null);
        var disp_settled: usize = 0;
        for (out_r.events.items[ev_disp..]) |ev| {
            if (ev.entry == .turn_settled) disp_settled += 1;
        }
        tiger.assert(disp_settled == 1);
    }

    // 4. Grok ACP + arbitrary corrupted lines across all 4 drivers.
    {
        var gr = drv_grok.Grok{ .cwd = "/tmp/ws" };
        var out = drv_proto.Out.init(a, 4);
        try gr.start(&out);
        tiger.assert(out.writes.items.len == 1);
        tiger.assert(std.mem.indexOf(u8, out.writes.items[0].json_line, "\"clientCapabilities\":{}") != null);
        try gr.on_line(a, "{\"id\":1,\"result\":{}}", &out);
        try gr.on_line(a, "{\"id\":2,\"result\":{\"sessionId\":\"gs-1\",\"models\":{\"currentModelId\":\"grok-4.7\",\"availableModels\":[{\"modelId\":\"grok-4.7\",\"_meta\":{\"totalContextTokens\":256000}}]}}}", &out);
        try gr.send_user("gr-1", "run", null, &out);
        try gr.on_line(a, "{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc-1\",\"status\":\"completed\",\"rawOutput\":{\"output_for_prompt\":\"exit: 1\\nfail-out\\n\",\"exit_code\":1}}}}", &out);
        try gr.on_line(a, "{\"id\":3,\"result\":{\"stopReason\":\"end_turn\",\"_meta\":{\"totalTokens\":18199,\"usage\":{\"inputTokens\":36282,\"outputTokens\":66,\"cachedReadTokens\":20224,\"cacheCreationTokens\":0}}}}", &out);
        var saw_gr_tool = false;
        var saw_gr_usage = false;
        for (out.events.items) |ev| {
            switch (ev.entry) {
                .tool_result => |tr| {
                    if (std.mem.eql(u8, tr.id, "tc-1") and tr.status == .failed and std.mem.indexOf(u8, tr.output, "fail-out") != null) {
                        saw_gr_tool = true;
                    }
                },
                .turn_settled => |ts| {
                    if (ts.usage.input == 36282 and ts.usage.output == 66 and ts.usage.cache_read == 20224 and
                        ts.usage.context_tokens == 18199 and ts.usage.context_window == 256000)
                    {
                        saw_gr_usage = true;
                    }
                },
                else => {},
            }
        }
        tiger.assert(saw_gr_tool and saw_gr_usage);

        // 4a-bis. Grok permission allow_always fallback + JSON-escaped optionId.
        var gr_sup = drv_grok.Grok{ .cwd = "/tmp/ws", .supervised = true };
        var gr_out = drv_proto.Out.init(a, 4);
        try gr_sup.on_line(
            a,
            "{\"id\":9,\"method\":\"session/request_permission\",\"params\":{\"toolCall\":{\"title\":\"bash\"},\"options\":[{\"kind\":\"allow_always\",\"optionId\":\"opt-\\\"q\\\\s\"}]}}",
            &gr_out,
        );
        try gr_sup.respond_approval("grok-9", .allow_once, &gr_out);
        tiger.assert(gr_out.writes.items.len == 1);
        tiger.assert(std.mem.findPos(u8, gr_out.writes.items[0].json_line, 0, "\"optionId\":\"opt-\\\"q\\\\s\"") != null);

        const garbage = [_][]const u8{
            "",
            "{bad json",
            "[]",
            "{\"type\":123}",
            "{\"method\":null,\"id\":null}",
            "{\"type\":\"stream_event\",\"event\":{}}",
            "{\"type\":\"result\",\"is_error\":true,\"result\":\"401 unauthorized\"}",
        };
        var cl2 = drv_claude.Claude{ .session_id = "s", .uuid_base = "b" };
        var pi2 = drv_pi.Pi{ .session_id = "p" };
        var ag2 = drv_agy.Antigravity{ .session_id = "a" };
        for (0..12) |_| {
            const line = garbage[rng.uintLessThan(usize, garbage.len)];
            try cl2.on_line(a, line, &out);
            try gr.on_line(a, line, &out);
            try pi2.on_line(a, line, &out);
            try ag2.on_line(a, line, &out);
        }

        // 4b. Split-allocator streaming memory bound & immediate session_info.context_window.
        var state_arena = std.heap.ArenaAllocator.init(gpa);
        defer state_arena.deinit();
        var line_arena = std.heap.ArenaAllocator.init(gpa);
        defer line_arena.deinit();
        var split_out = drv_proto.Out.init_split(state_arena.allocator(), gpa, 1);
        defer split_out.deinit();
        var pi_stream = drv_pi.Pi{ .session_id = "pi-stream" };
        split_out.event_alloc = line_arena.allocator();
        try pi_stream.start(&split_out);
        split_out.writes.clearRetainingCapacity();
        split_out.events.clearRetainingCapacity();
        _ = line_arena.reset(.{ .retain_with_limit = 64 * 1024 });

        split_out.event_alloc = line_arena.allocator();
        try pi_stream.on_line(
            line_arena.allocator(),
            "{\"type\":\"response\",\"id\":\"pi-1\",\"success\":true,\"data\":{\"sessionId\":\"pi-stream-1\",\"model\":{\"id\":\"hotschmoe-dd\",\"provider\":\"hotschmoe-local\",\"contextWindow\":200000}}}",
            &split_out,
        );
        var saw_pi_cw = false;
        for (split_out.events.items) |ev| {
            if (ev.entry == .session_info and ev.entry.session_info.context_window == 200_000) saw_pi_cw = true;
        }
        tiger.assert(saw_pi_cw);
        split_out.events.clearRetainingCapacity();
        _ = line_arena.reset(.{ .retain_with_limit = 64 * 1024 });

        const base_state_cap = state_arena.queryCapacity();
        var pad: [2048]u8 = @splat('x');
        const big_delta = try std.fmt.allocPrint(
            a,
            "{{\"type\":\"message_update\",\"message\":{{\"role\":\"assistant\",\"pad\":\"{s}\"}},\"assistantMessageEvent\":{{\"type\":\"thinking_delta\",\"contentIndex\":0,\"delta\":\"tok \"}}}}",
            .{pad[0..]},
        );
        for (0..2000) |_| {
            split_out.event_alloc = line_arena.allocator();
            try pi_stream.on_line(line_arena.allocator(), big_delta, &split_out);
            tiger.assert(split_out.events.items.len == 1);
            split_out.events.clearRetainingCapacity();
            _ = line_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        }
        split_out.event_alloc = line_arena.allocator();
        try pi_stream.on_line(line_arena.allocator(), "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\"}}", &split_out);
        tiger.assert(split_out.open == null);
        tiger.assert(state_arena.queryCapacity() == base_state_cap);
        split_out.events.clearRetainingCapacity();
    }

    // 5. Antigravity stream-json argv, multi-turn cumulative usage deltas, tools, and errors.
    {
        const ag_argv = try drv_agy.Antigravity.build_argv(a, .{
            .harness = .antigravity,
            .program = "agy",
            .cwd = "/tmp/ws",
            .model = "gemini-3.8-flash-medium",
            .effort = "medium",
            .resume_id = "conv-prev",
            .permission = .unsupervised,
        });
        var saw_in_fmt = false;
        var saw_out_fmt = false;
        for (ag_argv, 0..) |arg, idx| {
            tiger.assert(!std.mem.eql(u8, arg, "-p") and !std.mem.eql(u8, arg, "--print"));
            if (std.mem.eql(u8, arg, "--input-format") and idx + 1 < ag_argv.len) {
                saw_in_fmt = std.mem.eql(u8, ag_argv[idx + 1], "stream-json");
            }
            if (std.mem.eql(u8, arg, "--output-format") and idx + 1 < ag_argv.len) {
                saw_out_fmt = std.mem.eql(u8, ag_argv[idx + 1], "stream-json");
            }
        }
        tiger.assert(saw_in_fmt and saw_out_fmt);

        var ag = drv_agy.Antigravity{ .session_id = "ag-s1", .model = "gemini-3.8-flash-medium" };
        var out = drv_proto.Out.init(a, 5);
        try ag.start(&out);
        try ag.on_line(a, "{\"event\":\"init\",\"conversation_id\":\"conv-live\",\"init\":{\"cwd\":\"/tmp/ws\",\"model\":\"gemini-3.8-flash-medium\",\"permission_mode\":\"always-proceed\"}}", &out);
        tiger.assert(std.mem.eql(u8, ag.session_id, "conv-live"));

        try ag.send_user("ag-req-1", "edit a file", null, &out);
        tiger.assert(out.writes.items.len > 0);
        const w0 = out.writes.items[out.writes.items.len - 1].json_line;
        tiger.assert(std.mem.findPos(u8, w0, 0, "\"event\":\"user\"") != null);

        try ag.on_line(a, "{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"conv-live\",\"step_index\":0,\"state\":\"DONE\",\"step_type\":\"user_input\"}}", &out);
        try ag.on_line(a, "{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"conv-live\",\"step_index\":1,\"state\":\"DONE\",\"step_type\":\"tool\",\"tool_name\":\"write_to_file\",\"duration_seconds\":0.12,\"tool_info\":{\"name\":\"write_to_file\",\"parameters\":{\"TargetFile\":\"/tmp/ws/a.txt\"},\"output\":\"ok\"}}}", &out);
        try ag.on_line(a, "{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"conv-live\",\"step_index\":2,\"state\":\"ACTIVE\",\"step_type\":\"agent_response\",\"text_delta\":\"Do\"}}", &out);
        try ag.on_line(a, "{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"conv-live\",\"step_index\":2,\"state\":\"DONE\",\"step_type\":\"agent_response\",\"text_delta\":\"ne\"}}", &out);
        try ag.on_line(a, "{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"conv-live\",\"step_index\":3,\"state\":\"DONE\",\"step_type\":\"checkpoint\"}}", &out);
        try ag.on_line(a, "{\"event\":\"result\",\"result\":{\"conversation_id\":\"conv-live\",\"status\":\"SUCCESS\",\"response\":\"Done\",\"duration_seconds\":1.5,\"num_turns\":1,\"usage\":{\"input_tokens\":100,\"output_tokens\":20,\"cache_read_tokens\":10,\"total_tokens\":120}}}", &out);
        tiger.assert(!ag.turn_active);

        // Turn 2: huge/negative duration_seconds must not overflow @intFromFloat; repeated identical cid stays bounded.
        try ag.send_user("ag-req-2", "fail check", null, &out);
        try ag.on_line(a, "{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"conv-live\",\"step_index\":0,\"state\":\"DONE\",\"step_type\":\"tool\",\"tool_name\":\"read_file\",\"duration_seconds\":1e25,\"tool_info\":{\"output\":\"x\"}}}", &out);
        try ag.on_line(a, "{\"event\":\"result\",\"result\":{\"conversation_id\":\"conv-live\",\"status\":\"ERROR\",\"response\":\"\",\"error\":\"rate limit exceeded\",\"duration_seconds\":2.5,\"num_turns\":2,\"usage\":{\"input_tokens\":130,\"output_tokens\":30,\"cache_read_tokens\":25,\"total_tokens\":160}}}", &out);
        tiger.assert(!ag.turn_active);

        var settles: usize = 0;
        var saw_file_delta = false;
        var saw_clamped_dur = false;
        for (out.events.items) |ev| {
            switch (ev.entry) {
                .file_change => |fc| {
                    if (fc.files.len > 0 and std.mem.eql(u8, fc.files[0].path, "/tmp/ws/a.txt")) {
                        saw_file_delta = true;
                    }
                },
                .tool_result => |tr| {
                    if (std.mem.eql(u8, tr.id, "agy-tool-2-0") and tr.duration_ms == null) {
                        saw_clamped_dur = true;
                    }
                },
                .turn_settled => |ts| {
                    settles += 1;
                    if (settles == 1) {
                        tiger.assert(ts.stop == .end_turn and ts.usage.input == 100 and ts.usage.output == 20 and ts.usage.cache_read == 10);
                    } else if (settles == 2) {
                        tiger.assert(ts.stop == .@"error" and ts.usage.input == 30 and ts.usage.output == 10 and ts.usage.cache_read == 15);
                        tiger.assert(ts.duration_ms.? == 1000);
                    }
                },
                else => {},
            }
        }
        tiger.assert(saw_file_delta and saw_clamped_dur and settles == 2);

        // Repeated identical conversation_id must not leak in state_arena.
        var ag_sa = std.heap.ArenaAllocator.init(gpa);
        defer ag_sa.deinit();
        var ag_la = std.heap.ArenaAllocator.init(gpa);
        defer ag_la.deinit();
        var ag_out = drv_proto.Out.init_split(ag_sa.allocator(), gpa, 1);
        defer ag_out.deinit();
        var ag3 = drv_agy.Antigravity{ .session_id = "conv-fixed" };
        const base_ag_cap = ag_sa.queryCapacity();
        for (0..500) |_| {
            ag_out.event_alloc = ag_la.allocator();
            try ag3.on_line(ag_la.allocator(), "{\"event\":\"step_update\",\"conversation_id\":\"conv-fixed\",\"step_update\":{\"conversation_id\":\"conv-fixed\",\"step_index\":0,\"state\":\"DONE\",\"step_type\":\"checkpoint\"}}", &ag_out);
            ag_out.events.clearRetainingCapacity();
            _ = ag_la.reset(.{ .retain_with_limit = 64 * 1024 });
        }
        tiger.assert(ag_sa.queryCapacity() == base_ag_cap);
    }
}

fn run_misc_oracle(gpa: std.mem.Allocator) !void {
    // 1. Sandbox spec ordering & mask protection.
    const masks = try sbox.default_masks(gpa, "/home/alice");
    defer {
        for (masks) |m| gpa.free(m.path);
        gpa.free(masks);
    }
    const spec_ok = sbox.SandboxSpec{
        .workspace = "/home/alice/repo",
        .readonly = true,
        .extra_rw = &.{"/home/alice/extra"},
        .always_rw = &.{"/home/alice/.local/share/protectorate/cache"},
        .masks = masks,
        .git_mounts = &.{.{ .path = "/home/alice/repo/.git", .kind = .ro }},
    };
    const argv = try sbox.build_bwrap_argv(gpa, spec_ok, &.{ "pi", "--mode", "rpc" });
    defer gpa.free(argv);
    var saw_ro_ws = false;
    var saw_ro_extra = false;
    var saw_rw_cache = false;
    for (argv, 0..) |arg, idx| {
        if (std.mem.eql(u8, arg, "/home/alice/repo") and idx > 0 and std.mem.eql(u8, argv[idx - 1], "--ro-bind")) {
            saw_ro_ws = true;
        }
        // Readonly spec must not emit --bind for workspace or extra_rw.
        if (std.mem.eql(u8, arg, "/home/alice/repo") and idx > 0) {
            tiger.assert(!std.mem.eql(u8, argv[idx - 1], "--bind"));
        }
        if (std.mem.eql(u8, arg, "/home/alice/extra") and idx > 0 and std.mem.eql(u8, argv[idx - 1], "--ro-bind")) {
            saw_ro_extra = true;
        }
        if (std.mem.eql(u8, arg, "/home/alice/.local/share/protectorate/cache") and idx > 0 and std.mem.eql(u8, argv[idx - 1], "--bind")) {
            saw_rw_cache = true;
        }
    }
    tiger.assert(saw_ro_ws and saw_ro_extra and saw_rw_cache);

    var saw_gemini_mask = false;
    for (masks) |m| {
        if (std.mem.endsWith(u8, m.path, "/.gemini")) saw_gemini_mask = true;
    }
    tiger.assert(saw_gemini_mask);

    const guard_ro = try sbox.build_guard_argv(gpa, "/usr/bin/protectorate", .{
        .workspace = "/home/alice/repo",
        .readonly = true,
        .runtime_dir = "/tmp/run-ro",
        .memory_max_bytes = 512 * 1024 * 1024,
    }, &.{ "agy", "--input-format", "stream-json" });
    defer sbox.free_guard_argv(gpa, guard_ro);
    var ro_has_flag = false;
    var ro_has_ws_rw = false;
    var ro_has_tmp = false;
    for (guard_ro, 0..) |arg, idx| {
        if (std.mem.eql(u8, arg, "--readonly")) ro_has_flag = true;
        if (std.mem.eql(u8, arg, "--rw") and idx + 1 < guard_ro.len and std.mem.eql(u8, guard_ro[idx + 1], "/home/alice/repo")) {
            ro_has_ws_rw = true;
        }
        if (std.mem.eql(u8, arg, "--tmp") and idx + 1 < guard_ro.len and std.mem.eql(u8, guard_ro[idx + 1], "/tmp/run-ro")) {
            ro_has_tmp = true;
        }
    }
    tiger.assert(ro_has_flag and !ro_has_ws_rw and ro_has_tmp);

    const guard_rw = try sbox.build_guard_argv(gpa, "/usr/bin/protectorate", .{
        .workspace = "/home/alice/repo",
        .readonly = false,
    }, &.{ "agy", "--input-format", "stream-json" });
    defer sbox.free_guard_argv(gpa, guard_rw);
    var rw_has_ws = false;
    for (guard_rw, 0..) |arg, idx| {
        if (std.mem.eql(u8, arg, "--rw") and idx + 1 < guard_rw.len and std.mem.eql(u8, guard_rw[idx + 1], "/home/alice/repo")) {
            rw_has_ws = true;
        }
    }
    tiger.assert(rw_has_ws);

    // Git dir overlapping credential mask must fail closed.
    const spec_bad = sbox.SandboxSpec{
        .workspace = "/home/alice/repo",
        .masks = masks,
        .git_mounts = &.{.{ .path = "/home/alice/.ssh/gitdir", .kind = .rw }},
    };
    if (sbox.build_mounts(gpa, spec_bad)) |ms| {
        gpa.free(ms);
        tiger.assert(false);
    } else |err| {
        tiger.assert(err == error.GitDirMasked);
    }

    // 2. Update version + SHA256SUMS + verify.
    const v_stab = upd_ver.Version.parse_tag("v1.2.3").?;
    const v_dev = upd_ver.Version.parse_tag("v1.2.3-dev.99").?;
    tiger.assert(upd_ver.Version.order(v_stab, v_dev) == .gt);
    tiger.assert(!upd_ver.Version.is_newer(v_dev, upd_ver.Version.parse_tag("v1.2.2").?, .stable));
    tiger.assert(upd_ver.Version.is_newer(v_dev, upd_ver.Version.parse_tag("v1.2.2").?, .dev));

    const payload = "protectorate-release-binary";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
    const hex_chars = "0123456789abcdef";
    var hex: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        hex[i * 2] = hex_chars[b >> 4];
        hex[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    tiger.assert(upd_ver.verify_sha256(payload, &hex));
    tiger.assert(!upd_ver.verify_sha256("tampered", &hex));

    const sums_txt = try std.fmt.allocPrint(gpa, "{s}  protectorate-linux-x86_64.tar.gz\n", .{&hex});
    defer gpa.free(sums_txt);
    const sums = try upd_ver.parse_sha256sums(gpa, sums_txt);
    defer {
        for (sums) |s| gpa.free(s.filename);
        gpa.free(sums);
    }
    tiger.assert(sums.len == 1 and std.mem.eql(u8, sums[0].filename, "protectorate-linux-x86_64.tar.gz"));

    // 3. QR code encoding & terminal render.
    const mat = try qr.encode("ptjoin1:node-abc:0123456789abcdef", .low);
    tiger.assert(mat.size >= 21);
    const term = try mat.to_terminal_alloc(gpa, 1, false);
    defer gpa.free(term);
    tiger.assert(term.len > 0);

    // 4. API JSON roundtrip with unknown forward-compatible enum/union arms.
    var api_arena = std.heap.ArenaAllocator.init(gpa);
    defer api_arena.deinit();
    const aa = api_arena.allocator();
    const raw_entry = "{\"type\":\"future_block\",\"payload\":42}";
    const dec_e = try schema.decode_arena(schema.Entry, aa, raw_entry);
    switch (dec_e) {
        .unknown => {},
        else => tiger.assert(false),
    }

    // 5. Extractors line sanity (Pi, Claude, Codex).
    var ext_st = extract.ExtractState{ .harness = .pi_local, .session = "ps" };
    var items: std.ArrayList(extract.Item) = .empty;
    const pi_line = "{\"type\":\"message\",\"timestamp\":\"2026-11-22T01:02:03.000Z\",\"message\":{\"role\":\"user\",\"content\":\"hello index\"}}";
    const pv = try std.json.parseFromSliceLeaky(std.json.Value, aa, pi_line, .{});
    _ = try extract.extract_pi_line(aa, pv, &ext_st, &items);
    tiger.assert(items.items.len == 1 and items.items[0].doc.turn == 1);

    var cl_st = extract.ExtractState{ .harness = .claude, .session = "cs" };
    items.clearRetainingCapacity();
    const cl_u = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"type\":\"user\",\"timestamp\":\"2026-11-22T01:02:03Z\",\"message\":{\"content\":\"fix bug\"}}", .{});
    const cl_a = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":50},\"content\":[{\"type\":\"text\",\"text\":\"fixed\"}]}}", .{});
    _ = try extract.extract_claude_line(aa, cl_u, &cl_st, &items);
    _ = try extract.extract_claude_line(aa, cl_a, &cl_st, &items);
    tiger.assert(items.items.len == 3);

    var cx_st = extract.ExtractState{ .harness = .codex, .session = "xs" };
    items.clearRetainingCapacity();
    const cx_u = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"check\"}]}}", .{});
    const cx_e = try std.json.parseFromSliceLeaky(std.json.Value, aa, "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"output\":\"Process exited with code 2\"}}", .{});
    _ = try extract.extract_codex_line(aa, cx_u, &cx_st, &items);
    _ = try extract.extract_codex_line(aa, cx_e, &cx_st, &items);
    tiger.assert(items.items.len == 2 and items.items[1].doc.role == .tool_error);

    // 6. Quota select: Antigravity unmetered with empty windows + 3-target fallback.
    const now_q: i64 = 1_700_000_000_000;
    const ag_only = [_]q_select.Candidate{.{ .harness = .antigravity }};
    const ag_quotas = [_]q_select.Quota{
        .{ .subscription = .antigravity, .reading = .ok, .fetched_at_ms = now_q, .windows = &.{} },
        .{ .subscription = .claude, .reading = .ok, .fetched_at_ms = now_q, .windows = &.{.{ .label = "5h", .used_pct = 100.0 }} },
        .{ .subscription = .grok, .reading = .ok, .fetched_at_ms = now_q, .windows = &.{.{ .label = "mo", .used_pct = 99.0 }} },
        .{ .subscription = .codex, .reading = .ok, .fetched_at_ms = now_q, .windows = &.{.{ .label = "5h", .used_pct = 40.0, .resets_at_ms = now_q + 3_600_000, .length_ms = 5 * 3_600_000 }} },
    };
    tiger.assert(q_select.candidate_availability(now_q, .medium, ag_only[0], &ag_quotas) == .unmetered);
    tiger.assert(q_select.select_with_fallback(&ag_only, &ag_quotas, .medium, now_q) == error.NoMeteredTarget);
    const three_cands = [_]q_select.Candidate{
        .{ .harness = .claude },
        .{ .harness = .grok },
        .{ .harness = .codex },
    };
    const third_pick = try q_select.select_with_fallback(&three_cands, &ag_quotas, .medium, now_q);
    tiger.assert(third_pick.index == 2 and third_pick.candidate.harness == .codex);

    // 7. Listening ports host parsing and non-loopback classification.
    tiger.assert(std.mem.eql(u8, lports.extract_host("127.0.0.1:7470"), "127.0.0.1"));
    tiger.assert(std.mem.eql(u8, lports.extract_host("[::1]:7470"), "::1"));
    tiger.assert(std.mem.eql(u8, lports.extract_host("[fe80::1]"), "fe80::1"));
    tiger.assert(!lports.is_non_loopback_host(""));
    tiger.assert(!lports.is_non_loopback_host("0.0.0.0"));
    tiger.assert(!lports.is_non_loopback_host("::"));
    tiger.assert(!lports.is_non_loopback_host("127.0.0.1"));
    tiger.assert(!lports.is_non_loopback_host("127.0.1.1"));
    tiger.assert(!lports.is_non_loopback_host("::1"));
    tiger.assert(!lports.is_non_loopback_host("localhost"));
    tiger.assert(lports.is_non_loopback_host("192.168.10.41"));
    tiger.assert(lports.is_non_loopback_host("10.0.0.5"));
}

fn check_admission_invariants(auth: *const admission.Authority, last_max_epoch: *u64) void {
    tiger.assert(auth.next_epoch >= last_max_epoch.*);
    last_max_epoch.* = auth.next_epoch;
    tiger.assert(auth.grants.items.len <= admission.max_grants);
    tiger.assert(auth.used_slots() <= auth.cfg.slots);
    tiger.assert(auth.used_long_slots() <= auth.cfg.long_slots);

    var excl_epoch: ?u64 = null;
    for (auth.grants.items, 0..) |g, i| {
        tiger.assert(g.epoch >= 1 and g.epoch < auth.next_epoch);
        for (auth.grants.items[i + 1 ..]) |other| {
            tiger.assert(g.epoch != other.epoch);
            tiger.assert(!std.mem.eql(u8, g.lease_id, other.lease_id));
        }
        if (g.mode == .exclusive) {
            tiger.assert(excl_epoch == null);
            excl_epoch = g.epoch;
        }
        if (g.parent_epoch) |pe| {
            if (g.state != .fencing) {
                const p = auth.find_grant_by_epoch(pe) orelse unreachable;
                tiger.assert(p.parent_epoch == null);
                tiger.assert(p.state == .active);
                tiger.assert(g.deadline_ms <= p.deadline_ms);
            }
        }
    }
    if (excl_epoch) |ee| {
        for (auth.grants.items) |g| {
            if (g.epoch != ee) {
                tiger.assert(g.parent_epoch != null and g.parent_epoch.? == ee);
            }
        }
    }
    var idx: usize = 1;
    while (idx < auth.queue.items.len) : (idx += 1) {
        tiger.assert(auth.queue.items[idx - 1].seq < auth.queue.items[idx].seq);
    }
}

fn run_admission_oracle(gpa: std.mem.Allocator, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xA01D_7127);
    const rng = prng.random();

    const cfg: admission.CapacityConfig = .{
        .slots = 2 + rng.uintLessThan(u32, 7),
        .long_slots = 1 + rng.uintLessThan(u32, 3),
        .mem_margin_bytes = 512 * 1024 * 1024,
        .total_ram_bytes = 8 * 1024 * 1024 * 1024,
        .max_queue = 64,
        .default_ttl_ms = 5_000,
    };
    var auth = try admission.Authority.init(gpa, "boot-sim-1", cfg);
    defer auth.deinit();

    const LeaseRef = struct { lease_id: []u8, epoch: u64 };
    var leases: std.ArrayList(LeaseRef) = .empty;
    defer {
        for (leases.items) |l| gpa.free(l.lease_id);
        leases.deinit(gpa);
    }
    var tickets: std.ArrayList([]u8) = .empty;
    defer {
        for (tickets.items) |t| gpa.free(t);
        tickets.deinit(gpa);
    }

    var now_ms: i64 = 1_000_000;
    var last_max_epoch: u64 = 1;

    for (0..120) |step_idx| {
        const mem_avail: u64 = if (rng.uintLessThan(u8, 10) == 0)
            512 * 1024 * 1024
        else
            6 * 1024 * 1024 * 1024;
        var actions: std.ArrayList(admission.Action) = .empty;
        defer admission.deinit_actions(gpa, &actions);

        const op = rng.uintLessThan(u8, 12);
        switch (op) {
            0, 1, 2 => {
                var hbuf: [32]u8 = undefined;
                const holder = std.fmt.bufPrint(&hbuf, "h-{d}", .{step_idx}) catch "h";
                const excl = rng.uintLessThan(u8, 5) == 0;
                const req_slots: u32 = if (excl) cfg.slots else 1 + rng.uintLessThan(u32, 2);
                const req_long: u32 = if (rng.uintLessThan(u8, 4) == 0) 1 else 0;
                const req_mem: u64 = if (rng.boolean()) 512 * 1024 * 1024 else 0;
                const wait_ms: i64 = if (rng.uintLessThan(u8, 3) == 0) 0 else 4_000 + @as(i64, rng.uintLessThan(u32, 12_000));
                const res = try auth.enqueue_or_grant(
                    holder,
                    null,
                    if (excl) .exclusive else .shared,
                    .{ .slots = req_slots, .long_slots = req_long, .mem_bytes = req_mem },
                    3_000 + @as(i64, rng.uintLessThan(u32, 6_000)),
                    wait_ms,
                    now_ms,
                    mem_avail,
                    &actions,
                );
                switch (res) {
                    .granted => |g| try leases.append(gpa, .{
                        .lease_id = try gpa.dupe(u8, g.lease_id),
                        .epoch = g.epoch,
                    }),
                    .queued => |q| try tickets.append(gpa, try gpa.dupe(u8, q.ticket_id)),
                    .refused => {},
                }
            },
            3 => {
                if (leases.items.len > 0) {
                    const pick = leases.items[rng.uintLessThan(usize, leases.items.len)];
                    const res = try auth.acquire_child(
                        pick.epoch,
                        "child",
                        null,
                        .{ .slots = 1 },
                        4_000,
                        now_ms,
                        mem_avail,
                    );
                    switch (res) {
                        .granted => |g| try leases.append(gpa, .{
                            .lease_id = try gpa.dupe(u8, g.lease_id),
                            .epoch = g.epoch,
                        }),
                        else => {},
                    }
                }
            },
            4 => {
                if (leases.items.len > 0) {
                    const pick = leases.items[rng.uintLessThan(usize, leases.items.len)];
                    const ok_verify = auth.verify_epoch(auth.boot_id, pick.epoch, now_ms);
                    if (ok_verify) {
                        const g = auth.find_grant_by_epoch(pick.epoch).?;
                        tiger.assert(g.state != .fencing and now_ms < g.deadline_ms and auth.quarantined() == null);
                    }
                    _ = auth.renew_lease(pick.lease_id, pick.epoch, now_ms);
                }
            },
            5 => {
                if (tickets.items.len > 0) {
                    const idx = rng.uintLessThan(usize, tickets.items.len);
                    if (rng.boolean()) {
                        _ = auth.renew_ticket(tickets.items[idx], now_ms);
                    } else {
                        _ = auth.cancel_ticket(tickets.items[idx]);
                        gpa.free(tickets.orderedRemove(idx));
                    }
                }
            },
            6 => {
                if (auth.grants.items.len > 0) {
                    const g = auth.grants.items[rng.uintLessThan(usize, auth.grants.items.len)];
                    _ = try auth.begin_collecting(g.lease_id, g.epoch, now_ms, &actions);
                }
            },
            7 => {
                if (auth.grants.items.len > 0) {
                    const g = auth.grants.items[rng.uintLessThan(usize, auth.grants.items.len)];
                    const pe = g.epoch;
                    _ = try auth.release_lease(g.lease_id, g.epoch, now_ms, &actions);
                    for (auth.grants.items) |cg| {
                        if (cg.parent_epoch != null and cg.parent_epoch.? == pe) {
                            tiger.assert(cg.state == .fencing);
                        }
                    }
                }
            },
            8 => {
                for (auth.grants.items) |g| {
                    if (g.state == .fencing) {
                        const lid = try gpa.dupe(u8, g.lease_id);
                        defer gpa.free(lid);
                        _ = try auth.confirm_fence(lid, g.epoch, now_ms, mem_avail, &actions);
                        break;
                    }
                }
            },
            9, 10 => {
                now_ms += 400 + @as(i64, rng.uintLessThan(u32, 3_600));
                try auth.tick(now_ms, mem_avail, &actions);
            },
            else => {
                if (rng.uintLessThan(u8, 6) == 0 and auth.grants.items.len > 0) {
                    const g = auth.grants.items[0];
                    const lid = try gpa.dupe(u8, g.lease_id);
                    defer gpa.free(lid);
                    try auth.fail_fence(lid, g.epoch, "sim fence timeout");
                    tiger.assert(auth.quarantined() != null);
                    tiger.assert(!auth.verify_epoch(auth.boot_id, g.epoch, now_ms));
                    var tmp_act: std.ArrayList(admission.Action) = .empty;
                    defer admission.deinit_actions(gpa, &tmp_act);
                    const qres = try auth.enqueue_or_grant("qchk", null, .shared, .{ .slots = 1 }, 5_000, 0, now_ms, mem_avail, &tmp_act);
                    switch (qres) {
                        .refused => |r| tiger.assert(std.mem.eql(u8, r, "quarantined")),
                        else => tiger.assert(false),
                    }
                    // Confirm remaining fencing grants before clearing quarantine.
                    while (true) {
                        var fence_target: ?LeaseRef = null;
                        for (auth.grants.items) |fg| {
                            if (fg.state == .fencing) {
                                fence_target = .{ .lease_id = try gpa.dupe(u8, fg.lease_id), .epoch = fg.epoch };
                                break;
                            }
                        }
                        if (fence_target) |ft| {
                            defer gpa.free(ft.lease_id);
                            _ = try auth.confirm_fence(ft.lease_id, ft.epoch, now_ms, mem_avail, &tmp_act);
                        } else break;
                    }
                    tiger.assert(auth.clear_quarantine());
                    tiger.assert(auth.quarantined() == null);
                }
            },
        }
        for (actions.items) |act| {
            switch (act) {
                .grant_admitted => |ga| try leases.append(gpa, .{
                    .lease_id = try gpa.dupe(u8, ga.lease_id),
                    .epoch = ga.epoch,
                }),
                else => {},
            }
        }
        check_admission_invariants(&auth, &last_max_epoch);
    }

    // Drain all leases and tickets, confirming zero leaked slots/memory.
    var drain_act: std.ArrayList(admission.Action) = .empty;
    defer admission.deinit_actions(gpa, &drain_act);
    now_ms += 100_000;
    try auth.tick(now_ms, 6 * 1024 * 1024 * 1024, &drain_act);
    while (auth.grants.items.len > 0) {
        const g = auth.grants.items[0];
        if (g.state != .fencing) {
            const lid = try gpa.dupe(u8, g.lease_id);
            defer gpa.free(lid);
            _ = try auth.release_lease(lid, g.epoch, now_ms, &drain_act);
        } else {
            const lid = try gpa.dupe(u8, g.lease_id);
            defer gpa.free(lid);
            _ = try auth.confirm_fence(lid, g.epoch, now_ms, 6 * 1024 * 1024 * 1024, &drain_act);
        }
    }
    try auth.tick(now_ms + 1, 6 * 1024 * 1024 * 1024, &drain_act);
    tiger.assert(auth.grants.items.len == 0);
    tiger.assert(auth.used_slots() == 0 and auth.used_long_slots() == 0 and auth.reserved_mem_bytes() == 0);

    // Simulated node reboot: old boot_id/epoch is rejected on new Authority instance.
    var post_boot = try admission.Authority.init(gpa, "boot-sim-2", cfg);
    defer post_boot.deinit();
    tiger.assert(!post_boot.verify_epoch("boot-sim-1", 1, now_ms));

    if (seed == 0 or (seed % 7) == 0) {
        try run_admission_t127_regression(gpa);
    }
}

fn run_admission_t127_regression(gpa: std.mem.Allocator) !void {
    const cfg: admission.CapacityConfig = .{
        .slots = 4,
        .long_slots = 1,
        .mem_margin_bytes = 512 * 1024 * 1024,
        .total_ram_bytes = 8 * 1024 * 1024 * 1024,
        .max_queue = 32,
        .default_ttl_ms = 5_000,
    };
    var auth = try admission.Authority.init(gpa, "boot-t127", cfg);
    defer auth.deinit();

    var actions: std.ArrayList(admission.Action) = .empty;
    defer admission.deinit_actions(gpa, &actions);
    const mem: u64 = 6 * 1024 * 1024 * 1024;

    const rA = try auth.enqueue_or_grant("holder-A", "job-A", .shared, .{ .slots = 1 }, 5_000, 10_000, 1_000, mem, &actions);
    const gA = rA.granted;
    tiger.assert(gA.epoch == 1 and gA.deadline_ms == 6_000);

    const rB = try auth.enqueue_or_grant("holder-B", "job-B", .exclusive, .{ .slots = 4 }, 5_000, 20_000, 1_000, mem, &actions);
    const tB = rB.queued;
    tiger.assert(tB.position == 0);

    // Negative control: fifo_bypass — shared holder C MUST queue behind exclusive waiter B even though 1 slot is free.
    const rC = try auth.enqueue_or_grant("holder-C", "job-C", .shared, .{ .slots = 1 }, 5_000, 20_000, 1_000, mem, &actions);
    const tC = rC.queued;
    tiger.assert(tC.position == 1);

    // Child borrow under active parent A MUST succeed while B waits, capped to parent's deadline.
    const rChild = try auth.acquire_child(gA.epoch, "child-of-A", null, .{ .slots = 1 }, 15_000, 2_000, mem);
    const gChild = rChild.granted;
    tiger.assert(gChild.epoch == 2 and gChild.deadline_ms == 6_000);
    tiger.assert(auth.verify_epoch("boot-t127", gChild.epoch, 2_000));

    // Save IDs before clock expiry / mutations.
    const lidA = try gpa.dupe(u8, gA.lease_id);
    defer gpa.free(lidA);
    const lidChild = try gpa.dupe(u8, gChild.lease_id);
    defer gpa.free(lidChild);
    const tidB = try gpa.dupe(u8, tB.ticket_id);
    defer gpa.free(tidB);
    const tidC = try gpa.dupe(u8, tC.ticket_id);
    defer gpa.free(tidC);

    // Live waiters heartbeat their queued tickets before initial ticket TTL elapses.
    tiger.assert(auth.renew_ticket(tidB, 3_500));
    tiger.assert(auth.renew_ticket(tidC, 3_500));

    // Negative control: immortal_lease — reaching deadline transitions both A and child to .fencing & rejects verify_epoch.
    try auth.tick(6_000, mem, &actions);
    tiger.assert(!auth.verify_epoch("boot-t127", 1, 6_000));
    tiger.assert(!auth.verify_epoch("boot-t127", 2, 6_000));
    tiger.assert(auth.find_grant_by_id(lidA).?.state == .fencing);
    tiger.assert(auth.find_grant_by_id(lidChild).?.state == .fencing);

    // Negative control: reuse_before_fence — B is NOT admitted until BOTH A and child finish confirm_fence.
    tiger.assert(auth.find_grant_by_ticket(tidB) == null);
    tiger.assert(try auth.confirm_fence(lidA, 1, 6_050, mem, &actions));
    tiger.assert(auth.find_grant_by_ticket(tidB) == null);

    tiger.assert(try auth.confirm_fence(lidChild, 2, 6_100, mem, &actions));
    const gB = auth.find_grant_by_ticket(tidB).?;
    tiger.assert(gB.epoch == 3 and gB.mode == .exclusive);
    tiger.assert(auth.find_grant_by_ticket(tidC) == null);

    const lidB = try gpa.dupe(u8, gB.lease_id);
    defer gpa.free(lidB);
    tiger.assert(try auth.release_lease(lidB, 3, 6_200, &actions));
    tiger.assert(auth.find_grant_by_ticket(tidC) == null);
    tiger.assert(try auth.confirm_fence(lidB, 3, 6_250, mem, &actions));
    const gC = auth.find_grant_by_ticket(tidC).?;
    tiger.assert(gC.epoch == 4 and gC.mode == .shared);

    const lidC = try gpa.dupe(u8, gC.lease_id);
    defer gpa.free(lidC);
    tiger.assert(try auth.release_lease(lidC, 4, 6_300, &actions));
    tiger.assert(try auth.confirm_fence(lidC, 4, 6_350, mem, &actions));
    tiger.assert(auth.grants.items.len == 0 and auth.queue.items.len == 0);
}

fn run_transition_gating_and_bounds_oracle(gpa: std.mem.Allocator) !void {
    var st = state.State.init(gpa);
    defer st.deinit();
    var intents: std.ArrayList(intent.Intent) = .empty;
    defer intents.deinit(gpa);

    var seq: u64 = 1;
    var ts: i64 = 1_700_000_000_000;

    // Register, approve, and connect a node.
    const pk: [32]u8 = @splat(0x42);
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_registered = .{ .node_id = "nd-1", .name = "box", .pub_key = pk } } }, &intents));
    seq += 1;
    ts += 10;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_approved = .{ .node_id = "nd-1", .name = "box" } } }, &intents));
    seq += 1;
    ts += 10;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_connected = .{ .node_id = "nd-1", .arch = "x86_64", .version = "v0.8.0" } } }, &intents));
    seq += 1;
    ts += 10;

    // First presence change mutates state; repeated identical presence MUST be a no-op (0 journal frames).
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_presence_updated = .{ .node_id = "nd-1", .presence = .away } } }, &intents));
    seq += 1;
    ts += 10;
    const seq_before_noop = st.event_seq;
    tiger.assert(!(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_presence_updated = .{ .node_id = "nd-1", .presence = .away } } }, &intents)));
    tiger.assert(st.event_seq == seq_before_noop);

    // Idle tick with nothing active MUST be a no-op.
    ts += 10_000;
    tiger.assert(!(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tick = .{} } }, &intents)));
    tiger.assert(st.event_seq == seq_before_noop);

    // Job interrupted is terminal; duplicate job_interrupted MUST be a no-op.
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_queued = .{ .job_id = "job-int", .requested_by = "owner" } } }, &intents));
    seq += 1;
    ts += 10;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_interrupted = .{ .job_id = "job-int", .attempt = 1 } } }, &intents));
    seq += 1;
    ts += 10;
    tiger.assert(st.jobs.get("job-int").?.state.is_terminal());
    tiger.assert(!(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_interrupted = .{ .job_id = "job-int", .attempt = 1 } } }, &intents)));
    tiger.assert(st.event_seq == seq - 1);

    // Bounded hot working set: keep active jobs while capping terminal jobs at state.max_terminal_jobs.
    var id_buf: [32]u8 = undefined;
    for (0..(state.max_terminal_jobs + 24)) |i| {
        const jid = std.fmt.bufPrint(&id_buf, "job-term-{d:0>4}", .{i}) catch unreachable;
        intents.clearRetainingCapacity();
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_queued = .{ .job_id = jid, .requested_by = "owner" } } }, &intents));
        seq += 1;
        ts += 1;
        intents.clearRetainingCapacity();
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_completed = .{ .job_id = jid, .attempt = 1, .exit_code = 0 } } }, &intents));
        seq += 1;
        ts += 1;
    }
    // Add one active running job and one queued job (targeting offline arch so it stays queued).
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_queued = .{ .job_id = "job-active-run", .requested_by = "owner" } } }, &intents));
    seq += 1;
    ts += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_queued = .{ .job_id = "job-active-q", .target_arch = "riscv64", .requested_by = "owner" } } }, &intents));
    seq += 1;

    tiger.assert(st.jobs.count() == state.max_terminal_jobs + 2);
    tiger.assert(st.jobs.contains("job-active-run"));
    tiger.assert(st.jobs.contains("job-active-q"));
    tiger.assert(!st.jobs.contains("job-int"));

    // Snapshot roundtrip preserves exact bounded state.
    const snap = try snapshot.encode_state(gpa, &st);
    defer gpa.free(snap);
    var decoded = try snapshot.decode_state(gpa, snap);
    defer decoded.deinit();
    tiger.assert(try st.state_hash(gpa) == try decoded.state_hash(gpa));

    // DeclaredStatus text parsing + sleeve mail `from` attribution + `--until-done` halt on blocked/done.
    tiger.assert(model.DeclaredStatus.parse_from_text("All checks green.\nStatus: done\n") == .done);
    tiger.assert(model.DeclaredStatus.parse_from_text("- **Status:** `blocked` (missing token)") == .blocked);
    tiger.assert(model.DeclaredStatus.parse_from_text("Status: continuing\nFinished.\nStatus: done") == .done);
    tiger.assert(model.DeclaredStatus.parse_from_text("The status of the build is fine.") == null);

    var sl_st = state.State.init(gpa);
    defer sl_st.deinit();
    var sl_seq: u64 = 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .sleeve_created = .{
        .sleeve_id = "sl-u",
        .name = "worker",
        .role = .root,
        .path = "/tmp/ws",
        .workspace_id = "ws-u",
        .layout = .shared,
        .until_done = 4,
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .provisioned = .{ .sleeve_id = "sl-u" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .launched = .{
        .sleeve_id = "sl-u",
        .g = 1,
        .harness = .codex,
        .mode = .headless,
        .model_name = "gpt",
        .provider = "openai",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .session_bound = .{ .sleeve_id = "sl-u", .g = 1, .native_id = "n1" } } }, &intents));
    sl_seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-u",
        .request_id = "mail-1",
        .from = "sleeve:kerf-fix",
        .kind = .mail,
        .mode = .queue,
        .text = "hi",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(intents.items.len == 1 and intents.items[0] == .deliver_prompt);
    tiger.assert(std.mem.eql(u8, intents.items[0].deliver_prompt.from, "sleeve:kerf-fix"));

    // Settling with declared_status = .blocked stops `--until-done` immediately (no ud-* continuation).
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-u",
        .g = 1,
        .turn_end = .end_turn,
        .declared_status = .blocked,
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(sl_st.sleeves.get("sl-u").?.until_done_left == 0);
    for (intents.items) |it| tiger.assert(it != .deliver_prompt);

    // Async root-to-Envoy settle notification: only when Envoy dispatched and sleeve settles idle.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .sleeve_created = .{
        .sleeve_id = "envoy",
        .name = "envoy",
        .role = .envoy,
        .path = "/tmp/envoy",
        .workspace_id = "ws-envoy",
        .layout = .shared,
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .provisioned = .{ .sleeve_id = "envoy" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .launched = .{
        .sleeve_id = "envoy",
        .g = 1,
        .harness = .pi_local,
        .mode = .headless,
        .model_name = "m",
        .provider = "p",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .session_bound = .{ .sleeve_id = "envoy", .g = 1, .native_id = "e1" } } }, &intents));
    sl_seq += 1;

    // Envoy dispatches root sleeve with --until-done 1: turn 1 continuing auto-continues without notifying Envoy.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-u",
        .request_id = "env-req-1",
        .from = "envoy",
        .kind = .mail,
        .mode = .queue,
        .text = "build feature",
        .until_done = 1,
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(sl_st.sleeves.get("sl-u").?.report_to_envoy);
    tiger.assert(!sl_st.sleeves.get("sl-u").?.report_d9);
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "sl-u", .g = 1, .request_id = "env-req-1" } } }, &intents));
    sl_seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-u",
        .g = 1,
        .turn_end = .end_turn,
        .declared_status = .continuing,
    } } }, &intents));
    sl_seq += 1;
    var saw_notify = false;
    var saw_deliver = false;
    for (intents.items) |it| {
        if (it == .notify_envoy) saw_notify = true;
        if (it == .deliver_prompt) saw_deliver = true;
    }
    tiger.assert(!saw_notify and saw_deliver);

    // Continuation turn settles done -> now notifies Envoy (non-D9).
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "sl-u", .g = 1 } } }, &intents));
    sl_seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-u",
        .g = 1,
        .turn_end = .end_turn,
        .declared_status = .done,
    } } }, &intents));
    sl_seq += 1;
    saw_notify = false;
    for (intents.items) |it| {
        if (it == .notify_envoy) {
            saw_notify = true;
            tiger.assert(std.mem.eql(u8, it.notify_envoy.envoy_id, "envoy"));
            tiger.assert(std.mem.eql(u8, it.notify_envoy.sleeve_id, "sl-u"));
            tiger.assert(it.notify_envoy.status == .done);
            tiger.assert(!it.notify_envoy.is_d9);
        }
    }
    tiger.assert(saw_notify);

    // Owner direct prompt clears report_to_envoy so owner-only turns don't wake Envoy.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-u",
        .request_id = "own-req-2",
        .from = "owner",
        .kind = .prompt,
        .mode = .queue,
        .text = "quick direct question",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(!sl_st.sleeves.get("sl-u").?.report_to_envoy);
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "sl-u", .g = 1, .request_id = "own-req-2" } } }, &intents));
    sl_seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-u",
        .g = 1,
        .turn_end = .end_turn,
    } } }, &intents));
    sl_seq += 1;
    for (intents.items) |it| tiger.assert(it != .notify_envoy);

    // Explicit mail from root sleeve to Envoy during a turn suppresses duplicate auto-settle notify_envoy,
    // and pi_local sleeve auto-compacts at sleeve_context_ceiling.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-u",
        .request_id = "env-req-3",
        .from = "envoy",
        .kind = .mail,
        .mode = .queue,
        .text = "do work and mail me",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "sl-u", .g = 1, .request_id = "env-req-3" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "envoy",
        .request_id = "mail-from-root-1",
        .from = "sleeve:worker",
        .kind = .mail,
        .mode = .queue,
        .text = "[from sleeve worker]\ndone",
    } } }, &intents));
    sl_seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-u",
        .g = 1,
        .turn_end = .end_turn,
        .context_tokens = model.sleeve_context_ceiling,
    } } }, &intents));
    sl_seq += 1;
    for (intents.items) |it| {
        tiger.assert(it != .notify_envoy);
        // Codex does not support native in-place compact, so sleeve ceiling must not resleeve it.
        tiger.assert(it != .compact_incarnation);
    }

    // Child pi_local sleeve mailing parent during its turn suppresses duplicate notify_parent on normal settle,
    // and auto-compacts at sleeve_context_ceiling.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .sleeve_created = .{
        .sleeve_id = "sl-c",
        .name = "c",
        .role = .child,
        .path = "/tmp/u-child",
        .workspace_id = "ws-u",
        .parent_id = "sl-u",
        .layout = .worktree,
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .provisioned = .{ .sleeve_id = "sl-c" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .launched = .{
        .sleeve_id = "sl-c",
        .g = 1,
        .harness = .pi_local,
        .mode = .headless,
        .model_name = "m",
        .provider = "p",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .session_bound = .{ .sleeve_id = "sl-c", .g = 1, .native_id = "c1" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-c",
        .request_id = "c-req-1",
        .from = "sleeve:worker",
        .kind = .mail,
        .mode = .queue,
        .text = "work",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "sl-c", .g = 1, .request_id = "c-req-1" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-u",
        .request_id = "mail-from-child-1",
        .from = "sleeve:c",
        .kind = .mail,
        .mode = .queue,
        .text = "[from sleeve c]\ndone",
    } } }, &intents));
    sl_seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-c",
        .g = 1,
        .turn_end = .end_turn,
        .context_tokens = model.sleeve_context_ceiling,
    } } }, &intents));
    var saw_compact = false;
    for (intents.items) |it| {
        tiger.assert(it != .notify_parent);
        if (it == .compact_incarnation and std.mem.eql(u8, it.compact_incarnation.sleeve_id, "sl-c")) {
            saw_compact = true;
        }
    }
    tiger.assert(saw_compact);

    // Compaction clears .compacting -> .idle and drains queued prompt; 60s timeout unsticks .compacting.
    tiger.assert(sl_st.sleeves.get("sl-c").?.inc.?.activity == .compacting);
    intents.clearRetainingCapacity();
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-c",
        .request_id = "c-queued-cmp",
        .from = "owner",
        .kind = .prompt,
        .mode = .queue,
        .text = "after compact",
    } } }, &intents));
    sl_seq += 1;
    for (intents.items) |it| tiger.assert(it != .deliver_prompt);
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .compacted = .{
        .sleeve_id = "sl-c",
        .g = 1,
        .tokens_after = 1200,
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(sl_st.sleeves.get("sl-c").?.inc.?.activity == .delivering);
    var saw_post_compact_deliver = false;
    for (intents.items) |it| {
        if (it == .deliver_prompt and std.mem.eql(u8, it.deliver_prompt.request_id, "c-queued-cmp")) {
            saw_post_compact_deliver = true;
        }
    }
    tiger.assert(saw_post_compact_deliver);

    // 60s timeout recovers stuck .compacting, and approvals fence on .stopped/.parked/.removed.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .approval_requested = .{
        .approval_id = "app-fence-1",
        .sleeve_id = "sl-c",
        .g = 1,
        .kind = .tool,
        .title = "cmd",
        .summary = "run",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(sl_st.approvals.contains("app-fence-1"));
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .stopped = .{ .sleeve_id = "sl-c" } } }, &intents));
    sl_seq += 1;
    tiger.assert(sl_st.approvals.get("app-fence-1").?.state == .fenced);

    // Agent mail vs regular mail on Envoy: only .agent_mail sets d9, and queue batching stops at .agent_mail boundary.
    // Settle the earlier mail-from-root-1 turn on envoy first so envoy is idle.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "envoy", .g = 1, .request_id = "mail-from-root-1" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{ .sleeve_id = "envoy", .g = 1, .turn_end = .end_turn } } }, &intents));
    sl_seq += 1;
    // Start a working turn on envoy, enqueue .mail + .agent_mail, and settle to trigger maybe_deliver_next batching check.
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "envoy",
        .request_id = "env-w0",
        .from = "owner",
        .kind = .prompt,
        .mode = .queue,
        .text = "w0",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "envoy", .g = 1, .request_id = "env-w0" } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "envoy",
        .request_id = "env-m1",
        .from = "sleeve:worker",
        .kind = .mail,
        .mode = .queue,
        .text = "m1",
    } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "envoy",
        .request_id = "env-am1",
        .from = "agent",
        .kind = .agent_mail,
        .mode = .queue,
        .text = "am1",
    } } }, &intents));
    sl_seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{ .sleeve_id = "envoy", .g = 1, .turn_end = .end_turn } } }, &intents));
    sl_seq += 1;
    // Queue must still hold env-am1 (not merged into env-m1 batch).
    tiger.assert(sl_st.sleeves.get("envoy").?.queued.items.len == 1);
    tiger.assert(std.mem.eql(u8, sl_st.sleeves.get("envoy").?.queued.items[0].request_id, "env-am1"));
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "envoy", .g = 1, .request_id = "env-m1" } } }, &intents));
    sl_seq += 1;
    tiger.assert(!sl_st.sleeves.get("envoy").?.d9);
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_settled = .{ .sleeve_id = "envoy", .g = 1, .turn_end = .end_turn } } }, &intents));
    sl_seq += 1;
    tiger.assert(try apply.apply(gpa, &sl_st, .{ .seq = sl_seq, .ts_ms = ts, .event = .{ .turn_started = .{ .sleeve_id = "envoy", .g = 1, .request_id = "env-am1" } } }, &intents));
    sl_seq += 1;
    tiger.assert(sl_st.sleeves.get("envoy").?.d9);

    // NodeJobs.owner filtering, targeted job_failed non-exclusion, and job_verified lease refresh.
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_jobs_updated = .{
        .node_id = "nd-1",
        .jobs = .owner,
    } } }, &intents));
    seq += 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_queued = .{
        .job_id = "job-envoy-blocked",
        .requested_by = "envoy",
    } } }, &intents));
    seq += 1;
    tiger.assert(st.jobs.get("job-envoy-blocked").?.state == .queued);
    for (intents.items) |it| tiger.assert(it != .dispatch_job);

    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_queued = .{
        .job_id = "job-owner-ok",
        .target_node = "nd-1",
        .requested_by = "owner",
    } } }, &intents));
    seq += 1;
    var saw_owner_dispatch = false;
    for (intents.items) |it| {
        if (it == .dispatch_job and std.mem.eql(u8, it.dispatch_job.job_id, "job-owner-ok")) saw_owner_dispatch = true;
    }
    tiger.assert(saw_owner_dispatch);

    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_submitted = .{
        .job_id = "job-owner-ok",
        .node_id = "nd-1",
        .attempt = 1,
    } } }, &intents));
    seq += 1;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_started = .{
        .job_id = "job-owner-ok",
        .attempt = 1,
    } } }, &intents));
    seq += 1;
    // Tick past job_lease_ms increments verify_probes; job_verified resets verify_probes to 0.
    ts += model.job_lease_ms + 1;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tick = .{} } }, &intents));
    seq += 1;
    tiger.assert(st.jobs.get("job-owner-ok").?.verify_probes == 1);
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_verified = .{
        .job_id = "job-owner-ok",
        .still_running = true,
    } } }, &intents));
    seq += 1;
    tiger.assert(st.jobs.get("job-owner-ok").?.verify_probes == 0 and st.jobs.get("job-owner-ok").?.state == .running);

    // Targeted job_failed must NOT exclude nd-1.
    const excl_before = st.nodes.get("nd-1").?.excluded_until_ms;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .job_failed = .{
        .job_id = "job-owner-ok",
        .attempt = 1,
        .err = "exit 1",
    } } }, &intents));
    seq += 1;
    tiger.assert(st.nodes.get("nd-1").?.excluded_until_ms == excl_before);

    // Full snapshot roundtrip on sleeve state with multiple sleeves/approvals/queues/d9.
    const sl_snap = try snapshot.encode_state(gpa, &sl_st);
    defer gpa.free(sl_snap);
    var sl_dec = try snapshot.decode_state(gpa, sl_snap);
    defer sl_dec.deinit();
    tiger.assert(try sl_st.state_hash(gpa) == try sl_dec.state_hash(gpa));
}

fn run_incarnation_activity_oracle(gpa: std.mem.Allocator) !void {
    // Codec roundtrip for incarnation_activity.
    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(gpa);
    try ccodec.encode_stamped(gpa, .{
        .seq = 42,
        .ts_ms = 123_456,
        .event = .{ .incarnation_activity = .{ .sleeve_id = "sl-act", .g = 7 } },
    }, &blob);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const dec = try ccodec.decode_stamped(arena.allocator(), blob.items);
    tiger.assert(dec.seq == 42 and dec.ts_ms == 123_456);
    tiger.assert(dec.event == .incarnation_activity);
    tiger.assert(std.mem.eql(u8, dec.event.incarnation_activity.sleeve_id, "sl-act"));
    tiger.assert(dec.event.incarnation_activity.g == 7);

    var st = state.State.init(gpa);
    defer st.deinit();
    var intents: std.ArrayList(intent.Intent) = .empty;
    defer intents.deinit(gpa);
    var seq: u64 = 1;
    var ts: i64 = 1_000_000;

    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .sleeve_created = .{
        .sleeve_id = "sl-act",
        .name = "act",
        .role = .root,
        .path = "/tmp/sl-act",
        .workspace_id = "ws-act",
        .layout = .worktree,
    } } }, &intents));
    seq += 1;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .provisioned = .{
        .sleeve_id = "sl-act",
    } } }, &intents));
    seq += 1;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .launched = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .harness = .pi_local,
        .mode = .headless,
        .model_name = "m",
        .provider = "p",
    } } }, &intents));
    seq += 1;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .session_bound = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .native_id = "n-act-1",
    } } }, &intents));
    seq += 1;

    // No-op gating: .idle rejects incarnation_activity.
    ts += 10_000;
    tiger.assert(sl_activity(&st, "sl-act") == .idle);
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));

    // No-op gating: .delivering rejects incarnation_activity.
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-act",
        .request_id = "req-act-1",
        .from = "owner",
        .kind = .prompt,
        .mode = .queue,
        .text = "stream",
    } } }, &intents));
    seq += 1;
    ts += 10_000;
    tiger.assert(sl_activity(&st, "sl-act") == .delivering);
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));

    // Start working turn; verify wrong generation and non-monotonic timestamps are rejected.
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .turn_started = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .request_id = "req-act-1",
    } } }, &intents));
    seq += 1;
    const turn1_start = ts;
    tiger.assert(sl_activity(&st, "sl-act") == .working);
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts + 10_000, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 99,
    } } }, &intents));
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts - 1, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));

    // Streaming liveness prevents false g5_silence_timeout past model.silent_ms (15m).
    ts = turn1_start + 10 * 60_000;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));
    seq += 1;
    ts = turn1_start + 16 * 60_000;
    intents.clearRetainingCapacity();
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tick = .{} } }, &intents));
    for (intents.items) |it| {
        tiger.assert(it != .interrupt_incarnation);
        if (it == .emit_notice) tiger.assert(!std.mem.eql(u8, it.emit_notice.code, "g5_silence_timeout"));
    }
    tiger.assert(sl_activity(&st, "sl-act") == .working);

    ts = turn1_start + 20 * 60_000;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));
    seq += 1;
    ts = turn1_start + 25 * 60_000;
    intents.clearRetainingCapacity();
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tick = .{} } }, &intents));
    tiger.assert(intents.items.len == 0);
    tiger.assert(sl_activity(&st, "sl-act") == .working);

    // g6_loop_detection stays intact across interleaved incarnation_activity heartbeats.
    for (0..model.loop_repeats - 1) |_| {
        ts += 1_000;
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tool_activity = .{
            .sleeve_id = "sl-act",
            .g = 1,
            .tool_sig = "bash:loop",
        } } }, &intents));
        seq += 1;
        ts += 1_000;
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
            .sleeve_id = "sl-act",
            .g = 1,
        } } }, &intents));
        seq += 1;
    }
    tiger.assert(st.sleeves.get("sl-act").?.inc.?.tool_repeat_count == model.loop_repeats - 1);
    tiger.assert(sl_activity(&st, "sl-act") == .working);

    ts += 1_000;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tool_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .tool_sig = "bash:loop",
    } } }, &intents));
    seq += 1;
    var saw_g6_notice = false;
    var saw_g6_interrupt = false;
    for (intents.items) |it| {
        if (it == .emit_notice and std.mem.eql(u8, it.emit_notice.code, "g6_loop_detection")) saw_g6_notice = true;
        if (it == .interrupt_incarnation) saw_g6_interrupt = true;
    }
    tiger.assert(saw_g6_notice and saw_g6_interrupt);
    tiger.assert(sl_activity(&st, "sl-act") == .interrupting);

    // Non-working .interrupting rejects incarnation_activity.
    ts += 1_000;
    tiger.assert(!try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));

    // g7_wallclock_timeout (90m) still fires despite continuous incarnation_activity heartbeats.
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .turn_end = .cancelled,
    } } }, &intents));
    seq += 1;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-act",
        .request_id = "req-act-wall",
        .from = "owner",
        .kind = .prompt,
        .mode = .queue,
        .text = "wallclock",
    } } }, &intents));
    seq += 1;
    ts += 1_000;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .turn_started = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .request_id = "req-act-wall",
    } } }, &intents));
    seq += 1;
    for (0..9) |_| {
        ts += 10 * 60_000;
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
            .sleeve_id = "sl-act",
            .g = 1,
        } } }, &intents));
        seq += 1;
    }
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tick = .{} } }, &intents));
    seq += 1;
    var saw_g7_notice = false;
    var saw_g7_interrupt = false;
    for (intents.items) |it| {
        if (it == .emit_notice and std.mem.eql(u8, it.emit_notice.code, "g7_wallclock_timeout")) saw_g7_notice = true;
        if (it == .interrupt_incarnation) saw_g7_interrupt = true;
    }
    tiger.assert(saw_g7_notice and saw_g7_interrupt);
    tiger.assert(sl_activity(&st, "sl-act") == .interrupting);

    // Genuine silence still triggers g5_silence_timeout after heartbeat stops.
    ts += 1_000;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .turn_settled = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .turn_end = .cancelled,
    } } }, &intents));
    seq += 1;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .prompt_enqueued = .{
        .sleeve_id = "sl-act",
        .request_id = "req-act-silence",
        .from = "owner",
        .kind = .prompt,
        .mode = .queue,
        .text = "silence",
    } } }, &intents));
    seq += 1;
    ts += 1_000;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .turn_started = .{
        .sleeve_id = "sl-act",
        .g = 1,
        .request_id = "req-act-silence",
    } } }, &intents));
    seq += 1;
    ts += 5 * 60_000;
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .incarnation_activity = .{
        .sleeve_id = "sl-act",
        .g = 1,
    } } }, &intents));
    seq += 1;
    ts += model.silent_ms;
    intents.clearRetainingCapacity();
    tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .tick = .{} } }, &intents));
    seq += 1;
    var saw_g5_notice = false;
    var saw_g5_interrupt = false;
    for (intents.items) |it| {
        if (it == .emit_notice and std.mem.eql(u8, it.emit_notice.code, "g5_silence_timeout")) saw_g5_notice = true;
        if (it == .interrupt_incarnation) saw_g5_interrupt = true;
    }
    tiger.assert(saw_g5_notice and saw_g5_interrupt);
    tiger.assert(sl_activity(&st, "sl-act") == .interrupting);

    // Repeated node_presence_updated with unchanged presence must return false,
    // leave event_seq unchanged, and leave durable last_seen_ms untouched.
    {
        const pk: [32]u8 = @splat(0x42);
        intents.clearRetainingCapacity();
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_registered = .{ .node_id = "nd-pres", .name = "nd-pres", .pub_key = pk } } }, &intents));
        seq += 1;
        intents.clearRetainingCapacity();
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_approved = .{ .node_id = "nd-pres", .name = "nd-pres" } } }, &intents));
        seq += 1;
        intents.clearRetainingCapacity();
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_connected = .{ .node_id = "nd-pres", .arch = "x86_64", .version = "v0.8.0" } } }, &intents));
        seq += 1;
        ts += 1_000;
        intents.clearRetainingCapacity();
        tiger.assert(try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_presence_updated = .{ .node_id = "nd-pres", .presence = .away } } }, &intents));
        seq += 1;
        const seq_before = st.event_seq;
        const ts_before = st.nodes.get("nd-pres").?.last_seen_ms;
        tiger.assert(ts_before == ts);
        ts += 15_000;
        intents.clearRetainingCapacity();
        const changed = try apply.apply(gpa, &st, .{ .seq = seq, .ts_ms = ts, .event = .{ .node_presence_updated = .{ .node_id = "nd-pres", .presence = .away } } }, &intents);
        tiger.assert(!changed);
        tiger.assert(st.event_seq == seq_before);
        tiger.assert(st.nodes.get("nd-pres").?.last_seen_ms == ts_before);
    }
}

fn sl_activity(st: *const state.State, sleeve_id: []const u8) model.Activity {
    return st.sleeves.get(sleeve_id).?.inc.?.activity;
}

fn run_byte_ring_oracle(gpa: std.mem.Allocator, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xB7E1_2196);
    const rng = prng.random();

    const cap: usize = 1 + rng.uintLessThan(usize, 64);
    var ring = try byte_ring.ByteRing.init(gpa, cap);
    defer ring.deinit(gpa);

    var ref: std.ArrayList(u8) = .empty;
    defer ref.deinit(gpa);

    var write_buf: [160]u8 = undefined;
    var read_buf: [160]u8 = undefined;

    for (0..256) |_| {
        if (rng.boolean()) {
            const n = rng.uintLessThan(usize, write_buf.len + 1);
            rng.bytes(write_buf[0..n]);
            ring.write(write_buf[0..n]);
            try ref.appendSlice(gpa, write_buf[0..n]);

            const tail: u64 = ref.items.len;
            const head: u64 = tail -| @as(u64, cap);
            tiger.assert(ring.tail_offset() == tail);
            tiger.assert(ring.head_offset() == head);
            tiger.assert(ring.len() == @as(usize, @intCast(@min(tail, @as(u64, cap)))));
        } else {
            const tail: u64 = ref.items.len;
            const head: u64 = tail -| @as(u64, cap);
            const offset: u64 = switch (rng.uintLessThan(u8, 4)) {
                0 => 0,
                1 => if (head > 0) rng.uintLessThan(u64, head) else 0,
                2 => if (tail > head) head + rng.uintLessThan(u64, tail - head) else tail,
                else => tail + rng.uintLessThan(u64, 16),
            };
            const dst_len = rng.uintLessThan(usize, read_buf.len + 1);
            const got = ring.read_from(offset, read_buf[0..dst_len]);

            var expected_dropped: u64 = 0;
            var start = offset;
            if (start < head) {
                expected_dropped = head - start;
                start = head;
            }
            if (start >= tail) {
                tiger.assert(got.dropped == expected_dropped);
                tiger.assert(got.data.len == 0);
                tiger.assert(got.next_offset == tail);
            } else {
                const avail: usize = @intCast(tail - start);
                const to_read = @min(avail, dst_len);
                const s_idx: usize = @intCast(start);
                tiger.assert(got.dropped == expected_dropped);
                tiger.assert(got.next_offset == start + @as(u64, to_read));
                tiger.assert(std.mem.eql(u8, got.data, ref.items[s_idx .. s_idx + to_read]));
            }
        }
    }
}

fn run_inbox_policy_oracle(gpa: std.mem.Allocator, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1B0C_9011);
    const rng = prng.random();

    const names = [_][]const u8{ "s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7" };
    var pol: inbox_policy.PolicyTable = .{};
    defer pol.deinit(gpa);

    const RefGrant = struct { from: []u8, to: []u8 };
    var ref_modes: [names.len]inbox_policy.Mode = @splat(.open);
    var ref_grants: std.ArrayList(RefGrant) = .empty;
    defer {
        for (ref_grants.items) |g| {
            gpa.free(g.from);
            gpa.free(g.to);
        }
        ref_grants.deinit(gpa);
    }

    const find_ref_grant = struct {
        fn find(list: []const RefGrant, from: []const u8, to: []const u8) ?usize {
            for (list, 0..) |g, gi| {
                if (std.mem.eql(u8, g.from, from) and std.mem.eql(u8, g.to, to)) return gi;
            }
            return null;
        }
    }.find;

    for (0..400) |_| {
        const op = rng.uintLessThan(u8, 11);
        switch (op) {
            0, 1 => {
                const idx = rng.uintLessThan(usize, names.len);
                const mode: inbox_policy.Mode = if (rng.boolean()) .replies else .open;
                try pol.set_mode(gpa, names[idx], mode);
                ref_modes[idx] = mode;
                tiger.assert(pol.get_mode(names[idx]) == mode);
            },
            2, 3, 4, 5, 6 => {
                const from_idx = rng.uintLessThan(usize, names.len);
                const to_idx = rng.uintLessThan(usize, names.len);
                const from = names[from_idx];
                const to = names[to_idx];
                const got_ok = try pol.check_and_record_send(gpa, from, to);

                var want_ok = false;
                switch (ref_modes[to_idx]) {
                    .open => {
                        want_ok = true;
                        if (find_ref_grant(ref_grants.items, to, from)) |fi| {
                            const item = ref_grants.orderedRemove(fi);
                            try ref_grants.append(gpa, item);
                        } else {
                            if (ref_grants.items.len == inbox_policy.max_grants) {
                                const evicted = ref_grants.orderedRemove(0);
                                gpa.free(evicted.from);
                                gpa.free(evicted.to);
                            }
                            const f_dup = try gpa.dupe(u8, to);
                            errdefer gpa.free(f_dup);
                            const t_dup = try gpa.dupe(u8, from);
                            try ref_grants.append(gpa, .{ .from = f_dup, .to = t_dup });
                        }
                    },
                    .replies => {
                        if (find_ref_grant(ref_grants.items, from, to)) |fi| {
                            want_ok = true;
                            const consumed = ref_grants.orderedRemove(fi);
                            if (find_ref_grant(ref_grants.items, to, from)) |rfi| {
                                gpa.free(consumed.from);
                                gpa.free(consumed.to);
                                const rev = ref_grants.orderedRemove(rfi);
                                try ref_grants.append(gpa, rev);
                            } else {
                                try ref_grants.append(gpa, .{ .from = consumed.to, .to = consumed.from });
                            }
                        }
                    },
                }
                tiger.assert(got_ok == want_ok);
                tiger.assert(pol.grants.items.len == ref_grants.items.len);
                for (pol.grants.items, ref_grants.items) |gg, rg| {
                    tiger.assert(std.mem.eql(u8, gg.from, rg.from));
                    tiger.assert(std.mem.eql(u8, gg.to, rg.to));
                }
            },
            7 => {
                const idx = rng.uintLessThan(usize, names.len);
                const target = names[idx];
                pol.remove_sleeve(gpa, target);
                ref_modes[idx] = .open;
                var w: usize = 0;
                for (ref_grants.items) |g| {
                    if (std.mem.eql(u8, g.from, target) or std.mem.eql(u8, g.to, target)) {
                        gpa.free(g.from);
                        gpa.free(g.to);
                    } else {
                        ref_grants.items[w] = g;
                        w += 1;
                    }
                }
                ref_grants.items.len = w;
                tiger.assert(pol.get_mode(target) == .open);
                tiger.assert(pol.grants.items.len == ref_grants.items.len);
            },
            8 => {
                var enc_arena = std.heap.ArenaAllocator.init(gpa);
                defer enc_arena.deinit();
                const encoded = try pol.encode_modes_json(enc_arena.allocator());
                var pol_copy: inbox_policy.PolicyTable = .{};
                defer pol_copy.deinit(gpa);
                try pol_copy.load_modes_json(gpa, encoded);
                for (names, ref_modes) |nm, rm| {
                    tiger.assert(pol_copy.get_mode(nm) == rm);
                }
                tiger.assert(pol_copy.grants.items.len == ref_grants.items.len);
                for (pol_copy.grants.items, ref_grants.items) |gg, rg| {
                    tiger.assert(std.mem.eql(u8, gg.from, rg.from));
                    tiger.assert(std.mem.eql(u8, gg.to, rg.to));
                }
            },
            10 => {
                // Inject malformed / unsupported version payloads and verify rejection without mutating live state.
                var bad_arena = std.heap.ArenaAllocator.init(gpa);
                defer bad_arena.deinit();
                const ba = bad_arena.allocator();
                const kind = rng.uintLessThan(u8, 4);
                const bad_json: []const u8 = switch (kind) {
                    0 => try std.fmt.allocPrint(ba, "{{\"version\":{d},\"modes\":{{}},\"grants\":[]}}", .{3 + rng.uintLessThan(u32, 100)}),
                    1 => switch (rng.uintLessThan(u8, 3)) {
                        0 => "{\"version\":\"2\",\"modes\":{},\"grants\":[]}",
                        1 => "{\"version\":true,\"modes\":{},\"grants\":[]}",
                        else => "{\"version\":null,\"modes\":{},\"grants\":[]}",
                    },
                    2 => switch (rng.uintLessThan(u8, 3)) {
                        0 => try std.fmt.allocPrint(ba, "{{\"version\":{d}}}", .{3 + rng.uintLessThan(u32, 100)}),
                        1 => try std.fmt.allocPrint(ba, "{{\"version\":{d},\"modes\":{{}}}}", .{3 + rng.uintLessThan(u32, 100)}),
                        else => try std.fmt.allocPrint(ba, "{{\"version\":{d},\"grants\":[]}}", .{3 + rng.uintLessThan(u32, 100)}),
                    },
                    else => switch (rng.uintLessThan(u8, 4)) {
                        0 => "{\"modes\":{}}",
                        1 => "{\"grants\":[]}",
                        2 => "{\"version\":2,\"modes\":[]}",
                        else => "{\"version\":2,\"grants\":{}}",
                    },
                };
                if (kind == 3) {
                    tiger.assert(pol.load_modes_json(gpa, bad_json) == error.InvalidInboxPolicy);
                } else {
                    tiger.assert(pol.load_modes_json(gpa, bad_json) == error.UnsupportedVersion);
                }
                for (names, ref_modes) |nm, rm| {
                    tiger.assert(pol.get_mode(nm) == rm);
                }
                tiger.assert(pol.grants.items.len == ref_grants.items.len);
                for (pol.grants.items, ref_grants.items) |gg, rg| {
                    tiger.assert(std.mem.eql(u8, gg.from, rg.from));
                    tiger.assert(std.mem.eql(u8, gg.to, rg.to));
                }
            },
            else => {
                // Force grant table eviction pressure against the same reference model.
                const to_idx = rng.uintLessThan(usize, names.len);
                const to = names[to_idx];
                if (ref_modes[to_idx] != .open) continue;
                var synth_buf: [24]u8 = undefined;
                const synth = std.fmt.bufPrint(&synth_buf, "ephem-{d}", .{rng.uintLessThan(u16, 400)}) catch "ephem-0";
                const got_ok = try pol.check_and_record_send(gpa, synth, to);
                tiger.assert(got_ok);
                if (find_ref_grant(ref_grants.items, to, synth)) |fi| {
                    const item = ref_grants.orderedRemove(fi);
                    try ref_grants.append(gpa, item);
                } else {
                    if (ref_grants.items.len == inbox_policy.max_grants) {
                        const evicted = ref_grants.orderedRemove(0);
                        gpa.free(evicted.from);
                        gpa.free(evicted.to);
                    }
                    const f_dup = try gpa.dupe(u8, to);
                    errdefer gpa.free(f_dup);
                    const t_dup = try gpa.dupe(u8, synth);
                    try ref_grants.append(gpa, .{ .from = f_dup, .to = t_dup });
                }
                tiger.assert(pol.grants.items.len == ref_grants.items.len);
                tiger.assert(pol.grants.items.len <= inbox_policy.max_grants);
                for (pol.grants.items, ref_grants.items) |gg, rg| {
                    tiger.assert(std.mem.eql(u8, gg.from, rg.from));
                    tiger.assert(std.mem.eql(u8, gg.to, rg.to));
                }
            },
        }
    }

    // Deterministic FIFO oldest-eviction burst exceeding inbox_policy.max_grants.
    {
        const target_idx = rng.uintLessThan(usize, names.len);
        const target = names[target_idx];
        try pol.set_mode(gpa, target, .open);
        ref_modes[target_idx] = .open;
        for (0..(inbox_policy.max_grants + 16)) |bi| {
            var sender_buf: [40]u8 = undefined;
            const sender = try std.fmt.bufPrint(&sender_buf, "burst-{x}-{d}", .{ seed, bi });
            const ok = try pol.check_and_record_send(gpa, sender, target);
            tiger.assert(ok);
            if (find_ref_grant(ref_grants.items, target, sender)) |fi| {
                const item = ref_grants.orderedRemove(fi);
                try ref_grants.append(gpa, item);
            } else {
                if (ref_grants.items.len == inbox_policy.max_grants) {
                    const evicted = ref_grants.orderedRemove(0);
                    gpa.free(evicted.from);
                    gpa.free(evicted.to);
                }
                const f_dup = try gpa.dupe(u8, target);
                errdefer gpa.free(f_dup);
                const t_dup = try gpa.dupe(u8, sender);
                try ref_grants.append(gpa, .{ .from = f_dup, .to = t_dup });
            }
            tiger.assert(pol.grants.items.len == ref_grants.items.len);
            tiger.assert(pol.grants.items.len <= inbox_policy.max_grants);
        }
        tiger.assert(pol.grants.items.len == inbox_policy.max_grants);
        for (pol.grants.items, ref_grants.items) |gg, rg| {
            tiger.assert(std.mem.eql(u8, gg.from, rg.from));
            tiger.assert(std.mem.eql(u8, gg.to, rg.to));
        }

        // Verify v2 JSON round-trip preserves exact FIFO order at full capacity.
        var enc_arena = std.heap.ArenaAllocator.init(gpa);
        defer enc_arena.deinit();
        const encoded = try pol.encode_modes_json(enc_arena.allocator());
        var pol_full: inbox_policy.PolicyTable = .{};
        defer pol_full.deinit(gpa);
        try pol_full.load_modes_json(gpa, encoded);
        tiger.assert(pol_full.grants.items.len == ref_grants.items.len);
        for (pol_full.grants.items, ref_grants.items) |gg, rg| {
            tiger.assert(std.mem.eql(u8, gg.from, rg.from));
            tiger.assert(std.mem.eql(u8, gg.to, rg.to));
        }
    }

    // Legacy v1 flat map decode check with seeded modes.
    {
        var v1_arena = std.heap.ArenaAllocator.init(gpa);
        defer v1_arena.deinit();
        const va = v1_arena.allocator();
        var aw: std.Io.Writer.Allocating = .init(va);
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        var want_v1: [names.len]inbox_policy.Mode = undefined;
        try jw.beginObject();
        for (names, 0..) |nm, ni| {
            const m: inbox_policy.Mode = if (rng.boolean()) .replies else .open;
            want_v1[ni] = m;
            try jw.objectField(nm);
            try jw.write(@tagName(m));
        }
        try jw.endObject();

        var pol_v1: inbox_policy.PolicyTable = .{};
        defer pol_v1.deinit(gpa);
        try pol_v1.load_modes_json(gpa, aw.written());
        tiger.assert(pol_v1.grants.items.len == 0);
        for (names, want_v1) |nm, wm| {
            tiger.assert(pol_v1.get_mode(nm) == wm);
        }
    }
}

pub fn run_seed(gpa: std.mem.Allocator, seed: u64, steps: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    var world = CoreWorld.init(gpa, prng.random());
    defer world.deinit();

    for (0..steps) |_| {
        try world.step();
    }
    try world.verify_replay_equals_live();

    try run_drivers_oracle(gpa, seed);
    try run_admission_oracle(gpa, seed);
    try run_byte_ring_oracle(gpa, seed);
    try run_inbox_policy_oracle(gpa, seed);

    // Seeded PRNG oracle checks for extension_manifest scope validation and default-deny.
    {
        var ext_prng = std.Random.DefaultPrng.init(seed ^ 0xE871_5C09);
        const erng = ext_prng.random();
        const forbidden_methods = [_][]const u8{
            "InstallExtension",
            "RemoveExtension",
            "Decide",
            "RevokeDevice",
            "TakeoverTerminal",
            "RebuildHistory",
            "ReadTerminal",
            "WriteTerminal",
            "ResizeTerminal",
            "CloseTerminal",
            "ApproveNode",
            "RemoveNode",
            "SpawnSleeve",
            "RemoveSleeve",
            "RunJob",
            "PushNodeFile",
            "HubPrune",
            "GetEnvoyToken",
            "UnknownMethod",
        };
        const bad_scopes = [_][]const u8{
            "",
            "admin",
            "owner",
            "write_all",
            "read_sleeve",
            "install_extension",
        };
        const MethodScope = struct { method: []const u8, scope: []const u8 };
        const method_scopes = [_]MethodScope{
            .{ .method = "ListSleeves", .scope = "read_sleeves" },
            .{ .method = "GetInbox", .scope = "read_sleeves" },
            .{ .method = "GetTranscript", .scope = "read_sleeves" },
            .{ .method = "GetSleeveDiff", .scope = "read_sleeves" },
            .{ .method = "ListNodes", .scope = "read_nodes" },
            .{ .method = "GetNode", .scope = "read_nodes" },
            .{ .method = "ListNodeFiles", .scope = "read_nodes" },
            .{ .method = "ListJobs", .scope = "read_nodes" },
            .{ .method = "GetJob", .scope = "read_nodes" },
            .{ .method = "GetJobLog", .scope = "read_nodes" },
            .{ .method = "SearchHistory", .scope = "read_history" },
            .{ .method = "ReadHistory", .scope = "read_history" },
            .{ .method = "ListPreviews", .scope = "read_previews" },
            .{ .method = "CheckPreviews", .scope = "read_previews" },
            .{ .method = "ListQuotas", .scope = "read_quotas" },
            .{ .method = "GetHubInfo", .scope = "read_quotas" },
            .{ .method = "GetDoctor", .scope = "read_quotas" },
            .{ .method = "ListEvents", .scope = "read_events" },
            .{ .method = "ListExtensions", .scope = "read_extensions" },
            .{ .method = "SendMessage", .scope = "send_mail" },
            .{ .method = "StartPreview", .scope = "manage_previews" },
            .{ .method = "RegisterPreview", .scope = "manage_previews" },
            .{ .method = "StopPreview", .scope = "manage_previews" },
        };

        for (0..64) |_| {
            var pool: [ext_manifest.allowed_scopes.len][]const u8 = ext_manifest.allowed_scopes;
            var p_idx: usize = pool.len;
            while (p_idx > 1) {
                p_idx -= 1;
                const j = erng.uintLessThan(usize, p_idx + 1);
                const tmp = pool[p_idx];
                pool[p_idx] = pool[j];
                pool[j] = tmp;
            }
            const pick_n = erng.uintLessThan(usize, ext_manifest.max_scopes + 1);
            const subset = pool[0..pick_n];
            const net = erng.boolean();

            if (subset.len > 0 and !net) {
                const res = ext_manifest.validate_scopes(subset, false);
                tiger.assert(res == error.ScopesRequireNetwork);
            } else {
                try ext_manifest.validate_scopes(subset, net);
            }

            // Duplicate scope must always fail with InvalidScope.
            if (subset.len > 0) {
                var dup_buf: [ext_manifest.max_scopes + 1][]const u8 = undefined;
                for (subset, 0..) |s, si| dup_buf[si] = s;
                dup_buf[subset.len] = subset[erng.uintLessThan(usize, subset.len)];
                tiger.assert(ext_manifest.validate_scopes(dup_buf[0 .. subset.len + 1], true) == error.InvalidScope);
            }

            // Unknown scope must always fail with InvalidScope.
            {
                var unk_buf: [ext_manifest.max_scopes + 1][]const u8 = undefined;
                for (subset, 0..) |s, si| unk_buf[si] = s;
                unk_buf[subset.len] = bad_scopes[erng.uintLessThan(usize, bad_scopes.len)];
                tiger.assert(ext_manifest.validate_scopes(unk_buf[0 .. subset.len + 1], true) == error.InvalidScope);
            }

            // Exceeding max_scopes must fail with InvalidScope.
            if (ext_manifest.allowed_scopes.len > ext_manifest.max_scopes) {
                tiger.assert(ext_manifest.validate_scopes(&pool, true) == error.InvalidScope);
            }

            // Randomized full manifest JSON parse_and_validate check.
            {
                var man_arena = std.heap.ArenaAllocator.init(gpa);
                defer man_arena.deinit();
                const ma = man_arena.allocator();
                var aw: std.Io.Writer.Allocating = .init(ma);
                var jw: std.json.Stringify = .{ .writer = &aw.writer };
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write("ext-sim");
                try jw.objectField("version");
                try jw.write("1.0.0");
                try jw.objectField("entry");
                try jw.beginArray();
                try jw.write("run.py");
                try jw.endArray();
                try jw.objectField("network");
                try jw.write(net);
                try jw.objectField("scopes");
                try jw.beginArray();
                for (subset) |s| try jw.write(s);
                try jw.endArray();
                try jw.endObject();

                if (subset.len > 0 and !net) {
                    tiger.assert(ext_manifest.parse_and_validate(ma, aw.written()) == error.ScopesRequireNetwork);
                } else {
                    const parsed = try ext_manifest.parse_and_validate(ma, aw.written());
                    tiger.assert(parsed.network == net);
                    tiger.assert(parsed.scopes.len == subset.len);
                }
            }

            // Default-deny for all owner/envoy-only methods regardless of scopes.
            for (forbidden_methods) |fm| {
                tiger.assert(!ext_manifest.scope_allows_method(subset, fm));
            }
            // Exact match against reference mapping for scoped methods.
            for (method_scopes) |ms| {
                var has_scope = false;
                for (subset) |s| {
                    if (std.mem.eql(u8, s, ms.scope)) {
                        has_scope = true;
                        break;
                    }
                }
                tiger.assert(ext_manifest.scope_allows_method(subset, ms.method) == has_scope);
            }
        }
    }

    if (seed == 0 or (seed % 7) == 0) {
        try run_misc_oracle(gpa);
        try run_transition_gating_and_bounds_oracle(gpa);
        try run_incarnation_activity_oracle(gpa);
    }
}
