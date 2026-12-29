const std = @import("std");
const tiger = @import("../tiger.zig");
const schema = @import("../api/schema.zig");
const event = @import("../core/event.zig");
const model = @import("../core/model.zig");
const msg = @import("../net/msg.zig");
const noise = @import("../net/noise.zig");
const h_seg = @import("../history/segment.zig");
const h_ext = @import("../history/extract.zig");
const u_ver = @import("../update/version.zig");
const u_store = @import("../update/store.zig");
const doctor = @import("../doctor/doctor.zig");
const claude = @import("../drivers/claude.zig");
const drv_pi = @import("../drivers/pi.zig");
const ext_manifest = @import("../core/extension_manifest.zig");
const inbox_policy = @import("../core/inbox_policy.zig");
const artifact_sink = @import("artifact_sink.zig");
const home = @import("home.zig");
const git = @import("git.zig");
const fleet = @import("fleet.zig");
const extensions_mod = @import("extensions.zig");
const runtime = @import("runtime.zig");

fn expand_tilde_alloc(a: std.mem.Allocator, home_opt: ?[]const u8, p: []const u8) ![]const u8 {
    var trimmed = std.mem.trim(u8, p, " \t\r\n");
    while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (std.mem.eql(u8, trimmed, "~")) {
        if (home_opt) |h| return a.dupe(u8, std.mem.trimEnd(u8, h, "/"));
    } else if (std.mem.startsWith(u8, trimmed, "~/")) {
        if (home_opt) |h| return std.fs.path.join(a, &.{ h, trimmed[2..] });
    }
    return a.dupe(u8, trimmed);
}

const max_prompt_bytes: usize = 1024 * 1024;

fn utf8_slice_bounds(raw: []const u8, req_off: u64, req_lim: ?u64) struct { off: usize, end: usize } {
    var off: usize = @intCast(@min(req_off, raw.len));
    while (off > 0 and off < raw.len and (raw[off] & 0xC0) == 0x80) : (off += 1) {}
    const max_end: usize = if (req_lim) |l| @intCast(@min(@as(u64, raw.len), @as(u64, off) +| l)) else raw.len;
    var end = max_end;
    if (end < raw.len) {
        var back: usize = 0;
        while (end > off and back < 3 and (raw[end] & 0xC0) == 0x80) : (back += 1) {
            end -= 1;
        }
    }
    return .{ .off = off, .end = end };
}

fn sleeve_can_access(rt: *runtime.Runtime, principal: ?home.Principal, target_sid: []const u8) bool {
    const p = principal orelse return false;
    switch (p) {
        .owner, .device, .envoy, .extension => return true,
        .sleeve => |caller_sid| {
            if (std.mem.eql(u8, caller_sid, target_sid)) return true;
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            var cur = rt.core_state.sleeves.get(target_sid);
            var hops: usize = 0;
            while (cur) |sl| : (hops += 1) {
                if (hops >= 32) break;
                if (std.mem.eql(u8, sl.id, caller_sid)) return true;
                const pid = sl.parent_id orelse break;
                if (std.mem.eql(u8, pid, caller_sid)) return true;
                cur = rt.core_state.sleeves.get(pid);
            }
            return false;
        },
    }
}

fn collect_allowed_sleeves(rt: *runtime.Runtime, a: std.mem.Allocator, caller_sid: []const u8) ![]const []const u8 {
    var allowed: std.ArrayList([]const u8) = .empty;
    try allowed.append(a, try a.dupe(u8, caller_sid));
    rt.state_mu.lockUncancelable(rt.io);
    defer rt.state_mu.unlock(rt.io);
    var sit = rt.core_state.sleeves.iterator();
    while (sit.next()) |e| {
        const sl = e.value_ptr.*;
        if (std.mem.eql(u8, sl.id, caller_sid)) continue;
        var cur: ?@TypeOf(sl) = sl;
        var hops: usize = 0;
        while (cur) |c| : (hops += 1) {
            if (hops >= 32) break;
            const pid = c.parent_id orelse break;
            if (std.mem.eql(u8, pid, caller_sid)) {
                try allowed.append(a, try a.dupe(u8, sl.id));
                break;
            }
            cur = rt.core_state.sleeves.get(pid);
        }
    }
    return allowed.items;
}

pub const DispatchResult = struct {
    status: u16,
    body_json: []u8,
};

fn ok_json(gpa: std.mem.Allocator, value: anytype) !DispatchResult {
    return .{
        .status = 200,
        .body_json = try schema.encode_alloc(gpa, value),
    };
}

fn err_json(gpa: std.mem.Allocator, code: schema.ErrorCode, message: []const u8) !DispatchResult {
    const body = schema.ErrorBody{ .@"error" = .{ .code = code, .message = message } };
    return .{
        .status = code.http_status(),
        .body_json = try schema.encode_alloc(gpa, body),
    };
}

fn provider_error(harness: schema.Harness, provider: ?[]const u8, model_name: ?[]const u8) ?[]const u8 {
    const id = provider orelse return null;
    if (id.len == 0) return null;
    return switch (harness) {
        .claude, .unknown => if (std.meta.stringToEnum(claude.Provider, id) == null)
            "Claude provider must be anthropic, bedrock, vertex, or foundry"
        else
            null,
        .antigravity => if (std.mem.eql(u8, id, "gemini")) null else "Antigravity provider must be gemini",
        .grok => "Select a configured Grok provider by its custom --model ID",
        .pi_local, .pi_vendor => if (model_name == null or model_name.?.len == 0)
            "Pi --provider requires --model"
        else
            null,
        else => null,
    };
}

fn path_within(child: []const u8, parent: []const u8) bool {
    if (std.mem.eql(u8, child, parent)) return true;
    if (std.mem.eql(u8, parent, "/")) return true;
    if (child.len <= parent.len) return false;
    return std.mem.startsWith(u8, child, parent) and child[parent.len] == '/';
}

fn is_valid_rel_subpath(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/') return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    var count: usize = 0;
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        count += 1;
    }
    return count > 0;
}

const NewPathOutcome = union(enum) {
    ok: []const u8,
    err: struct { code: schema.ErrorCode, msg: []const u8 },
};

fn resolve_new_project_path(
    a: std.mem.Allocator,
    rt: *runtime.Runtime,
    raw_input: []const u8,
) !NewPathOutcome {
    const cfg_pd_raw = rt.hub_home.config.projects_dir orelse
        return .{ .err = .{ .code = .invalid, .msg = "projects_dir is not configured in config.json" } };
    const cfg_pd_trimmed = std.mem.trim(u8, cfg_pd_raw, " \t\r\n");
    if (cfg_pd_trimmed.len == 0) {
        return .{ .err = .{ .code = .invalid, .msg = "projects_dir is not configured in config.json" } };
    }
    const cfg_pd = try expand_tilde_alloc(a, rt.env.get("HOME"), cfg_pd_trimmed);
    if (std.mem.eql(u8, cfg_pd, "/")) {
        return .{ .err = .{ .code = .invalid, .msg = "projects_dir cannot be /" } };
    }
    const real_pd = std.Io.Dir.cwd().realPathFileAlloc(rt.io, cfg_pd, a) catch {
        return .{ .err = .{ .code = .invalid, .msg = "the hub cannot see projects_dir" } };
    };
    if (std.mem.eql(u8, real_pd, "/")) {
        return .{ .err = .{ .code = .invalid, .msg = "projects_dir cannot be /" } };
    }

    var req_trimmed = std.mem.trim(u8, raw_input, " \t\r\n");
    while (req_trimmed.len > 1 and req_trimmed[req_trimmed.len - 1] == '/') {
        req_trimmed = req_trimmed[0 .. req_trimmed.len - 1];
    }
    if (req_trimmed.len == 0) {
        return .{ .err = .{ .code = .invalid, .msg = "new_path must not be empty" } };
    }

    const rel_sub: []const u8 = blk: {
        if (req_trimmed[0] == '~' or req_trimmed[0] == '/') {
            const expanded = try expand_tilde_alloc(a, rt.env.get("HOME"), req_trimmed);
            if (expanded.len > cfg_pd.len and std.mem.startsWith(u8, expanded, cfg_pd) and expanded[cfg_pd.len] == '/') {
                break :blk expanded[cfg_pd.len + 1 ..];
            }
            if (expanded.len > real_pd.len and std.mem.startsWith(u8, expanded, real_pd) and expanded[real_pd.len] == '/') {
                break :blk expanded[real_pd.len + 1 ..];
            }
            return .{ .err = .{ .code = .invalid, .msg = "new_path must be strictly inside projects_dir" } };
        }
        break :blk req_trimmed;
    };

    if (!is_valid_rel_subpath(rel_sub)) {
        return .{ .err = .{ .code = .invalid, .msg = "new_path must not contain . or .. components" } };
    }

    // Verify no symlink exists along any component under projects_dir and target does not already exist.
    var cur: []const u8 = real_pd;
    var seg_it = std.mem.splitScalar(u8, rel_sub, '/');
    while (seg_it.next()) |seg| {
        const next_p = try std.fs.path.join(a, &.{ cur, seg });
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.cwd().readLink(rt.io, next_p, &link_buf)) |_| {
            return .{ .err = .{ .code = .invalid, .msg = "new_path must not traverse a symlink under projects_dir" } };
        } else |_| {}
        cur = next_p;
    }

    const real_hub = std.Io.Dir.cwd().realPathFileAlloc(rt.io, rt.hub_home.root_path, a) catch rt.hub_home.root_path;
    if (path_within(cur, real_hub)) {
        return .{ .err = .{ .code = .invalid, .msg = "new_path cannot be inside the hub home" } };
    }

    if (std.Io.Dir.cwd().statFile(rt.io, cur, .{})) |_| {
        return .{ .err = .{ .code = .conflict, .msg = "path already exists; use --path to adopt it" } };
    } else |_| {}
    if (std.Io.Dir.cwd().openDir(rt.io, cur, .{})) |dval| {
        var d = dval;
        d.close(rt.io);
        return .{ .err = .{ .code = .conflict, .msg = "path already exists; use --path to adopt it" } };
    } else |_| {}

    return .{ .ok = cur };
}

