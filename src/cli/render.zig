const std = @import("std");
const schema = @import("../api/schema.zig");

pub fn print_out(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

pub fn print_error_or_raw(
    arena: std.mem.Allocator,
    io: std.Io,
    status: u16,
    body: []const u8,
    json_out: bool,
) !void {
    if (!json_out) {
        if (schema.decode_arena(schema.ErrorBody, arena, body)) |eb| {
            try print_out(io, "error ({d} {s}): {s}\n", .{ status, @tagName(eb.@"error".code), eb.@"error".message });
            return;
        } else |_| {}
    }
    try print_out(io, "{s}\n", .{body});
}

pub fn print_doctor(io: std.Io, rep: schema.DoctorReport) !void {
    try print_out(io, "protectorate doctor  os={s}  arch={s}  sandbox={s}  gh={s}\n", .{
        rep.os,
        rep.arch,
        if (rep.sandbox_ok) "ok" else "UNAVAILABLE",
        if (rep.gh_logged_in) "logged_in" else "no",
    });
    if (rep.sleeve_devices.len > 0) {
        try print_out(io, "devices:", .{});
        for (rep.sleeve_devices) |d| try print_out(io, " [{s}]", .{d});
        try print_out(io, "\n", .{});
    }
    try print_out(io, "{s:<12} {s:<10} {s:<28} {s}\n", .{ "HARNESS", "STATUS", "VERSION", "NOTE" });
    for (rep.harnesses) |h| {
        const st: []const u8 = if (h.eligible) "ready" else if (h.present) "installed" else "missing";
        const ver: []const u8 = if (h.version.len > 0) h.version else "-";
        const note: []const u8 = if (!h.present)
            h.install
        else if (h.reasons.len > 0)
            h.reasons[0]
        else
            "ok";
        try print_out(io, "{s:<12} {s:<10} {s:<28} {s}\n", .{ h.name, st, ver, note });
    }
    if (rep.problems.len > 0) {
        try print_out(io, "\nProblems:\n", .{});
        for (rep.problems) |p| try print_out(io, "  - {s}\n", .{p});
    }
}

pub fn print_doctor_json(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const rep = try schema.decode_arena(schema.DoctorReport, arena, body);
    try print_doctor(io, rep);
}

pub fn print_hub_info(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const info = try schema.decode_arena(schema.HubInfo, arena, body);
    try print_out(io, "hub={s}  version={s}  started_at_ms={d}  artifact_cap={d}\n", .{
        info.name,
        info.version,
        info.started_at_ms.ms,
        info.job_artifact_max_bytes,
    });
    if (info.pools.len > 0) try print_out(io, "{s:<22} {s:>10} {s:>10} {s:>10} {s:>8}\n", .{ "pool", "size", "used", "high", "refused" });
    for (info.pools) |p| {
        if (p.reserved > 0) {
            try print_out(io, "{s:<22} {d:>10} {d:>10} {d:>10} {d:>8}  (reserve {d})\n", .{ p.name, p.size, p.used, p.high_water, p.refused, p.reserved });
        } else {
            try print_out(io, "{s:<22} {d:>10} {d:>10} {d:>10} {d:>8}\n", .{ p.name, p.size, p.used, p.high_water, p.refused });
        }
    }
    if (info.restore_error) |re| {
        try print_out(io, "WARNING restore_error: {s}\n", .{re});
    }
    if (info.inventory) |inv| {
        try print_out(io, "host={s}  os={s}  arch={s}  cpus={d}  ram={d}GiB\n", .{
            inv.hostname,
            inv.os,
            inv.arch,
            inv.cpu_count,
            inv.ram_bytes / (1024 * 1024 * 1024),
        });
    }
    if (info.sample) |smp| {
        var cpu_buf: [16]u8 = undefined;
        const cpu_s: []const u8 = if (smp.cpu_pct) |c| std.fmt.bufPrint(&cpu_buf, "{d:.1}%", .{c}) catch "-" else "-";
        var load_buf: [16]u8 = undefined;
        const load_s: []const u8 = if (smp.load1) |l| std.fmt.bufPrint(&load_buf, "{d:.2}", .{l}) catch "-" else "-";
        var mem_buf: [24]u8 = undefined;
        const mem_s: []const u8 = if (smp.mem_avail_bytes) |m| std.fmt.bufPrint(&mem_buf, "{d}MiB", .{m / (1024 * 1024)}) catch "-" else "-";
        var swap_buf: [24]u8 = undefined;
        const swap_s: []const u8 = if (smp.swap_used_bytes) |sw| std.fmt.bufPrint(&swap_buf, "{d}MiB", .{sw / (1024 * 1024)}) catch "-" else "-";
        try print_out(io, "sample cpu={s}  load1={s}  mem_avail={s}  swap_used={s}", .{
            cpu_s,
            load_s,
            mem_s,
            swap_s,
        });
        if (info.lan_ip) |ip| {
            try print_out(io, "  lan_ip={s}", .{ip});
        }
        try print_out(io, "\n", .{});
    } else if (info.lan_ip) |ip| {
        try print_out(io, "lan_ip={s}\n", .{ip});
    }
    if (info.history_capped.len > 0) {
        for (info.history_capped) |hc| {
            try print_out(io, "WARNING history_capped: {s}\n", .{hc});
        }
    }
}

pub fn print_status(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const st = try schema.decode_arena(schema.HubState, arena, body);
    try print_out(io, "hub={s}  version={s}  seq={d}  sleeves={d}  nodes={d}  jobs={d}  approvals={d}\n", .{
        st.hub.name,
        st.hub.version,
        st.seq,
        st.sleeves.len,
        st.nodes.len,
        st.jobs.len,
        st.approvals.len,
    });
    if (st.hub.restore_error) |re| {
        try print_out(io, "WARNING restore_error: {s}\n", .{re});
    }
    if (st.sleeves.len > 0) {
        try print_out(io, "\n", .{});
        render_sleeves(io, st.sleeves) catch {};
    }
    if (st.nodes.len > 0) {
        try print_out(io, "\n", .{});
        render_nodes(io, st.nodes) catch {};
    }
    if (st.approvals.len > 0) {
        var pending_any = false;
        for (st.approvals) |ap| {
            if (ap.state == .pending) {
                pending_any = true;
                break;
            }
        }
        if (pending_any) {
            try print_out(io, "\n", .{});
            try render_approvals(io, st.approvals, true);
        }
    }
    if (st.jobs.len > 0) {
        try print_out(io, "\n", .{});
        render_status_jobs(arena, io, st.jobs) catch {};
    }
}

fn is_terminal_job(state: schema.JobState) bool {
    return switch (state) {
        .succeeded, .failed, .interrupted, .lost, .cancelled, .abandoned => true,
        else => false,
    };
}

fn job_sort_ts(j: schema.Job) i64 {
    if (j.ended_at_ms) |e| return e.ms;
    if (j.started_at_ms) |s| return s.ms;
    return j.queued_at_ms.ms;
}

fn job_more_recent(_: void, a: schema.Job, b: schema.Job) bool {
    const ta = job_sort_ts(a);
    const tb = job_sort_ts(b);
    if (ta != tb) return ta > tb;
    if (a.queued_at_ms.ms != b.queued_at_ms.ms) return a.queued_at_ms.ms > b.queued_at_ms.ms;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

fn render_status_jobs(arena: std.mem.Allocator, io: std.Io, jobs: []const schema.Job) !void {
    var inflight: std.ArrayList(schema.Job) = .empty;
    var terminal: std.ArrayList(schema.Job) = .empty;
    for (jobs) |j| {
        if (is_terminal_job(j.state)) {
            try terminal.append(arena, j);
        } else {
            try inflight.append(arena, j);
        }
    }
    std.mem.sort(schema.Job, inflight.items, {}, job_more_recent);
    std.mem.sort(schema.Job, terminal.items, {}, job_more_recent);

    const max_terminal: usize = 10;
    const shown_terminal = terminal.items[0..@min(terminal.items.len, max_terminal)];

    var shown: std.ArrayList(schema.Job) = .empty;
    try shown.appendSlice(arena, inflight.items);
    try shown.appendSlice(arena, shown_terminal);
    if (shown.items.len > 0) {
        try render_jobs(io, shown.items);
    }
    if (terminal.items.len > max_terminal) {
        const omitted = terminal.items.len - max_terminal;
        try print_out(io, "... ({d} older jobs omitted; use 'protectorate job list')\n", .{omitted});
    }
}

pub fn print_sleeve_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const ls = try schema.decode_arena(schema.SleeveList, arena, body);
    if (ls.sleeves.len == 0) {
        try print_out(io, "no sleeves\n", .{});
        return;
    }
    try render_sleeves(io, ls.sleeves);
}

pub fn print_model_catalog(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const catalog = try schema.decode_arena(schema.ModelCatalog, arena, body);
    for (catalog.harnesses) |h| {
        try print_out(io, "{s} (efforts: {s}; default effort: {s})\n", .{
            @tagName(h.harness),
            if (h.efforts.len == 0) "-" else try std.mem.join(arena, ", ", h.efforts),
            h.default_effort orelse "native",
        });
        if (h.models.len == 0) try print_out(io, "  No catalog entries. Use --model to enter an ID.\n", .{});
        for (h.models) |m| {
            try print_out(io, "  {s}{s}{s}  {s}{s}\n", .{
                m.provider orelse "",
                if (m.provider != null) "/" else "",
                m.id,
                m.label,
                if (m.is_default) " (default)" else "",
            });
        }
    }
}

pub fn render_sleeves(io: std.Io, sleeves: []const schema.Sleeve) !void {
    try print_out(io, "{s:<16} {s:<14} {s:<7} {s:<10} {s:<12} {s:<10} {s:<5} {s}\n", .{
        "ID", "NAME", "ROLE", "STATE", "HARNESS", "ACTIVITY", "Q", "PATH",
    });
    for (sleeves) |sv| {
        const h_s: []const u8 = if (sv.incarnation) |inc| @tagName(inc.harness) else if (sv.resleeve_to.len > 0) @tagName(sv.resleeve_to[0]) else "-";
        const act_s: []const u8 = if (sv.incarnation) |inc| @tagName(inc.activity.state) else "-";
        try print_out(io, "{s:<16} {s:<14} {s:<7} {s:<10} {s:<12} {s:<10} {d:<5} {s}", .{
            sv.id,
            sv.name,
            @tagName(sv.role),
            @tagName(sv.lifecycle),
            h_s,
            act_s,
            sv.queued,
            sv.path,
        });
        if (sv.branch) |b| try print_out(io, " ({s})", .{b});
        if (sv.d9) try print_out(io, " [d9]", .{});
        try print_out(io, "\n", .{});
    }
}

pub fn print_sleeve_detail(io: std.Io, sv: schema.Sleeve) !void {
    try render_sleeves(io, &.{sv});
    if (sv.parent_id) |pid| try print_out(io, "parent={s}\n", .{pid});
    try print_out(io, "inbox_mode={s}\n", .{@tagName(sv.inbox_mode)});
    if (sv.d9 or sv.d9_spawns_used > 0) {
        try print_out(io, "d9_spawns={d}/{d}\n", .{ sv.d9_spawns_used, sv.d9_spawn_limit });
    }
    if (sv.incarnation) |inc| {
        try print_out(
            io,
            "incarnation g={d} harness={s} sub={s} model={s} turn={d} ctx={d}/{d} mem_limit={?d}\n",
            .{
                inc.g,
                @tagName(inc.harness),
                @tagName(inc.subscription),
                if (inc.model.len > 0) inc.model else "-",
                inc.turn,
                inc.context_tokens,
                inc.context_window,
                inc.memory_max_bytes,
            },
        );
    }
}

pub fn print_sleeve_single(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const sv = try schema.decode_arena(schema.Sleeve, arena, body);
    try print_sleeve_detail(io, sv);
}

pub fn print_inbox(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const ib = try schema.decode_arena(schema.Inbox, arena, body);
    if (ib.messages.len == 0) {
        try print_out(io, "inbox empty\n", .{});
        return;
    }
    for (ib.messages, 0..) |m, i| {
        try print_out(io, "[{d}] from={s} at={d}: {s}\n", .{ i, m.sender, m.queued_at_ms.ms, m.text });
    }
}

pub fn print_dropped_messages(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const dm = try schema.decode_arena(schema.DroppedMessages, arena, body);
    if (dm.messages.len == 0) {
        try print_out(io, "no messages dropped\n", .{});
        return;
    }
    try print_out(io, "dropped {d} message(s)\n", .{dm.messages.len});
    for (dm.messages, 0..) |m, i| {
        try print_out(io, "[{d}] from={s} at={d}: {s}\n", .{ i, m.sender, m.queued_at_ms.ms, m.text });
    }
}

pub fn print_interrupt_result(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const ir = try schema.decode_arena(schema.InterruptResult, arena, body);
    if (ir.withdrawn.len == 0) {
        try print_out(io, "interrupted\n", .{});
        return;
    }
    try print_out(io, "interrupted; withdrew {d} prompt(s)\n", .{ir.withdrawn.len});
    for (ir.withdrawn, 0..) |m, i| {
        try print_out(io, "[{d}] from={s} at={d}: {s}\n", .{ i, m.sender, m.queued_at_ms.ms, m.text });
    }
}

pub fn print_wait_result(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const wr = try schema.decode_arena(schema.WaitResult, arena, body);
    try print_out(io, "reached={}  sleeves={d}\n", .{ wr.reached, wr.sleeves.len });
    for (wr.sleeves) |ws| {
        try print_out(io, "  {s} ({s}) reached={} lifecycle={s}\n", .{
            ws.sleeve.id,
            ws.sleeve.name,
            ws.reached,
            @tagName(ws.sleeve.lifecycle),
        });
    }
}

pub fn print_transcript(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const tx = try schema.decode_arena(schema.Transcript, arena, body);
    if (tx.entries.len == 0) {
        try print_out(io, "no transcript entries for {s}\n", .{tx.sleeve_id});
        return;
    }
    for (tx.entries) |ce| {
        switch (ce.entry) {
            .session_info => |s| {
                try print_out(io, "[#{d} g{d}.t{d}] session harness={s} id={s}", .{ ce.seq, ce.g, ce.turn, @tagName(s.harness), s.native_id });
                if (s.model) |model| try print_out(io, " model={s}", .{model});
                if (s.effort) |effort| try print_out(io, " effort={s}", .{effort});
                if (s.effort_notice) |notice| try print_out(io, "  {s}", .{notice});
                try print_out(io, "\n", .{});
            },
            .user_message => |u| try print_out(io, "[#{d} g{d}.t{d}] {s}: {s}\n", .{ ce.seq, ce.g, ce.turn, u.from, u.text }),
            .prompt_ack => |p| try print_out(io, "[#{d} g{d}.t{d}] ack({s}) {s}\n", .{ ce.seq, ce.g, ce.turn, @tagName(p.ack), p.detail orelse "" }),
            .assistant_text => |a| try print_out(io, "[#{d} g{d}.t{d}] assistant: {s}\n", .{ ce.seq, ce.g, ce.turn, a.text }),
            .reasoning => |r| try print_out(io, "[#{d} g{d}.t{d}] thinking: {s}\n", .{ ce.seq, ce.g, ce.turn, r.text }),
            .tool_call => |t| try print_out(io, "[#{d} g{d}.t{d}] tool {s}: {s}\n", .{ ce.seq, ce.g, ce.turn, t.name, t.summary }),
            .tool_result => |t| try print_out(io, "[#{d} g{d}.t{d}] tool_result ({s}): {s}\n", .{ ce.seq, ce.g, ce.turn, @tagName(t.status), t.output }),
            .file_change => |f| try print_out(io, "[#{d} g{d}.t{d}] files ({d})\n", .{ ce.seq, ce.g, ce.turn, f.files.len }),
            .approval_request => |ap| try print_out(io, "[#{d} g{d}.t{d}] approval_req {s}: {s}\n", .{ ce.seq, ce.g, ce.turn, ap.title, ap.summary }),
            .approval_decision => |ad| try print_out(io, "[#{d} g{d}.t{d}] approval_dec {s}: {s}\n", .{ ce.seq, ce.g, ce.turn, ad.approval_id, @tagName(ad.decision) }),
            .turn_started => try print_out(io, "[#{d} g{d}.t{d}] turn_started\n", .{ ce.seq, ce.g, ce.turn }),
            .turn_settled => |ts| try print_out(io, "[#{d} g{d}.t{d}] turn_settled stop={s}\n", .{ ce.seq, ce.g, ce.turn, @tagName(ts.stop) }),
            .@"error" => |e| try print_out(io, "[#{d} g{d}.t{d}] error ({s}): {s}\n", .{ ce.seq, ce.g, ce.turn, @tagName(e.kind), e.text }),
            .compaction => try print_out(io, "[#{d} g{d}.t{d}] compaction\n", .{ ce.seq, ce.g, ce.turn }),
            .notice => |n| try print_out(io, "[#{d} g{d}.t{d}] notice ({s}): {s}\n", .{ ce.seq, ce.g, ce.turn, @tagName(n.level), n.text }),
            .exited => |x| try print_out(io, "[#{d} g{d}.t{d}] exited code={?d}\n", .{ ce.seq, ce.g, ce.turn, x.code }),
            .unknown => try print_out(io, "[#{d} g{d}.t{d}] <unknown>\n", .{ ce.seq, ce.g, ce.turn }),
        }
    }
}

pub fn print_node_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const nl = try schema.decode_arena(schema.NodeList, arena, body);
    if (nl.nodes.len == 0) {
        try print_out(io, "no nodes\n", .{});
        return;
    }
    try render_nodes(io, nl.nodes);
}

