const std = @import("std");
const tiger = @import("../tiger.zig");
const model = @import("../core/model.zig");

pub const HandoffContext = struct {
    sleeve_name: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    retiring_harness: ?[]const u8 = null,
    retiring_model: ?[]const u8 = null,
    turn: u64 = 0,
    context_tokens: u64 = 0,
    context_window: u64 = 0,
    last_status: ?[]const u8 = null,
    budget_used: u64 = 0,
    budget_limit: ?u64 = null,
    notes: ?[]const u8 = null,
    pending_mail: ?[]const u8 = null,
    active_children: ?[]const u8 = null,
    history_hits: ?[]const u8 = null,
    recent_commits: ?[]const u8 = null,
    git_status: ?[]const u8 = null,
    last_reply: ?[]const u8 = null,
};

fn append_fmt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(s);
    try out.appendSlice(gpa, s);
}

fn append_section(gpa: std.mem.Allocator, out: *std.ArrayList(u8), title: []const u8, body_opt: ?[]const u8, fenced: bool) !void {
    const raw = body_opt orelse return;
    const body = std.mem.trim(u8, raw, "\r\n");
    if (body.len == 0) return;
    try append_fmt(gpa, out, "\n## {s}\n\n", .{title});
    if (fenced) {
        try out.appendSlice(gpa, "```\n");
        try out.appendSlice(gpa, body);
        try out.appendSlice(gpa, "\n```\n");
    } else {
        try out.appendSlice(gpa, body);
        try out.appendSlice(gpa, "\n");
    }
}

pub fn write_handoff(
    gpa: std.mem.Allocator,
    io: std.Io,
    briefs_dir: []const u8,
    sleeve_id: []const u8,
    g: model.Gen,
    cause: model.Cause,
    summary: []const u8,
    ctx: HandoffContext,
) !void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, briefs_dir, .{});
    defer dir.close(io);

    const fname = try std.fmt.allocPrint(gpa, "{s}.md", .{sleeve_id});
    defer gpa.free(fname);
    const tmp_name = try std.fmt.allocPrint(gpa, "{s}.md.tmp", .{sleeve_id});
    defer gpa.free(tmp_name);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try append_fmt(
        gpa,
        &out,
        "# Sleeve Handoff Brief ({s})\n\nGeneration: {d}\nCause: {s}\n",
        .{ ctx.sleeve_name orelse sleeve_id, g, @tagName(cause) },
    );
    if (ctx.workspace) |ws| try append_fmt(gpa, &out, "Workspace: {s}\n", .{ws});
    if (ctx.branch) |br| try append_fmt(gpa, &out, "Branch: {s}\n", .{br});
    if (ctx.retiring_harness != null or ctx.retiring_model != null) {
        try append_fmt(gpa, &out, "Retiring incarnation: {s}{s}{s}\n", .{
            ctx.retiring_harness orelse "unknown",
            if (ctx.retiring_model != null) "/" else "",
            ctx.retiring_model orelse "",
        });
    }
    if (ctx.turn > 0) try append_fmt(gpa, &out, "Turn: {d}\n", .{ctx.turn});
    if (ctx.context_tokens > 0 or ctx.context_window > 0) {
        if (ctx.context_window > 0) {
            try append_fmt(gpa, &out, "Context: {d}/{d} tokens\n", .{ ctx.context_tokens, ctx.context_window });
        } else {
            try append_fmt(gpa, &out, "Context: {d} tokens\n", .{ctx.context_tokens});
        }
    }
    if (ctx.budget_limit) |lim| {
        try append_fmt(gpa, &out, "Budget: {d}/{d}\n", .{ ctx.budget_used, lim });
    } else if (ctx.budget_used > 0) {
        try append_fmt(gpa, &out, "Budget: {d}\n", .{ctx.budget_used});
    }
    if (ctx.last_status) |st| try append_fmt(gpa, &out, "Last status: {s}\n", .{st});

    try out.appendSlice(gpa, "\n");
    try out.appendSlice(gpa, summary);
    try out.appendSlice(gpa, "\n");

    try append_section(gpa, &out, "Persistent notes", ctx.notes, false);
    try append_section(gpa, &out, "Pending inbox", ctx.pending_mail, false);
    try append_section(gpa, &out, "Active children", ctx.active_children, false);
    try append_section(gpa, &out, "Recent commits", ctx.recent_commits, true);
    try append_section(gpa, &out, "Working tree status", ctx.git_status, true);
    try append_section(gpa, &out, "Relevant history", ctx.history_hits, false);
    try append_section(gpa, &out, "Last assistant reply", ctx.last_reply, false);

    try dir.writeFile(io, .{ .sub_path = tmp_name, .data = out.items });
    try std.Io.Dir.rename(dir, tmp_name, dir, fname, io);
}

pub fn read_brief(arena: std.mem.Allocator, io: std.Io, briefs_dir: []const u8, sleeve_id: []const u8) ?[]const u8 {
    const p = std.fmt.allocPrint(arena, "{s}/{s}.md", .{ briefs_dir, sleeve_id }) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20)) catch null;
}