pub fn dispatch(
    rt: *runtime.Runtime,
    principal: ?home.Principal,
    method: []const u8,
    raw_body: []const u8,
) !DispatchResult {
    var arena_st = std.heap.ArenaAllocator.init(rt.gpa);
    defer arena_st.deinit();
    const a = arena_st.allocator();

    const scope_val = find_method_scope(method) orelse {
        return err_json(rt.gpa, .not_found, "unknown rpc method");
    };

    if (principal) |p| {
        if (p == .extension) {
            if (!ext_manifest.scope_allows_method(p.extension.scopes, method)) {
                return err_json(rt.gpa, .forbidden, "extension scope does not allow this method");
            }
        } else if (scope_val != .public) {
            switch (scope_val) {
                .owner => switch (p) {
                    .owner, .device => {},
                    else => return err_json(rt.gpa, .forbidden, "owner scope required"),
                },
                .envoy_only => switch (p) {
                    .envoy, .owner, .device => {},
                    else => return err_json(rt.gpa, .forbidden, "envoy scope required"),
                },
                .sleeve, .public => {},
            }
        }
    } else if (scope_val != .public) {
        return err_json(rt.gpa, .unauthenticated, "missing or invalid bearer token");
    }

    const body = if (std.mem.trim(u8, raw_body, " \t\r\n").len == 0) "{}" else raw_body;

    if (std.mem.eql(u8, method, "GetState")) {
        return ok_json(rt.gpa, try rt.view_state(a));
    } else if (std.mem.eql(u8, method, "GetHubInfo")) {
        return ok_json(rt.gpa, try rt.view_hub_info(a));
    } else if (std.mem.eql(u8, method, "ListSleeves")) {
        const st = try rt.view_state(a);
        return ok_json(rt.gpa, schema.SleeveList{ .sleeves = st.sleeves });
    } else if (std.mem.eql(u8, method, "ListModels")) {
        const req = schema.decode_arena(schema.ModelCatalogRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (req.harness == .unknown) return err_json(rt.gpa, .invalid, "unknown harness");
        return .{ .status = 200, .body_json = try rt.model_catalog.encode(rt.gpa, rt.io, rt.env, req.harness) };
    } else if (std.mem.eql(u8, method, "GetInbox")) {
        const req = schema.decode_arena(schema.InboxRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const raw_sid = req.sleeve_id orelse "envoy";
        const sid = rt.resolve_sleeve_id(a, raw_sid) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        if (!sleeve_can_access(rt, principal, sid)) return err_json(rt.gpa, .forbidden, "sleeve access denied");
        rt.state_mu.lockUncancelable(rt.io);
        defer rt.state_mu.unlock(rt.io);
        const sl = rt.core_state.sleeves.get(sid) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        var msgs = try a.alloc(schema.QueuedMessage, sl.queued.items.len);
        for (sl.queued.items, 0..) |m, i| {
            msgs[i] = .{ .sender = m.from, .queued_at_ms = .{ .ms = m.queued_at_ms }, .text = m.text };
        }
        return ok_json(rt.gpa, schema.Inbox{ .messages = msgs });
    } else if (std.mem.eql(u8, method, "DropQueued")) {
        const req = schema.decode_arena(schema.SleeveRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        if (!sleeve_can_access(rt, principal, sid)) return err_json(rt.gpa, .forbidden, "sleeve access denied");
        const msgs = rt.withdraw_queued(a, sid, false) catch |err| return switch (err) {
            error.NotFound => err_json(rt.gpa, .not_found, "sleeve not found"),
            else => err,
        };
        return ok_json(rt.gpa, schema.DroppedMessages{ .messages = msgs });
    } else if (std.mem.eql(u8, method, "SetInboxPolicy")) {
        const req = schema.decode_arena(schema.SetInboxPolicyRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (req.mode == .unknown) return err_json(rt.gpa, .invalid, "invalid inbox mode (use open or replies)");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        const can_set = if (principal) |p| switch (p) {
            .owner, .device, .envoy => true,
            .sleeve => |caller_sid| std.mem.eql(u8, caller_sid, sid),
            .extension => false,
        } else false;
        if (!can_set) return err_json(rt.gpa, .forbidden, "inbox policy access denied");
        const mode: inbox_policy.Mode = switch (req.mode) {
            .open => .open,
            .replies => .replies,
            .unknown => unreachable,
        };
        rt.set_inbox_mode(sid, mode) catch |err| return switch (err) {
            error.NotFound => err_json(rt.gpa, .not_found, "sleeve not found"),
            error.InvalidState => err_json(rt.gpa, .conflict, "sleeve is removed"),
            else => err,
        };
        const sv = (try rt.view_sleeve(a, sid)) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        rt.stream_hub.publish_raw(.{ .sleeve = .{ .seq = 0, .sleeve = sv } });
        return ok_json(rt.gpa, sv);
    } else if (std.mem.eql(u8, method, "GetSleeveDiff")) {
        const req = schema.decode_arena(schema.SleeveDiffRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        if (!sleeve_can_access(rt, principal, sid)) return err_json(rt.gpa, .forbidden, "sleeve access denied");
        var sl_path: ?[]const u8 = null;
        {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            if (rt.core_state.sleeves.get(sid)) |sl| {
                if (sl.lifecycle != .removed) sl_path = try a.dupe(u8, sl.path);
            }
        }
        const workdir = sl_path orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        const dr = git.inspect_diff(a, rt.io, workdir, req.stat_only, req.base_ref, 256 * 1024) catch |err| return switch (err) {
            error.InvalidRef => err_json(rt.gpa, .invalid, "invalid base ref"),
            error.GitDiffFailed => err_json(rt.gpa, .invalid, "git diff failed"),
            error.GitStatusFailed => err_json(rt.gpa, .internal, "git status failed"),
            else => err_json(rt.gpa, .internal, @errorName(err)),
        };
        return ok_json(rt.gpa, schema.SleeveDiff{
            .sleeve_id = sid,
            .branch = dr.branch,
            .head = dr.head,
            .status = dr.status,
            .recent_commits = dr.recent_commits,
            .diff_stat = dr.diff_stat,
            .diff = dr.diff,
            .truncated = dr.truncated,
        });
    } else if (std.mem.eql(u8, method, "GetTranscript")) {
        const req = schema.decode_arena(schema.GetTranscriptRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        if (!sleeve_can_access(rt, principal, sid)) return err_json(rt.gpa, .forbidden, "sleeve access denied");
        const tx = try rt.transcripts.read(a, sid, req.from_seq, req.limit);
        return ok_json(rt.gpa, tx);
    } else if (std.mem.eql(u8, method, "SpawnSleeve")) {
        const req = schema.decode_arena(schema.SpawnSleeveRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (req.harness == .unknown or req.task_size == .unknown) return err_json(rt.gpa, .invalid, "unknown harness or task size");
        if (req.message) |msg_txt| {
            if (msg_txt.len > max_prompt_bytes) return err_json(rt.gpa, .invalid, "message exceeds 1 MiB limit");
        }
        if (req.auto_select and (req.model != null or req.provider != null)) {
            return err_json(rt.gpa, .invalid, "--harness auto cannot be combined with --model or --provider");
        }
        const caller = principal.?;
        if (req.task_size != null and caller == .sleeve) return err_json(rt.gpa, .forbidden, "task size requires owner or Envoy scope");
        if (provider_error(req.harness, req.provider, req.model)) |message| return err_json(rt.gpa, .invalid, message);
        var parent_sid: ?[]const u8 = null;
        var parent_path: ?[]const u8 = null;
        var parent_ws_id: ?[]const u8 = null;
        if (req.parent_id) |raw_pid| {
            parent_sid = rt.resolve_sleeve_id(a, raw_pid) orelse return err_json(rt.gpa, .not_found, "parent sleeve not found");
            if (try rt.view_sleeve(a, parent_sid.?)) |psv| {
                parent_path = psv.path;
                parent_ws_id = psv.workspace_id;
            }
        }
        const is_envoy = parent_sid == null and std.mem.eql(u8, req.name, "envoy");
        if (is_envoy) {
            if (req.auto_select) return err_json(rt.gpa, .invalid, "Envoy requires a fixed harness");
            rt.state_mu.lockUncancelable(rt.io);
            var dup_envoy = false;
            var sit = rt.core_state.sleeves.iterator();
            while (sit.next()) |e| {
                const sl = e.value_ptr.*;
                if (sl.lifecycle != .removed and (std.mem.eql(u8, sl.id, "envoy") or sl.role == .envoy)) {
                    dup_envoy = true;
                    break;
                }
            }
            rt.state_mu.unlock(rt.io);
            if (dup_envoy) return err_json(rt.gpa, .conflict, "envoy sleeve already exists");
        } else {
            rt.state_mu.lockUncancelable(rt.io);
            var dup_name = false;
            var sit = rt.core_state.sleeves.iterator();
            while (sit.next()) |e| {
                const sl = e.value_ptr.*;
                if (sl.lifecycle != .removed and std.mem.eql(u8, sl.name, req.name)) {
                    dup_name = true;
                    break;
                }
            }
            rt.state_mu.unlock(rt.io);
            if (dup_name) return err_json(rt.gpa, .conflict, "sleeve name already in use");
        }
        if (req.new_path != null) {
            if (caller == .sleeve) return err_json(rt.gpa, .forbidden, "sleeves cannot create new project roots");
            if (parent_sid != null or is_envoy) return err_json(rt.gpa, .invalid, "--new-path creates a new root sleeve only");
        }

        const raw_base_path: []const u8 = if (req.path) |p|
            try expand_tilde_alloc(a, rt.env.get("HOME"), p)
        else if (req.new_path) |p| switch (try resolve_new_project_path(a, rt, p)) {
            .ok => |resolved| resolved,
            .err => |e| return err_json(rt.gpa, e.code, e.msg),
        } else if (parent_path) |p|
            p
        else if (is_envoy)
            try std.fs.path.join(a, &.{ rt.hub_home.root_path, "envoy" })
        else
            return err_json(rt.gpa, .invalid, "path or --parent required");

        if (is_envoy) {
            runtime.Runtime.sync_envoy_docs(rt.io, rt.gpa, raw_base_path);
        } else if (req.path != null and parent_sid == null) {
            var d = std.Io.Dir.cwd().openDir(rt.io, raw_base_path, .{}) catch {
                return err_json(rt.gpa, .invalid, "path does not exist");
            };
            d.close(rt.io);
        }

        const choice: ?event.QuotaSelection = if (req.auto_select and req.harness == .claude and req.model == null and req.provider == null)
            try rt.choose_target(a, &runtime.spawn_harnesses, null, parent_sid, raw_base_path, req.task_size, caller == .envoy)
        else
            null;
        const harness = if (choice) |picked|
            picked.harness orelse return err_json(rt.gpa, .unavailable, picked.reason)
        else
            runtime.schema_to_model_harness(req.harness);

        if (req.extra_args.len > 0) {
            if (harness != .pi_local and harness != .pi_vendor) {
                return err_json(rt.gpa, .invalid, "extra_args is only supported for pi_local and pi_vendor");
            }
            if (!drv_pi.Pi.validate_extra_args(req.extra_args)) {
                return err_json(rt.gpa, .invalid, "invalid extra_args (allowed: up to 16 --tools/--skill pairs)");
            }
        }

        if (rt.gate_d9(a, principal, .spawn_sleeve, req.name)) |_| {} else |err| {
            return map_d9_err(rt.gpa, err);
        }
        var created_new_project = false;
        if (req.new_path != null) {
            git.init_project_repo(rt.gpa, rt.io, raw_base_path) catch |err| {
                std.Io.Dir.cwd().deleteTree(rt.io, raw_base_path) catch {};
                return err_json(rt.gpa, .internal, @errorName(err));
            };
            created_new_project = true;
        }
        const sid = if (is_envoy) "envoy" else try rt.gen_id(a, "slv");
        const inherit_parent_ws = parent_sid != null and req.path == null and req.new_path == null and parent_ws_id != null;
        const ws_id = if (is_envoy) "ws-envoy" else if (inherit_parent_ws) parent_ws_id.? else try rt.gen_id(a, "ws");
        const layout: model.Layout = if (req.view) |v| switch (v) {
            .readonly => .readonly,
            .worktree => .worktree,
            .unknown => .shared,
        } else if (parent_sid != null) .worktree else .shared;
        var sl_path: []const u8 = raw_base_path;
        var sl_branch: ?[]const u8 = null;
        if (layout == .worktree) {
            sl_path = if (req.new_path != null) raw_base_path else try std.fs.path.join(a, &.{ rt.hub_home.root_path, "worktrees", sid });
            sl_branch = try std.fmt.allocPrint(a, "pt/{s}", .{sid});
            try rt.register_worktree_base(sid, raw_base_path);
        }
        if (!inherit_parent_ws) try rt.register_workspace(ws_id, req.name, raw_base_path);
        rt.commit(.{ .sleeve_created = .{
            .sleeve_id = sid,
            .name = req.name,
            .role = if (is_envoy) .envoy else if (parent_sid != null) .child else .root,
            .path = sl_path,
            .workspace_id = ws_id,
            .parent_id = parent_sid,
            .layout = layout,
            .branch = sl_branch,
            .budget_limit = req.budget,
            .until_done = req.until_done orelse 0,
        } }) catch |err| {
            if (!inherit_parent_ws) rt.unregister_workspace(ws_id);
            if (created_new_project) std.Io.Dir.cwd().deleteTree(rt.io, raw_base_path) catch {};
            return map_commit_err(rt.gpa, err);
        };

        var targets: [model.max_targets]model.Harness = undefined;
        targets[0] = harness;
        var tlen: u8 = 1;
        for (req.resleeve_to) |rh| {
            if (tlen >= model.max_targets) break;
            if (rh == .unknown) continue;
            targets[tlen] = runtime.schema_to_model_harness(rh);
            tlen += 1;
        }
        _ = rt.commit_start_with_extra_args(sid, .{ .start_requested = .{
            .sleeve_id = sid,
            .targets = targets,
            .target_len = tlen,
            .mode = switch (req.mode) {
                .pane => .pane,
                else => .headless,
            },
            .model_name = if (choice) |picked| picked.model_name else req.model,
            .provider = if (choice) |picked| picked.provider else req.provider,
            .effort = req.effort,
            .until_done = req.until_done,
            .selection_reason = if (choice) |picked| picked.reason else null,
        } }, req.extra_args) catch |err| return map_commit_err(rt.gpa, err);

        if (req.message) |msg_txt| {
            const rid = try rt.gen_id(a, "req");
            var msg_from: []const u8 = "owner";
            var msg_kind: model.MsgKind = .prompt;
            var caller_sleeve_id: ?[]const u8 = null;
            switch (caller) {
                .envoy => {
                    msg_from = "envoy";
                    msg_kind = .mail;
                },
                .sleeve => |caller_sid| {
                    caller_sleeve_id = caller_sid;
                    var caller_name: []const u8 = caller_sid;
                    rt.state_mu.lockUncancelable(rt.io);
                    if (rt.core_state.sleeves.get(caller_sid)) |csl| {
                        caller_name = try a.dupe(u8, csl.name);
                    }
                    rt.state_mu.unlock(rt.io);
                    msg_from = try std.fmt.allocPrint(a, "sleeve:{s}", .{caller_name});
                    msg_kind = .mail;
                },
                .owner, .device, .extension => {},
            }
            const ev: event.Event = .{ .prompt_enqueued = .{
                .sleeve_id = sid,
                .request_id = rid,
                .from = msg_from,
                .kind = msg_kind,
                .mode = .queue,
                .text = msg_txt,
                .until_done = req.until_done,
            } };
            if (caller_sleeve_id) |csid| {
                rt.send_sleeve_mail(csid, sid, ev, true) catch |err| return switch (err) {
                    error.ReplyGrantRequired => err_json(rt.gpa, .forbidden, "target sleeve inbox is replies-only (no reply grant)"),
                    else => map_commit_err(rt.gpa, err),
                };
            } else {
                rt.commit(ev) catch |err| return map_commit_err(rt.gpa, err);
            }
        }

        const sv = (try rt.view_sleeve(a, sid)) orelse return err_json(rt.gpa, .not_found, "sleeve missing");
        return ok_json(rt.gpa, sv);
    } else if (std.mem.eql(u8, method, "StartSleeve")) {
        const req = schema.decode_arena(schema.StartSleeveRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        var targets: [model.max_targets]model.Harness = undefined;
        var target_len: u8 = 1;
        var envoy_dir: ?[]const u8 = null;
        {
            rt.state_mu.lockUncancelable(rt.io);
            defer rt.state_mu.unlock(rt.io);
            const sl = rt.core_state.sleeves.get(sid) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
            if (sl.role == .envoy) envoy_dir = try a.dupe(u8, sl.path);
            const primary = if (sl.target_len > 0) sl.targets[0] else .claude;
            targets[0] = if (req.target) |h| runtime.schema_to_model_harness(h) else if (sl.inc) |inc| inc.harness else primary;
            for (sl.targets[1..@max(sl.target_len, 1)]) |h| {
                targets[target_len] = h;
                target_len += 1;
            }
        }
        if (provider_error(runtime.model_to_schema_harness(targets[0]), req.provider, req.model)) |message| return err_json(rt.gpa, .invalid, message);
        if (req.extra_args.len > 0) {
            if (targets[0] != .pi_local and targets[0] != .pi_vendor) {
                return err_json(rt.gpa, .invalid, "extra_args is only supported for pi_local and pi_vendor");
            }
            if (!drv_pi.Pi.validate_extra_args(req.extra_args)) {
                return err_json(rt.gpa, .invalid, "invalid extra_args (allowed: up to 16 --tools/--skill pairs)");
            }
        }
        if (envoy_dir) |ed| runtime.Runtime.sync_envoy_docs(rt.io, rt.gpa, ed);
        _ = rt.commit_start_with_extra_args(sid, .{ .start_requested = .{
            .sleeve_id = sid,
            .targets = targets,
            .target_len = target_len,
            .mode = .headless,
            .model_name = req.model,
            .provider = req.provider,
            .effort = req.effort,
            .until_done = req.until_done,
        } }, req.extra_args) catch |err| return map_commit_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.Accepted{});
    } else if (std.mem.eql(u8, method, "SendMessage")) {
        const req = schema.decode_arena(schema.SendMessageRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (req.text.len > max_prompt_bytes) return err_json(rt.gpa, .invalid, "message exceeds 1 MiB limit");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        const rid = try rt.gen_id(a, "req");
        const mode: model.SendMode = if (req.delivery == .steer) .steer else .queue;
        var from: []const u8 = "owner";
        var msg_kind: model.MsgKind = .prompt;
        var msg_text: []const u8 = req.text;
        var caller_mail_id: ?[]const u8 = null;
        if (principal) |p| switch (p) {
            .envoy => {
                from = "envoy";
                msg_kind = .mail;
            },
            .sleeve => |caller_sid| {
                caller_mail_id = caller_sid;
                var caller_name: []const u8 = caller_sid;
                rt.state_mu.lockUncancelable(rt.io);
                if (rt.core_state.sleeves.get(caller_sid)) |csl| {
                    caller_name = try a.dupe(u8, csl.name);
                }
                rt.state_mu.unlock(rt.io);
                from = try std.fmt.allocPrint(a, "sleeve:{s}", .{caller_name});
                msg_kind = .mail;
                msg_text = try std.fmt.allocPrint(a, "[from sleeve {s}]\n{s}", .{ caller_name, req.text });
            },
            .extension => |ext| {
                const ext_from = try std.fmt.allocPrint(a, "ext:{s}", .{ext.name});
                caller_mail_id = ext_from;
                from = ext_from;
                msg_kind = .agent_mail;
                msg_text = try std.fmt.allocPrint(a, "[from extension {s}]\n{s}", .{ ext.name, req.text });
            },
            .owner, .device => {},
        };
        const ev: event.Event = .{ .prompt_enqueued = .{
            .sleeve_id = sid,
            .request_id = rid,
            .from = from,
            .kind = msg_kind,
            .mode = mode,
            .text = msg_text,
            .supersede = req.supersede,
            .until_done = req.until_done,
        } };
        if (caller_mail_id) |cmid| {
            rt.send_sleeve_mail(cmid, sid, ev, false) catch |err| return switch (err) {
                error.ReplyGrantRequired => err_json(rt.gpa, .forbidden, "target sleeve inbox is replies-only (no reply grant)"),
                else => map_commit_err(rt.gpa, err),
            };
        } else {
            rt.commit(ev) catch |err| return map_commit_err(rt.gpa, err);
        }
        const sv = try rt.view_sleeve(a, sid);
        return ok_json(rt.gpa, schema.Sent{
            .request_id = rid,
            .queued = true,
            .queue_length = if (sv) |s| s.queued else 0,
        });
    } else if (std.mem.eql(u8, method, "Interrupt")) {
        const req = schema.decode_arena(schema.InterruptRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        if (!sleeve_can_access(rt, principal, sid)) return err_json(rt.gpa, .forbidden, "sleeve access denied");
        const res = rt.interrupt_and_withdraw(a, sid, req.withdraw_queued) catch |err| return switch (err) {
            error.NotFound => err_json(rt.gpa, .not_found, "sleeve not found"),
            error.DuplicateId, error.WorkspaceConflict, error.InvalidState => err_json(rt.gpa, .conflict, @errorName(err)),
            else => err,
        };
        return ok_json(rt.gpa, res);
    } else if (std.mem.eql(u8, method, "StopSleeve")) {
        const req = schema.decode_arena(schema.SleeveRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        rt.commit(.{ .stop_requested = .{ .sleeve_id = sid, .by = .owner } }) catch |err| return map_commit_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.Accepted{});
    } else if (std.mem.eql(u8, method, "RemoveSleeve")) {
        const req = schema.decode_arena(schema.SleeveRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        if (rt.gate_d9(a, principal, .remove_sleeve, sid)) |_| {} else |err| {
            return map_d9_err(rt.gpa, err);
        }
        rt.commit(.{ .removed = .{ .sleeve_id = sid } }) catch |err| return map_commit_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.Accepted{});
    } else if (std.mem.eql(u8, method, "Resleeve")) {
        const req = schema.decode_arena(schema.ResleeveRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (req.target == .unknown) return err_json(rt.gpa, .invalid, "unknown harness");
        if (provider_error(req.target, req.provider, req.model)) |message| return err_json(rt.gpa, .invalid, message);
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        var envoy_dir: ?[]const u8 = null;
        {
            rt.state_mu.lockUncancelable(rt.io);
            if (rt.core_state.sleeves.get(sid)) |sl| {
                if (sl.role == .envoy) envoy_dir = try a.dupe(u8, sl.path);
            }
            rt.state_mu.unlock(rt.io);
        }
        if (envoy_dir) |ed| runtime.Runtime.sync_envoy_docs(rt.io, rt.gpa, ed);
        const target_harness = runtime.schema_to_model_harness(req.target);
        rt.commit(.{ .resleeve_requested = .{
            .sleeve_id = sid,
            .harness = target_harness,
            .model_name = req.model,
            .provider = req.provider,
            .effort = req.effort,
            .by = .owner,
            .cause = .manual,
        } }) catch |err| return map_commit_err(rt.gpa, err);
        if (target_harness != .pi_local and target_harness != .pi_vendor) {
            rt.set_sleeve_extra_args(sid, &.{}) catch {};
        }
        return ok_json(rt.gpa, schema.Accepted{});
    } else if (std.mem.eql(u8, method, "TakeoverTerminal")) {
        var req = schema.decode_arena(schema.TakeoverRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        req.sleeve_id = sid;
        const st = rt.takeover_terminal(a, req) catch |err| return map_pty_err(rt.gpa, err);
        return ok_json(rt.gpa, st);
    } else if (std.mem.eql(u8, method, "ReadTerminal")) {
        var req = schema.decode_arena(schema.ReadTerminalRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        req.sleeve_id = sid;
        const chunk = rt.read_terminal(a, req) catch |err| return map_pty_err(rt.gpa, err);
        return ok_json(rt.gpa, chunk);
    } else if (std.mem.eql(u8, method, "WriteTerminal")) {
        const req = schema.decode_arena(schema.WriteTerminalRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        rt.write_terminal(sid, req.data_b64) catch |err| return map_pty_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.Empty{});
    } else if (std.mem.eql(u8, method, "ResizeTerminal")) {
        var req = schema.decode_arena(schema.ResizeTerminalRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        req.sleeve_id = sid;
        rt.resize_terminal(req) catch |err| return map_pty_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.Empty{});
    } else if (std.mem.eql(u8, method, "CloseTerminal")) {
        var req = schema.decode_arena(schema.CloseTerminalRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        req.sleeve_id = sid;
        rt.close_terminal(a, req) catch |err| return map_pty_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.Empty{});
    } else if (std.mem.eql(u8, method, "GitPush")) {
        const req = schema.decode_arena(schema.GitPushRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const sid = rt.resolve_sleeve_id(a, req.sleeve_id) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        const sv = (try rt.view_sleeve(a, sid)) orelse return err_json(rt.gpa, .not_found, "sleeve not found");
        const summary = try std.fmt.allocPrint(a, "{s} {s}", .{ req.remote orelse "origin", req.branch orelse (sv.branch orelse "HEAD") });
        const d9_app = rt.gate_d9(a, principal, .git_push, summary) catch |err| return map_d9_err(rt.gpa, err);
        var res = git.push(a, rt.io, sid, sv.path, req.remote, req.branch, req.force) catch |err| {
            return err_json(rt.gpa, switch (err) {
                error.GitCurrentBranchTimedOut, error.GitHeadCommitTimedOut, error.GitPushTimedOut => .timeout,
                else => .invalid,
            }, @errorName(err));
        };
        if (d9_app) |aid| res.approval_id = aid;
        return ok_json(rt.gpa, res);
    } else if (std.mem.eql(u8, method, "ListApprovals")) {
        const req = schema.decode_arena(schema.ListApprovalsRequest, a, body) catch schema.ListApprovalsRequest{};
        const st = try rt.view_state(a);
        var list: std.ArrayList(schema.Approval) = .empty;
        for (st.approvals) |ap| {
            if (req.pending_only and ap.state != .pending) continue;
            try list.append(a, ap);
        }
        return ok_json(rt.gpa, schema.ApprovalList{ .approvals = list.items });
    } else if (std.mem.eql(u8, method, "Decide")) {
        const req = schema.decode_arena(schema.DecideRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const v: model.Verdict = switch (req.decision) {
            .allow_once => .allow_once,
            .allow_session => .allow_session,
            .deny, .unknown => .deny,
        };
        rt.commit(.{ .approval_decided = .{ .approval_id = req.approval_id, .verdict = v, .by = .owner } }) catch |err| return map_commit_err(rt.gpa, err);
        const ap = (try rt.view_approval(a, req.approval_id)) orelse return err_json(rt.gpa, .not_found, "approval not found");
        return ok_json(rt.gpa, ap);
    } else if (std.mem.eql(u8, method, "ListNodes")) {
        const st = try rt.view_state(a);
        return ok_json(rt.gpa, schema.NodeList{ .nodes = st.nodes });
    } else if (std.mem.eql(u8, method, "GetNode")) {
        const req = schema.decode_arena(schema.NodeRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const nd = (try rt.view_node(a, nid)) orelse return err_json(rt.gpa, .not_found, "node not found");
        return ok_json(rt.gpa, nd);
    } else if (std.mem.eql(u8, method, "SetNodeJobs")) {
        const req = schema.decode_arena(schema.SetNodeJobsRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const jp: model.NodeJobs = switch (req.jobs) {
            .any => .any,
            .owner => .owner,
            .none, .unknown => .none,
        };
        rt.commit(.{ .node_jobs_updated = .{ .node_id = nid, .jobs = jp, .note = req.note } }) catch |err| return map_commit_err(rt.gpa, err);
        const nd = (try rt.view_node(a, nid)) orelse return err_json(rt.gpa, .not_found, "node not found");
        return ok_json(rt.gpa, nd);
    } else if (std.mem.eql(u8, method, "GetEnrollment")) {
        const addrs = try rt.advertise_addrs(a);
        const tok = try fleet.FleetServer.build_join_token(a, rt.hub_home.hub_keypair.public, addrs);
        const hub_hex = hex32(rt.hub_home.hub_keypair.public);
        const fp = noise.fingerprint_prefixed(rt.hub_home.hub_keypair.public);
        const join_cmd = try std.fmt.allocPrint(a, "protectorate-node join {s} && protectorate-node authorize", .{tok});

        var pending_list: std.ArrayList(schema.PendingNode) = .empty;
        {
            rt.meta_mu.lockUncancelable(rt.io);
            defer rt.meta_mu.unlock(rt.io);
            var pit = rt.pending_nodes.iterator();
            while (pit.next()) |pe| {
                const pr = pe.value_ptr.*;
                const nfp = noise.fingerprint_prefixed(pr.pub_key);
                const addrs_copy = try a.alloc([]const u8, pr.addrs.len);
                for (pr.addrs, 0..) |pa, i| addrs_copy[i] = try a.dupe(u8, pa);
                try pending_list.append(a, .{
                    .auth_id = try a.dupe(u8, pr.auth_id),
                    .name = try a.dupe(u8, pr.name),
                    .control_key = try a.dupe(u8, &pr.pub_hex),
                    .seen_at_ms = .{ .ms = pr.seen_at_ms },
                    .expires_at_ms = .{ .ms = pr.expires_at_ms },
                    .key_matches = true,
                    .fingerprint = try a.dupe(u8, &nfp),
                    .addrs = addrs_copy,
                });
            }
        }

        return ok_json(rt.gpa, schema.Enrollment{
            .server_url = if (addrs.len > 0) addrs[0] else "",
            .control_key = tok,
            .join_command = join_cmd,
            .pending = pending_list.items,
            .hub_fingerprint = &fp,
            .hub_public_key = &hub_hex,
            .addrs = addrs,
        });
    } else if (std.mem.eql(u8, method, "AddNode")) {
        const req = schema.decode_arena(schema.AddNodeRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const parsed = parse_registration(req.registration) orelse return err_json(rt.gpa, .invalid, "registration must be 64-hex node_key or name:64-hex");
        var pk: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&pk, &parsed.hex) catch return err_json(rt.gpa, .invalid, "invalid public key hex");

        const auth_id = try rt.gen_id(a, "node");
        const now = std.Io.Clock.real.now(rt.io).toMilliseconds();
        const fp = noise.fingerprint_prefixed(pk);

        rt.commit(.{ .node_registered = .{
            .node_id = auth_id,
            .name = parsed.name,
            .pub_key = pk,
        } }) catch |err| return map_commit_err(rt.gpa, err);

        {
            const aid_d = try rt.gpa.dupe(u8, auth_id);
            const name_d = try rt.gpa.dupe(u8, parsed.name);
            rt.meta_mu.lockUncancelable(rt.io);
            defer rt.meta_mu.unlock(rt.io);
            try rt.pending_nodes.put(rt.gpa, aid_d, .{
                .auth_id = aid_d,
                .name = name_d,
                .pub_key = pk,
                .pub_hex = parsed.hex,
                .seen_at_ms = now,
                .expires_at_ms = now + 3600_000,
                .addrs = &.{},
            });
        }

        return ok_json(rt.gpa, schema.PendingNode{
            .auth_id = auth_id,
            .name = parsed.name,
            .control_key = &parsed.hex,
            .seen_at_ms = .{ .ms = now },
            .expires_at_ms = .{ .ms = now + 3600_000 },
            .key_matches = true,
            .fingerprint = &fp,
        });
    } else if (std.mem.eql(u8, method, "ApproveNode")) {
        const req = schema.decode_arena(schema.ApproveNodeRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        var chosen_name = req.name orelse "";
        {
            rt.meta_mu.lockUncancelable(rt.io);
            if (rt.pending_nodes.get(req.auth_id)) |kv| {
                if (req.fingerprint) |want_fp| {
                    if (want_fp.len > 0) {
                        const actual_fp = noise.fingerprint_prefixed(kv.pub_key);
                        if (!std.mem.eql(u8, want_fp, &actual_fp)) {
                            rt.meta_mu.unlock(rt.io);
                            return err_json(rt.gpa, .invalid, "fingerprint mismatch");
                        }
                    }
                }
            }
            if (rt.pending_nodes.fetchRemove(req.auth_id)) |kv| {
                if (chosen_name.len == 0) chosen_name = try a.dupe(u8, kv.value.name);
                rt.gpa.free(kv.key);
                rt.gpa.free(kv.value.name);
                rt.gpa.free(kv.value.addrs);
            }
            rt.meta_mu.unlock(rt.io);
        }
        if (chosen_name.len == 0) chosen_name = req.auth_id;

        rt.commit(.{ .node_approved = .{
            .node_id = req.auth_id,
            .name = chosen_name,
        } }) catch |err| return map_commit_err(rt.gpa, err);

        const addrs = try rt.advertise_addrs(a);
        const hub_hex = hex32(rt.hub_home.hub_keypair.public);
        const fp = noise.fingerprint_prefixed(rt.hub_home.hub_keypair.public);
        return ok_json(rt.gpa, schema.ApprovedNode{
            .node_id = req.auth_id,
            .name = chosen_name,
            .hub_public_key = &hub_hex,
            .hub_fingerprint = &fp,
            .addrs = addrs,
        });
    } else if (std.mem.eql(u8, method, "RemoveNode")) {
        const req = schema.decode_arena(schema.RemoveNodeRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const old_name = if (try rt.view_node(a, nid)) |nd| nd.name else nid;
        rt.commit(.{ .node_removed = .{ .node_id = nid } }) catch |err| return map_commit_err(rt.gpa, err);
        rt.fleet_srv.disconnect_node(nid);
        return ok_json(rt.gpa, schema.RemovedNode{ .node_id = nid, .name = old_name });
    } else if (std.mem.eql(u8, method, "RenameNode")) {
        const req = schema.decode_arena(schema.RenameNodeRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const old_name = if (try rt.view_node(a, nid)) |nd| nd.name else nid;
        rt.commit(.{ .node_renamed = .{ .node_id = nid, .name = req.name } }) catch |err| return map_commit_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.RenamedNode{ .node_id = nid, .from = old_name, .to = req.name });
    } else if (std.mem.eql(u8, method, "RunJob")) {
        const req = schema.decode_arena(schema.RunJobRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (req.argv.len == 0) return err_json(rt.gpa, .invalid, "argv must not be empty");
        var resolved_node_opt: ?[]const u8 = null;
        switch (req.target) {
            .node => |n| {
                const nid = rt.resolve_node_id(a, n.node_id) orelse
                    return err_json(rt.gpa, .not_found, "unknown or removed node");
                rt.state_mu.lockUncancelable(rt.io);
                const valid = if (rt.core_state.nodes.get(nid)) |nr| nr.approved and !nr.removed else false;
                rt.state_mu.unlock(rt.io);
                if (!valid) return err_json(rt.gpa, .not_found, "unknown or removed node");
                resolved_node_opt = nid;
            },
            else => {},
        }
        const job_summary = try std.mem.join(a, " ", req.argv);
        if (rt.gate_d9(a, principal, .run_job, job_summary)) |_| {} else |err| {
            return map_d9_err(rt.gpa, err);
        }
        const jid = try rt.gen_id(a, "job");
        const tarch_opt: ?[]const u8 = switch (req.target) {
            .arch => |ar| ar.arch,
            else => null,
        };
        var meta_owned = true;
        const target_copy: schema.JobTarget = switch (req.target) {
            .node => .{ .node = .{ .node_id = try rt.gpa.dupe(u8, resolved_node_opt.?) } },
            .arch => .{ .arch = .{ .arch = try rt.gpa.dupe(u8, tarch_opt.?) } },
            .unknown => .{ .arch = .{ .arch = try rt.gpa.dupe(u8, "x86_64") } },
        };
        errdefer if (meta_owned) switch (target_copy) {
            .node => |n| rt.gpa.free(n.node_id),
            .arch => |ar| rt.gpa.free(ar.arch),
            .unknown => {},
        };
        const log_path = try std.fmt.allocPrint(rt.gpa, "{s}/{s}.log", .{ rt.hub_home.artifacts_path, jid });
        errdefer if (meta_owned) rt.gpa.free(log_path);

        const argv_c = try rt.gpa.alloc([]const u8, req.argv.len);
        var argv_init: usize = 0;
        errdefer if (meta_owned) {
            for (argv_c[0..argv_init]) |s| rt.gpa.free(s);
            if (argv_c.len > 0) rt.gpa.free(argv_c);
        };
        for (req.argv, 0..) |s, i| {
            argv_c[i] = try rt.gpa.dupe(u8, s);
            argv_init += 1;
        }
        const arts_c = try rt.gpa.alloc([]const u8, req.artifacts.len);
        var arts_init: usize = 0;
        errdefer if (meta_owned) {
            for (arts_c[0..arts_init]) |s| rt.gpa.free(s);
            if (arts_c.len > 0) rt.gpa.free(arts_c);
        };
        for (req.artifacts, 0..) |s, i| {
            arts_c[i] = try rt.gpa.dupe(u8, s);
            arts_init += 1;
        }
        const cwd_copy: ?[]const u8 = if (req.cwd) |c| try rt.gpa.dupe(u8, c) else null;
        errdefer if (meta_owned) {
            if (cwd_copy) |c| rt.gpa.free(c);
        };

        const req_by: []const u8 = if (principal) |p| switch (p) {
            .owner, .device => "owner",
            .envoy => "envoy",
            .sleeve => "sleeve",
            .extension => "extension",
        } else "owner";
        const req_by_copy = try rt.gpa.dupe(u8, req_by);
        errdefer if (meta_owned) rt.gpa.free(req_by_copy);
        const now_ms = std.Io.Clock.real.now(rt.io).toMilliseconds();

        try rt.put_job_meta(jid, .{
            .target = target_copy,
            .argv = argv_c,
            .cwd = cwd_copy,
            .decl_artifacts = arts_c,
            .log_path = log_path,
            .queued_at_ms = now_ms,
            .started_at_ms = now_ms,
            .timeout_secs = req.timeout_secs,
            .exclusive = req.exclusive,
            .slots = if (req.slots == 0) 1 else req.slots,
            .long_slots = req.long_slots,
            .mem_bytes = req.mem_bytes,
            .wait_ms = if (req.wait_ms) |w| @intCast(w) else null,
            .lease_ttl_ms = if (req.lease_ttl_ms) |t| @intCast(t) else null,
            .parent_epoch = req.parent_epoch,
            .requested_by = req_by_copy,
        });
        meta_owned = false;

        rt.try_save_job_meta(jid) catch |err| {
            rt.remove_job_meta(jid);
            return err_json(rt.gpa, .internal, @errorName(err));
        };

        rt.commit(.{ .job_queued = .{
            .job_id = jid,
            .target_node = resolved_node_opt,
            .target_arch = tarch_opt,
            .requested_by = req_by,
            .on_present = switch (req.on_present) {
                .kill => .kill,
                else => .idle,
            },
            .even_if_present = req.even_if_present,
            .maintenance = req.maintenance,
        } }) catch |err| {
            rt.remove_job_meta(jid);
            rt.save_job_meta();
            return map_commit_err(rt.gpa, err);
        };

        const jv = (try rt.view_job(a, jid)) orelse return err_json(rt.gpa, .not_found, "job missing");
        return ok_json(rt.gpa, jv);
    } else if (std.mem.eql(u8, method, "PushNodeFile")) {
        const req = schema.decode_arena(schema.PushNodeFileRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (req.local_path.len == 0 or req.remote_path.len == 0) return err_json(rt.gpa, .invalid, "local_path and remote_path are required");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "unknown or removed node");
        {
            rt.state_mu.lockUncancelable(rt.io);
            const valid = if (rt.core_state.nodes.get(nid)) |nr| nr.approved and !nr.removed else false;
            rt.state_mu.unlock(rt.io);
            if (!valid) return err_json(rt.gpa, .not_found, "unknown or removed node");
        }
        var local_path = req.local_path;
        if (principal) |p| switch (p) {
            .sleeve => |caller_sid| {
                var ws_path: ?[]const u8 = null;
                rt.state_mu.lockUncancelable(rt.io);
                if (rt.core_state.sleeves.get(caller_sid)) |csl| {
                    ws_path = a.dupe(u8, csl.path) catch null;
                }
                rt.state_mu.unlock(rt.io);
                const ws = ws_path orelse return err_json(rt.gpa, .not_found, "sleeve workspace not found");
                const joined = if (std.fs.path.isAbsolute(req.local_path)) req.local_path else try std.fs.path.join(a, &.{ ws, req.local_path });
                const real_local = std.Io.Dir.cwd().realPathFileAlloc(rt.io, joined, a) catch return err_json(rt.gpa, .not_found, "local file not found");
                const real_ws = std.Io.Dir.cwd().realPathFileAlloc(rt.io, ws, a) catch return err_json(rt.gpa, .not_found, "sleeve workspace not found");
                const run_tmp_raw = try std.fs.path.join(a, &.{ rt.hub_home.run_path, caller_sid, "tmp" });
                const real_tmp = std.Io.Dir.cwd().realPathFileAlloc(rt.io, run_tmp_raw, a) catch null;
                const in_ws = path_within(real_local, real_ws);
                const in_tmp = if (real_tmp) |rtmp| path_within(real_local, rtmp) else false;
                if (!in_ws and !in_tmp) return err_json(rt.gpa, .forbidden, "sleeves may only push files from their own workspace or tmp dir");
                local_path = real_local;
            },
            else => {},
        };
        const summary = try std.fmt.allocPrint(a, "push {s} -> {s}:{s}", .{ local_path, nid, req.remote_path });
        if (rt.gate_d9(a, principal, .run_job, summary)) |_| {} else |err| {
            return map_d9_err(rt.gpa, err);
        }
        const res = rt.fleet_srv.push_file(a, nid, local_path, req.remote_path, req.executable) catch |err| return map_fleet_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.PushNodeFileResult{
            .node_id = nid,
            .remote_path = req.remote_path,
            .size_bytes = res.size_bytes,
            .sha256 = res.sha256,
        });
    } else if (std.mem.eql(u8, method, "ListJobs")) {
        const req = schema.decode_arena(schema.ListJobsRequest, a, body) catch schema.ListJobsRequest{};
        const st = try rt.view_state(a);
        const want_id = if (req.node_id) |w| (rt.resolve_node_id(a, w) orelse w) else null;
        var list: std.ArrayList(schema.Job) = .empty;
        for (st.jobs) |j| {
            if (want_id) |want| {
                if (j.node_id == null or !std.mem.eql(u8, j.node_id.?, want)) continue;
            }
            try list.append(a, j);
            if (req.limit) |lim| {
                if (list.items.len >= lim) break;
            }
        }
        return ok_json(rt.gpa, schema.JobList{ .jobs = list.items });
    } else if (std.mem.eql(u8, method, "GetJob")) {
        const req = schema.decode_arena(schema.JobRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const jv = (try rt.view_job(a, req.job_id)) orelse return err_json(rt.gpa, .not_found, "job not found");
        return ok_json(rt.gpa, jv);
    } else if (std.mem.eql(u8, method, "GetJobLog")) {
        const req = schema.decode_arena(schema.GetJobLogRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        var lp: []const u8 = "";
        {
            rt.meta_mu.lockUncancelable(rt.io);
            if (rt.job_meta.get(req.job_id)) |jm| lp = try a.dupe(u8, jm.log_path);
            rt.meta_mu.unlock(rt.io);
        }
        if (lp.len == 0) return err_json(rt.gpa, .not_found, "job not found");
        const raw = std.Io.Dir.cwd().readFileAlloc(rt.io, lp, a, .limited(16 << 20)) catch "";
        const bounds = utf8_slice_bounds(raw, req.offset, req.limit);
        return ok_json(rt.gpa, schema.JobLog{
            .job_id = req.job_id,
            .offset = bounds.off,
            .next_offset = bounds.end,
            .text = raw[bounds.off..bounds.end],
            .eof = (bounds.end >= raw.len),
        });
    } else if (std.mem.eql(u8, method, "GetJobArtifact")) {
        const req = schema.decode_arena(schema.GetJobArtifactRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        if (!artifact_sink.is_safe_id(req.job_id)) {
            return err_json(rt.gpa, .invalid, "invalid job id");
        }
        if (!artifact_sink.is_valid_rel_path(req.path)) {
            return err_json(rt.gpa, .invalid, "invalid artifact path");
        }
        const art_path = try std.fs.path.join(a, &.{ rt.hub_home.artifacts_path, req.job_id, req.path });
        const raw = std.Io.Dir.cwd().readFileAlloc(rt.io, art_path, a, .limited(64 << 20)) catch {
            return err_json(rt.gpa, .not_found, "artifact not found");
        };
        const off: usize = @intCast(@min(req.offset, raw.len));
        const lim: usize = @intCast(@min(req.limit orelse raw.len, raw.len - off));
        const slice = raw[off .. off + lim];

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const sha_hex = hex32(digest);

        const chars = "0123456789abcdef";
        var data_hex = try a.alloc(u8, slice.len * 2);
        for (slice, 0..) |b, i| {
            data_hex[i * 2] = chars[b >> 4];
            data_hex[i * 2 + 1] = chars[b & 0x0f];
        }

        return ok_json(rt.gpa, schema.JobArtifactData{
            .job_id = req.job_id,
            .path = req.path,
            .offset = off,
            .next_offset = off + lim,
            .size_bytes = raw.len,
            .sha256 = &sha_hex,
            .hex = data_hex,
            .eof = (off + lim >= raw.len),
        });
    } else if (std.mem.eql(u8, method, "CancelJob")) {
        const req = schema.decode_arena(schema.JobRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        rt.commit(.{ .job_cancel_requested = .{ .job_id = req.job_id, .by = .owner } }) catch |err| return map_commit_err(rt.gpa, err);
        const jv = (try rt.view_job(a, req.job_id)) orelse return err_json(rt.gpa, .not_found, "job not found");
        return ok_json(rt.gpa, jv);
    } else if (std.mem.eql(u8, method, "ListQuotas")) {
        const disable_remote = rt.env.get("PROTECTORATE_NO_REMOTE_QUOTA") != null or rt.env.get("PROTECTORATE_NO_HOST_HISTORY") != null;
        if (!disable_remote and !rt.quotas_remote_polled.load(.acquire)) {
            rt.refresh_quotas_sync(true);
        } else if (rt.cached_quotas.len == 0) {
            rt.refresh_quotas_sync(false);
        }
        const qs = try rt.copy_cached_quotas(a);
        return ok_json(rt.gpa, schema.QuotaList{ .quotas = qs });
    } else if (std.mem.eql(u8, method, "ListEvents")) {
        const req = schema.decode_arena(schema.ListEventsRequest, a, body) catch schema.ListEventsRequest{};
        rt.meta_mu.lockUncancelable(rt.io);
        defer rt.meta_mu.unlock(rt.io);
        var list: std.ArrayList(schema.HubEvent) = .empty;
        for (rt.hub_events.items) |ev| {
            if (req.from_seq) |fs| {
                if (ev.seq < fs) continue;
            }
            try list.append(a, ev);
            if (req.limit) |lim| {
                if (list.items.len >= lim) break;
            }
        }
        return ok_json(rt.gpa, schema.EventList{ .events = list.items });
    } else if (std.mem.eql(u8, method, "MarkEventsRead")) {
        const req = schema.decode_arena(schema.MarkEventsReadRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        rt.meta_mu.lockUncancelable(rt.io);
        defer rt.meta_mu.unlock(rt.io);
        for (rt.hub_events.items) |*ev| {
            if (ev.seq <= req.up_to_seq) ev.read = true;
        }
        return ok_json(rt.gpa, schema.Empty{});
    } else if (std.mem.eql(u8, method, "EnvoySend")) {
        const req = schema.decode_arena(schema.EnvoySendRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const rid = try rt.gen_id(a, "envoy");
        const vendor = req.agent != null or (principal != null and principal.? == .envoy);
        const from = if (vendor) try std.fmt.allocPrint(a, "agent:{s}", .{req.agent orelse ""}) else "owner";
        rt.commit(.{ .prompt_enqueued = .{
            .sleeve_id = "envoy",
            .request_id = rid,
            .from = from,
            .kind = if (vendor) .agent_mail else .prompt,
            .mode = .queue,
            .text = if (vendor) try std.fmt.allocPrint(a, "[from {s}]\n{s}", .{ from, req.text }) else req.text,
        } }) catch |err| return map_commit_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.Sent{ .request_id = rid, .queued = true, .queue_length = 1 });
    } else if (std.mem.eql(u8, method, "EnvoyWait")) {
        const req = schema.decode_arena(schema.EnvoyWaitRequest, a, body) catch schema.EnvoyWaitRequest{};
        const deadline = std.Io.Clock.real.now(rt.io).toMilliseconds() + @as(i64, @intCast(@min(req.timeout_ms, 60_000)));
        var cursor: u64 = 0;
        var settled = false;
        while (true) {
            {
                rt.state_mu.lockUncancelable(rt.io);
                defer rt.state_mu.unlock(rt.io);
                if (rt.core_state.sleeves.get("envoy")) |sl| {
                    if (req.request_id) |rid| {
                        var pending = false;
                        for (sl.queued.items) |qi| {
                            if (std.mem.eql(u8, qi.request_id, rid)) {
                                pending = true;
                                break;
                            }
                        }
                        if (!pending) {
                            if (sl.inc) |inc| {
                                const same_req = if (inc.delivered_request_id) |dr| std.mem.eql(u8, dr, rid) else false;
                                if (!same_req and inc.activity == .idle and sl.queued.items.len == 0) {
                                    settled = true;
                                }
                            } else {
                                settled = true;
                            }
                        }
                    } else {
                        settled = (sl.lifecycle == .stopped or sl.lifecycle == .parked) or
                            (sl.inc != null and sl.inc.?.activity == .idle and sl.queued.items.len == 0);
                    }
                } else {
                    settled = true;
                }
            }
            if (settled) break;
            const now = std.Io.Clock.real.now(rt.io).toMilliseconds();
            if (now >= deadline) break;
            cursor = try rt.stream_hub.wait_change(cursor, @min(500, deadline - now));
        }
        const reply_text = extract_envoy_reply(a, rt, req.request_id);
        return ok_json(rt.gpa, schema.EnvoyReply{
            .request_id = req.request_id orelse "",
            .settled = settled,
            .text = reply_text,
            .seq = rt.stream_hub.current_seq(),
        });
    } else if (std.mem.eql(u8, method, "EnvoyRead")) {
        const req = schema.decode_arena(schema.EnvoyReadRequest, a, body) catch schema.EnvoyReadRequest{};
        const tx = try rt.transcripts.read(a, "envoy", req.from_seq, req.limit);
        return ok_json(rt.gpa, tx);
    } else if (std.mem.eql(u8, method, "GetEnvoyToken")) {
        return ok_json(rt.gpa, schema.EnvoyToken{ .token = rt.hub_home.envoy_token });
    } else if (std.mem.eql(u8, method, "Wait")) {
        const req = schema.decode_arena(schema.WaitRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const deadline = std.Io.Clock.real.now(rt.io).toMilliseconds() + @as(i64, @intCast(@min(req.timeout_ms, 60_000)));
        var cursor = req.after_seq orelse 0;
        var res_sleeves: std.ArrayList(schema.WaitSleeveResult) = .empty;
        var reached = false;
        while (true) {
            res_sleeves.clearRetainingCapacity();
            var match_count: usize = 0;
            const cur_seq = rt.stream_hub.current_seq();
            for (req.sleeve_ids) |raw_sid| {
                const sid = rt.resolve_sleeve_id(a, raw_sid) orelse raw_sid;
                const sv = (try rt.view_sleeve(a, sid)) orelse continue;
                const ok = switch (req.until) {
                    .idle => sv.lifecycle == .stopped or sv.lifecycle == .parked or (sv.incarnation != null and sv.incarnation.?.activity.state == .idle and sv.queued == 0),
                    .done => sv.lifecycle == .stopped or sv.lifecycle == .parked or (sv.incarnation != null and sv.incarnation.?.activity.state == .idle and sv.queued == 0),
                    .blocked => sv.incarnation != null and sv.incarnation.?.activity.state == .blocked,
                    .ended => sv.lifecycle == .stopped or sv.lifecycle == .removed or sv.lifecycle == .parked,
                    .parked => sv.lifecycle == .parked,
                    .report, .unknown => sv.incarnation != null,
                };
                if (ok) match_count += 1;
                try res_sleeves.append(a, .{ .reached = ok, .sleeve = sv, .seq = cur_seq });
            }
            const seq_ok = if (req.after_seq) |as| cur_seq > as else true;
            if (seq_ok and (req.sleeve_ids.len == 0 or (if (req.any) match_count > 0 else match_count == req.sleeve_ids.len))) {
                reached = true;
                break;
            }
            const now = std.Io.Clock.real.now(rt.io).toMilliseconds();
            if (now >= deadline) break;
            cursor = try rt.stream_hub.wait_change(cursor, @min(500, deadline - now));
        }
        return ok_json(rt.gpa, schema.WaitResult{ .reached = reached, .sleeves = res_sleeves.items });
    } else if (std.mem.eql(u8, method, "SearchHistory")) {
        const req = schema.decode_arena(schema.SearchHistoryRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        _ = rt.history.ingest_roots(null, rt.hub_home.transcripts_path);
        const hmode: h_seg.QueryMode = switch (req.mode) {
            .any => .any,
            .phrase => .phrase,
            else => .all,
        };
        var hroles: std.ArrayList(h_ext.Role) = .empty;
        for (req.roles) |r| {
            switch (r) {
                .user => try hroles.append(a, .user),
                .assistant => try hroles.append(a, .assistant),
                .tool_call => try hroles.append(a, .tool_call),
                .tool_error => try hroles.append(a, .tool_error),
                .compaction => try hroles.append(a, .compaction),
                .unknown => {},
            }
        }
        const hhar: ?h_ext.Harness = if (req.harness) |hh| switch (hh) {
            .claude => .claude,
            .codex => .codex,
            .grok => .grok,
            .pi_vendor => .pi_vendor,
            .pi_local => .pi_local,
            .antigravity => .antigravity,
            .unknown => null,
        } else null;

        var search_sleeves: []const []const u8 = req.sleeves;
        if (principal) |p| switch (p) {
            .sleeve => |caller_sid| {
                const allowed = try collect_allowed_sleeves(rt, a, caller_sid);
                if (req.sleeves.len == 0) {
                    search_sleeves = allowed;
                } else {
                    var filtered: std.ArrayList([]const u8) = .empty;
                    for (req.sleeves) |want| {
                        const r_want = rt.resolve_sleeve_id(a, want) orelse want;
                        var ok_want = false;
                        for (allowed) |al| {
                            if (std.mem.eql(u8, al, r_want)) {
                                ok_want = true;
                                break;
                            }
                        }
                        if (!ok_want) return err_json(rt.gpa, .forbidden, "sleeve history access denied");
                        try filtered.append(a, r_want);
                    }
                    search_sleeves = filtered.items;
                }
            },
            else => {},
        };

        const res = try rt.history.search(a, req.query, hmode, .{
            .sleeves = search_sleeves,
            .session = req.session,
            .harness = hhar,
            .since_ms = if (req.since_ms) |s| @intCast(@max(0, s.ms)) else null,
            .until_ms = if (req.until_ms) |u| @intCast(@max(0, u.ms)) else null,
            .roles = hroles.items,
        }, @intCast(req.limit orelse 20));

        var hits = try a.alloc(schema.HistoryHit, res.hits.len);
        for (res.hits, 0..) |hit, i| {
            var spans = try a.alloc(schema.HistorySpan, hit.highlights.len);
            for (hit.highlights, 0..) |sp, si| spans[si] = .{ .start = sp.start, .end = sp.end };
            hits[i] = .{
                .doc = .{
                    .doc_id = hit.doc_id,
                    .sleeve_id = hit.sleeve_id,
                    .sleeve = hit.sleeve,
                    .harness = if (hit.harness) |hh| map_ext_harness(hh) else null,
                    .session = hit.session,
                    .turn = hit.turn,
                    .role = map_ext_role(hit.role),
                    .time_ms = .{ .ms = @intCast(hit.time_ms) },
                    .tool = hit.tool,
                    .files = hit.files,
                    .path = hit.path,
                    .offset = hit.offset,
                },
                .score = hit.score,
                .snippet = hit.snippet,
                .highlights = spans,
            };
        }
        return ok_json(rt.gpa, schema.HistoryHits{ .hits = hits, .indexed_docs = res.indexed_docs });
    } else if (std.mem.eql(u8, method, "ReadHistory")) {
        const req = schema.decode_arena(schema.ReadHistoryRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const allowed_sleeves: ?[]const []const u8 = if (principal) |p| switch (p) {
            .sleeve => |caller_sid| try collect_allowed_sleeves(rt, a, caller_sid),
            else => null,
        } else null;
        const rr = rt.history.read_docs(a, req.doc_id, req.session, req.from_turn, req.to_turn, req.after_doc, 50, allowed_sleeves) catch |err| switch (err) {
            error.PermissionDenied => return err_json(rt.gpa, .forbidden, "sleeve history access denied"),
            else => return err,
        };
        var docs = try a.alloc(schema.HistoryText, rr.docs.len);
        for (rr.docs, 0..) |d, i| {
            docs[i] = .{
                .doc = .{
                    .doc_id = d.doc_id,
                    .sleeve_id = d.sleeve_id,
                    .sleeve = d.sleeve,
                    .harness = if (d.harness) |hh| map_ext_harness(hh) else null,
                    .session = d.session,
                    .turn = d.turn,
                    .role = map_ext_role(d.role),
                    .time_ms = .{ .ms = @intCast(d.time_ms) },
                    .tool = d.tool,
                    .files = d.files,
                    .path = d.path,
                    .offset = d.offset,
                },
                .text = d.text,
            };
        }
        return ok_json(rt.gpa, schema.HistoryRead{ .docs = docs, .more = rr.more });
    } else if (std.mem.eql(u8, method, "RebuildHistory")) {
        const res = rt.rebuild_history() catch |err| return err_json(rt.gpa, .internal, @errorName(err));
        return ok_json(rt.gpa, res);
    } else if (std.mem.eql(u8, method, "ListNodeFiles")) {
        const req = schema.decode_arena(schema.ListNodeFilesRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const rep = rt.fleet_srv.list_files(a, nid, .{
            .path = req.path,
            .max_entries = req.max_entries,
            .max_depth = req.max_depth,
            .include_hidden = req.include_hidden,
        }) catch |err| switch (err) {
            error.NodeUpgradeRequired => return err_json(rt.gpa, .unavailable, "node does not support list_files; upgrade protectorate-node"),
            else => return map_fleet_err(rt.gpa, err),
        };
        const entries = try a.alloc(schema.NodeFileEntry, rep.entries.len);
        for (rep.entries, 0..) |e, i| {
            entries[i] = .{
                .path = e.path,
                .kind = e.kind,
                .size = e.size,
            };
        }
        return ok_json(rt.gpa, schema.NodeFileList{
            .node_id = nid,
            .root = rep.root,
            .entries = entries,
            .truncated = rep.truncated,
        });
    } else if (std.mem.eql(u8, method, "GetDoctor")) {
        var rep = try doctor.run_checks(a, rt.io, rt.env.get("HOME"));
        const hs = try a.alloc(schema.DoctorHarness, rep.harnesses.len);
        @memcpy(hs, rep.harnesses);
        var probs: std.ArrayList([]const u8) = .empty;
        try probs.appendSlice(a, rep.problems);
        const qs = rt.copy_cached_quotas(a) catch &.{};
        for (qs) |q| {
            if (q.reading != .@"error") continue;
            const hname: []const u8 = switch (q.subscription) {
                .claude => "claude",
                .codex => "codex",
                .grok => "grok",
                .antigravity => "antigravity",
                else => continue,
            };
            const note = if (q.note.len > 0) q.note else "quota/login error";
            for (hs) |*h| {
                if (!std.mem.eql(u8, h.name, hname)) continue;
                h.eligible = false;
                const reasons = try a.alloc([]const u8, h.reasons.len + 1);
                @memcpy(reasons[0..h.reasons.len], h.reasons);
                reasons[h.reasons.len] = note;
                h.reasons = reasons;
                try probs.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ h.name, note }));
            }
        }
        rep.harnesses = hs;
        const capped = rt.history.capped_summary(a) catch &.{};
        try probs.appendSlice(a, capped);
        if (rt.hub_home.config.sleeve_devices.len > 0) {
            var devs: std.ArrayList([]const u8) = .empty;
            for (rt.hub_home.config.sleeve_devices) |dp| {
                if (runtime.Runtime.stat_device_inode(rt.io, dp)) |ino| {
                    try devs.append(a, try std.fmt.allocPrint(a, "{s}: present (ino {d})", .{ dp, ino }));
                } else {
                    try devs.append(a, try std.fmt.allocPrint(a, "{s}: missing", .{dp}));
                    try probs.append(a, try std.fmt.allocPrint(a, "sleeve device missing: {s}", .{dp}));
                }
            }
            rep.sleeve_devices = devs.items;
        }
        rep.problems = probs.items;
        return ok_json(rt.gpa, rep);
    } else if (std.mem.eql(u8, method, "HubPrune")) {
        const trimmed_body = std.mem.trim(u8, body, " \t\r\n");
        const req: schema.HubPruneRequest = if (trimmed_body.len == 0 or std.mem.eql(u8, trimmed_body, "{}"))
            .{}
        else
            schema.decode_arena(schema.HubPruneRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const res = rt.prune_hub(a, req) catch |err| return switch (err) {
            error.RetentionMetadataUnavailable => err_json(rt.gpa, .unavailable, "release retention metadata unavailable"),
            else => err_json(rt.gpa, .internal, @errorName(err)),
        };
        return ok_json(rt.gpa, res);
    } else if (std.mem.eql(u8, method, "UpdateHarnesses")) {
        const req = schema.decode_arena(schema.UpdateHarnessesRequest, a, body) catch schema.UpdateHarnessesRequest{};
        const progs = try rt.update_harnesses(a, req.programs);
        return ok_json(rt.gpa, schema.HarnessUpdates{ .programs = progs });
    } else if (std.mem.eql(u8, method, "UpdateHub")) {
        const req = schema.decode_arena(schema.UpdateHubRequest, a, body) catch schema.UpdateHubRequest{};
        const cur_ver = @import("../version.zig").version;
        if (req.rollback) {
            rt.release_mu.lockUncancelable(rt.io);
            const rolled = u_store.rollback(a, rt.io, rt.hub_home.releases_path);
            rt.release_mu.unlock(rt.io);
            const target = rolled catch {
                return err_json(rt.gpa, .not_found, "no previous release");
            };
            rt.record_hub_event(.hub, "hub_update", target, "rolled back release", .warn);
            return ok_json(rt.gpa, schema.HubUpdate{ .current = cur_ver, .target = target, .available = true });
        }
        if (req.version) |want_ver| {
            if (std.mem.eql(u8, want_ver, cur_ver)) {
                return ok_json(rt.gpa, schema.HubUpdate{ .current = cur_ver, .target = cur_ver, .available = false });
            }
            const activated = if (req.check) false else blk: {
                rt.release_mu.lockUncancelable(rt.io);
                defer rt.release_mu.unlock(rt.io);
                break :blk u_store.activate_staged(rt.gpa, rt.io, rt.hub_home.releases_path, want_ver) catch false;
            };
            if (activated) {
                rt.auto_prune_releases_best_effort(a);
                rt.record_hub_event(.hub, "hub_update", want_ver, "activated staged release", .info);
                return ok_json(rt.gpa, schema.HubUpdate{ .current = cur_ver, .target = want_ver, .available = true });
            }
        }
        const cfg_ch: u_ver.Channel = if (std.mem.eql(u8, rt.hub_home.config.update_channel, "dev")) .dev else .stable;
        const ch: u_ver.Channel = if (req.channel) |rc| (if (rc == .dev) .dev else .stable) else cfg_ch;
        const latest = u_store.check_latest(a, rt.io, rt.hub_home.config.update_repo, ch, cur_ver, .hub, req.version) catch |err| {
            return err_json(rt.gpa, .internal, @errorName(err));
        };
        if (latest) |rel| {
            if (!req.check) {
                try rt.set_staging_release_tag(rel.tag);
                defer rt.set_staging_release_tag(null) catch {};
                u_store.stage_release(rt.gpa, rt.io, rt.hub_home.releases_path, rel, .hub) catch |err| {
                    return err_json(rt.gpa, .internal, @errorName(err));
                };
                rt.release_mu.lockUncancelable(rt.io);
                const applied = u_store.activate_staged(rt.gpa, rt.io, rt.hub_home.releases_path, rel.tag);
                rt.release_mu.unlock(rt.io);
                const did_activate = applied catch |err| {
                    return err_json(rt.gpa, .internal, @errorName(err));
                };
                if (!did_activate) {
                    return err_json(rt.gpa, .internal, "failed to activate staged release");
                }
                u_store.cache_release_clients(rt.gpa, rt.io, rt.hub_home.clients_path, rel) catch {};
                rt.auto_prune_releases_best_effort(a);
                rt.record_hub_event(.hub, "hub_update", rel.tag, "staged hub update", .info);
            }
            return ok_json(rt.gpa, schema.HubUpdate{
                .current = cur_ver,
                .target = rel.tag,
                .available = true,
            });
        }
        return ok_json(rt.gpa, schema.HubUpdate{
            .current = cur_ver,
            .target = cur_ver,
            .available = false,
        });
    } else if (std.mem.eql(u8, method, "UpdateNodes")) {
        const req = schema.decode_arena(schema.UpdateNodesRequest, a, body) catch schema.UpdateNodesRequest{};
        const cur_ver = @import("../version.zig").version;
        if (req.cancel) |cid| {
            rt.commit(.{ .rollout_cancelled = .{ .rollout_id = cid } }) catch |err| return map_commit_err(rt.gpa, err);
            rt.record_hub_event(.node, "node_rollout", cid, "rollout cancelled", .warn);
            const updates = try rt.collect_rollout_updates(a, cid);
            return ok_json(rt.gpa, schema.NodeUpdates{
                .version = req.version orelse cur_ver,
                .nodes = updates,
                .rollout_id = cid,
            });
        }
        const res = try rt.start_and_wait_node_rollout(a, req);
        return ok_json(rt.gpa, res);
    } else if (std.mem.eql(u8, method, "AcquireLease")) {
        const req = schema.decode_arena(schema.AcquireLeaseRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const rep = rt.fleet_srv.acquire_lease(a, nid, .{
            .holder_id = req.holder_id,
            .exclusive = req.exclusive,
            .slots = if (req.slots == 0 and !req.exclusive) 1 else req.slots,
            .long_slots = req.long_slots,
            .mem_bytes = req.mem_bytes,
            .ttl_ms = if (req.ttl_ms) |t| @intCast(t) else null,
            .wait_ms = if (req.wait_ms) |w| @intCast(w) else null,
            .parent_epoch = req.parent_epoch,
        }) catch |err| return map_fleet_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.LeaseGrant{
            .ok = rep.ok,
            .node_id = nid,
            .boot_id = rep.boot_id,
            .lease_id = rep.lease_id,
            .epoch = rep.epoch,
            .parent_epoch = rep.parent_epoch,
            .deadline_ms = if (rep.deadline_ms > 0) .{ .ms = rep.deadline_ms } else null,
            .reason = rep.reason,
        });
    } else if (std.mem.eql(u8, method, "RenewLease")) {
        const req = schema.decode_arena(schema.RenewLeaseRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const rep = rt.fleet_srv.renew_lease(a, nid, .{
            .lease_id = req.lease_id,
            .epoch = req.epoch,
        }) catch |err| return map_fleet_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.LeaseGrant{
            .ok = rep.ok,
            .node_id = nid,
            .boot_id = rep.boot_id,
            .lease_id = rep.lease_id,
            .epoch = rep.epoch,
            .parent_epoch = rep.parent_epoch,
            .deadline_ms = if (rep.deadline_ms > 0) .{ .ms = rep.deadline_ms } else null,
            .reason = rep.reason,
        });
    } else if (std.mem.eql(u8, method, "ReleaseLease")) {
        const req = schema.decode_arena(schema.ReleaseLeaseRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const rep = rt.fleet_srv.release_lease(a, nid, .{
            .lease_id = req.lease_id,
            .epoch = req.epoch,
        }) catch |err| return map_fleet_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.ReleaseLeaseResult{
            .ok = rep.ok,
            .fenced = rep.fenced,
            .quarantined = rep.quarantined,
        });
    } else if (std.mem.eql(u8, method, "VerifyEpoch")) {
        const req = schema.decode_arena(schema.VerifyEpochRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const rep = rt.fleet_srv.verify_epoch(a, nid, .{
            .boot_id = req.boot_id,
            .epoch = req.epoch,
        }) catch |err| return map_fleet_err(rt.gpa, err);
        return ok_json(rt.gpa, schema.VerifyEpochResult{
            .valid = rep.valid,
            .boot_id = rep.boot_id,
            .state = if (rep.state) |st| map_lease_state(st) else null,
            .expires_in_ms = rep.expires_in_ms,
            .quarantined = rep.quarantined,
            .reason = rep.reason,
        });
    } else if (std.mem.eql(u8, method, "GetNodeAdmission")) {
        const req = schema.decode_arena(schema.NodeRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const st = rt.fleet_srv.list_leases(a, nid) catch |err| return map_fleet_err(rt.gpa, err);
        const grants = try a.alloc(schema.LeaseInfo, st.grants.len);
        for (st.grants, 0..) |g, i| {
            grants[i] = .{
                .lease_id = g.lease_id,
                .epoch = g.epoch,
                .parent_epoch = g.parent_epoch,
                .holder_id = g.holder_id,
                .job_id = g.job_id,
                .mode = if (g.mode == .exclusive) .exclusive else .shared,
                .state = map_lease_state(g.state),
                .slots = g.slots,
                .long_slots = g.long_slots,
                .mem_bytes = g.mem_bytes,
                .deadline_ms = .{ .ms = g.deadline_ms },
            };
        }
        const queue = try a.alloc(schema.TicketInfo, st.queue.len);
        for (st.queue, 0..) |t, i| {
            queue[i] = .{
                .ticket_id = t.ticket_id,
                .seq = t.seq,
                .holder_id = t.holder_id,
                .mode = if (t.mode == .exclusive) .exclusive else .shared,
                .slots = t.slots,
                .long_slots = t.long_slots,
                .mem_bytes = t.mem_bytes,
                .wait_deadline_ms = .{ .ms = t.wait_deadline_ms },
                .lease_deadline_ms = .{ .ms = t.lease_deadline_ms },
            };
        }
        return ok_json(rt.gpa, schema.NodeAdmission{
            .node_id = nid,
            .boot_id = st.boot_id,
            .next_epoch = st.next_epoch,
            .slots_total = st.slots_total,
            .slots_used = st.slots_used,
            .long_slots_total = st.long_slots_total,
            .long_slots_used = st.long_slots_used,
            .mem_margin_bytes = st.mem_margin_bytes,
            .mem_reserved_bytes = st.mem_reserved_bytes,
            .mem_avail_bytes = st.mem_avail_bytes,
            .quarantined = st.quarantined,
            .grants = grants,
            .queue = queue,
        });
    } else if (std.mem.eql(u8, method, "ClearNodeQuarantine")) {
        const req = schema.decode_arena(schema.NodeRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const nid = rt.resolve_node_id(a, req.node_id) orelse return err_json(rt.gpa, .not_found, "node not found");
        const rep = rt.fleet_srv.clear_quarantine(a, nid) catch |err| return map_fleet_err(rt.gpa, err);
        if (rep.ok and rep.quarantined == null) {
            rt.meta_mu.lockUncancelable(rt.io);
            if (rt.node_tele.getPtr(nid)) |tel| tel.quarantined = null;
            rt.meta_mu.unlock(rt.io);
        }
        return ok_json(rt.gpa, schema.ClearQuarantineResult{
            .node_id = nid,
            .cleared = rep.cleared,
            .quarantined = rep.quarantined,
            .detail = rep.detail,
        });
    } else if (std.mem.eql(u8, method, "ListPreviews")) {
        return ok_json(rt.gpa, try rt.view_previews(a));
    } else if (std.mem.eql(u8, method, "StartPreview")) {
        var req = schema.decode_arena(schema.StartPreviewRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const caller_owner: ?[]const u8 = if (principal) |p| switch (p) {
            .sleeve => |caller_sid| caller_sid,
            .extension => |ext| try std.fmt.allocPrint(a, "ext:{s}", .{ext.name}),
            .owner, .device, .envoy => null,
        } else null;
        if (principal) |p| switch (p) {
            .sleeve => |caller_sid| {
                if (req.argv.len > 0) {
                    return err_json(rt.gpa, .forbidden, "sleeves may only start static --dir previews");
                }
                req.sleeve_id = caller_sid;
                var ws_path: ?[]const u8 = null;
                rt.state_mu.lockUncancelable(rt.io);
                if (rt.core_state.sleeves.get(caller_sid)) |csl| {
                    ws_path = a.dupe(u8, csl.path) catch null;
                }
                rt.state_mu.unlock(rt.io);
                const ws = ws_path orelse return err_json(rt.gpa, .not_found, "sleeve workspace not found");
                const raw_dir = req.dir orelse return err_json(rt.gpa, .invalid, "specify --dir");
                if (raw_dir.len == 0) return err_json(rt.gpa, .invalid, "specify --dir");
                const joined_dir = if (std.fs.path.isAbsolute(raw_dir)) raw_dir else try std.fs.path.join(a, &.{ ws, raw_dir });
                const real_ws = std.Io.Dir.cwd().realPathFileAlloc(rt.io, ws, a) catch return err_json(rt.gpa, .not_found, "sleeve workspace not found");
                const real_dir = std.Io.Dir.cwd().realPathFileAlloc(rt.io, joined_dir, a) catch return err_json(rt.gpa, .not_found, "preview directory not found");
                if (!path_within(real_dir, real_ws)) {
                    return err_json(rt.gpa, .forbidden, "preview directory must be inside sleeve workspace");
                }
                req.dir = real_dir;
            },
            .extension => |ext| {
                if (req.argv.len > 0) {
                    return err_json(rt.gpa, .forbidden, "extensions may only start static --dir previews");
                }
                req.sleeve_id = caller_owner;
                const ext_dir = rt.extensions.ext_dir_path(a, ext.name) catch return err_json(rt.gpa, .not_found, "extension directory not found");
                const raw_dir = req.dir orelse return err_json(rt.gpa, .invalid, "specify --dir");
                if (raw_dir.len == 0) return err_json(rt.gpa, .invalid, "specify --dir");
                const joined_dir = if (std.fs.path.isAbsolute(raw_dir)) raw_dir else try std.fs.path.join(a, &.{ ext_dir, raw_dir });
                const real_ext_dir = std.Io.Dir.cwd().realPathFileAlloc(rt.io, ext_dir, a) catch return err_json(rt.gpa, .not_found, "extension directory not found");
                const real_dir = std.Io.Dir.cwd().realPathFileAlloc(rt.io, joined_dir, a) catch return err_json(rt.gpa, .not_found, "preview directory not found");
                if (!path_within(real_dir, real_ext_dir)) {
                    return err_json(rt.gpa, .forbidden, "preview directory must be inside extension directory");
                }
                req.dir = real_dir;
            },
            .envoy, .owner, .device => {
                if (p == .envoy and req.argv.len > 0) {
                    const summary = try std.mem.join(a, " ", req.argv);
                    if (rt.gate_d9(a, principal, .start_preview, summary)) |_| {} else |err| {
                        return map_d9_err(rt.gpa, err);
                    }
                }
                if (req.sleeve_id) |sid| {
                    if (rt.resolve_sleeve_id(a, sid)) |resolved| {
                        req.sleeve_id = resolved;
                        if (req.dir) |d| {
                            if (!std.fs.path.isAbsolute(d)) {
                                rt.state_mu.lockUncancelable(rt.io);
                                const ws = if (rt.core_state.sleeves.get(resolved)) |sl| (a.dupe(u8, sl.path) catch null) else null;
                                rt.state_mu.unlock(rt.io);
                                if (ws) |w| req.dir = try std.fs.path.join(a, &.{ w, d });
                            }
                        }
                    }
                }
            },
        };
        const res = rt.previews.start_replacing(a, rt.env, req, caller_owner) catch |err| return switch (err) {
            error.OwnershipMismatch => err_json(rt.gpa, .forbidden, if (principal != null and principal.? == .extension) "preview owned by another caller" else "preview owned by another sleeve"),
            error.InvalidName => err_json(rt.gpa, .invalid, "invalid preview name"),
            error.InvalidCsp => err_json(rt.gpa, .invalid, "invalid Content-Security-Policy header"),
            error.MissingTarget => err_json(rt.gpa, .invalid, "specify --dir or command argv"),
            error.AmbiguousTarget => err_json(rt.gpa, .invalid, "specify either --dir or command argv, not both"),
            error.DirNotFound => err_json(rt.gpa, .not_found, "preview directory not found"),
            error.InvalidPort => err_json(rt.gpa, .invalid, "invalid port (use 1024-65535)"),
            error.PortInUse => err_json(rt.gpa, .conflict, "port already in use"),
            error.NoFreePort => err_json(rt.gpa, .unavailable, "no free preview port in configured range"),
            error.TlsCertGenFailed => err_json(rt.gpa, .internal, "failed to generate TLS cert with openssl"),
            else => err_json(rt.gpa, .internal, @errorName(err)),
        };
        if (res.displaced_id) |disp_id| {
            rt.stream_hub.publish_raw(.{ .preview_removed = .{ .seq = 0, .id = disp_id } });
        }
        rt.stream_hub.publish_raw(.{ .preview = .{ .seq = 0, .preview = res.preview } });
        rt.record_hub_event(.hub, "preview", res.preview.name, res.preview.url, .info);
        return ok_json(rt.gpa, res.preview);
    } else if (std.mem.eql(u8, method, "RegisterPreview")) {
        var req = schema.decode_arena(schema.RegisterPreviewRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const caller_owner: ?[]const u8 = if (principal) |p| switch (p) {
            .sleeve => |caller_sid| caller_sid,
            .extension => |ext| try std.fmt.allocPrint(a, "ext:{s}", .{ext.name}),
            .owner, .device, .envoy => null,
        } else null;
        if (caller_owner) |co| {
            req.sleeve_id = co;
        } else if (req.sleeve_id) |sid| {
            if (rt.resolve_sleeve_id(a, sid)) |resolved| req.sleeve_id = resolved;
        }
        if (req.node_id) |nid| {
            if (rt.resolve_node_id(a, nid)) |resolved| req.node_id = resolved;
        }
        const res = rt.previews.register_replacing(a, req, caller_owner) catch |err| return switch (err) {
            error.OwnershipMismatch => err_json(rt.gpa, .forbidden, if (principal != null and principal.? == .extension) "preview owned by another caller" else "preview owned by another sleeve"),
            error.InvalidName => err_json(rt.gpa, .invalid, "invalid preview name"),
            error.InvalidCsp => err_json(rt.gpa, .invalid, "invalid Content-Security-Policy header"),
            error.InvalidUrl => err_json(rt.gpa, .invalid, "url must start with http:// or https://"),
            error.InvalidPort => err_json(rt.gpa, .invalid, "invalid port"),
            else => err_json(rt.gpa, .internal, @errorName(err)),
        };
        if (res.displaced_id) |disp_id| {
            rt.stream_hub.publish_raw(.{ .preview_removed = .{ .seq = 0, .id = disp_id } });
        }
        rt.stream_hub.publish_raw(.{ .preview = .{ .seq = 0, .preview = res.preview } });
        rt.record_hub_event(.hub, "preview", res.preview.name, res.preview.url, .info);
        return ok_json(rt.gpa, res.preview);
    } else if (std.mem.eql(u8, method, "StopPreview")) {
        const req = schema.decode_arena(schema.PreviewRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const caller_owner: ?[]const u8 = if (principal) |p| switch (p) {
            .sleeve => |caller_sid| caller_sid,
            .extension => |ext| try std.fmt.allocPrint(a, "ext:{s}", .{ext.name}),
            .owner, .device, .envoy => null,
        } else null;
        const removed_id = (rt.previews.stop(a, req.id_or_name, caller_owner) catch |err| switch (err) {
            error.OwnershipMismatch => return err_json(rt.gpa, .forbidden, if (principal != null and principal.? == .extension) "preview owned by another caller" else "preview owned by another sleeve"),
            else => return err,
        }) orelse return err_json(rt.gpa, .not_found, "preview not found");
        rt.stream_hub.publish_raw(.{ .preview_removed = .{ .seq = 0, .id = removed_id } });
        rt.record_hub_event(.hub, "preview", req.id_or_name, "stopped", .info);
        return ok_json(rt.gpa, schema.Empty{});
    } else if (std.mem.eql(u8, method, "CheckPreviews")) {
        const req = schema.decode_arena(schema.CheckPreviewsRequest, a, body) catch schema.CheckPreviewsRequest{};
        const raw = try rt.previews.check_health(a, req.name);
        const checks = try a.alloc(schema.PreviewHealth, raw.len);
        for (raw, checks) |r, *c| {
            c.* = .{
                .name = r.name,
                .url = r.url,
                .kind = r.kind,
                .alive = r.alive,
                .http_status = if (r.http_status) |st| @as(u32, st) else null,
                .latency_ms = r.latency_ms,
                .err = r.err,
            };
        }
        return ok_json(rt.gpa, schema.PreviewHealthList{ .checks = checks });
    } else if (std.mem.eql(u8, method, "ListExtensions")) {
        const list = try rt.extensions.list(a);
        return ok_json(rt.gpa, schema.ExtensionList{ .extensions = list });
    } else if (std.mem.eql(u8, method, "InstallExtension")) {
        const req = schema.decode_arena(schema.InstallExtensionRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        var staged = rt.extensions.stage_and_hash(req.name, req.source_dir) catch |err| return map_ext_err(rt.gpa, err);
        defer rt.extensions.discard_staged(&staged);
        const summary = try format_extension_approval_summary(
            a,
            staged.manifest.name,
            staged.manifest.version,
            null,
            staged.manifest.network,
            staged.manifest.scopes,
            &staged.sha256,
        );
        if (rt.gate_d9(a, principal, .install_extension, summary)) |_| {} else |err| {
            return map_d9_err(rt.gpa, err);
        }
        const installed_by: []const u8 = if (principal) |p| switch (p) {
            .envoy => "envoy",
            .owner, .device => "owner",
            .sleeve => "sleeve",
            .extension => "extension",
        } else "owner";
        var old_preview_to_stop: ?[]const u8 = null;
        var displaced_preview_id: ?[]const u8 = null;
        var conflict_stopped_id: ?[]const u8 = null;
        var old_preview_removed_id: ?[]const u8 = null;
        var old_preview_stopped_name: ?[]const u8 = null;
        var started_preview: ?schema.Preview = null;
        var info: schema.ExtensionInfo = undefined;
        {
            rt.ext_lifecycle_mu.lockUncancelable(rt.io);
            defer rt.ext_lifecycle_mu.unlock(rt.io);

            const cr = rt.extensions.commit_staged(a, &staged, installed_by, null) catch |err| return map_ext_err(rt.gpa, err);
            info = cr.info;
            const pname = try extensions_mod.preview_name_for(a, info.name);

            if (req.start_ui and info.ui_dir != null) {
                const ui_rel = info.ui_dir.?;
                const ext_dir = try rt.extensions.ext_dir_path(a, info.name);
                const ui_path = try std.fs.path.join(a, &.{ ext_dir, ui_rel });
                const note = try std.fmt.allocPrint(a, "Extension {s}@{s}", .{ info.name, info.version });
                if (rt.previews.start_replacing(a, rt.env, .{
                    .name = pname,
                    .dir = ui_path,
                    .app = true,
                    .note = note,
                }, null)) |sres| {
                    displaced_preview_id = sres.displaced_id;
                    if (rt.extensions.set_preview_name_checked(info.name, cr.generation, pname)) {
                        info.preview_name = pname;
                        started_preview = sres.preview;
                        if (cr.old_preview_name) |old_pn| {
                            if (!std.mem.eql(u8, old_pn, pname)) {
                                old_preview_to_stop = old_pn;
                            }
                        }
                    } else |err| {
                        std.log.warn("extension '{s}' failed to persist preview_name: {s}", .{ info.name, @errorName(err) });
                        conflict_stopped_id = rt.previews.stop(a, sres.preview.id, null) catch null;
                        if (cr.old_preview_name) |old_pn| {
                            if (!std.mem.eql(u8, old_pn, pname)) {
                                old_preview_to_stop = old_pn;
                            }
                        }
                    }
                } else |err| {
                    std.log.warn("extension '{s}' UI preview failed to start: {s}", .{ info.name, @errorName(err) });
                    if (cr.old_preview_name) |old_pn| {
                        old_preview_to_stop = old_pn;
                    }
                }
            } else {
                if (cr.old_preview_name) |old_pn| {
                    old_preview_to_stop = old_pn;
                }
            }

            if (old_preview_to_stop) |old_pn| {
                old_preview_removed_id = rt.previews.stop(a, old_pn, null) catch null;
                old_preview_stopped_name = old_pn;
            }
        }
        if (displaced_preview_id) |disp_id| {
            rt.stream_hub.publish_raw(.{ .preview_removed = .{ .seq = 0, .id = disp_id } });
        }
        if (conflict_stopped_id) |stop_id| {
            rt.stream_hub.publish_raw(.{ .preview_removed = .{ .seq = 0, .id = stop_id } });
        }
        if (old_preview_removed_id) |removed_id| {
            rt.stream_hub.publish_raw(.{ .preview_removed = .{ .seq = 0, .id = removed_id } });
            if (old_preview_stopped_name) |old_pn| {
                rt.record_hub_event(.hub, "preview", old_pn, "stopped", .info);
            }
        }
        if (started_preview) |prev| {
            rt.stream_hub.publish_raw(.{ .preview = .{ .seq = 0, .preview = prev } });
            rt.record_hub_event(.hub, "preview", prev.name, prev.url, .info);
        }
        rt.record_hub_event(.hub, "extension", info.name, summary, .info);
        return ok_json(rt.gpa, info);
    } else if (std.mem.eql(u8, method, "RemoveExtension")) {
        const req = schema.decode_arena(schema.ExtensionRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const snap = (rt.extensions.get_snapshot(a, req.name) catch |err| return map_ext_err(rt.gpa, err)) orelse
            return err_json(rt.gpa, .not_found, "extension not found");
        const summary = try format_extension_approval_summary(
            a,
            snap.name,
            snap.version,
            snap.generation,
            snap.network,
            snap.scopes,
            &snap.sha256,
        );
        if (rt.gate_d9(a, principal, .remove_extension, summary)) |_| {} else |err| {
            return map_d9_err(rt.gpa, err);
        }
        var stopped_preview_id: ?[]const u8 = null;
        var stopped_preview_name: ?[]const u8 = null;
        {
            rt.ext_lifecycle_mu.lockUncancelable(rt.io);
            defer rt.ext_lifecycle_mu.unlock(rt.io);
            const rem = rt.extensions.remove_checked(a, req.name, snap.sha256, snap.generation) catch |err| return map_ext_err(rt.gpa, err);
            if (!rem.found) return err_json(rt.gpa, .not_found, "extension not found");
            if (rem.preview_name) |pn| {
                stopped_preview_id = rt.previews.stop(a, pn, null) catch null;
                stopped_preview_name = pn;
            }
        }
        if (stopped_preview_id) |removed_id| {
            rt.stream_hub.publish_raw(.{ .preview_removed = .{ .seq = 0, .id = removed_id } });
            if (stopped_preview_name) |pn| {
                rt.record_hub_event(.hub, "preview", pn, "stopped", .info);
            }
        }
        rt.record_hub_event(.hub, "extension", req.name, "removed", .info);
        return ok_json(rt.gpa, schema.Empty{});
    } else if (std.mem.eql(u8, method, "RunExtension")) {
        const req = schema.decode_arena(schema.RunExtensionRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const caller_is_sleeve = principal != null and principal.? == .sleeve;
        const hub_url = try rt.hub_loopback_url(a);
        const res = rt.extensions.run(a, rt.env, req.name, req.input, caller_is_sleeve, hub_url, &rt.hub_home) catch |err| return map_ext_err(rt.gpa, err);
        return ok_json(rt.gpa, res);
    } else if (std.mem.eql(u8, method, "ListDevices")) {
        const devs = try rt.hub_home.list_devices(a);
        return ok_json(rt.gpa, schema.DeviceList{ .devices = devs });
    } else if (std.mem.eql(u8, method, "AddDevice")) {
        const req = schema.decode_arena(schema.AddDeviceRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const now = std.Io.Clock.real.now(rt.io).toMilliseconds();
        const pc = try rt.hub_home.create_pairing(a, req.name, now);
        return ok_json(rt.gpa, pc);
    } else if (std.mem.eql(u8, method, "PairDevice")) {
        const req = schema.decode_arena(schema.PairDeviceRequest, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        const now = std.Io.Clock.real.now(rt.io).toMilliseconds();
        const paired = (rt.hub_home.claim_pairing(a, req.code, now) catch |err| switch (err) {
            error.RateLimited => return err_json(rt.gpa, .unavailable, "too many failed pairing attempts; retry later"),
            else => return err,
        }) orelse {
            return err_json(rt.gpa, .unauthenticated, "invalid or expired pairing code");
        };
        return ok_json(rt.gpa, paired);
    } else if (std.mem.eql(u8, method, "RevokeDevice")) {
        const req = schema.decode_arena(schema.DeviceRef, a, body) catch return err_json(rt.gpa, .invalid, "bad request");
        _ = try rt.hub_home.revoke_device(req.device_id);
        return ok_json(rt.gpa, schema.Empty{});
    }

    return err_json(rt.gpa, .not_found, "unhandled method");
}

fn find_method_scope(name: []const u8) ?schema.Scope {
    inline for (schema.methods) |m| {
        if (std.mem.eql(u8, m.name, name)) return m.scope;
    }
    return null;
}

fn map_commit_err(gpa: std.mem.Allocator, err: anyerror) !DispatchResult {
    return switch (err) {
        error.NotFound => err_json(gpa, .not_found, @errorName(err)),
        error.DuplicateId, error.WorkspaceConflict, error.InvalidState, error.Conflict => err_json(gpa, .conflict, @errorName(err)),
        else => err_json(gpa, .invalid, @errorName(err)),
    };
}

fn map_d9_err(gpa: std.mem.Allocator, err: anyerror) !DispatchResult {
    return switch (err) {
        error.ApprovalDenied => err_json(gpa, .forbidden, "owner denied D9 action"),
        error.ApprovalTimeout => err_json(gpa, .unavailable, "timed out waiting for D9 owner approval"),
        else => err_json(gpa, .internal, @errorName(err)),
    };
}

fn format_extension_approval_summary(
    arena: std.mem.Allocator,
    name: []const u8,
    ext_version: []const u8,
    generation: ?u64,
    network: bool,
    scopes: []const []const u8,
    sha256: *const [64]u8,
) ![]u8 {
    const net_str: []const u8 = if (network) "true" else "false";
    const scopes_str: []const u8 = if (scopes.len > 0)
        try std.mem.join(arena, ",", scopes)
    else
        "none";
    if (generation) |gen| {
        return std.fmt.allocPrint(
            arena,
            "{s}@{s} gen:{d} net={s} scopes={s} sha256:{s}",
            .{ name, ext_version, gen, net_str, scopes_str, sha256 },
        );
    }
    return std.fmt.allocPrint(
        arena,
        "{s}@{s} net={s} scopes={s} sha256:{s}",
        .{ name, ext_version, net_str, scopes_str, sha256 },
    );
}

fn map_ext_err(gpa: std.mem.Allocator, err: anyerror) !DispatchResult {
    return switch (err) {
        error.InvalidName,
        error.InvalidManifest,
        error.InvalidScope,
        error.ScopesRequireNetwork,
        error.ManifestTooLarge,
        error.InvalidFileName,
        error.InvalidDigest,
        error.InvalidSourceDir,
        error.InvalidInput,
        error.EntryNotExecutable,
        error.SymlinkNotAllowed,
        error.UnsupportedFileType,
        error.ManifestNameMismatch,
        error.InputTooLarge,
        error.TooManyFiles,
        error.TooManyEntries,
        error.ExtensionTooLarge,
        error.FileTooBig,
        error.PathTooDeep,
        => err_json(gpa, .invalid, @errorName(err)),
        error.SourceDirNotFound,
        error.NotFound,
        error.EntryNotFound,
        error.UiDirNotFound,
        => err_json(gpa, .not_found, @errorName(err)),
        error.Forbidden => err_json(gpa, .forbidden, "extension does not allow sleeve callers"),
        error.DigestMismatch => err_json(gpa, .conflict, "extension digest mismatch"),
        error.Conflict => err_json(gpa, .conflict, "extension changed concurrently"),
        error.SandboxUnavailable => err_json(gpa, .unavailable, "sandbox unavailable for extension execution"),
        error.CallbackUnavailable => err_json(gpa, .unavailable, "hub loopback callback URL unavailable"),
        error.TooManyConcurrentRuns => err_json(gpa, .unavailable, "too many concurrent extension runs"),
        error.OutputTooLarge => err_json(gpa, .internal, "extension output exceeded limit"),
        error.InvalidOutput => err_json(gpa, .internal, "extension returned invalid output"),
        error.RegistryTooLarge => err_json(gpa, .internal, "extension registry exceeded size limit"),
        error.FenceFailed => err_json(gpa, .internal, "extension process tree failed to terminate"),
        error.GenerationOverflow => err_json(gpa, .internal, "extension generation counter exhausted"),
        error.PipeSetupFailed => err_json(gpa, .internal, "extension pipe setup failed"),
        else => err_json(gpa, .internal, @errorName(err)),
    };
}

fn map_pty_err(gpa: std.mem.Allocator, err: anyerror) !DispatchResult {
    return switch (err) {
        error.PtyUnsupported => err_json(gpa, .unavailable, "PTY takeover is not supported on this platform"),
        error.TooManyTerminals => err_json(gpa, .unavailable, "too many active terminal sessions"),
        error.ShuttingDown => err_json(gpa, .unavailable, "hub is shutting down"),
        error.NotFound => err_json(gpa, .not_found, "terminal or sleeve not found"),
        error.InvalidState => err_json(gpa, .conflict, "sleeve is removed"),
        error.TerminalExited => err_json(gpa, .conflict, "terminal process has exited"),
        error.Conflict => err_json(gpa, .conflict, "terminal operation already in progress"),
        error.DriverStopTimeout => err_json(gpa, .conflict, "timed out waiting for managed driver to stop"),
        error.PtySpawnFailed => err_json(gpa, .internal, "failed to launch terminal process"),
        error.InvalidData,
        error.WriteTooLarge,
        error.InvalidSleeveId,
        error.EmptyArgv,
        error.InvalidGuardExe,
        => err_json(gpa, .invalid, @errorName(err)),
        error.WriteTimeout => err_json(gpa, .timeout, "terminal write timed out"),
        else => err_json(gpa, .internal, @errorName(err)),
    };
}

fn map_fleet_err(gpa: std.mem.Allocator, err: anyerror) !DispatchResult {
    return switch (err) {
        error.NodeOffline => err_json(gpa, .unavailable, "node is offline"),
        error.Busy, error.RemoteBusy => err_json(gpa, .unavailable, "node or fleet is busy"),
        error.RemoteNotFound => err_json(gpa, .not_found, "resource not found on node"),
        error.RemoteInvalid => err_json(gpa, .invalid, "node rejected invalid request"),
        error.RemoteDenied => err_json(gpa, .forbidden, "node denied request"),
        error.RemoteInternal => err_json(gpa, .internal, "node internal error"),
        error.RemoteError => err_json(gpa, .invalid, "node rejected request"),
        error.FileNotFound => err_json(gpa, .not_found, "local file not found"),
        error.StreamTooLong => err_json(gpa, .invalid, "file exceeds maximum push size"),
        else => err_json(gpa, .internal, @errorName(err)),
    };
}

fn map_lease_state(st: msg.LeaseState) schema.LeaseState {
    return switch (st) {
        .active => .active,
        .collecting => .collecting,
        .fencing => .fencing,
    };
}

fn extract_envoy_reply(arena: std.mem.Allocator, rt: *runtime.Runtime, request_id: ?[]const u8) []const u8 {
    return rt.transcripts.extract_reply(arena, "envoy", request_id) catch "";
}

fn parse_registration(reg: []const u8) ?struct { name: []const u8, hex: [64]u8 } {
    const tr = std.mem.trim(u8, reg, " \t\r\n");
    if (std.mem.findScalar(u8, tr, ':')) |colon| {
        const nm = tr[0..colon];
        const k = tr[colon + 1 ..];
        if (nm.len > 0 and k.len == 64) {
            var h: [64]u8 = undefined;
            @memcpy(&h, k);
            return .{ .name = nm, .hex = h };
        }
    }
    if (tr.len == 64) {
        var h: [64]u8 = undefined;
        @memcpy(&h, tr);
        return .{ .name = tr[0..12], .hex = h };
    }
    return null;
}

fn hex32(bytes: [32]u8) [64]u8 {
    const chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = chars[b >> 4];
        out[i * 2 + 1] = chars[b & 0x0f];
    }
    return out;
}

fn map_ext_harness(h: h_ext.Harness) schema.Harness {
    return switch (h) {
        .claude => .claude,
        .codex => .codex,
        .grok => .grok,
        .pi_vendor => .pi_vendor,
        .pi_local => .pi_local,
        .antigravity => .antigravity,
    };
}

fn map_ext_role(r: h_ext.Role) schema.HistoryRole {
    return switch (r) {
        .user => .user,
        .assistant => .assistant,
        .tool_call => .tool_call,
        .tool_error => .tool_error,
        .compaction => .compaction,
    };
}
