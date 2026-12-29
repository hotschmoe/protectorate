const std = @import("std");
const git_process = @import("../git_process.zig");
const schema = @import("../api/schema.zig");

pub fn provision_worktree(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_repo: []const u8,
    wt_path: []const u8,
    branch_name: []const u8,
) !void {
    if (std.Io.Dir.cwd().openDir(io, wt_path, .{})) |dir| {
        dir.close(io);
        return;
    } else |_| {}

    if (try revision(gpa, io, .check_worktree, base_repo, &.{ "rev-parse", "--is-inside-work-tree" })) |inside| {
        defer gpa.free(inside);
        if (std.mem.eql(u8, inside, "true")) {
            if (std.fs.path.dirname(wt_path)) |parent| {
                try std.Io.Dir.cwd().createDirPath(io, parent);
            }
            if (try worktree_add(gpa, io, base_repo, &.{ "worktree", "add", "-b", branch_name, "--", wt_path })) return;
            if (try worktree_add(gpa, io, base_repo, &.{ "worktree", "add", "--", wt_path, branch_name })) return;
            return error.GitWorktreeAddFailed;
        }
    }
    if (!std.mem.eql(u8, base_repo, wt_path)) return error.NotAGitRepo;
    try std.Io.Dir.cwd().createDirPath(io, wt_path);
}

fn worktree_add(gpa: std.mem.Allocator, io: std.Io, base_repo: []const u8, args: []const []const u8) !bool {
    const res = try git_process.run(gpa, io, .worktree_add, base_repo, args, 64 * 1024);
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        const err_txt = std.mem.trim(u8, res.stderr, " \t\r\n");
        if (err_txt.len > 0) {
            std.log.warn("git worktree add failed in {s}: {s}", .{ base_repo, err_txt });
        }
        return false;
    }
    return true;
}