pub fn print_node_single(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const n = try schema.decode_arena(schema.Node, arena, body);
    try render_nodes(io, &.{n});
    if (n.boot_id.len > 0) try print_out(io, "boot_id={s}\n", .{n.boot_id});
    if (n.quarantined) |q| try print_out(io, "quarantined={s}\n", .{q});
    if (n.jobs_note) |jn| try print_out(io, "jobs_note={s}\n", .{jn});
}

pub fn render_nodes(io: std.Io, nodes: []const schema.Node) !void {
    try print_out(io, "{s:<16} {s:<14} {s:<7} {s:<10} {s:<8} {s:<9} {s:<6} {s:<7} {s}\n", .{
        "ID", "NAME", "ONLINE", "VERSION", "ARCH", "PRESENCE", "JOBS", "CPU%", "HW",
    });
    for (nodes) |n| {
        var cpu_buf: [16]u8 = undefined;
        const cpu_s: []const u8 = if (n.sample) |smp|
            (if (smp.cpu_pct) |c| std.fmt.bufPrint(&cpu_buf, "{d:.1}%", .{c}) catch "-" else "-")
        else
            "-";
        const arch_s: []const u8 = if (n.inventory) |inv| inv.arch else "-";
        try print_out(io, "{s:<16} {s:<14} {s:<7} {s:<10} {s:<8} {s:<9} {s:<6} {s:<7}", .{
            n.id,
            n.name,
            if (n.online) "online" else "offline",
            n.node_version,
            arch_s,
            @tagName(n.presence.state),
            @tagName(n.jobs),
            cpu_s,
        });
        if (n.inventory) |inv| {
            try print_out(io, "{d}c/{d}GiB", .{ inv.cpu_count, inv.ram_bytes / (1024 * 1024 * 1024) });
            if (inv.disks.len > 0) {
                try print_out(io, " disk={s}:{d}GiBfree", .{ inv.disks[0].mount, inv.disks[0].free_bytes / (1024 * 1024 * 1024) });
            }
            if (inv.gpus.len > 0) {
                try print_out(io, " gpu={s}", .{inv.gpus[0].name});
            }
        } else {
            try print_out(io, "-", .{});
        }
        try print_out(io, "\n", .{});
    }
}

