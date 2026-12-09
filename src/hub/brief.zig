const std = @import("std");
const tiger = @import("../tiger.zig");
const model = @import("../core/model.zig");

pub const HandoffContext = struct {
    sleeve_name: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    recent_commits: ?[]const u8 = null,
    git_status: ?[]const u8 = null,
    last_reply: ?[]const u8 = null,
};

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
    const hdr = try std.fmt.allocPrint(
        gpa,
        "# Sleeve Handoff Brief ({s})\n\nGeneration: {d}\nCause: {s}\n",
        .{ ctx.sleeve_name orelse sleeve_id, g, @tagName(cause) },
    );
    defer gpa.free(hdr);
    try out.appendSlice(gpa, hdr);
    if (ctx.workspace) |ws| {
        const line = try std.fmt.allocPrint(gpa, "Workspace: {s}\n", .{ws});
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }
    if (ctx.branch) |br| {
        const line = try std.fmt.allocPrint(gpa, "Branch: {s}\n", .{br});
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }
    try out.appendSlice(gpa, "\n");
    try out.appendSlice(gpa, summary);
    try out.appendSlice(gpa, "\n");

    if (ctx.recent_commits) |commits| {
        if (commits.len > 0) {
            try out.appendSlice(gpa, "\n## Recent commits\n\n```\n");
            try out.appendSlice(gpa, commits);
            try out.appendSlice(gpa, "\n```\n");
        }
    }
    if (ctx.git_status) |st| {
        if (st.len > 0) {
            try out.appendSlice(gpa, "\n## Working tree status\n\n```\n");
            try out.appendSlice(gpa, st);
            try out.appendSlice(gpa, "\n```\n");
        }
    }
    if (ctx.last_reply) |rep| {
        if (rep.len > 0) {
            try out.appendSlice(gpa, "\n## Last assistant reply\n\n");
            try out.appendSlice(gpa, rep);
            try out.appendSlice(gpa, "\n");
        }
    }

    try dir.writeFile(io, .{ .sub_path = tmp_name, .data = out.items });
    try std.Io.Dir.rename(dir, tmp_name, dir, fname, io);
}

pub fn read_brief(arena: std.mem.Allocator, io: std.Io, briefs_dir: []const u8, sleeve_id: []const u8) ?[]const u8 {
    const p = std.fmt.allocPrint(arena, "{s}/{s}.md", .{ briefs_dir, sleeve_id }) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20)) catch null;
}