pub fn remove_worktree(gpa: std.mem.Allocator, io: std.Io, wt_path: []const u8) !void {
    const common_dir = try revision(gpa, io, .common_dir, wt_path, &.{
        "rev-parse", "--path-format=absolute", "--git-common-dir",
    });
    defer if (common_dir) |dir| gpa.free(dir);

    const res = git_process.run(gpa, io, .worktree_remove, common_dir orelse wt_path, &.{
        "worktree", "remove", "--force", "--", wt_path,
    }, 16 * 1024) catch |err| switch (err) {
        error.FileNotFound => {
            try std.Io.Dir.cwd().deleteTree(io, wt_path);
            return;
        },
        else => return err,
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (!res.term.success()) try std.Io.Dir.cwd().deleteTree(io, wt_path);
}

fn revision(
    gpa: std.mem.Allocator,
    io: std.Io,
    op: git_process.Operation,
    workdir: []const u8,
    args: []const []const u8,
) !?[]const u8 {
    const res = git_process.run(gpa, io, op, workdir, args, 8192) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (!res.term.success()) return null;
    const value = std.mem.trimEnd(u8, res.stdout, "\r\n");
    if (value.len == 0) return null;
    return try gpa.dupe(u8, value);
}

pub fn current_branch(gpa: std.mem.Allocator, io: std.Io, workdir: []const u8) !?[]const u8 {
    return revision(gpa, io, .current_branch, workdir, &.{ "rev-parse", "--abbrev-ref", "HEAD" });
}

pub fn recent_log(gpa: std.mem.Allocator, io: std.Io, workdir: []const u8) !?[]const u8 {
    return revision(gpa, io, .recent_log, workdir, &.{ "log", "--oneline", "-n", "5" });
}

pub fn status_short(gpa: std.mem.Allocator, io: std.Io, workdir: []const u8) !?[]const u8 {
    return revision(gpa, io, .status_short, workdir, &.{ "status", "--short" });
}

pub fn init_project_repo(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    const init_res = try git_process.run(gpa, io, .init_repo, dir_path, &.{ "init", "-b", "main" }, 16 * 1024);
    defer gpa.free(init_res.stdout);
    defer gpa.free(init_res.stderr);
    if (!init_res.term.success()) return error.GitInitFailed;

    const cfg_name = try revision(gpa, io, .config_get, dir_path, &.{ "config", "--get", "user.name" });
    defer if (cfg_name) |v| gpa.free(v);
    const cfg_email = try revision(gpa, io, .config_get, dir_path, &.{ "config", "--get", "user.email" });
    defer if (cfg_email) |v| gpa.free(v);

    const name_arg = try std.fmt.allocPrint(gpa, "user.name={s}", .{cfg_name orelse "protectorate"});
    defer gpa.free(name_arg);
    const email_arg = try std.fmt.allocPrint(gpa, "user.email={s}", .{cfg_email orelse "protectorate@localhost"});
    defer gpa.free(email_arg);

    const commit_res = try git_process.run(gpa, io, .commit_empty, dir_path, &.{
        "-c", name_arg, "-c", email_arg, "commit", "--allow-empty", "-m", "Initial commit",
    }, 16 * 1024);
    defer gpa.free(commit_res.stdout);
    defer gpa.free(commit_res.stderr);
    if (!commit_res.term.success()) return error.GitCommitFailed;
}

pub const DiffResult = struct {
    branch: []const u8,
    head: []const u8,
    status: []const u8,
    recent_commits: []const u8,
    diff_stat: []const u8,
    diff: []const u8,
    truncated: bool,
};

fn validate_ref(ref: []const u8) !void {
    if (ref.len == 0 or ref.len > 256) return error.InvalidRef;
    if (ref[0] == '-') return error.InvalidRef;
    for (ref) |c| {
        if (c <= 0x20 or c == 0x7f) return error.InvalidRef;
    }
}

pub fn inspect_diff(
    arena: std.mem.Allocator,
    io: std.Io,
    workdir: []const u8,
    stat_only: bool,
    base_ref: ?[]const u8,
    max_bytes: usize,
) !DiffResult {
    if (base_ref) |ref| try validate_ref(ref);
    const ref = base_ref orelse "HEAD";

    const branch = (try revision(arena, io, .current_branch, workdir, &.{ "rev-parse", "--abbrev-ref", "HEAD" })) orelse "";
    const head = (try revision(arena, io, .head_commit, workdir, &.{ "rev-parse", "--short", "HEAD" })) orelse "";

    var truncated = false;

    const status_res = try git_process.run_truncated(arena, io, .status_short, workdir, &.{ "status", "--short" }, 16 * 1024, 16 * 1024);
    defer arena.free(status_res.stderr);
    const status_ok = if (status_res.term) |t| t.success() else status_res.truncated;
    if (!status_ok) return error.GitStatusFailed;
    const status = std.mem.trimEnd(u8, status_res.stdout, "\r\n");
    if (status_res.truncated) truncated = true;

    const recent_commits = (try revision(arena, io, .recent_log, workdir, &.{ "log", "--oneline", "-n", "10" })) orelse "";

    const has_head = if (base_ref == null) blk: {
        const rev = try revision(arena, io, .head_commit, workdir, &.{ "rev-parse", "--verify", "HEAD" });
        if (rev) |r| {
            arena.free(r);
            break :blk true;
        }
        break :blk false;
    } else true;

    var diff_stat: []const u8 = "";
    var diff: []const u8 = "";
    if (has_head) {
        const stat_res = try git_process.run_truncated(
            arena,
            io,
            .diff_stat,
            workdir,
            &.{ "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--stat", ref, "--" },
            64 * 1024,
            16 * 1024,
        );
        defer arena.free(stat_res.stderr);
        const stat_ok = if (stat_res.term) |t| t.success() else stat_res.truncated;
        if (!stat_ok) return error.GitDiffFailed;
        diff_stat = std.mem.trimEnd(u8, stat_res.stdout, "\r\n");
        if (stat_res.truncated) truncated = true;

        if (!stat_only and max_bytes > 0) {
            const diff_res = try git_process.run_truncated(
                arena,
                io,
                .diff,
                workdir,
                &.{ "diff", "--no-color", "--no-ext-diff", "--no-textconv", ref, "--" },
                max_bytes,
                16 * 1024,
            );
            defer arena.free(diff_res.stderr);
            const diff_ok = if (diff_res.term) |t| t.success() else diff_res.truncated;
            if (!diff_ok) return error.GitDiffFailed;
            diff = diff_res.stdout;
            if (diff_res.truncated) truncated = true;
        }
    }

    return .{
        .branch = branch,
        .head = head,
        .status = status,
        .recent_commits = recent_commits,
        .diff_stat = diff_stat,
        .diff = diff,
        .truncated = truncated,
    };
}

pub fn push(
    arena: std.mem.Allocator,
    io: std.Io,
    sleeve_id: []const u8,
    workdir: []const u8,
    remote_opt: ?[]const u8,
    branch_opt: ?[]const u8,
    force: bool,
) !schema.GitPushResult {
    const remote = remote_opt orelse "origin";
    const branch = branch_opt orelse (try current_branch(arena, io, workdir)) orelse return error.NotABranch;
    const commit = (try revision(arena, io, .head_commit, workdir, &.{ "rev-parse", "HEAD" })) orelse "";

    const args: []const []const u8 = if (force)
        &.{ "push", "--force-with-lease", "--", remote, branch }
    else
        &.{ "push", "--", remote, branch };

    const res = try git_process.run(arena, io, .push, workdir, args, 64 * 1024);
    defer arena.free(res.stdout);
    defer arena.free(res.stderr);
    if (!res.term.success()) {
        const err_txt = std.mem.trim(u8, res.stderr, " \t\r\n");
        std.log.warn("git push failed ({s} -> {s}/{s}): {s}", .{ sleeve_id, remote, branch, err_txt });
        return error.GitPushFailed;
    }
    return .{
        .sleeve_id = sleeve_id,
        .remote = remote,
        .branch = branch,
        .commit = commit,
        .pushed = true,
    };
}