pub fn print_job_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const jl = try schema.decode_arena(schema.JobList, arena, body);
    if (jl.jobs.len == 0) {
        try print_out(io, "no jobs\n", .{});
        return;
    }
    try render_jobs(io, jl.jobs);
}

pub fn print_job_single(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const j = try schema.decode_arena(schema.Job, arena, body);
    try render_jobs(io, &.{j});
}

pub fn print_job_log(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const jl = try schema.decode_arena(schema.JobLog, arena, body);
    if (jl.text.len > 0) try print_out(io, "{s}", .{jl.text});
}

pub fn print_node_admission(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const na = try schema.decode_arena(schema.NodeAdmission, arena, body);
    try print_out(
        io,
        "node={s} boot={s} next_epoch={d} slots={d}/{d} long={d}/{d} mem_reserved={d}MiB mem_avail={d}MiB",
        .{
            na.node_id,
            na.boot_id,
            na.next_epoch,
            na.slots_used,
            na.slots_total,
            na.long_slots_used,
            na.long_slots_total,
            na.mem_reserved_bytes / (1024 * 1024),
            na.mem_avail_bytes / (1024 * 1024),
        },
    );
    if (na.quarantined) |q| try print_out(io, " QUARANTINED={s}", .{q});
    try print_out(io, "\n", .{});
    if (na.grants.len > 0) {
        try print_out(io, "LEASES ({d}):\n", .{na.grants.len});
        for (na.grants) |g| {
            try print_out(io, "  {s} ep={d} parent={?d} holder={s} job={s} mode={s} state={s} slots={d} long={d}\n", .{
                g.lease_id,
                g.epoch,
                g.parent_epoch,
                g.holder_id,
                g.job_id orelse "-",
                @tagName(g.mode),
                @tagName(g.state),
                g.slots,
                g.long_slots,
            });
        }
    }
    if (na.queue.len > 0) {
        try print_out(io, "QUEUE ({d}):\n", .{na.queue.len});
        for (na.queue) |t| {
            try print_out(io, "  {s} seq={d} holder={s} mode={s} slots={d} long={d}\n", .{
                t.ticket_id,
                t.seq,
                t.holder_id,
                @tagName(t.mode),
                t.slots,
                t.long_slots,
            });
        }
    }
}

