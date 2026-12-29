const std = @import("std");
const tiger = @import("../tiger.zig");
const version = @import("../version.zig");
const json_util = @import("../json_util.zig");
const client = @import("client.zig");

pub const RunOpts = struct {
    url: ?[]const u8 = null,
    token: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
    home: ?[]const u8 = null,
    as_name: ?[]const u8 = null,
    envoy_mode: bool = false,
};

const ToolDef = struct {
    name: []const u8,
    method: []const u8,
    desc: []const u8,
    required: []const []const u8 = &.{},
    props_json: []const u8,
};

const tools = [_]ToolDef{
    .{ .name = "status", .method = "GetHubInfo", .desc = "Get hub info and runtime status", .props_json = "{}" },
    .{
        .name = "hub_prune",
        .method = "HubPrune",
        .desc = "Prune old staged releases, client bundles, and stale run directories, and optionally compact history segments",
        .props_json = "{\"dry_run\":{\"type\":\"boolean\"},\"compact_history\":{\"type\":\"boolean\"}}",
    },
    .{ .name = "get_state", .method = "GetState", .desc = "Get full hub snapshot state", .props_json = "{}" },
    .{ .name = "list_sleeves", .method = "ListSleeves", .desc = "List active and stopped sleeves", .props_json = "{}" },
    .{
        .name = "spawn_sleeve",
        .method = "SpawnSleeve",
        .desc = "Create and start a sleeve in a workspace",
        .required = &.{"name"},
        .props_json = "{\"name\":{\"type\":\"string\"},\"harness\":{\"type\":\"string\"},\"auto_select\":{\"type\":\"boolean\"},\"path\":{\"type\":\"string\"},\"new_path\":{\"type\":\"string\"},\"parent_id\":{\"type\":\"string\"},\"view\":{\"enum\":[\"worktree\",\"readonly\"]},\"model\":{\"type\":\"string\"},\"provider\":{\"type\":\"string\"},\"effort\":{\"type\":\"string\"},\"resleeve_to\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"task_size\":{\"enum\":[\"small\",\"medium\",\"large\"]},\"message\":{\"type\":\"string\"},\"budget\":{\"type\":\"integer\"},\"until_done\":{\"type\":\"integer\"},\"extra_args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}",
    },
    .{
        .name = "send_message",
        .method = "SendMessage",
        .desc = "Send a message to a sleeve",
        .required = &.{ "sleeve_id", "text" },
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"text\":{\"type\":\"string\"},\"delivery\":{\"enum\":[\"queue\",\"steer\"]},\"supersede\":{\"type\":\"boolean\"},\"until_done\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "stop_sleeve",
        .method = "StopSleeve",
        .desc = "Stop a running sleeve",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"}}",
    },
    .{
        .name = "start_sleeve",
        .method = "StartSleeve",
        .desc = "Start a stopped or parked sleeve",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"target\":{\"type\":\"string\"},\"model\":{\"type\":\"string\"},\"provider\":{\"type\":\"string\"},\"effort\":{\"type\":\"string\"},\"until_done\":{\"type\":\"integer\"},\"extra_args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}",
    },
    .{
        .name = "resleeve",
        .method = "Resleeve",
        .desc = "Move a sleeve to another harness, model, or effort",
        .required = &.{ "sleeve_id", "target" },
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"target\":{\"type\":\"string\"},\"model\":{\"type\":\"string\"},\"provider\":{\"type\":\"string\"},\"effort\":{\"type\":\"string\"}}",
    },
    .{
        .name = "remove_sleeve",
        .method = "RemoveSleeve",
        .desc = "Remove a sleeve and its managed worktree",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"}}",
    },
    .{
        .name = "interrupt_sleeve",
        .method = "Interrupt",
        .desc = "Interrupt a sleeve's currently running turn",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"withdraw_queued\":{\"type\":\"boolean\"}}",
    },
    .{
        .name = "get_inbox",
        .method = "GetInbox",
        .desc = "Inspect queued messages in a sleeve's inbox",
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"}}",
    },
    .{
        .name = "sleeve_inbox_drop",
        .method = "DropQueued",
        .desc = "Drop all queued messages from a sleeve's inbox and return them",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"}}",
    },
    .{
        .name = "sleeve_inbox_mode",
        .method = "SetInboxPolicy",
        .desc = "Set a sleeve's inbox policy mode (open or replies)",
        .required = &.{ "sleeve_id", "mode" },
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"mode\":{\"enum\":[\"open\",\"replies\"]}}",
    },
    .{
        .name = "list_models",
        .method = "ListModels",
        .desc = "List available models and effort levels per harness",
        .props_json = "{\"harness\":{\"type\":\"string\"}}",
    },
    .{
        .name = "get_transcript",
        .method = "GetTranscript",
        .desc = "Read sleeve transcript entries",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"from_seq\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "sleeve_diff",
        .method = "GetSleeveDiff",
        .desc = "Inspect git status, recent commits, diff stat, and diff for a sleeve workspace",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"stat_only\":{\"type\":\"boolean\"},\"base_ref\":{\"type\":\"string\"}}",
    },
    .{
        .name = "wait_sleeve",
        .method = "Wait",
        .desc = "Wait for sleeve activity condition",
        .required = &.{"until"},
        .props_json = "{\"sleeve_ids\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"until\":{\"type\":\"string\"},\"timeout_ms\":{\"type\":\"integer\"}}",
    },
    .{ .name = "list_nodes", .method = "ListNodes", .desc = "List enrolled fleet nodes", .props_json = "{}" },
    .{
        .name = "run_job",
        .method = "RunJob",
        .desc = "Submit a job to a fleet node",
        .required = &.{ "target", "argv" },
        .props_json = "{\"target\":{\"type\":\"object\"},\"argv\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"cwd\":{\"type\":\"string\"},\"artifacts\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"even_if_present\":{\"type\":\"boolean\"},\"exclusive\":{\"type\":\"boolean\"},\"slots\":{\"type\":\"integer\"},\"long_slots\":{\"type\":\"integer\"},\"mem_bytes\":{\"type\":\"integer\"},\"parent_epoch\":{\"type\":\"integer\"},\"lease_ttl_ms\":{\"type\":\"integer\"},\"wait_ms\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "get_job",
        .method = "GetJob",
        .desc = "Inspect job state and artifacts",
        .required = &.{"job_id"},
        .props_json = "{\"job_id\":{\"type\":\"string\"}}",
    },
    .{
        .name = "get_job_log",
        .method = "GetJobLog",
        .desc = "Read stdout/stderr log for a job",
        .required = &.{"job_id"},
        .props_json = "{\"job_id\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "cancel_job",
        .method = "CancelJob",
        .desc = "Cancel a running or queued job",
        .required = &.{"job_id"},
        .props_json = "{\"job_id\":{\"type\":\"string\"}}",
    },
    .{
        .name = "node_admission",
        .method = "GetNodeAdmission",
        .desc = "Inspect a node's admission capacity, active leases, wait queue, and quarantine state",
        .required = &.{"node_id"},
        .props_json = "{\"node_id\":{\"type\":\"string\"}}",
    },
    .{
        .name = "node_push",
        .method = "PushNodeFile",
        .desc = "Push a local file to a fleet node and return its size and SHA-256",
        .required = &.{ "node_id", "local_path", "remote_path" },
        .props_json = "{\"node_id\":{\"type\":\"string\"},\"local_path\":{\"type\":\"string\"},\"remote_path\":{\"type\":\"string\"},\"executable\":{\"type\":\"boolean\"}}",
    },
    .{
        .name = "node_files",
        .method = "ListNodeFiles",
        .desc = "List files on a fleet node honoring .gitignore",
        .required = &.{"node_id"},
        .props_json = "{\"node_id\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"max_entries\":{\"type\":\"integer\"},\"max_depth\":{\"type\":\"integer\"},\"include_hidden\":{\"type\":\"boolean\"}}",
    },
    .{
        .name = "acquire_lease",
        .method = "AcquireLease",
        .desc = "Acquire a shared or exclusive admission lease on a node",
        .required = &.{"node_id"},
        .props_json = "{\"node_id\":{\"type\":\"string\"},\"holder_id\":{\"type\":\"string\"},\"exclusive\":{\"type\":\"boolean\"},\"slots\":{\"type\":\"integer\"},\"long_slots\":{\"type\":\"integer\"},\"mem_bytes\":{\"type\":\"integer\"},\"ttl_ms\":{\"type\":\"integer\"},\"wait_ms\":{\"type\":\"integer\"},\"parent_epoch\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "release_lease",
        .method = "ReleaseLease",
        .desc = "Release and fence an active admission lease",
        .required = &.{ "node_id", "lease_id", "epoch" },
        .props_json = "{\"node_id\":{\"type\":\"string\"},\"lease_id\":{\"type\":\"string\"},\"epoch\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "verify_epoch",
        .method = "VerifyEpoch",
        .desc = "Verify whether a boot_id + epoch fencing token is still valid on a node",
        .required = &.{ "node_id", "boot_id", "epoch" },
        .props_json = "{\"node_id\":{\"type\":\"string\"},\"boot_id\":{\"type\":\"string\"},\"epoch\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "search_history",
        .method = "SearchHistory",
        .desc = "BM25 search across hub and harness transcripts",
        .required = &.{"query"},
        .props_json = "{\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "read_history",
        .method = "ReadHistory",
        .desc = "Read full history documents or session turns",
        .props_json = "{\"doc_id\":{\"type\":\"integer\"},\"session\":{\"type\":\"string\"},\"from_turn\":{\"type\":\"integer\"},\"to_turn\":{\"type\":\"integer\"},\"after_doc\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "history_rebuild",
        .method = "RebuildHistory",
        .desc = "Rebuild and compact the history search index from source logs",
        .props_json = "{}",
    },
    .{ .name = "preview_list", .method = "ListPreviews", .desc = "List managed previews and discovered listening ports", .props_json = "{}" },
    .{
        .name = "preview_start",
        .method = "StartPreview",
        .desc = "Start a managed static directory or command LAN preview",
        .required = &.{"name"},
        .props_json = "{\"name\":{\"type\":\"string\"},\"dir\":{\"type\":\"string\"},\"argv\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"cwd\":{\"type\":\"string\"},\"port\":{\"type\":\"integer\"},\"https\":{\"type\":\"boolean\"},\"coop\":{\"type\":\"boolean\"},\"app\":{\"type\":\"boolean\"},\"csp\":{\"type\":\"string\"},\"sleeve_id\":{\"type\":\"string\"},\"note\":{\"type\":\"string\"}}",
    },
    .{
        .name = "preview_register",
        .method = "RegisterPreview",
        .desc = "Register an externally served preview URL",
        .required = &.{"name"},
        .props_json = "{\"name\":{\"type\":\"string\"},\"url\":{\"type\":\"string\"},\"host\":{\"type\":\"string\"},\"port\":{\"type\":\"integer\"},\"https\":{\"type\":\"boolean\"},\"app\":{\"type\":\"boolean\"},\"csp\":{\"type\":\"string\"},\"sleeve_id\":{\"type\":\"string\"},\"node_id\":{\"type\":\"string\"},\"note\":{\"type\":\"string\"}}",
    },
    .{
        .name = "preview_stop",
        .method = "StopPreview",
        .desc = "Stop or unregister a preview by name or id",
        .required = &.{"id_or_name"},
        .props_json = "{\"id_or_name\":{\"type\":\"string\"}}",
    },
    .{
        .name = "preview_check",
        .method = "CheckPreviews",
        .desc = "Check HTTP health and latency of managed/registered previews",
        .props_json = "{\"name\":{\"type\":\"string\"}}",
    },
    .{ .name = "ext_list", .method = "ListExtensions", .desc = "List installed dynamic extensions", .props_json = "{}" },
    .{
        .name = "ext_install",
        .method = "InstallExtension",
        .desc = "Install a dynamic extension from a directory containing manifest.json",
        .required = &.{ "name", "source_dir" },
        .props_json = "{\"name\":{\"type\":\"string\"},\"source_dir\":{\"type\":\"string\"},\"start_ui\":{\"type\":\"boolean\"}}",
    },
    .{
        .name = "ext_rm",
        .method = "RemoveExtension",
        .desc = "Remove an installed dynamic extension and stop its UI preview if active",
        .required = &.{"name"},
        .props_json = "{\"name\":{\"type\":\"string\"}}",
    },
    .{
        .name = "ext_run",
        .method = "RunExtension",
        .desc = "Run an installed dynamic extension with optional JSON input",
        .required = &.{"name"},
        .props_json = "{\"name\":{\"type\":\"string\"},\"input\":{\"description\":\"JSON input value\"}}",
    },
    .{ .name = "list_quotas", .method = "ListQuotas", .desc = "List cached harness subscription quotas", .props_json = "{}" },
    .{
        .name = "git_push",
        .method = "GitPush",
        .desc = "Push a sleeve git branch",
        .required = &.{"sleeve_id"},
        .props_json = "{\"sleeve_id\":{\"type\":\"string\"},\"remote\":{\"type\":\"string\"},\"branch\":{\"type\":\"string\"}}",
    },
    .{ .name = "doctor", .method = "GetDoctor", .desc = "Run host readiness diagnostics", .props_json = "{}" },
    .{
        .name = "envoy_send",
        .method = "EnvoySend",
        .desc = "Send a message to Envoy, returning request_id for envoy_wait",
        .required = &.{"text"},
        .props_json = "{\"text\":{\"type\":\"string\"},\"agent\":{\"type\":\"string\"}}",
    },
    .{
        .name = "envoy_wait",
        .method = "EnvoyWait",
        .desc = "Wait for Envoy's reply to a message",
        .props_json = "{\"request_id\":{\"type\":\"string\"},\"timeout_secs\":{\"type\":\"integer\"},\"timeout_ms\":{\"type\":\"integer\"}}",
    },
    .{
        .name = "envoy_read",
        .method = "EnvoyRead",
        .desc = "Read Envoy's transcript entries after a seq",
        .props_json = "{\"after_seq\":{\"type\":\"integer\"},\"from_seq\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}}",
    },
};

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: RunOpts,
) !u8 {
    var cl = try client.Client.resolve_opts(gpa, io, env, .{
        .url = opts.url,
        .token = opts.token,
        .token_file = opts.token_file,
        .home = opts.home,
        .prefer_envoy_token = opts.envoy_mode,
    });
    defer cl.deinit();

    var agent_label: ?[]u8 = if (opts.as_name) |a| try gpa.dupe(u8, a) else null;
    defer if (agent_label) |al| gpa.free(al);

    var in_buf: [16 * 1024]u8 = undefined;
    var in_r = std.Io.File.stdin().reader(io, &in_buf);
    var out_buf: [16 * 1024]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(io, &out_buf);

    var line_aw: std.Io.Writer.Allocating = .init(gpa);
    defer line_aw.deinit();

    var arena_st = std.heap.ArenaAllocator.init(gpa);
    defer arena_st.deinit();

    while (true) {
        line_aw.clearRetainingCapacity();
        _ = in_r.interface.streamDelimiterLimit(&line_aw.writer, '\n', .limited(4 << 20)) catch break;
        const at_eof = blk: {
            const b = in_r.interface.peekByte() catch |err| switch (err) {
                error.EndOfStream => break :blk true,
                else => break,
            };
            if (b == '\n') in_r.interface.toss(1);
            break :blk false;
        };
        const raw = std.mem.trim(u8, line_aw.written(), " \t\r");
        if (raw.len > 0) {
            _ = arena_st.reset(.retain_capacity);
            const a = arena_st.allocator();
            if (handle_line(gpa, a, &cl, &agent_label, raw)) |resp_opt| {
                if (resp_opt) |resp| {
                    try out_w.interface.writeAll(resp);
                    try out_w.interface.writeByte('\n');
                    try out_w.interface.flush();
                }
            } else |err| {
                if (extract_id_json(a, raw)) |id_json| {
                    if (jsonrpc_err_raw_id(a, id_json, -32603, @errorName(err))) |err_resp| {
                        try out_w.interface.writeAll(err_resp);
                        try out_w.interface.writeByte('\n');
                        try out_w.interface.flush();
                    } else |_| {}
                }
            }
        }
        if (at_eof) break;
    }
    return 0;
}

