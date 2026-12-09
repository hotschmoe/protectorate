const std = @import("std");
const tiger = @import("../tiger.zig");
const model = @import("model.zig");
const event = @import("event.zig");
const intent = @import("intent.zig");
const state = @import("state.zig");

pub const format_version: u32 = 2;
pub const max_str_len: usize = 4 << 20;
pub const max_items: usize = 65536;
pub const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const SnapshotError = error{
    CorruptSnapshot,
    UnsupportedVersion,
    OutOfMemory,
};

fn put_u8(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u8) !void {
    try out.append(gpa, v);
}

fn put_bool(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: bool) !void {
    try out.append(gpa, if (v) 1 else 0);
}

fn put_u32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn put_i32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: i32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn put_u64(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn put_i64(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: i64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(i64, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn put_str(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    tiger.assert(s.len <= max_str_len);
    try put_u32(gpa, out, @intCast(s.len));
    try out.appendSlice(gpa, s);
}

fn put_opt_str(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: ?[]const u8) !void {
    if (s) |v| {
        try put_u8(gpa, out, 1);
        try put_str(gpa, out, v);
    } else {
        try put_u8(gpa, out, 0);
    }
}

fn put_opt_u64(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: ?u64) !void {
    if (v) |n| {
        try put_u8(gpa, out, 1);
        try put_u64(gpa, out, n);
    } else {
        try put_u8(gpa, out, 0);
    }
}

fn put_opt_i64(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: ?i64) !void {
    if (v) |n| {
        try put_u8(gpa, out, 1);
        try put_i64(gpa, out, n);
    } else {
        try put_u8(gpa, out, 0);
    }
}

fn put_opt_i32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: ?i32) !void {
    if (v) |n| {
        try put_u8(gpa, out, 1);
        try put_i32(gpa, out, n);
    } else {
        try put_u8(gpa, out, 0);
    }
}

fn put_opt_enum(comptime T: type, gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: ?T) !void {
    if (v) |e| {
        try put_u8(gpa, out, 1);
        try put_u8(gpa, out, @intFromEnum(e));
    } else {
        try put_u8(gpa, out, 0);
    }
}

fn put_time_window(comptime cap: usize, gpa: std.mem.Allocator, out: *std.ArrayList(u8), tw: state.TimeWindow(cap)) !void {
    try put_u32(gpa, out, @intCast(tw.len));
    try put_u32(gpa, out, @intCast(tw.head));
    for (tw.items) |ts| try put_i64(gpa, out, ts);
}

fn put_launch(gpa: std.mem.Allocator, out: *std.ArrayList(u8), l: intent.LaunchIncarnation) !void {
    try put_str(gpa, out, l.sleeve_id);
    try put_u64(gpa, out, l.g);
    try put_u8(gpa, out, @intFromEnum(l.harness));
    try put_u8(gpa, out, @intFromEnum(l.mode));
    try put_str(gpa, out, l.model_name);
    try put_str(gpa, out, l.provider);
    try put_opt_str(gpa, out, l.effort);
    try put_opt_str(gpa, out, l.resume_id);
}

fn sort_keys(items: [][]const u8) void {
    std.mem.sort([]const u8, items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
}

pub fn encode_state(gpa: std.mem.Allocator, st: *const state.State) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try put_u32(gpa, &out, format_version);
    try put_u64(gpa, &out, st.event_seq);
    try put_time_window(32, gpa, &out, st.envoy_mail_win);

    // Sleeves (sorted by id for canonical snapshots).
    {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(gpa);
        var it = st.sleeves.keyIterator();
        while (it.next()) |kp| try keys.append(gpa, kp.*);
        sort_keys(keys.items);
        try put_u32(gpa, &out, @intCast(keys.items.len));
        for (keys.items) |k| {
            const sl = st.sleeves.get(k).?;
            try put_str(gpa, &out, sl.id);
            try put_str(gpa, &out, sl.name);
            try put_u8(gpa, &out, @intFromEnum(sl.role));
            try put_str(gpa, &out, sl.path);
            try put_str(gpa, &out, sl.workspace_id);
            try put_opt_str(gpa, &out, sl.parent_id);
            try put_u8(gpa, &out, @intFromEnum(sl.layout));
            try put_opt_str(gpa, &out, sl.branch);
            try put_u8(gpa, &out, @intFromEnum(sl.lifecycle));
            try put_opt_enum(model.ParkReason, gpa, &out, sl.park_reason);
            try put_bool(gpa, &out, sl.d9);
            try put_u64(gpa, &out, sl.next_g);

            if (sl.inc) |inc| {
                try put_u8(gpa, &out, 1);
                try put_u64(gpa, &out, inc.g);
                try put_u8(gpa, &out, @intFromEnum(inc.harness));
                try put_u8(gpa, &out, @intFromEnum(inc.mode));
                try put_str(gpa, &out, inc.model_name);
                try put_str(gpa, &out, inc.provider);
                try put_opt_str(gpa, &out, inc.effort);
                try put_opt_str(gpa, &out, inc.native_id);
                try put_u8(gpa, &out, @intFromEnum(inc.activity));
                try put_i64(gpa, &out, inc.started_at_ms);
                try put_i64(gpa, &out, inc.last_event_ms);
                try put_opt_i64(gpa, &out, inc.turn_started_ms);
                try put_opt_i64(gpa, &out, inc.stop_requested_ms);
                try put_u64(gpa, &out, inc.turn);
                try put_u64(gpa, &out, inc.context_tokens);
                try put_u64(gpa, &out, inc.context_window);
                try put_opt_str(gpa, &out, inc.last_tool_sig);
                try put_u32(gpa, &out, inc.tool_repeat_count);
                try put_opt_str(gpa, &out, inc.delivered_request_id);
                try put_opt_enum(model.MsgKind, gpa, &out, inc.delivered_kind);
                try put_bool(gpa, &out, inc.turn_is_agent_mail);
                try put_bool(gpa, &out, inc.mailed_parent_in_turn);
                try put_bool(gpa, &out, inc.mailed_envoy_in_turn);
                if (inc.next_launch) |nl| {
                    try put_u8(gpa, &out, 1);
                    try put_u8(gpa, &out, @intFromEnum(nl.harness));
                    try put_str(gpa, &out, nl.model_name);
                    try put_str(gpa, &out, nl.provider);
                    try put_opt_str(gpa, &out, nl.effort);
                    try put_u8(gpa, &out, @intFromEnum(nl.cause));
                } else {
                    try put_u8(gpa, &out, 0);
                }
                if (inc.classified_exit) |ce| {
                    try put_u8(gpa, &out, 1);
                    try put_u8(gpa, &out, @intFromEnum(ce.cause));
                    if (ce.selection) |sel| {
                        try put_u8(gpa, &out, 1);
                        try put_opt_enum(model.Harness, gpa, &out, sel.harness);
                        try put_opt_str(gpa, &out, sel.model_name);
                        try put_opt_str(gpa, &out, sel.provider);
                        try put_str(gpa, &out, sel.reason);
                    } else {
                        try put_u8(gpa, &out, 0);
                    }
                } else {
                    try put_u8(gpa, &out, 0);
                }
            } else {
                try put_u8(gpa, &out, 0);
            }

            if (sl.quota_launch) |ql| {
                try put_u8(gpa, &out, 1);
                try put_launch(gpa, &out, ql);
            } else {
                try put_u8(gpa, &out, 0);
            }

            try put_u32(gpa, &out, @intCast(sl.queued.items.len));
            for (sl.queued.items) |mi| {
                try put_str(gpa, &out, mi.request_id);
                try put_str(gpa, &out, mi.from);
                try put_u8(gpa, &out, @intFromEnum(mi.kind));
                try put_u8(gpa, &out, @intFromEnum(mi.mode));
                try put_str(gpa, &out, mi.text);
                try put_i64(gpa, &out, mi.queued_at_ms);
                try put_opt_u64(gpa, &out, mi.until_done);
            }

            try put_u8(gpa, &out, sl.target_len);
            for (0..sl.target_len) |ti| try put_u8(gpa, &out, @intFromEnum(sl.targets[ti]));
            try put_u8(gpa, &out, @intFromEnum(sl.preferred_mode));
            try put_opt_str(gpa, &out, sl.preferred_model);
            try put_opt_str(gpa, &out, sl.preferred_provider);
            try put_opt_str(gpa, &out, sl.preferred_effort);
            try put_opt_enum(model.DeclaredStatus, gpa, &out, sl.last_status);
            try put_u64(gpa, &out, sl.budget_used);
            try put_opt_u64(gpa, &out, sl.budget_limit);
            try put_u64(gpa, &out, sl.until_done_left);
            try put_u32(gpa, &out, sl.owed_continuations);
            try put_u32(gpa, &out, sl.children_active);
            try put_time_window(16, gpa, &out, sl.resleeve_win);
            try put_time_window(16, gpa, &out, sl.resume_win);
            try put_time_window(16, gpa, &out, sl.strike_win);
            try put_opt_i64(gpa, &out, sl.last_oom_ms);
            try put_bool(gpa, &out, sl.oom_notice_pending);
            try put_bool(gpa, &out, sl.report_to_envoy);
            try put_bool(gpa, &out, sl.report_d9);
        }
    }

    // Approvals.
    {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(gpa);
        var it = st.approvals.keyIterator();
        while (it.next()) |kp| try keys.append(gpa, kp.*);
        sort_keys(keys.items);
        try put_u32(gpa, &out, @intCast(keys.items.len));
        for (keys.items) |k| {
            const app = st.approvals.get(k).?;
            try put_str(gpa, &out, app.id);
            try put_str(gpa, &out, app.sleeve_id);
            try put_u64(gpa, &out, app.g);
            try put_u8(gpa, &out, @intFromEnum(app.kind));
            try put_str(gpa, &out, app.title);
            try put_str(gpa, &out, app.summary);
            try put_bool(gpa, &out, app.is_d9);
            try put_i64(gpa, &out, app.requested_at_ms);
            try put_i64(gpa, &out, app.timeout_at_ms);
            try put_u8(gpa, &out, @intFromEnum(app.state));
            try put_opt_enum(model.Verdict, gpa, &out, app.verdict);
            try put_opt_enum(model.Party, gpa, &out, app.decided_by);
            try put_opt_i64(gpa, &out, app.decided_at_ms);
        }
    }

    // Nodes.
    {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(gpa);
        var it = st.nodes.keyIterator();
        while (it.next()) |kp| try keys.append(gpa, kp.*);
        sort_keys(keys.items);
        try put_u32(gpa, &out, @intCast(keys.items.len));
        for (keys.items) |k| {
            const nd = st.nodes.get(k).?;
            try put_str(gpa, &out, nd.id);
            try put_str(gpa, &out, nd.name);
            try out.appendSlice(gpa, &nd.pub_key);
            try put_bool(gpa, &out, nd.approved);
            try put_bool(gpa, &out, nd.online);
            try put_str(gpa, &out, nd.arch);
            try put_str(gpa, &out, nd.version);
            try put_i64(gpa, &out, nd.last_seen_ms);
            try put_u8(gpa, &out, @intFromEnum(nd.jobs_policy));
            try put_u8(gpa, &out, @intFromEnum(nd.presence));
            try put_i64(gpa, &out, nd.excluded_until_ms);
            try put_bool(gpa, &out, nd.removed);
        }
    }

    // Jobs.
    {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(gpa);
        var it = st.jobs.keyIterator();
        while (it.next()) |kp| try keys.append(gpa, kp.*);
        sort_keys(keys.items);
        try put_u32(gpa, &out, @intCast(keys.items.len));
        for (keys.items) |k| {
            const j = st.jobs.get(k).?;
            try put_str(gpa, &out, j.id);
            try put_opt_str(gpa, &out, j.target_node);
            try put_opt_str(gpa, &out, j.target_arch);
            try put_opt_str(gpa, &out, j.assigned_node);
            try put_str(gpa, &out, j.requested_by);
            try put_u8(gpa, &out, @intFromEnum(j.on_present));
            try put_bool(gpa, &out, j.even_if_present);
            try put_bool(gpa, &out, j.maintenance);
            try put_u8(gpa, &out, @intFromEnum(j.state));
            try put_u32(gpa, &out, j.attempt);
            try put_u32(gpa, &out, j.verify_probes);
            try put_i64(gpa, &out, j.queued_at_ms);
            try put_i64(gpa, &out, j.state_at_ms);
            try put_opt_i64(gpa, &out, j.lost_at_ms);
            try put_opt_i32(gpa, &out, j.exit_code);
            try put_opt_str(gpa, &out, j.err);
        }
    }

    // Rollouts.
    {
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(gpa);
        var it = st.rollouts.keyIterator();
        while (it.next()) |kp| try keys.append(gpa, kp.*);
        sort_keys(keys.items);
        try put_u32(gpa, &out, @intCast(keys.items.len));
        for (keys.items) |k| {
            const ro = st.rollouts.get(k).?;
            try put_str(gpa, &out, ro.id);
            try put_str(gpa, &out, ro.version);
            try put_bool(gpa, &out, ro.cancelled);
            try put_u32(gpa, &out, @intCast(ro.nodes.items.len));
            for (ro.nodes.items) |rn| {
                try put_str(gpa, &out, rn.node_id);
                try put_bool(gpa, &out, rn.done);
                try put_bool(gpa, &out, rn.ok);
                try put_str(gpa, &out, rn.detail);
            }
        }
    }

    const crc = Crc32c.hash(out.items);
    try put_u32(gpa, &out, crc);
    return out.toOwnedSlice(gpa);
}

const Reader = struct {
    b: []const u8,
    i: usize = 0,

    fn take(self: *Reader, n: usize) SnapshotError![]const u8 {
        if (n > self.b.len - self.i) return error.CorruptSnapshot;
        const s = self.b[self.i .. self.i + n];
        self.i += n;
        return s;
    }

    fn r_u8(self: *Reader) SnapshotError!u8 {
        return (try self.take(1))[0];
    }

    fn r_bool(self: *Reader) SnapshotError!bool {
        return switch (try self.r_u8()) {
            0 => false,
            1 => true,
            else => error.CorruptSnapshot,
        };
    }

    fn r_u32(self: *Reader) SnapshotError!u32 {
        const s = try self.take(4);
        return std.mem.readInt(u32, s[0..4], .little);
    }

    fn r_i32(self: *Reader) SnapshotError!i32 {
        const s = try self.take(4);
        return std.mem.readInt(i32, s[0..4], .little);
    }

    fn r_u64(self: *Reader) SnapshotError!u64 {
        const s = try self.take(8);
        return std.mem.readInt(u64, s[0..8], .little);
    }

    fn r_i64(self: *Reader) SnapshotError!i64 {
        const s = try self.take(8);
        return std.mem.readInt(i64, s[0..8], .little);
    }

    fn r_str(self: *Reader, st: *state.State) SnapshotError![]const u8 {
        const len: usize = try self.r_u32();
        if (len > max_str_len) return error.CorruptSnapshot;
        const raw = try self.take(len);
        return try st.dupe_str(raw);
    }

    fn r_opt_str(self: *Reader, st: *state.State) SnapshotError!?[]const u8 {
        return switch (try self.r_u8()) {
            0 => null,
            1 => try self.r_str(st),
            else => error.CorruptSnapshot,
        };
    }

    fn r_opt_u64(self: *Reader) SnapshotError!?u64 {
        return switch (try self.r_u8()) {
            0 => null,
            1 => try self.r_u64(),
            else => error.CorruptSnapshot,
        };
    }

    fn r_opt_i64(self: *Reader) SnapshotError!?i64 {
        return switch (try self.r_u8()) {
            0 => null,
            1 => try self.r_i64(),
            else => error.CorruptSnapshot,
        };
    }

    fn r_opt_i32(self: *Reader) SnapshotError!?i32 {
        return switch (try self.r_u8()) {
            0 => null,
            1 => try self.r_i32(),
            else => error.CorruptSnapshot,
        };
    }

    fn r_enum(self: *Reader, comptime T: type) SnapshotError!T {
        const raw = try self.r_u8();
        return std.enums.fromInt(T, raw) orelse error.CorruptSnapshot;
    }

    fn r_opt_enum(self: *Reader, comptime T: type) SnapshotError!?T {
        return switch (try self.r_u8()) {
            0 => null,
            1 => try self.r_enum(T),
            else => error.CorruptSnapshot,
        };
    }

    fn r_time_window(self: *Reader, comptime cap: usize) SnapshotError!state.TimeWindow(cap) {
        const len = try self.r_u32();
        const head = try self.r_u32();
        if (len > cap or head >= cap) return error.CorruptSnapshot;
        var tw: state.TimeWindow(cap) = .{ .len = len, .head = head };
        for (0..cap) |idx| tw.items[idx] = try self.r_i64();
        return tw;
    }

    fn r_launch(self: *Reader, st: *state.State) SnapshotError!intent.LaunchIncarnation {
        return .{
            .sleeve_id = try self.r_str(st),
            .g = try self.r_u64(),
            .harness = try self.r_enum(model.Harness),
            .mode = try self.r_enum(model.Mode),
            .model_name = try self.r_str(st),
            .provider = try self.r_str(st),
            .effort = try self.r_opt_str(st),
            .resume_id = try self.r_opt_str(st),
        };
    }
};

pub fn decode_state(gpa: std.mem.Allocator, raw: []const u8) SnapshotError!state.State {
    if (raw.len < 8) return error.CorruptSnapshot;
    const body = raw[0 .. raw.len - 4];
    const want_crc = std.mem.readInt(u32, raw[raw.len - 4 ..][0..4], .little);
    if (Crc32c.hash(body) != want_crc) return error.CorruptSnapshot;

    var st = state.State.init(gpa);
    errdefer st.deinit();
    const a = st.alloc();

    var r = Reader{ .b = body };
    const ver = try r.r_u32();
    if (ver != 1 and ver != format_version) return error.UnsupportedVersion;
    st.event_seq = try r.r_u64();
    st.envoy_mail_win = try r.r_time_window(32);

    // Sleeves.
    const n_sleeves = try r.r_u32();
    if (n_sleeves > max_items) return error.CorruptSnapshot;
    for (0..n_sleeves) |_| {
        const id = try r.r_str(&st);
        const name = try r.r_str(&st);
        const role = try r.r_enum(model.SleeveRole);
        const path = try r.r_str(&st);
        const workspace_id = try r.r_str(&st);
        const parent_id = try r.r_opt_str(&st);
        const layout = try r.r_enum(model.Layout);
        const branch = try r.r_opt_str(&st);
        const lifecycle = try r.r_enum(model.Lifecycle);
        const park_reason = try r.r_opt_enum(model.ParkReason);
        const d9 = try r.r_bool();
        const next_g = try r.r_u64();

        const inc: ?state.IncarnationState = switch (try r.r_u8()) {
            0 => null,
            1 => blk: {
                const g = try r.r_u64();
                const harness = try r.r_enum(model.Harness);
                const mode = try r.r_enum(model.Mode);
                const model_name = try r.r_str(&st);
                const provider = try r.r_str(&st);
                const effort = try r.r_opt_str(&st);
                const native_id = try r.r_opt_str(&st);
                const activity = try r.r_enum(model.Activity);
                const started_at_ms = try r.r_i64();
                const last_event_ms = try r.r_i64();
                const turn_started_ms = try r.r_opt_i64();
                const stop_requested_ms = try r.r_opt_i64();
                const turn = try r.r_u64();
                const context_tokens = try r.r_u64();
                const context_window = try r.r_u64();
                const last_tool_sig = try r.r_opt_str(&st);
                const tool_repeat_count = try r.r_u32();
                const delivered_request_id = try r.r_opt_str(&st);
                const delivered_kind = try r.r_opt_enum(model.MsgKind);
                const turn_is_agent_mail = try r.r_bool();
                const mailed_parent_in_turn = if (ver >= 2) try r.r_bool() else false;
                const mailed_envoy_in_turn = if (ver >= 2) try r.r_bool() else false;
                const next_launch: ?state.PendingLaunch = switch (try r.r_u8()) {
                    0 => null,
                    1 => .{
                        .harness = try r.r_enum(model.Harness),
                        .model_name = try r.r_str(&st),
                        .provider = try r.r_str(&st),
                        .effort = try r.r_opt_str(&st),
                        .cause = try r.r_enum(model.Cause),
                    },
                    else => return error.CorruptSnapshot,
                };
                const classified_exit: ?event.ClassifiedExit = switch (try r.r_u8()) {
                    0 => null,
                    1 => .{
                        .cause = try r.r_enum(model.ExitCause),
                        .selection = switch (try r.r_u8()) {
                            0 => null,
                            1 => .{
                                .harness = try r.r_opt_enum(model.Harness),
                                .model_name = try r.r_opt_str(&st),
                                .provider = try r.r_opt_str(&st),
                                .reason = try r.r_str(&st),
                            },
                            else => return error.CorruptSnapshot,
                        },
                    },
                    else => return error.CorruptSnapshot,
                };
                break :blk .{
                    .g = g,
                    .harness = harness,
                    .mode = mode,
                    .model_name = model_name,
                    .provider = provider,
                    .effort = effort,
                    .native_id = native_id,
                    .activity = activity,
                    .started_at_ms = started_at_ms,
                    .last_event_ms = last_event_ms,
                    .turn_started_ms = turn_started_ms,
                    .stop_requested_ms = stop_requested_ms,
                    .turn = turn,
                    .context_tokens = context_tokens,
                    .context_window = context_window,
                    .last_tool_sig = last_tool_sig,
                    .tool_repeat_count = tool_repeat_count,
                    .delivered_request_id = delivered_request_id,
                    .delivered_kind = delivered_kind,
                    .turn_is_agent_mail = turn_is_agent_mail,
                    .mailed_parent_in_turn = mailed_parent_in_turn,
                    .mailed_envoy_in_turn = mailed_envoy_in_turn,
                    .next_launch = next_launch,
                    .classified_exit = classified_exit,
                };
            },
            else => return error.CorruptSnapshot,
        };

        const quota_launch: ?intent.LaunchIncarnation = switch (try r.r_u8()) {
            0 => null,
            1 => try r.r_launch(&st),
            else => return error.CorruptSnapshot,
        };

        const n_queued = try r.r_u32();
        if (n_queued > max_items) return error.CorruptSnapshot;
        var queued: std.ArrayList(state.MailItem) = .empty;
        for (0..n_queued) |_| {
            try queued.append(a, .{
                .request_id = try r.r_str(&st),
                .from = try r.r_str(&st),
                .kind = try r.r_enum(model.MsgKind),
                .mode = try r.r_enum(model.SendMode),
                .text = try r.r_str(&st),
                .queued_at_ms = try r.r_i64(),
                .until_done = try r.r_opt_u64(),
            });
        }

        const target_len = try r.r_u8();
        if (target_len > model.max_targets) return error.CorruptSnapshot;
        var targets: [model.max_targets]model.Harness = undefined;
        for (0..target_len) |ti| targets[ti] = try r.r_enum(model.Harness);

        const sl: state.SleeveState = .{
            .id = id,
            .name = name,
            .role = role,
            .path = path,
            .workspace_id = workspace_id,
            .parent_id = parent_id,
            .layout = layout,
            .branch = branch,
            .lifecycle = lifecycle,
            .park_reason = park_reason,
            .d9 = d9,
            .next_g = next_g,
            .inc = inc,
            .quota_launch = quota_launch,
            .queued = queued,
            .targets = targets,
            .target_len = target_len,
            .preferred_mode = try r.r_enum(model.Mode),
            .preferred_model = try r.r_opt_str(&st),
            .preferred_provider = try r.r_opt_str(&st),
            .preferred_effort = try r.r_opt_str(&st),
            .last_status = try r.r_opt_enum(model.DeclaredStatus),
            .budget_used = try r.r_u64(),
            .budget_limit = try r.r_opt_u64(),
            .until_done_left = try r.r_u64(),
            .owed_continuations = try r.r_u32(),
            .children_active = try r.r_u32(),
            .resleeve_win = try r.r_time_window(16),
            .resume_win = try r.r_time_window(16),
            .strike_win = try r.r_time_window(16),
            .last_oom_ms = try r.r_opt_i64(),
            .oom_notice_pending = try r.r_bool(),
            .report_to_envoy = if (ver >= 2) try r.r_bool() else false,
            .report_d9 = if (ver >= 2) try r.r_bool() else false,
        };
        try st.sleeves.put(a, id, sl);
    }

    // Approvals.
    const n_approvals = try r.r_u32();
    if (n_approvals > max_items) return error.CorruptSnapshot;
    for (0..n_approvals) |_| {
        const id = try r.r_str(&st);
        try st.approvals.put(a, id, .{
            .id = id,
            .sleeve_id = try r.r_str(&st),
            .g = try r.r_u64(),
            .kind = try r.r_enum(model.ApprovalKind),
            .title = try r.r_str(&st),
            .summary = try r.r_str(&st),
            .is_d9 = try r.r_bool(),
            .requested_at_ms = try r.r_i64(),
            .timeout_at_ms = try r.r_i64(),
            .state = try r.r_enum(model.ApprovalState),
            .verdict = try r.r_opt_enum(model.Verdict),
            .decided_by = try r.r_opt_enum(model.Party),
            .decided_at_ms = try r.r_opt_i64(),
        });
    }

    // Nodes.
    const n_nodes = try r.r_u32();
    if (n_nodes > max_items) return error.CorruptSnapshot;
    for (0..n_nodes) |_| {
        const id = try r.r_str(&st);
        const name = try r.r_str(&st);
        const pk_slice = try r.take(32);
        var pub_key: [32]u8 = undefined;
        @memcpy(&pub_key, pk_slice);
        try st.nodes.put(a, id, .{
            .id = id,
            .name = name,
            .pub_key = pub_key,
            .approved = try r.r_bool(),
            .online = try r.r_bool(),
            .arch = try r.r_str(&st),
            .version = try r.r_str(&st),
            .last_seen_ms = try r.r_i64(),
            .jobs_policy = try r.r_enum(model.NodeJobs),
            .presence = try r.r_enum(model.ProbeResult),
            .excluded_until_ms = try r.r_i64(),
            .removed = try r.r_bool(),
        });
    }

    // Jobs.
    const n_jobs = try r.r_u32();
    if (n_jobs > max_items) return error.CorruptSnapshot;
    for (0..n_jobs) |_| {
        const id = try r.r_str(&st);
        try st.jobs.put(a, id, .{
            .id = id,
            .target_node = try r.r_opt_str(&st),
            .target_arch = try r.r_opt_str(&st),
            .assigned_node = try r.r_opt_str(&st),
            .requested_by = try r.r_str(&st),
            .on_present = try r.r_enum(model.OnPresent),
            .even_if_present = try r.r_bool(),
            .maintenance = try r.r_bool(),
            .state = try r.r_enum(model.JobState),
            .attempt = try r.r_u32(),
            .verify_probes = try r.r_u32(),
            .queued_at_ms = try r.r_i64(),
            .state_at_ms = try r.r_i64(),
            .lost_at_ms = try r.r_opt_i64(),
            .exit_code = try r.r_opt_i32(),
            .err = try r.r_opt_str(&st),
        });
    }

    // Rollouts.
    const n_rollouts = try r.r_u32();
    if (n_rollouts > max_items) return error.CorruptSnapshot;
    for (0..n_rollouts) |_| {
        const id = try r.r_str(&st);
        const version = try r.r_str(&st);
        const cancelled = try r.r_bool();
        const n_rn = try r.r_u32();
        if (n_rn > max_items) return error.CorruptSnapshot;
        var nodes: std.ArrayList(state.RolloutNodeState) = .empty;
        for (0..n_rn) |_| {
            try nodes.append(a, .{
                .node_id = try r.r_str(&st),
                .done = try r.r_bool(),
                .ok = try r.r_bool(),
                .detail = try r.r_str(&st),
            });
        }
        try st.rollouts.put(a, id, .{
            .id = id,
            .version = version,
            .cancelled = cancelled,
            .nodes = nodes,
        });
    }

    if (r.i != body.len) return error.CorruptSnapshot;
    return st;
}