pub fn render_jobs(io: std.Io, jobs: []const schema.Job) !void {
    try print_out(io, "{s:<16} {s:<11} {s:<14} {s:<5} {s:<6} {s:<7} {s}\n", .{
        "ID", "STATE", "NODE", "TRY", "EXIT", "EPOCH", "COMMAND",
    });
    for (jobs) |j| {
        var ec_buf: [16]u8 = undefined;
        const ec_s: []const u8 = if (j.exit_code) |ec| std.fmt.bufPrint(&ec_buf, "{d}", .{ec}) catch "-" else "-";
        var ep_buf: [24]u8 = undefined;
        const ep_s: []const u8 = if (j.epoch) |ep| std.fmt.bufPrint(&ep_buf, "{d}", .{ep}) catch "-" else "-";
        const node_s: []const u8 = j.node_id orelse switch (j.target) {
            .node => |n| n.node_id,
            .arch => |ar| ar.arch,
            .unknown => "-",
        };
        try print_out(io, "{s:<16} {s:<11} {s:<14} {d:<5} {s:<6} {s:<7}", .{
            j.id,
            @tagName(j.state),
            node_s,
            j.attempt,
            ec_s,
            ep_s,
        });
        for (j.argv, 0..) |arg, idx| {
            try print_out(io, "{s}{s}", .{ if (idx == 0) "" else " ", arg });
        }
        if (j.held_reason) |hr| try print_out(io, " (held={s})", .{hr});
        if (j.@"error") |er| try print_out(io, " [{s}]", .{er});
        try print_out(io, "\n", .{});
    }
}