fn handle_line(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    cl: *const client.Client,
    agent_label: *?[]u8,
    line: []const u8,
) !?[]const u8 {
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
        return try jsonrpc_err(arena, .null, -32700, "parse error");
    };
    if (val != .object) return null;

    const id_val = val.object.get("id");
    const method = json_util.value_str(val, "method") orelse return null;

    if (id_val == null or id_val.? == .null) {
        return null;
    }
    const id_json = try std.json.Stringify.valueAlloc(arena, id_val.?, .{});

    if (std.mem.eql(u8, method, "initialize")) {
        if (agent_label.* == null) {
            if (json_util.value_get(val, "params")) |p| {
                if (json_util.value_get(p, "clientInfo")) |ci| {
                    if (json_util.value_str(ci, "name")) |cname| {
                        if (cname.len > 0) agent_label.* = gpa.dupe(u8, cname) catch null;
                    }
                }
            }
        }
        return try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":\"protectorate-envoy\",\"version\":\"{s}\"}}}}}}",
            .{ id_json, version.version },
        );
    }
    if (std.mem.eql(u8, method, "ping")) {
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_json});
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":[", .{id_json});
        for (tools, 0..) |t, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try std.json.Stringify.encodeJsonString(t.name, .{}, w);
            try w.writeAll(",\"description\":");
            try std.json.Stringify.encodeJsonString(t.desc, .{}, w);
            try w.writeAll(",\"inputSchema\":{\"type\":\"object\",\"properties\":");
            try w.writeAll(t.props_json);
            if (t.required.len > 0) {
                try w.writeAll(",\"required\":[");
                for (t.required, 0..) |req_k, ri| {
                    if (ri > 0) try w.writeByte(',');
                    try std.json.Stringify.encodeJsonString(req_k, .{}, w);
                }
                try w.writeByte(']');
            }
            try w.writeAll("}}");
        }
        try w.writeAll("]}}");
        return aw.written();
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const params = json_util.value_get(val, "params") orelse .null;
        const tool_name = json_util.value_str(params, "name") orelse {
            return try jsonrpc_err(arena, id_val.?, -32602, "missing tool name");
        };
        const args_val = json_util.value_get(params, "arguments");
        var args_json = if (args_val) |av| try std.json.Stringify.valueAlloc(arena, av, .{}) else "{}";

        var found: ?ToolDef = null;
        for (tools) |t| {
            if (std.mem.eql(u8, t.name, tool_name)) {
                found = t;
                break;
            }
        }
        const td = found orelse return try jsonrpc_err(arena, id_val.?, -32601, "unknown tool");

        if (std.mem.eql(u8, td.name, "envoy_send") and args_val != null and args_val.? == .object) {
            if (args_val.?.object.get("agent") == null) {
                if (agent_label.*) |al| {
                    const txt = json_util.value_str(args_val.?, "text") orelse "";
                    args_json = try std.json.Stringify.valueAlloc(arena, .{ .text = txt, .agent = al }, .{});
                }
            }
        } else if (std.mem.eql(u8, td.name, "envoy_wait") and args_val != null and args_val.? == .object) {
            if (args_val.?.object.get("timeout_ms") == null) {
                if (args_val.?.object.get("timeout_secs")) |ts| {
                    const secs: i64 = if (ts == .integer) ts.integer else 60;
                    const ms: i64 = @min(@as(i64, 60_000), @max(@as(i64, 1_000), secs * 1000));
                    args_json = try std.json.Stringify.valueAlloc(arena, .{
                        .request_id = json_util.value_str(args_val.?, "request_id"),
                        .timeout_ms = ms,
                    }, .{});
                }
            }
        } else if (std.mem.eql(u8, td.name, "envoy_read") and args_val != null and args_val.? == .object) {
            if (args_val.?.object.get("from_seq") == null) {
                if (args_val.?.object.get("after_seq")) |as| {
                    const raw_seq: i64 = if (as == .integer) as.integer else -1;
                    const fseq: u64 = if (raw_seq >= 0) @as(u64, @intCast(raw_seq)) +| 1 else 0;
                    const lim: ?i64 = if (args_val.?.object.get("limit")) |lv| (if (lv == .integer) lv.integer else null) else null;
                    args_json = try std.json.Stringify.valueAlloc(arena, .{
                        .from_seq = fseq,
                        .limit = lim,
                    }, .{});
                }
            }
        } else if (std.mem.eql(u8, td.name, "run_job") and args_val != null and args_val.? == .object) {
            if (args_val.?.object.get("lease_ttl_ms") == null) {
                if (args_val.?.object.get("ttl_ms")) |ttl_val| {
                    var mapped: std.json.ObjectMap = .empty;
                    var it = args_val.?.object.iterator();
                    while (it.next()) |entry| {
                        if (std.mem.eql(u8, entry.key_ptr.*, "ttl_ms")) continue;
                        try mapped.put(arena, entry.key_ptr.*, entry.value_ptr.*);
                    }
                    try mapped.put(arena, "lease_ttl_ms", ttl_val);
                    args_json = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = mapped }, .{});
                }
            }
        }

        const res = cl.call_raw(arena, td.method, args_json) catch |err| {
            return try wrap_tool_result(arena, id_json, @errorName(err), true);
        };
        var is_err = res.status >= 400;
        if (!is_err and std.mem.eql(u8, td.name, "ext_run")) {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{}) catch {
                return try wrap_tool_result(arena, id_json, res.body, true);
            };
            if (parsed != .object) {
                is_err = true;
            } else if (parsed.object.get("ok")) |ok_val| {
                is_err = (ok_val != .bool) or !ok_val.bool;
            } else {
                is_err = true;
            }
        }
        return try wrap_tool_result(arena, id_json, res.body, is_err);
    }

    return try jsonrpc_err(arena, id_val.?, -32601, "method not found");
}

fn wrap_tool_result(arena: std.mem.Allocator, id_json: []const u8, text: []const u8, is_err: bool) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":", .{id_json});
    try std.json.Stringify.encodeJsonString(text, .{}, w);
    try w.print("}}],\"isError\":{}}}", .{is_err});
    try w.writeByte('}');
    return aw.written();
}

fn extract_id_json(arena: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return null;
    if (val != .object) return null;
    const id_val = val.object.get("id") orelse return null;
    if (id_val == .null) return null;
    return std.json.Stringify.valueAlloc(arena, id_val, .{}) catch null;
}

fn jsonrpc_err_raw_id(arena: std.mem.Allocator, id_json: []const u8, code: i32, msg: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":", .{ id_json, code });
    try std.json.Stringify.encodeJsonString(msg, .{}, w);
    try w.writeAll("}}");
    return aw.written();
}

fn jsonrpc_err(arena: std.mem.Allocator, id_val: std.json.Value, code: i32, msg: []const u8) ![]const u8 {
    const id_json = try std.json.Stringify.valueAlloc(arena, id_val, .{});
    return jsonrpc_err_raw_id(arena, id_json, code, msg);
}