pub fn print_approval_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const al = try schema.decode_arena(schema.ApprovalList, arena, body);
    if (al.approvals.len == 0) {
        try print_out(io, "no approvals\n", .{});
        return;
    }
    try render_approvals(io, al.approvals, false);
}

fn render_approvals(io: std.Io, approvals: []const schema.Approval, pending_only: bool) !void {
    try print_out(io, "{s:<18} {s:<9} {s:<8} {s:<14} {s}\n", .{ "APPROVAL", "STATE", "KIND", "SLEEVE", "TITLE" });
    for (approvals) |ap| {
        if (pending_only and ap.state != .pending) continue;
        try print_out(io, "{s:<18} {s:<9} {s:<8} {s:<14} {s}\n", .{
            ap.id,
            @tagName(ap.state),
            @tagName(ap.kind),
            ap.sleeve_id,
            ap.title,
        });
    }
}

pub fn print_event_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const el = try schema.decode_arena(schema.EventList, arena, body);
    if (el.events.len == 0) {
        try print_out(io, "no events\n", .{});
        return;
    }
    try print_out(io, "{s:<6} {s:<10} {s:<6} {s:<12} {s}\n", .{ "SEQ", "KIND", "LEVEL", "SOURCE", "TEXT" });
    for (el.events) |ev| {
        try print_out(io, "{d:<6} {s:<10} {s:<6} {s:<12} {s}{s}\n", .{
            ev.seq,
            @tagName(ev.kind),
            @tagName(ev.level),
            ev.source,
            ev.text,
            if (ev.read) "" else " [unread]",
        });
    }
}

pub fn print_device_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const dl = try schema.decode_arena(schema.DeviceList, arena, body);
    if (dl.devices.len == 0) {
        try print_out(io, "no devices\n", .{});
        return;
    }
    try print_out(io, "{s:<18} {s:<18} {s}\n", .{ "ID", "NAME", "CREATED_MS" });
    for (dl.devices) |d| {
        try print_out(io, "{s:<18} {s:<18} {d}\n", .{ d.id, d.name, d.created_at_ms.ms });
    }
}

pub fn print_envoy_reply(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const er = try schema.decode_arena(schema.EnvoyReply, arena, body);
    try print_out(io, "request_id={s}  settled={}  seq={d}\n", .{ er.request_id, er.settled, er.seq });
    if (er.text.len > 0) try print_out(io, "{s}\n", .{er.text});
}

pub fn print_git_push(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const gp = try schema.decode_arena(schema.GitPushResult, arena, body);
    try print_out(io, "sleeve={s}  remote={s}  branch={s}  pushed={}  commit={s}\n", .{
        gp.sleeve_id,
        gp.remote,
        gp.branch,
        gp.pushed,
        gp.commit,
    });
}

pub fn print_quota_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const ql = try schema.decode_arena(schema.QuotaList, arena, body);
    if (ql.quotas.len == 0) {
        try print_out(io, "no quotas\n", .{});
        return;
    }
    try print_out(io, "{s:<13} {s}\n", .{ "SUB", "READING" });
    for (ql.quotas) |q| {
        try print_out(io, "{s:<13} {s}\n  {s}\n", .{
            @tagName(q.subscription),
            @tagName(q.reading),
            if (q.plan.len > 0) q.plan else "-",
        });
        const visible = if (q.subscription == .antigravity) @min(q.windows.len, 6) else q.windows.len;
        for (q.windows[0..visible]) |w| {
            if (w.used_pct) |pct| {
                const label = if (std.mem.startsWith(u8, w.label, "model ")) w.label[6..] else w.label;
                try print_out(io, "  {s}\n    {d:.0}% used\n", .{ label, pct });
                if (w.resets_at_ms) |reset| {
                    const now = std.Io.Clock.real.now(io).toMilliseconds();
                    const minutes = @divFloor(@max(@as(i64, 0), reset.ms -| now), 60_000);
                    try print_out(io, "    reset in {d}h {d}m\n", .{ @divFloor(minutes, 60), @mod(minutes, 60) });
                }
            }
        }
        if (q.windows.len > visible) {
            const hidden = q.windows.len - visible;
            try print_out(io, "  +{d} more model{s}\n", .{ hidden, if (hidden == 1) "" else "s" });
        }
        if (q.credits) |cr| {
            if (cr.balance) |bal| try print_out(io, "  balance={d:.2}\n", .{bal});
        }
        if (q.note.len > 0) try print_out(io, "  {s}\n", .{q.note});
    }
}

pub fn print_history_hits(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const hh = try schema.decode_arena(schema.HistoryHits, arena, body);
    try print_out(io, "hits={d}  indexed_docs={d}\n", .{ hh.hits.len, hh.indexed_docs });
    for (hh.hits) |h| {
        const har_s: []const u8 = if (h.doc.harness) |har| @tagName(har) else "-";
        try print_out(io, "  [{d:.2}] #{d} {s} ({s}) {s}: {s}\n", .{
            h.score,
            h.doc.doc_id,
            h.doc.sleeve,
            har_s,
            @tagName(h.doc.role),
            h.snippet,
        });
    }
}

pub fn print_history_read(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const hr = try schema.decode_arena(schema.HistoryRead, arena, body);
    try print_out(io, "docs={d}  more={}\n", .{ hr.docs.len, hr.more });
    for (hr.docs) |d| {
        try print_out(io, "[#{d} {s} t{d} {s}] {s}\n", .{
            d.doc.doc_id,
            d.doc.sleeve,
            d.doc.turn,
            @tagName(d.doc.role),
            d.text,
        });
    }
}

pub fn print_hub_update(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const hu = try schema.decode_arena(schema.HubUpdate, arena, body);
    try print_out(io, "current={s}  target={s}  available={}  restarting={}", .{
        hu.current orelse "-",
        hu.target,
        hu.available,
        hu.restarting,
    });
    if (hu.note.len > 0) try print_out(io, "  note={s}", .{hu.note});
    try print_out(io, "\n", .{});
}

pub fn print_node_updates(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const nu = try schema.decode_arena(schema.NodeUpdates, arena, body);
    try print_out(io, "rollout={s}  target={s}  nodes={d}\n", .{
        nu.rollout_id orelse "-",
        nu.version,
        nu.nodes.len,
    });
    if (nu.nodes.len > 0) {
        try print_out(io, "{s:<16} {s:<14} {s:<10} {s:<10} {s:<5} {s}\n", .{
            "ID", "NAME", "FROM", "TO", "OK", "DETAIL",
        });
        for (nu.nodes) |n| {
            try print_out(io, "{s:<16} {s:<14} {s:<10} {s:<10} {s:<5} {s}\n", .{
                n.node_id,
                n.name,
                n.from,
                n.to,
                if (n.ok) "yes" else "no",
                n.detail,
            });
        }
    }
}

pub fn print_harness_updates(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const hu = try schema.decode_arena(schema.HarnessUpdates, arena, body);
    if (hu.programs.len == 0) {
        try print_out(io, "no harnesses matched\n", .{});
        return;
    }
    try print_out(io, "{s:<14} {s:<12} {s}\n", .{ "PROGRAM", "STATE", "DETAIL" });
    for (hu.programs) |p| {
        try print_out(io, "{s:<14} {s:<12} {s}\n", .{ p.program, @tagName(p.state), p.detail });
    }
}

pub fn print_ok(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    _ = arena;
    _ = body;
    try print_out(io, "ok\n", .{});
}

pub fn print_preview(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const p = try schema.decode_arena(schema.Preview, arena, body);
    try print_out(io, "{s}  kind={s}  alive={}  url={s}", .{
        p.name,
        @tagName(p.kind),
        p.alive,
        p.url,
    });
    if (p.coop) try print_out(io, "  coop", .{});
    if (p.app) try print_out(io, "  app", .{});
    if (p.csp) |csp| try print_out(io, "  csp={s}", .{csp});
    if (p.sleeve_id) |s| try print_out(io, "  sleeve={s}", .{s});
    if (p.note.len > 0) try print_out(io, "  note={s}", .{p.note});
    try print_out(io, "\n", .{});
}

pub fn print_preview_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const pl = try schema.decode_arena(schema.PreviewList, arena, body);
    if (pl.previews.len == 0 and pl.discovered.len == 0) {
        try print_out(io, "no previews or listening ports\n", .{});
        return;
    }
    if (pl.previews.len > 0) {
        try print_out(io, "MANAGED / REGISTERED PREVIEWS\n", .{});
        try print_out(io, "{s:<16} {s:<10} {s:<6} {s:<38} {s}\n", .{ "NAME", "KIND", "STATE", "URL", "NOTE" });
        for (pl.previews) |p| {
            try print_out(io, "{s:<16} {s:<10} {s:<6} {s:<38} {s}\n", .{
                p.name,
                @tagName(p.kind),
                if (p.alive) "up" else "down",
                p.url,
                p.note,
            });
        }
    }
    if (pl.discovered.len > 0) {
        if (pl.previews.len > 0) try print_out(io, "\n", .{});
        try print_out(io, "DISCOVERED LISTENING PORTS\n", .{});
        try print_out(io, "{s:<16} {s:<7} {s:<14} {s}\n", .{ "HOST", "PORT", "PROCESS", "URL" });
        for (pl.discovered) |d| {
            const host_label = if (d.node_id == null)
                try std.fmt.allocPrint(arena, "{s} (hub)", .{d.node_name})
            else
                d.node_name;
            try print_out(io, "{s:<16} {d:<7} {s:<14} {s}\n", .{
                host_label,
                d.port,
                if (d.process.len > 0) d.process else "-",
                d.url,
            });
        }
    }
}

pub fn print_sleeve_diff(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const sd = try schema.decode_arena(schema.SleeveDiff, arena, body);
    try print_out(io, "sleeve={s}  branch={s}  head={s}\n", .{ sd.sleeve_id, sd.branch, sd.head });
    if (sd.status.len > 0) {
        try print_out(io, "\nSTATUS\n{s}", .{sd.status});
        if (sd.status[sd.status.len - 1] != '\n') try print_out(io, "\n", .{});
    }
    if (sd.recent_commits.len > 0) {
        try print_out(io, "\nRECENT COMMITS\n{s}", .{sd.recent_commits});
        if (sd.recent_commits[sd.recent_commits.len - 1] != '\n') try print_out(io, "\n", .{});
    }
    if (sd.diff_stat.len > 0) {
        try print_out(io, "\nDIFF STAT\n{s}", .{sd.diff_stat});
        if (sd.diff_stat[sd.diff_stat.len - 1] != '\n') try print_out(io, "\n", .{});
    }
    if (sd.diff.len > 0) {
        try print_out(io, "\nDIFF\n{s}", .{sd.diff});
        if (sd.diff[sd.diff.len - 1] != '\n') try print_out(io, "\n", .{});
    }
    if (sd.truncated) {
        try print_out(io, "[truncated]\n", .{});
    }
}

fn print_prune_section(io: std.Io, name: []const u8, sec: schema.HubPruneSection) !void {
    try print_out(io, "{s:<12} removed={d}  freed={d} bytes\n", .{ name, sec.removed_count, sec.freed_bytes });
    for (sec.items) |item| {
        try print_out(io, "  - {s}\n", .{item});
    }
}

pub fn print_hub_prune(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const res = try schema.decode_arena(schema.HubPruneResult, arena, body);
    try print_out(io, "mode={s}  total_freed={d} bytes  history_segments_merged={d}\n", .{
        if (res.dry_run) "dry-run" else "pruned",
        res.total_freed_bytes,
        res.history_segments_merged,
    });
    try print_prune_section(io, "releases", res.releases);
    try print_prune_section(io, "clients", res.clients);
    try print_prune_section(io, "run_dirs", res.run_dirs);
}

pub fn print_node_push(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const res = try schema.decode_arena(schema.PushNodeFileResult, arena, body);
    try print_out(io, "node={s}  remote={s}  size={d}  sha256={s}\n", .{
        res.node_id,
        res.remote_path,
        res.size_bytes,
        res.sha256,
    });
}

pub fn print_preview_health(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const phl = try schema.decode_arena(schema.PreviewHealthList, arena, body);
    if (phl.checks.len == 0) {
        try print_out(io, "no previews to check\n", .{});
        return;
    }
    try print_out(io, "{s:<16} {s:<10} {s:<6} {s:<6} {s:<9} {s:<38} {s}\n", .{
        "NAME", "KIND", "STATE", "HTTP", "LATENCY", "URL", "ERROR",
    });
    for (phl.checks) |c| {
        var st_buf: [16]u8 = undefined;
        const st_s: []const u8 = if (c.http_status) |st| std.fmt.bufPrint(&st_buf, "{d}", .{st}) catch "-" else "-";
        var lat_buf: [24]u8 = undefined;
        const lat_s = std.fmt.bufPrint(&lat_buf, "{d}ms", .{c.latency_ms}) catch "-";
        try print_out(io, "{s:<16} {s:<10} {s:<6} {s:<6} {s:<9} {s:<38} {s}\n", .{
            c.name,
            @tagName(c.kind),
            if (c.alive) "up" else "down",
            st_s,
            lat_s,
            c.url,
            c.err orelse "",
        });
    }
}

pub fn print_extension_list(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const el = try schema.decode_arena(schema.ExtensionList, arena, body);
    if (el.extensions.len == 0) {
        try print_out(io, "no extensions\n", .{});
        return;
    }
    try print_out(io, "{s:<16} {s:<10} {s:<4} {s:<12} {s:<18} {s:<8} {s:<7} {s:<14} {s:<64} {s}\n", .{
        "NAME", "VERSION", "GEN", "NET", "SCOPES", "TIMEOUT", "MEM", "UI", "SHA256", "DESCRIPTION",
    });
    for (el.extensions) |e| {
        const mem_mib = e.memory_max_bytes / (1024 * 1024);
        const net_s: []const u8 = if (e.network) "net=on" else "net=off";
        const scopes_s: []const u8 = if (e.scopes.len == 0) "-" else try std.mem.join(arena, ",", e.scopes);
        const ui_s: []const u8 = e.preview_name orelse (e.ui_dir orelse "-");
        try print_out(io, "{s:<16} {s:<10} {d:<4} {s:<12} {s:<18} {d:<6}ms {d:<4}MiB {s:<14} {s:<64} {s}\n", .{
            e.name,
            e.version,
            e.generation,
            net_s,
            scopes_s,
            e.timeout_ms,
            mem_mib,
            ui_s,
            e.sha256,
            e.description,
        });
    }
}

pub fn print_extension_info(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const e = try schema.decode_arena(schema.ExtensionInfo, arena, body);
    const net_s: []const u8 = if (e.network) "net=on" else "net=off";
    const scopes_s: []const u8 = if (e.scopes.len == 0) "-" else try std.mem.join(arena, ",", e.scopes);
    try print_out(io, "name={s}  version={s}  gen={d}  {s}  scopes={s}  sha256={s}  timeout_ms={d}  memory_max_bytes={d}  allow_sleeves={}", .{
        e.name,
        e.version,
        e.generation,
        net_s,
        scopes_s,
        e.sha256,
        e.timeout_ms,
        e.memory_max_bytes,
        e.allow_sleeves,
    });
    if (e.ui_dir) |ud| try print_out(io, "  ui_dir={s}", .{ud});
    if (e.preview_name) |pn| try print_out(io, "  preview={s}", .{pn});
    try print_out(io, "\n", .{});
    if (e.description.len > 0) try print_out(io, "  {s}\n", .{e.description});
}

pub fn print_history_rebuild(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const hr = try schema.decode_arena(schema.RebuildHistoryResult, arena, body);
    try print_out(io, "removed_segments={d}  new_segments={d}  indexed_docs={d}  bytes_freed={d}\n", .{
        hr.removed_segments,
        hr.new_segments,
        hr.indexed_docs,
        hr.bytes_freed,
    });
}

pub fn print_node_files(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const nfl = try schema.decode_arena(schema.NodeFileList, arena, body);
    if (nfl.entries.len == 0) {
        try print_out(io, "no files\n", .{});
        if (nfl.truncated) try print_out(io, "(truncated)\n", .{});
        return;
    }
    try print_out(io, "{s:<6} {s:>10} {s}\n", .{ "KIND", "SIZE", "PATH" });
    for (nfl.entries) |e| {
        try print_out(io, "{s:<6} {d:>10} {s}\n", .{ e.kind, e.size, e.path });
    }
    if (nfl.truncated) {
        try print_out(io, "(truncated)\n", .{});
    }
}

pub fn print_terminal_status(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const ts = try schema.decode_arena(schema.TerminalStatus, arena, body);
    try print_out(io, "sleeve={s}  active={}  size={d}x{d}  head={d}  tail={d}  exited={}  exit_code={?d}", .{
        ts.sleeve_id,
        ts.active,
        ts.cols,
        ts.rows,
        ts.head_offset,
        ts.tail_offset,
        ts.exited,
        ts.exit_code,
    });
    if (ts.command.len > 0) try print_out(io, "  command={s}", .{ts.command});
    try print_out(io, "\n", .{});
}

pub fn print_extension_run(arena: std.mem.Allocator, io: std.Io, body: []const u8) !void {
    const rr = try schema.decode_arena(schema.RunExtensionResult, arena, body);
    try print_out(io, "ok={}  exit_code={d}  timed_out={}  duration_ms={d}\n", .{
        rr.ok,
        rr.exit_code,
        rr.timed_out,
        rr.duration_ms,
    });
    if (rr.output) |out_val| {
        const j = try std.json.Stringify.valueAlloc(arena, out_val.val, .{});
        try print_out(io, "{s}\n", .{j});
    } else if (rr.raw_stdout.len > 0) {
        try print_out(io, "{s}\n", .{rr.raw_stdout});
    }
    if (rr.stderr.len > 0) {
        try print_out(io, "stderr:\n{s}", .{rr.stderr});
        if (rr.stderr[rr.stderr.len - 1] != '\n') try print_out(io, "\n", .{});
    }
}
