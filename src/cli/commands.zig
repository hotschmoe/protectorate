const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const version = @import("../version.zig");
const qr = @import("../qr.zig");
const schema = @import("../api/schema.zig");
const doctor = @import("../doctor/doctor.zig");
const u_store = @import("../update/store.zig");
const client = @import("client.zig");
const mcp = @import("mcp.zig");
const render = @import("render.zig");

pub const print_out = render.print_out;

pub const ServeOpts = struct {
    home_opt: ?[]const u8 = null,
    listen_opt: ?[]const u8 = null,
    proxy_listen_opt: ?[]const u8 = null,
    trusted_proxies: []const []const u8 = &.{},
    fleet_opt: ?[]const u8 = null,
    dev_token_opt: ?[]const u8 = null,
    no_sandbox: bool = false,
};

pub const TokenOpts = struct {
    home_opt: ?[]const u8 = null,
    dev_token_opt: ?[]const u8 = null,
};

pub const Action = union(enum) {
    exit: u8,
    serve: ServeOpts,
    token: TokenOpts,
};

pub fn dispatch_cli(init: std.process.Init, arena: std.mem.Allocator) !Action {
    const args = try init.minimal.args.toSlice(arena);

    var home_opt: ?[]const u8 = null;
    var listen_opt: ?[]const u8 = null;
    var proxy_listen_opt: ?[]const u8 = null;
    var trusted_proxies: std.ArrayList([]const u8) = .empty;
    var fleet_opt: ?[]const u8 = null;
    var url_opt: ?[]const u8 = null;
    var token_opt: ?[]const u8 = null;
    var token_file_opt: ?[]const u8 = null;
    var as_name_opt: ?[]const u8 = null;
    var dev_token_opt: ?[]const u8 = null;
    var no_sandbox = false;
    var envoy_mode = false;
    var json_out = false;
    var pos: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            while (i < args.len) : (i += 1) {
                try pos.append(arena, args[i]);
            }
            break;
        } else if (pos.items.len == 0 and (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V"))) {
            try render.print_out(init.io, "protectorate {s} ({s})\n", .{ version.version, version.git_commit });
            return .{ .exit = 0 };
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try print_usage(init.io);
            return .{ .exit = 0 };
        } else if (std.mem.eql(u8, arg, "--envoy")) {
            envoy_mode = true;
        } else if (std.mem.eql(u8, arg, "--no-sandbox")) {
            no_sandbox = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--home") and i + 1 < args.len) {
            i += 1;
            home_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--listen") and i + 1 < args.len) {
            i += 1;
            listen_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--proxy-listen") and i + 1 < args.len) {
            i += 1;
            proxy_listen_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--trusted-proxy") and i + 1 < args.len) {
            i += 1;
            try trusted_proxies.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "--fleet-listen") and i + 1 < args.len) {
            i += 1;
            fleet_opt = args[i];
        } else if (pos.items.len == 0 and std.mem.eql(u8, arg, "--url") and i + 1 < args.len) {
            i += 1;
            url_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--token") and i + 1 < args.len) {
            i += 1;
            token_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--token-file") and i + 1 < args.len) {
            i += 1;
            token_file_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--as") and i + 1 < args.len) {
            i += 1;
            as_name_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--dev-token") and i + 1 < args.len) {
            i += 1;
            dev_token_opt = args[i];
        } else {
            try pos.append(arena, arg);
        }
    }

    if (envoy_mode and pos.items.len == 0) {
        return .{ .exit = try mcp.run(init.gpa, init.io, init.environ_map, .{
            .url = url_opt,
            .token = token_opt,
            .token_file = token_file_opt,
            .home = home_opt,
            .as_name = as_name_opt,
            .envoy_mode = true,
        }) };
    }
    if (pos.items.len == 0) {
        try print_usage(init.io);
        return .{ .exit = 0 };
    }

    const sub = pos.items[0];
    if (std.mem.eql(u8, sub, "version")) {
        try render.print_out(init.io, "protectorate {s} ({s})\n", .{ version.version, version.git_commit });
        return .{ .exit = 0 };
    }
    if (std.mem.eql(u8, sub, "mcp")) {
        return .{ .exit = try mcp.run(init.gpa, init.io, init.environ_map, .{
            .url = url_opt,
            .token = token_opt,
            .token_file = token_file_opt,
            .home = home_opt,
            .as_name = as_name_opt,
            .envoy_mode = envoy_mode,
        }) };
    }
    if (std.mem.eql(u8, sub, "serve")) {
        return .{ .serve = .{
            .home_opt = home_opt,
            .listen_opt = listen_opt,
            .proxy_listen_opt = proxy_listen_opt,
            .trusted_proxies = trusted_proxies.items,
            .fleet_opt = fleet_opt,
            .dev_token_opt = dev_token_opt,
            .no_sandbox = no_sandbox,
        } };
    }
    if (std.mem.eql(u8, sub, "token")) {
        return .{ .token = .{
            .home_opt = home_opt,
            .dev_token_opt = dev_token_opt,
        } };
    }

    var cl = try client.Client.resolve_opts(init.gpa, init.io, init.environ_map, .{
        .url = url_opt,
        .token = token_opt,
        .token_file = token_file_opt,
        .home = home_opt,
    });
    defer cl.deinit();

    if (std.mem.eql(u8, sub, "doctor")) {
        return .{ .exit = try cmd_doctor(arena, init, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "status")) {
        return .{ .exit = try call_and_render(arena, init.io, &cl, "GetState", "{}", json_out, render.print_status) };
    }
    if (std.mem.eql(u8, sub, "pair")) {
        const name = if (pos.items.len > 1) pos.items[1] else "device";
        return .{ .exit = try cmd_device_add(arena, init.io, &cl, name, json_out) };
    }
    if (std.mem.eql(u8, sub, "rpc") and pos.items.len >= 2) {
        const method = pos.items[1];
        const body = if (pos.items.len >= 3) pos.items[2] else "{}";
        return .{ .exit = try call_and_print(arena, init.io, &cl, method, body) };
    }
    if (std.mem.eql(u8, sub, "hub") and pos.items.len >= 2) {
        return .{ .exit = try cmd_hub(arena, init, &cl, home_opt, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "harness") and pos.items.len >= 2) {
        return .{ .exit = try cmd_harness(arena, init, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "sleeve") and pos.items.len >= 2) {
        return .{ .exit = try cmd_sleeve(arena, init, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "mail") and pos.items.len >= 2) {
        var mail_args: std.ArrayList([]const u8) = .empty;
        try mail_args.append(arena, "send");
        try mail_args.appendSlice(arena, pos.items[1..]);
        return .{ .exit = try cmd_sleeve(arena, init, &cl, mail_args.items, json_out) };
    }
    if (std.mem.eql(u8, sub, "node") and pos.items.len >= 2) {
        return .{ .exit = try cmd_node(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "job") and pos.items.len >= 2) {
        return .{ .exit = try cmd_job(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "lease") and pos.items.len >= 2) {
        return .{ .exit = try cmd_lease(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "approval") and pos.items.len >= 2) {
        return .{ .exit = try cmd_approval(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "event") and pos.items.len >= 2) {
        return .{ .exit = try cmd_event(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "envoy") and pos.items.len >= 2) {
        return .{ .exit = try cmd_envoy(arena, init.io, &cl, as_name_opt, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "history") and pos.items.len >= 2) {
        return .{ .exit = try cmd_history(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "device") and pos.items.len >= 2) {
        return .{ .exit = try cmd_device(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "preview")) {
        return .{ .exit = try cmd_preview(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "ext")) {
        return .{ .exit = try cmd_ext(arena, init.io, &cl, pos.items[1..], json_out) };
    }
    if (std.mem.eql(u8, sub, "quota")) {
        return .{ .exit = try call_and_render(arena, init.io, &cl, "ListQuotas", "{}", json_out, render.print_quota_list) };
    }

    try print_usage(init.io);
    return .{ .exit = 2 };
}

fn cmd_doctor(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    var refresh = false;
    for (rest) |a| {
        if (std.mem.eql(u8, a, "--refresh")) refresh = true;
    }
    const req = try schema.encode_alloc(arena, schema.GetDoctorRequest{ .refresh = refresh });
    if (cl.call_raw(arena, "GetDoctor", req)) |res| {
        if (res.status < 300) {
            if (json_out) {
                try render.print_out(init.io, "{s}\n", .{res.body});
            } else {
                render.print_doctor_json(arena, init.io, res.body) catch {
                    try render.print_out(init.io, "{s}\n", .{res.body});
                };
            }
            return 0;
        }
    } else |_| {}

    const rep = try doctor.run_checks(arena, init.io, init.environ_map.get("HOME"));
    if (json_out) {
        const j = try std.json.Stringify.valueAlloc(arena, rep, .{ .whitespace = .indent_2 });
        try render.print_out(init.io, "{s}\n", .{j});
    } else {
        try render.print_doctor(init.io, rep);
    }
    return 0;
}

fn cmd_hub(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cl: *const client.Client,
    home_opt: ?[]const u8,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "info")) {
        return call_and_render(arena, init.io, cl, "GetHubInfo", "{}", json_out, render.print_hub_info);
    }
    if (std.mem.eql(u8, act, "state")) {
        return call_and_render(arena, init.io, cl, "GetState", "{}", json_out, render.print_status);
    }
    if (std.mem.eql(u8, act, "update")) {
        return cmd_hub_update(arena, init.io, cl, rest[1..], json_out);
    }
    if (std.mem.eql(u8, act, "prune")) {
        var dry_run = false;
        var compact_history = true;
        for (rest[1..]) |a| {
            if (std.mem.eql(u8, a, "--dry-run")) {
                dry_run = true;
            } else if (std.mem.eql(u8, a, "--no-compact")) {
                compact_history = false;
            } else {
                if (std.mem.startsWith(u8, a, "--")) {
                    print_err(init.io, "unknown flag: {s}\n", .{a});
                } else {
                    print_err(init.io, "unexpected argument: {s}\n", .{a});
                }
                print_err(init.io, "usage: protectorate hub prune [--dry-run] [--no-compact]\n", .{});
                return 2;
            }
        }
        const req = try schema.encode_alloc(arena, schema.HubPruneRequest{
            .dry_run = dry_run,
            .compact_history = compact_history,
        });
        return call_and_render(arena, init.io, cl, "HubPrune", req, json_out, render.print_hub_prune);
    }
    if (std.mem.eql(u8, act, "probation")) {
        var retry_rollback = false;
        for (rest[1..]) |a| {
            if (std.mem.eql(u8, a, "--retry-rollback")) retry_rollback = true;
        }
        const hp = try resolve_hub_home(arena, init.environ_map, home_opt);
        const rel_dir = try std.fs.path.join(arena, &.{ hp, "releases" });
        const out = try u_store.check_probation(init.gpa, arena, init.io, rel_dir, retry_rollback);
        switch (out) {
            .none => {
                try render.print_out(init.io, "{s}\n", .{if (json_out) "{\"status\":\"ok\",\"probation\":false}" else "no probation marker present (ok)"});
                return 0;
            },
            .invalid => {
                try render.print_out(init.io, "{s}\n", .{if (json_out) "{\"status\":\"error\",\"reason\":\"unparseable probation marker\"}" else "unparseable probation marker"});
                return 1;
            },
            .healthy => |h| {
                const text = if (json_out)
                    try std.json.Stringify.valueAlloc(arena, .{ .active = h.active, .healthy = true }, .{})
                else
                    try std.fmt.allocPrint(arena, "active={s} healthy=true", .{h.active});
                try render.print_out(init.io, "{s}\n", .{text});
                return 0;
            },
            .launch_pending => |lp| {
                const text = if (json_out)
                    try std.json.Stringify.valueAlloc(arena, .{
                        .active = lp.active,
                        .healthy = false,
                        .probation = "pending",
                        .attempts = lp.attempts,
                    }, .{})
                else
                    try std.fmt.allocPrint(arena, "active={s} healthy=false probation=pending (attempt {d})", .{ lp.active, lp.attempts });
                try render.print_out(init.io, "{s}\n", .{text});
                return 0;
            },
            .rolled_back => |rb| {
                const text = if (json_out)
                    try std.json.Stringify.valueAlloc(arena, .{ .rolled_back = true, .from = rb.from, .to = rb.to }, .{})
                else
                    try std.fmt.allocPrint(arena, "rolled back from {s} to {s} (probation failed)", .{ rb.from, rb.to });
                try render.print_out(init.io, "{s}\n", .{text});
                return 0;
            },
            .unhealthy_no_previous => |np| {
                const text = if (json_out)
                    try std.json.Stringify.valueAlloc(arena, .{ .active = np.active, .healthy = false, .rolled_back = false }, .{})
                else
                    try std.fmt.allocPrint(arena, "active={s} healthy=false (no previous release for rollback)", .{np.active});
                try render.print_out(init.io, "{s}\n", .{text});
                return 0;
            },
        }
    }
    try print_usage(init.io);
    return 2;
}

fn cmd_harness(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "update")) {
        const req = try schema.encode_alloc(arena, schema.UpdateHarnessesRequest{ .programs = rest[1..] });
        return call_and_render(arena, init.io, cl, "UpdateHarnesses", req, json_out, render.print_harness_updates);
    }
    if (std.mem.eql(u8, act, "login") and rest.len >= 2) {
        const prog = rest[1];
        const h = parse_harness(prog) orelse {
            try render.print_out(init.io, "unknown harness '{s}' (use claude|codex|grok|pi|agy)\n", .{prog});
            return 2;
        };
        var argv: std.ArrayList([]const u8) = .empty;
        switch (h) {
            .claude => try argv.append(arena, "claude"),
            .codex => try argv.appendSlice(arena, &.{ "codex", "login" }),
            .grok => try argv.append(arena, "grok"),
            .pi_vendor, .pi_local => try argv.append(arena, "pi"),
            .antigravity => try argv.append(arena, "agy"),
            .unknown => return 2,
        }
        var idx: usize = 2;
        if (idx < rest.len and std.mem.eql(u8, rest[idx], "--")) idx += 1;
        while (idx < rest.len) : (idx += 1) {
            try argv.append(arena, rest[idx]);
        }
        var child = std.process.spawn(init.io, .{
            .argv = argv.items,
            .environ_map = init.environ_map,
        }) catch |err| {
            try render.print_out(init.io, "failed to launch {s}: {s}\n", .{ argv.items[0], @errorName(err) });
            return 1;
        };
        const term = child.wait(init.io) catch return 1;
        return switch (term) {
            .exited => |c| @intCast(c),
            else => 1,
        };
    }
    try print_usage(init.io);
    return 2;
}

fn cmd_sleeve(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "list")) {
        return call_and_render(arena, init.io, cl, "ListSleeves", "{}", json_out, render.print_sleeve_list);
    }
    if (std.mem.eql(u8, act, "models") and rest.len <= 2) {
        const harness = if (rest.len == 2) parse_harness(rest[1]) orelse {
            print_err(init.io, "unknown harness: '{s}'\n", .{rest[1]});
            return 2;
        } else null;
        const req = try schema.encode_alloc(arena, schema.ModelCatalogRequest{ .harness = harness });
        return call_and_render(arena, init.io, cl, "ListModels", req, json_out, render.print_model_catalog);
    }
    if (std.mem.eql(u8, act, "show") and rest.len >= 2) {
        const res = cl.call_raw(arena, "ListSleeves", "{}") catch |err| {
            try render.print_out(init.io, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (res.status >= 300) {
            try render.print_error_or_raw(arena, init.io, res.status, res.body, json_out);
            return 1;
        }
        const ls = try schema.decode_arena(schema.SleeveList, arena, res.body);
        for (ls.sleeves) |sv| {
            if (std.mem.eql(u8, sv.id, rest[1]) or std.mem.eql(u8, sv.name, rest[1])) {
                if (json_out) {
                    const j = try schema.encode_alloc(arena, sv);
                    try render.print_out(init.io, "{s}\n", .{j});
                } else {
                    try render.print_sleeve_detail(init.io, sv);
                }
                return 0;
            }
        }
        try render.print_out(init.io, "sleeve not found: {s}\n", .{rest[1]});
        return 1;
    }
    if (std.mem.eql(u8, act, "spawn") and rest.len >= 2) {
        return cmd_sleeve_spawn(arena, init.io, cl, rest[1..], json_out);
    }
    if ((std.mem.eql(u8, act, "send") or std.mem.eql(u8, act, "prompt")) and rest.len >= 3) {
        return cmd_sleeve_send(arena, init.io, cl, rest[1..]);
    }
    if (std.mem.eql(u8, act, "inbox")) {
        var target: ?[]const u8 = null;
        var drop = false;
        for (rest[1..]) |a| {
            if (std.mem.eql(u8, a, "--drop")) {
                drop = true;
            } else if (target == null) {
                target = a;
            }
        }
        const sid = target orelse "envoy";
        if (drop) {
            const req = try schema.encode_alloc(arena, schema.SleeveRef{ .sleeve_id = sid });
            return call_and_render(arena, init.io, cl, "DropQueued", req, json_out, render.print_dropped_messages);
        }
        const req = try schema.encode_alloc(arena, schema.InboxRequest{ .sleeve_id = sid });
        return call_and_render(arena, init.io, cl, "GetInbox", req, json_out, render.print_inbox);
    }
    if (std.mem.eql(u8, act, "inbox-mode") and rest.len >= 3) {
        if (rest.len > 3 and reject_unknown_flags(init.io, rest[3..]) != 0) return 2;
        const mode: schema.InboxMode = if (std.mem.eql(u8, rest[2], "open"))
            .open
        else if (std.mem.eql(u8, rest[2], "replies"))
            .replies
        else {
            print_err(init.io, "invalid inbox mode '{s}' (use open|replies)\n", .{rest[2]});
            return 2;
        };
        const req = try schema.encode_alloc(arena, schema.SetInboxPolicyRequest{
            .sleeve_id = rest[1],
            .mode = mode,
        });
        return call_and_render(arena, init.io, cl, "SetInboxPolicy", req, json_out, render.print_sleeve_single);
    }
    if (std.mem.eql(u8, act, "interrupt") and rest.len >= 2) {
        var withdraw = false;
        for (rest[2..]) |a| {
            if (std.mem.eql(u8, a, "--withdraw")) {
                withdraw = true;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(init.io, "unknown flag: {s}\n", .{a});
                return 2;
            }
        }
        const req = try schema.encode_alloc(arena, schema.InterruptRequest{
            .sleeve_id = rest[1],
            .withdraw_queued = withdraw,
        });
        return call_and_render(arena, init.io, cl, "Interrupt", req, json_out, render.print_interrupt_result);
    }
    if (std.mem.eql(u8, act, "stop") and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.SleeveRef{ .sleeve_id = rest[1] });
        return call_and_print(arena, init.io, cl, "StopSleeve", req);
    }
    if (std.mem.eql(u8, act, "rm") and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.SleeveRef{ .sleeve_id = rest[1] });
        return call_and_print(arena, init.io, cl, "RemoveSleeve", req);
    }
    if (std.mem.eql(u8, act, "start") and rest.len >= 2) {
        return cmd_sleeve_start(arena, init.io, cl, rest[1..]);
    }
    if (std.mem.eql(u8, act, "resleeve") and rest.len >= 2) {
        return cmd_sleeve_resleeve(arena, init.io, cl, rest[1..]);
    }
    if (std.mem.eql(u8, act, "takeover") and rest.len >= 2) {
        var req = schema.TakeoverRequest{ .sleeve_id = rest[1] };
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--shell")) {
                req.shell = true;
            } else if (std.mem.eql(u8, a, "--cols")) {
                const v = require_flag_val(init.io, rest, &idx, a) orelse return 2;
                req.cols = parse_u32_flag(init.io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--rows")) {
                const v = require_flag_val(init.io, rest, &idx, a) orelse return 2;
                req.rows = parse_u32_flag(init.io, a, v) orelse return 2;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(init.io, "unknown flag: {s}\n", .{a});
                return 2;
            } else {
                print_err(init.io, "unexpected argument: {s}\n", .{a});
                return 2;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, init.io, cl, "TakeoverTerminal", body, json_out, render.print_terminal_status);
    }
    if (std.mem.eql(u8, act, "takeover-close") and rest.len >= 2) {
        var req = schema.CloseTerminalRequest{ .sleeve_id = rest[1] };
        for (rest[2..]) |a| {
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--resume")) {
                req.resume_headless = true;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(init.io, "unknown flag: {s}\n", .{a});
                return 2;
            } else {
                print_err(init.io, "unexpected argument: {s}\n", .{a});
                return 2;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, init.io, cl, "CloseTerminal", body, json_out, render.print_ok);
    }
    if (std.mem.eql(u8, act, "attach") and rest.len >= 2) {
        return cmd_sleeve_attach(arena, init, cl, rest[1..]);
    }
    if (std.mem.eql(u8, act, "transcript") and rest.len >= 2) {
        var from_seq: ?u64 = null;
        var limit: ?u64 = null;
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            if (std.mem.eql(u8, rest[idx], "--from") and idx + 1 < rest.len) {
                idx += 1;
                from_seq = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            } else if (std.mem.eql(u8, rest[idx], "--limit") and idx + 1 < rest.len) {
                idx += 1;
                limit = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            }
        }
        const req = try schema.encode_alloc(arena, schema.GetTranscriptRequest{
            .sleeve_id = rest[1],
            .from_seq = from_seq,
            .limit = limit,
        });
        return call_and_render(arena, init.io, cl, "GetTranscript", req, json_out, render.print_transcript);
    }
    if (std.mem.eql(u8, act, "wait") and rest.len >= 2) {
        return cmd_sleeve_wait(arena, init.io, cl, rest[1..], json_out);
    }
    if (std.mem.eql(u8, act, "push") and rest.len >= 2) {
        var remote: ?[]const u8 = null;
        var branch: ?[]const u8 = null;
        var force = false;
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--remote") and idx + 1 < rest.len) {
                idx += 1;
                remote = rest[idx];
            } else if (std.mem.eql(u8, a, "--branch") and idx + 1 < rest.len) {
                idx += 1;
                branch = rest[idx];
            } else if (std.mem.eql(u8, a, "--force")) {
                force = true;
            }
        }
        const req = try schema.encode_alloc(arena, schema.GitPushRequest{
            .sleeve_id = rest[1],
            .remote = remote,
            .branch = branch,
            .force = force,
        });
        return call_and_render(arena, init.io, cl, "GitPush", req, json_out, render.print_git_push);
    }
    if (std.mem.eql(u8, act, "diff") and rest.len >= 2) {
        var stat_only = false;
        var base_ref: ?[]const u8 = null;
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--stat")) {
                stat_only = true;
            } else if (std.mem.eql(u8, a, "--base")) {
                base_ref = require_flag_val(init.io, rest, &idx, a) orelse return 2;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(init.io, "unknown flag: {s}\n", .{a});
                return 2;
            }
        }
        const req = try schema.encode_alloc(arena, schema.SleeveDiffRequest{
            .sleeve_id = rest[1],
            .stat_only = stat_only,
            .base_ref = base_ref,
        });
        return call_and_render(arena, init.io, cl, "GetSleeveDiff", req, json_out, render.print_sleeve_diff);
    }
    try print_usage(init.io);
    return 2;
}

fn cmd_sleeve_spawn(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    var req = schema.SpawnSleeveRequest{ .name = rest[0], .harness = .claude };
    var resleeve_list: std.ArrayList(schema.Harness) = .empty;
    var extra_args: std.ArrayList([]const u8) = .empty;
    var idx: usize = 1;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (std.mem.eql(u8, a, "--")) {
            break;
        } else if (std.mem.eql(u8, a, "--path")) {
            req.path = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--new-path")) {
            req.new_path = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--parent")) {
            req.parent_id = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--readonly")) {
            req.view = .readonly;
        } else if (std.mem.eql(u8, a, "--worktree")) {
            req.view = .worktree;
        } else if (std.mem.eql(u8, a, "--harness")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            req.auto_select = std.mem.eql(u8, v, "auto");
            req.harness = if (req.auto_select) .claude else parse_harness(v) orelse {
                print_err(io, "unknown harness: '{s}'\n", .{v});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--provider")) {
            req.provider = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--model")) {
            req.model = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--effort")) {
            req.effort = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--resleeve-to")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            var parts = std.mem.splitScalar(u8, v, ',');
            while (parts.next()) |p| {
                const tr = std.mem.trim(u8, p, " \t");
                if (tr.len == 0) continue;
                const rh = parse_harness(tr) orelse {
                    print_err(io, "unknown harness in --resleeve-to: '{s}'\n", .{tr});
                    return 2;
                };
                try resleeve_list.append(arena, rh);
            }
        } else if (std.mem.eql(u8, a, "--task-size")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            req.task_size = parse_task_size(v) orelse {
                print_err(io, "invalid task-size: '{s}' (use small|medium|large)\n", .{v});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--budget")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            req.budget = parse_u64_flag(io, a, v) orelse return 2;
        } else if (std.mem.eql(u8, a, "--message")) {
            req.message = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--message-file")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            req.message = try read_message_file(arena, io, v);
        } else if (std.mem.eql(u8, a, "--until-done")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            req.until_done = parse_u64_flag(io, a, v) orelse return 2;
        } else if (std.mem.eql(u8, a, "--pi-tools")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            try extra_args.appendSlice(arena, &.{ "--tools", v });
        } else if (std.mem.eql(u8, a, "--pi-skill")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            try extra_args.appendSlice(arena, &.{ "--skill", v });
        } else if (std.mem.startsWith(u8, a, "--")) {
            print_err(io, "unknown flag: {s}\n", .{a});
            return 2;
        }
    }
    req.resleeve_to = resleeve_list.items;
    req.extra_args = extra_args.items;
    const body = try schema.encode_alloc(arena, req);
    if (json_out) return call_and_print(arena, io, cl, "SpawnSleeve", body);
    const res = cl.call_raw(arena, "SpawnSleeve", body) catch |err| {
        try render.print_out(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (res.status >= 300) {
        try render.print_error_or_raw(arena, io, res.status, res.body, false);
        return 1;
    }
    const sv = try schema.decode_arena(schema.Sleeve, arena, res.body);
    try render.print_sleeve_detail(io, sv);
    return 0;
}

fn cmd_sleeve_send(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
) !u8 {
    const sid = rest[0];
    var delivery: schema.Delivery = .queue;
    var supersede = false;
    var until_done: ?u64 = null;
    var msg_file: ?[]const u8 = null;
    var words: std.ArrayList([]const u8) = .empty;
    var after_dd = false;
    var idx: usize = 1;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (after_dd) {
            try words.append(arena, a);
        } else if (std.mem.eql(u8, a, "--")) {
            after_dd = true;
        } else if (std.mem.eql(u8, a, "--steer")) {
            delivery = .steer;
        } else if (std.mem.eql(u8, a, "--supersede")) {
            supersede = true;
        } else if (std.mem.eql(u8, a, "--until-done")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            until_done = parse_u64_flag(io, a, v) orelse return 2;
        } else if (std.mem.eql(u8, a, "--message-file")) {
            msg_file = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.startsWith(u8, a, "--")) {
            print_err(io, "unknown flag: {s}\n", .{a});
            return 2;
        } else {
            try words.append(arena, a);
        }
    }
    const text = if (msg_file) |mf|
        try read_message_file(arena, io, mf)
    else
        try std.mem.join(arena, " ", words.items);
    if (text.len == 0) {
        print_err(io, "message text must not be empty\n", .{});
        return 2;
    }
    const req = try schema.encode_alloc(arena, schema.SendMessageRequest{
        .sleeve_id = sid,
        .text = text,
        .delivery = delivery,
        .supersede = supersede,
        .until_done = until_done,
    });
    return call_and_print(arena, io, cl, "SendMessage", req);
}

fn cmd_sleeve_start(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
) !u8 {
    var req = schema.StartSleeveRequest{ .sleeve_id = rest[0] };
    var extra_args: std.ArrayList([]const u8) = .empty;
    var idx: usize = 1;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (std.mem.eql(u8, a, "--")) {
            break;
        } else if (std.mem.eql(u8, a, "--harness")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            req.target = parse_harness(v) orelse {
                print_err(io, "unknown harness: '{s}'\n", .{v});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--provider")) {
            req.provider = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--model")) {
            req.model = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--effort")) {
            req.effort = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--until-done")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            req.until_done = parse_u64_flag(io, a, v) orelse return 2;
        } else if (std.mem.eql(u8, a, "--pi-tools")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            try extra_args.appendSlice(arena, &.{ "--tools", v });
        } else if (std.mem.eql(u8, a, "--pi-skill")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            try extra_args.appendSlice(arena, &.{ "--skill", v });
        } else if (std.mem.startsWith(u8, a, "--")) {
            print_err(io, "unknown flag: {s}\n", .{a});
            return 2;
        }
    }
    req.extra_args = extra_args.items;
    const body = try schema.encode_alloc(arena, req);
    return call_and_print(arena, io, cl, "StartSleeve", body);
}

fn cmd_sleeve_resleeve(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
) !u8 {
    var target: ?schema.Harness = null;
    var model: ?[]const u8 = null;
    var provider: ?[]const u8 = null;
    var effort: ?[]const u8 = null;
    var idx: usize = 1;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (std.mem.eql(u8, a, "--")) {
            break;
        } else if (std.mem.eql(u8, a, "--harness")) {
            const v = require_flag_val(io, rest, &idx, a) orelse return 2;
            target = parse_harness(v) orelse {
                print_err(io, "unknown harness: '{s}'\n", .{v});
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--provider")) {
            provider = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--model")) {
            model = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.eql(u8, a, "--effort")) {
            effort = require_flag_val(io, rest, &idx, a) orelse return 2;
        } else if (std.mem.startsWith(u8, a, "--")) {
            print_err(io, "unknown flag: {s}\n", .{a});
            return 2;
        }
    }
    const chosen_target = target orelse {
        print_err(io, "--harness is required\n", .{});
        return 2;
    };
    const req = try schema.encode_alloc(arena, schema.ResleeveRequest{
        .sleeve_id = rest[0],
        .target = chosen_target,
        .model = model,
        .provider = provider,
        .effort = effort,
    });
    return call_and_print(arena, io, cl, "Resleeve", req);
}

fn cmd_sleeve_wait(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    var sids: std.ArrayList([]const u8) = .empty;
    var until: schema.WaitUntil = .done;
    var any = false;
    var after_seq: ?u64 = null;
    var timeout_ms: u64 = 30_000;
    var idx: usize = 0;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (std.mem.eql(u8, a, "--all")) {
            any = false;
        } else if (std.mem.eql(u8, a, "--any")) {
            any = true;
        } else if (std.mem.eql(u8, a, "--until") and idx + 1 < rest.len) {
            idx += 1;
            until = std.meta.stringToEnum(schema.WaitUntil, rest[idx]) orelse return 2;
        } else if (std.mem.eql(u8, a, "--after-seq") and idx + 1 < rest.len) {
            idx += 1;
            after_seq = std.fmt.parseInt(u64, rest[idx], 10) catch null;
        } else if (std.mem.eql(u8, a, "--timeout") and idx + 1 < rest.len) {
            idx += 1;
            const secs = std.fmt.parseInt(u64, rest[idx], 10) catch 30;
            timeout_ms = secs *| 1000;
        } else {
            try sids.append(arena, a);
        }
    }
    const req = try schema.encode_alloc(arena, schema.WaitRequest{
        .sleeve_ids = sids.items,
        .until = until,
        .any = any,
        .timeout_ms = timeout_ms,
        .after_seq = after_seq,
    });
    const res = cl.call_raw(arena, "Wait", req) catch |err| {
        try render.print_out(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (res.status >= 300) {
        try render.print_error_or_raw(arena, io, res.status, res.body, json_out);
        return 1;
    }
    const wr = schema.decode_arena(schema.WaitResult, arena, res.body) catch {
        try render.print_out(io, "{s}\n", .{res.body});
        return 1;
    };
    if (json_out) {
        try render.print_out(io, "{s}\n", .{res.body});
    } else {
        try render.print_wait_result(arena, io, res.body);
    }
    return if (wr.reached) 0 else 6;
}

const RawTermGuard = struct {
    active: bool = false,
    saved: if (builtin.os.tag != .windows) std.posix.termios else void =
        if (builtin.os.tag != .windows) undefined else {},

    fn enter() RawTermGuard {
        if (comptime builtin.os.tag == .windows) {
            return .{};
        } else {
            const fd = std.posix.STDIN_FILENO;
            const orig = std.posix.tcgetattr(fd) catch return .{};
            var raw = orig;
            raw.iflag.BRKINT = false;
            raw.iflag.ICRNL = false;
            raw.iflag.INPCK = false;
            raw.iflag.ISTRIP = false;
            raw.iflag.IXON = false;
            raw.oflag.OPOST = false;
            raw.lflag.ECHO = false;
            raw.lflag.ICANON = false;
            raw.lflag.IEXTEN = false;
            raw.lflag.ISIG = false;
            raw.cc[@backingInt(std.posix.V.MIN)] = 1;
            raw.cc[@backingInt(std.posix.V.TIME)] = 0;
            std.posix.tcsetattr(fd, .FLUSH, raw) catch return .{};
            return .{ .active = true, .saved = orig };
        }
    }

    fn restore(self: *RawTermGuard) void {
        if (comptime builtin.os.tag == .windows) {
            return;
        } else {
            if (!self.active) return;
            std.posix.tcsetattr(std.posix.STDIN_FILENO, .FLUSH, self.saved) catch {};
            self.active = false;
        }
    }
};

const AttachExitReason = enum(u8) {
    none,
    detached,
    child_exited,
    transport_error,
    decode_error,
    stdin_error,
    signaled,
};

fn record_exit_reason(reason_atom: *std.atomic.Value(AttachExitReason), reason: AttachExitReason) void {
    _ = reason_atom.cmpxchgStrong(.none, reason, .acq_rel, .acquire);
}

var attach_stop_requested: std.atomic.Value(bool) = .init(false);
var attach_signal_num: std.atomic.Value(u8) = .init(0);

fn handle_attach_sig(sig: std.posix.SIG) callconv(.c) void {
    const num: u8 = switch (sig) {
        .INT => 2,
        .TERM => 15,
        else => 1,
    };
    attach_signal_num.store(num, .release);
    attach_stop_requested.store(true, .release);
}

const AttachSignalGuard = struct {
    active: bool = false,
    prev_int: if (builtin.os.tag == .linux or builtin.os.tag == .macos) std.posix.Sigaction else void =
        if (builtin.os.tag == .linux or builtin.os.tag == .macos) undefined else {},
    prev_term: if (builtin.os.tag == .linux or builtin.os.tag == .macos) std.posix.Sigaction else void =
        if (builtin.os.tag == .linux or builtin.os.tag == .macos) undefined else {},

    fn install() AttachSignalGuard {
        attach_stop_requested.store(false, .release);
        attach_signal_num.store(0, .release);
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const act: std.posix.Sigaction = .{
                .handler = .{ .handler = handle_attach_sig },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            var g: AttachSignalGuard = .{ .active = true };
            std.posix.sigaction(.INT, &act, &g.prev_int);
            std.posix.sigaction(.TERM, &act, &g.prev_term);
            return g;
        }
        return .{};
    }

    fn restore(self: *AttachSignalGuard) void {
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            if (!self.active) return;
            std.posix.sigaction(.INT, &self.prev_int, null);
            std.posix.sigaction(.TERM, &self.prev_term, null);
            self.active = false;
        }
    }
};

const AttachStdinCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    sleeve_id: []const u8,
    stop: *std.atomic.Value(bool),
    detached: *std.atomic.Value(bool),
    exit_reason: *std.atomic.Value(AttachExitReason),
};

const WinReadResult = union(enum) {
    bytes: usize,
    wait_again,
    eof,
    err,
};

fn win_read_stdin(io: std.Io, out: []u8) WinReadResult {
    if (comptime builtin.os.tag != .windows) {
        return .eof;
    } else {
        const WinKeyEventRecord = extern struct {
            bKeyDown: i32,
            wRepeatCount: u16,
            wVirtualKeyCode: u16,
            wVirtualScanCode: u16,
            uChar: extern union {
                UnicodeChar: u16,
                AsciiChar: u8,
            },
            dwControlKeyState: u32,
        };
        const WinInputRecord = extern struct {
            EventType: u16,
            Event: extern union {
                KeyEvent: WinKeyEventRecord,
                raw: [16]u8,
            },
        };
        comptime {
            if (@sizeOf(WinKeyEventRecord) != 16) @compileError("WinKeyEventRecord size mismatch");
            if (@sizeOf(WinInputRecord) != 20) @compileError("WinInputRecord size mismatch");
        }
        const k32 = struct {
            extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(.winapi) ?*anyopaque;
            extern "kernel32" fn GetConsoleMode(hConsoleHandle: *anyopaque, lpMode: *u32) callconv(.winapi) c_int;
            extern "kernel32" fn GetFileType(hFile: *anyopaque) callconv(.winapi) u32;
            extern "kernel32" fn WaitForSingleObject(hHandle: *anyopaque, dwMilliseconds: u32) callconv(.winapi) u32;
            extern "kernel32" fn ReadConsoleInputA(
                hConsoleInput: *anyopaque,
                lpBuffer: [*]WinInputRecord,
                nLength: u32,
                lpNumberOfEventsRead: *u32,
            ) callconv(.winapi) c_int;
            extern "kernel32" fn PeekNamedPipe(
                hNamedPipe: *anyopaque,
                lpBuffer: ?*anyopaque,
                nBufferSize: u32,
                lpBytesRead: ?*u32,
                lpTotalBytesAvail: ?*u32,
                lpBytesLeftThisMessage: ?*u32,
            ) callconv(.winapi) c_int;
            extern "kernel32" fn ReadFile(
                hFile: *anyopaque,
                lpBuffer: [*]u8,
                nNumberOfBytesToRead: u32,
                lpNumberOfBytesRead: *u32,
                lpOverlapped: ?*anyopaque,
            ) callconv(.winapi) c_int;
        };
        const std_input_handle: u32 = @bitCast(@as(i32, -10));
        const invalid_handle_value: *anyopaque = @ptrFromInt(std.math.maxInt(usize));
        const file_type_pipe: u32 = 0x0003;
        const wait_object_0: u32 = 0x0000_0000;
        const wait_timeout: u32 = 0x0000_0102;
        const key_event: u16 = 1;

        const h = k32.GetStdHandle(std_input_handle) orelse return .eof;
        if (h == invalid_handle_value) return .eof;

        var mode: u32 = 0;
        if (k32.GetConsoleMode(h, &mode) != 0) {
            const rc = k32.WaitForSingleObject(h, 100);
            if (rc == wait_timeout) return .wait_again;
            if (rc != wait_object_0) return .err;

            var recs: [32]WinInputRecord = undefined;
            var read_count: u32 = 0;
            if (k32.ReadConsoleInputA(h, recs[0..].ptr, recs.len, &read_count) == 0) return .eof;
            var n: usize = 0;
            for (recs[0..@min(@as(usize, read_count), recs.len)]) |rec| {
                if (rec.EventType != key_event) continue;
                const ke = rec.Event.KeyEvent;
                if (ke.bKeyDown == 0) continue;
                const ch = ke.uChar.AsciiChar;
                if (ch == 0) continue;
                const rep: usize = @max(@as(usize, 1), @as(usize, ke.wRepeatCount));
                const emit = @min(rep, out.len - n);
                if (emit == 0) break;
                @memset(out[n .. n + emit], ch);
                n += emit;
            }
            if (n == 0) return .wait_again;
            return .{ .bytes = n };
        }

        if (k32.GetFileType(h) == file_type_pipe) {
            var avail: u32 = 0;
            if (k32.PeekNamedPipe(h, null, 0, null, &avail, null) == 0) return .eof;
            if (avail == 0) {
                io.sleep(.fromMilliseconds(50), .awake) catch {};
                return .wait_again;
            }
            const to_read: u32 = @intCast(@min(@as(usize, avail), out.len));
            var got: u32 = 0;
            if (k32.ReadFile(h, out.ptr, to_read, &got, null) == 0) return .eof;
            if (got == 0) return .eof;
            return .{ .bytes = got };
        }

        const bufs = [_][]u8{out};
        const got = std.Io.File.stdin().readStreaming(io, &bufs) catch return .err;
        if (got == 0) return .eof;
        return .{ .bytes = got };
    }
}

fn attach_write_bytes(
    arena: std.mem.Allocator,
    cl: *const client.Client,
    sleeve_id: []const u8,
    raw: []const u8,
) AttachExitReason {
    if (raw.len == 0) return .none;
    const b64_len = std.base64.standard.Encoder.calcSize(raw.len);
    const b64_buf = arena.alloc(u8, b64_len) catch return .transport_error;
    const b64 = std.base64.standard.Encoder.encode(b64_buf, raw);
    const req = schema.encode_alloc(arena, schema.WriteTerminalRequest{
        .sleeve_id = sleeve_id,
        .data_b64 = b64,
    }) catch return .transport_error;
    const res = cl.call_raw(arena, "WriteTerminal", req) catch return .transport_error;
    if (res.status >= 300) return .transport_error;
    return .none;
}

fn attach_stdin_thread(ctx: *AttachStdinCtx) void {
    var arena_st = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_st.deinit();

    var in_buf: [1024]u8 = undefined;
    while (!ctx.stop.load(.acquire) and !attach_stop_requested.load(.acquire)) {
        const got: usize = blk: {
            if (comptime builtin.os.tag != .windows) {
                var pfds = [_]std.posix.pollfd{.{
                    .fd = std.posix.STDIN_FILENO,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.poll(&pfds, 100) catch {
                    if (!ctx.stop.load(.acquire) and !attach_stop_requested.load(.acquire)) {
                        record_exit_reason(ctx.exit_reason, .stdin_error);
                    }
                    ctx.stop.store(true, .release);
                    break;
                };
                if (rc == 0) continue;
                if ((pfds[0].revents & std.posix.POLL.IN) == 0) {
                    if ((pfds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                        record_exit_reason(ctx.exit_reason, .stdin_error);
                    }
                    ctx.stop.store(true, .release);
                    break;
                }
                break :blk std.posix.read(std.posix.STDIN_FILENO, &in_buf) catch {
                    if (!ctx.stop.load(.acquire) and !attach_stop_requested.load(.acquire)) {
                        record_exit_reason(ctx.exit_reason, .stdin_error);
                    }
                    ctx.stop.store(true, .release);
                    break;
                };
            } else {
                switch (win_read_stdin(ctx.io, &in_buf)) {
                    .wait_again => continue,
                    .eof => {
                        ctx.stop.store(true, .release);
                        break;
                    },
                    .err => {
                        if (!ctx.stop.load(.acquire) and !attach_stop_requested.load(.acquire)) {
                            record_exit_reason(ctx.exit_reason, .stdin_error);
                        }
                        ctx.stop.store(true, .release);
                        break;
                    },
                    .bytes => |n| break :blk n,
                }
            }
        };
        if (got == 0) {
            ctx.stop.store(true, .release);
            break;
        }
        _ = arena_st.reset(.retain_capacity);
        const a = arena_st.allocator();
        const chunk = in_buf[0..got];
        if (std.mem.findScalar(u8, chunk, 0x1d)) |d_idx| {
            if (d_idx > 0) {
                const wr = attach_write_bytes(a, ctx.cl, ctx.sleeve_id, chunk[0..d_idx]);
                if (wr != .none) record_exit_reason(ctx.exit_reason, wr);
            }
            record_exit_reason(ctx.exit_reason, .detached);
            ctx.detached.store(true, .release);
            ctx.stop.store(true, .release);
            break;
        }
        const wr = attach_write_bytes(a, ctx.cl, ctx.sleeve_id, chunk);
        if (wr != .none) {
            record_exit_reason(ctx.exit_reason, wr);
            ctx.stop.store(true, .release);
            break;
        }
    }
}

fn cmd_sleeve_attach(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cl: *const client.Client,
    rest: []const []const u8,
) !u8 {
    const target_arg = rest[0];
    var shell = false;
    for (rest[1..]) |a| {
        if (std.mem.eql(u8, a, "--")) {
            break;
        } else if (std.mem.eql(u8, a, "--shell")) {
            shell = true;
        } else if (std.mem.startsWith(u8, a, "--")) {
            print_err(init.io, "unknown flag: {s}\n", .{a});
            return 2;
        } else {
            print_err(init.io, "unexpected argument: {s}\n", .{a});
            return 2;
        }
    }

    const to_req = try schema.encode_alloc(arena, schema.TakeoverRequest{
        .sleeve_id = target_arg,
        .cols = 120,
        .rows = 36,
        .shell = shell,
    });
    const to_res = cl.call_raw(arena, "TakeoverTerminal", to_req) catch |err| {
        try render.print_out(init.io, "takeover failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (to_res.status >= 300) {
        try render.print_error_or_raw(arena, init.io, to_res.status, to_res.body, false);
        return 1;
    }
    const status = schema.decode_arena(schema.TerminalStatus, arena, to_res.body) catch {
        try render.print_out(init.io, "{s}\n", .{to_res.body});
        return 1;
    };
    if (!status.active) {
        try render.print_out(init.io, "terminal takeover for {s} is not active\n", .{status.sleeve_id});
        return 1;
    }

    var offset: u64 = if (status.tail_offset > 65536) status.tail_offset - 65536 else 0;
    var stop = std.atomic.Value(bool).init(false);
    var detached = std.atomic.Value(bool).init(false);
    var exit_reason = std.atomic.Value(AttachExitReason).init(.none);
    var child_exit_code = std.atomic.Value(i32).init(0);
    var has_child_exit_code = false;

    {
        var sig_guard = AttachSignalGuard.install();
        defer sig_guard.restore();

        var raw_guard = RawTermGuard.enter();
        defer raw_guard.restore();

        var stdin_ctx = AttachStdinCtx{
            .gpa = init.gpa,
            .io = init.io,
            .cl = cl,
            .sleeve_id = status.sleeve_id,
            .stop = &stop,
            .detached = &detached,
            .exit_reason = &exit_reason,
        };
        const stdin_t = std.Thread.spawn(.{}, attach_stdin_thread, .{&stdin_ctx}) catch |err| {
            try render.print_out(init.io, "failed to start stdin reader: {s}\n", .{@errorName(err)});
            return 1;
        };
        defer {
            stop.store(true, .release);
            stdin_t.join();
        }

        var read_arena_st = std.heap.ArenaAllocator.init(init.gpa);
        defer read_arena_st.deinit();
        var out_buf: [8192]u8 = undefined;
        var out_w = std.Io.File.stdout().writer(init.io, &out_buf);

        while (!stop.load(.acquire) and !attach_stop_requested.load(.acquire)) {
            _ = read_arena_st.reset(.retain_capacity);
            const ra = read_arena_st.allocator();
            const rd_req = schema.encode_alloc(ra, schema.ReadTerminalRequest{
                .sleeve_id = status.sleeve_id,
                .offset = offset,
                .max_bytes = 65536,
                .wait_ms = 250,
            }) catch {
                record_exit_reason(&exit_reason, .transport_error);
                stop.store(true, .release);
                break;
            };
            const rd_res = cl.call_raw(ra, "ReadTerminal", rd_req) catch {
                record_exit_reason(&exit_reason, .transport_error);
                stop.store(true, .release);
                break;
            };
            if (rd_res.status >= 300) {
                record_exit_reason(&exit_reason, .transport_error);
                stop.store(true, .release);
                break;
            }
            const chunk = schema.decode_arena(schema.TerminalChunk, ra, rd_res.body) catch {
                record_exit_reason(&exit_reason, .decode_error);
                stop.store(true, .release);
                break;
            };

            // Always decode and flush trailing bytes before checking chunk.exited.
            if (chunk.data_b64.len > 0) {
                const dec_len = std.base64.standard.Decoder.calcSizeForSlice(chunk.data_b64) catch {
                    record_exit_reason(&exit_reason, .decode_error);
                    stop.store(true, .release);
                    break;
                };
                if (dec_len > 0) {
                    const dec_buf = ra.alloc(u8, dec_len) catch {
                        record_exit_reason(&exit_reason, .decode_error);
                        stop.store(true, .release);
                        break;
                    };
                    std.base64.standard.Decoder.decode(dec_buf, chunk.data_b64) catch {
                        record_exit_reason(&exit_reason, .decode_error);
                        stop.store(true, .release);
                        break;
                    };
                    out_w.interface.writeAll(dec_buf) catch {
                        record_exit_reason(&exit_reason, .transport_error);
                        stop.store(true, .release);
                        break;
                    };
                    out_w.interface.flush() catch {
                        record_exit_reason(&exit_reason, .transport_error);
                        stop.store(true, .release);
                        break;
                    };
                }
            }
            offset = chunk.next_offset;

            if (chunk.exited) {
                if (chunk.exit_code) |ec| {
                    child_exit_code.store(ec, .release);
                    has_child_exit_code = true;
                }
                record_exit_reason(&exit_reason, .child_exited);
                stop.store(true, .release);
                break;
            }
            if (!chunk.active) {
                stop.store(true, .release);
                break;
            }
        }
    }

    if (attach_stop_requested.load(.acquire)) {
        record_exit_reason(&exit_reason, .signaled);
    }

    return switch (exit_reason.load(.acquire)) {
        .detached => blk: {
            try render.print_out(init.io, "\n[detached from {s}; close with 'protectorate sleeve takeover-close {s}']\n", .{
                status.sleeve_id,
                status.sleeve_id,
            });
            break :blk 0;
        },
        .child_exited => blk: {
            const code_opt: ?i32 = if (has_child_exit_code) child_exit_code.load(.acquire) else null;
            try render.print_out(init.io, "\n[pty exited code={?d}]\n", .{code_opt});
            if (code_opt) |ec| {
                if (ec == 0) break :blk 0;
                break :blk @intCast(@min(@as(i32, 255), @max(@as(i32, 1), ec)));
            }
            break :blk 0;
        },
        .signaled => blk: {
            const sig = attach_signal_num.load(.acquire);
            break :blk if (sig > 0) 128 +| sig else 1;
        },
        .transport_error => blk: {
            print_err(init.io, "\n[attach failed: transport error]\n", .{});
            break :blk 1;
        },
        .decode_error => blk: {
            print_err(init.io, "\n[attach failed: decode error]\n", .{});
            break :blk 1;
        },
        .stdin_error => blk: {
            print_err(init.io, "\n[attach failed: stdin error]\n", .{});
            break :blk 1;
        },
        .none => 0,
    };
}

fn cmd_node(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "list")) {
        return call_and_render(arena, io, cl, "ListNodes", "{}", json_out, render.print_node_list);
    }
    if (std.mem.eql(u8, act, "show") and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.NodeRef{ .node_id = rest[1] });
        return call_and_render(arena, io, cl, "GetNode", req, json_out, render.print_node_single);
    }
    if (std.mem.eql(u8, act, "set") and rest.len >= 4) {
        var jobs: ?schema.NodeJobs = null;
        var note: ?[]const u8 = null;
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            if (std.mem.eql(u8, rest[idx], "--jobs") and idx + 1 < rest.len) {
                idx += 1;
                jobs = std.meta.stringToEnum(schema.NodeJobs, rest[idx]) orelse return 2;
            } else if (std.mem.eql(u8, rest[idx], "--note") and idx + 1 < rest.len) {
                idx += 1;
                note = rest[idx];
            }
        }
        const req = try schema.encode_alloc(arena, schema.SetNodeJobsRequest{
            .node_id = rest[1],
            .jobs = jobs orelse return 2,
            .note = note,
        });
        return call_and_render(arena, io, cl, "SetNodeJobs", req, json_out, render.print_node_single);
    }
    if (std.mem.eql(u8, act, "join-token")) {
        const res = try cl.call_raw(arena, "GetEnrollment", "{}");
        try render.print_out(io, "{s}\n", .{res.body});
        if (!json_out and res.status == 200) {
            if (schema.decode_arena(schema.Enrollment, arena, res.body)) |en| {
                if (qr.encode(en.control_key, .medium)) |qcode| {
                    const art = try qcode.to_terminal_alloc(arena, 2, false);
                    try render.print_out(io, "{s}\n", .{art});
                } else |_| {}
            } else |_| {}
        }
        return if (res.status < 300) 0 else 1;
    }
    if (std.mem.eql(u8, act, "add") and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.AddNodeRequest{ .registration = rest[1] });
        return call_and_print(arena, io, cl, "AddNode", req);
    }
    if (std.mem.eql(u8, act, "approve") and rest.len >= 2) {
        var name: ?[]const u8 = null;
        var fp: ?[]const u8 = null;
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            if (std.mem.eql(u8, rest[idx], "--name") and idx + 1 < rest.len) {
                idx += 1;
                name = rest[idx];
            } else if (std.mem.eql(u8, rest[idx], "--fingerprint") and idx + 1 < rest.len) {
                idx += 1;
                fp = rest[idx];
            } else if (name == null) {
                name = rest[idx];
            }
        }
        const req = try schema.encode_alloc(arena, schema.ApproveNodeRequest{
            .auth_id = rest[1],
            .name = name,
            .fingerprint = fp,
        });
        return call_and_print(arena, io, cl, "ApproveNode", req);
    }
    if (std.mem.eql(u8, act, "rename") and rest.len >= 3) {
        const req = try schema.encode_alloc(arena, schema.RenameNodeRequest{
            .node_id = rest[1],
            .name = rest[2],
        });
        return call_and_print(arena, io, cl, "RenameNode", req);
    }
    if (std.mem.eql(u8, act, "rm") and rest.len >= 2) {
        var force = false;
        for (rest[2..]) |a| {
            if (std.mem.eql(u8, a, "--force")) force = true;
        }
        const req = try schema.encode_alloc(arena, schema.RemoveNodeRequest{
            .node_id = rest[1],
            .force = force,
        });
        return call_and_print(arena, io, cl, "RemoveNode", req);
    }
    if (std.mem.eql(u8, act, "update")) {
        return cmd_node_update(arena, io, cl, rest[1..], json_out);
    }
    if (std.mem.eql(u8, act, "files") and rest.len >= 2) {
        var req = schema.ListNodeFilesRequest{ .node_id = rest[1] };
        var path_set = false;
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--max")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                req.max_entries = parse_u32_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--depth")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                req.max_depth = parse_u32_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--hidden")) {
                req.include_hidden = true;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            } else if (!path_set) {
                req.path = a;
                path_set = true;
            } else {
                print_err(io, "unexpected argument: {s}\n", .{a});
                return 2;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, io, cl, "ListNodeFiles", body, json_out, render.print_node_files);
    }
    if (std.mem.eql(u8, act, "push") and rest.len >= 4) {
        var executable = false;
        for (rest[4..]) |a| {
            if (std.mem.eql(u8, a, "--executable")) {
                executable = true;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            }
        }
        const abs_local = std.Io.Dir.cwd().realPathFileAlloc(io, rest[2], arena) catch |err| {
            print_err(io, "cannot resolve local path '{s}': {s}\n", .{ rest[2], @errorName(err) });
            return 2;
        };
        const req = try schema.encode_alloc(arena, schema.PushNodeFileRequest{
            .node_id = rest[1],
            .local_path = abs_local,
            .remote_path = rest[3],
            .executable = executable,
        });
        return call_and_render(arena, io, cl, "PushNodeFile", req, json_out, render.print_node_push);
    }
    try print_usage(io);
    return 2;
}

fn cmd_job(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "list")) {
        var req = schema.ListJobsRequest{};
        var idx: usize = 1;
        while (idx < rest.len) : (idx += 1) {
            if (std.mem.eql(u8, rest[idx], "--node") and idx + 1 < rest.len) {
                idx += 1;
                req.node_id = rest[idx];
            } else if (std.mem.eql(u8, rest[idx], "--limit") and idx + 1 < rest.len) {
                idx += 1;
                req.limit = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, io, cl, "ListJobs", body, json_out, render.print_job_list);
    }
    if ((std.mem.eql(u8, act, "get") or std.mem.eql(u8, act, "show")) and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.JobRef{ .job_id = rest[1] });
        return call_and_render(arena, io, cl, "GetJob", req, json_out, render.print_job_single);
    }
    if (std.mem.eql(u8, act, "run")) {
        return cmd_job_run(arena, io, cl, rest[1..], json_out);
    }
    if (std.mem.eql(u8, act, "cancel") and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.JobRef{ .job_id = rest[1] });
        return call_and_print(arena, io, cl, "CancelJob", req);
    }
    if ((std.mem.eql(u8, act, "logs") or std.mem.eql(u8, act, "log")) and rest.len >= 2) {
        var req = schema.GetJobLogRequest{ .job_id = rest[1] };
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            if (std.mem.eql(u8, rest[idx], "--offset") and idx + 1 < rest.len) {
                idx += 1;
                req.offset = std.fmt.parseInt(u64, rest[idx], 10) catch 0;
            } else if (std.mem.eql(u8, rest[idx], "--limit") and idx + 1 < rest.len) {
                idx += 1;
                req.limit = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, io, cl, "GetJobLog", body, json_out, render.print_job_log);
    }
    if (std.mem.eql(u8, act, "artifact") and rest.len >= 3) {
        return cmd_job_artifact(arena, io, cl, rest[1..], json_out);
    }
    try print_usage(io);
    return 2;
}

fn cmd_approval(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "list")) {
        var pending = false;
        for (rest[1..]) |a| {
            if (std.mem.eql(u8, a, "--pending")) pending = true;
        }
        const req = try schema.encode_alloc(arena, schema.ListApprovalsRequest{ .pending_only = pending });
        return call_and_render(arena, io, cl, "ListApprovals", req, json_out, render.print_approval_list);
    }
    if (std.mem.eql(u8, act, "decide") and rest.len >= 3) {
        const d_str = rest[2];
        const dec: schema.Decision = if (std.mem.eql(u8, d_str, "allow") or std.mem.eql(u8, d_str, "allow-once") or std.mem.eql(u8, d_str, "allow_once"))
            .allow_once
        else if (std.mem.eql(u8, d_str, "allow-session") or std.mem.eql(u8, d_str, "allow_session"))
            .allow_session
        else if (std.mem.eql(u8, d_str, "deny"))
            .deny
        else
            return 2;
        const req = try schema.encode_alloc(arena, schema.DecideRequest{
            .approval_id = rest[1],
            .decision = dec,
        });
        return call_and_print(arena, io, cl, "Decide", req);
    }
    try print_usage(io);
    return 2;
}

fn cmd_event(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "list")) {
        var req = schema.ListEventsRequest{};
        var idx: usize = 1;
        while (idx < rest.len) : (idx += 1) {
            if (std.mem.eql(u8, rest[idx], "--from") and idx + 1 < rest.len) {
                idx += 1;
                req.from_seq = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            } else if (std.mem.eql(u8, rest[idx], "--limit") and idx + 1 < rest.len) {
                idx += 1;
                req.limit = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, io, cl, "ListEvents", body, json_out, render.print_event_list);
    }
    if (std.mem.eql(u8, act, "read") and rest.len >= 2) {
        const seq = std.fmt.parseInt(u64, rest[1], 10) catch return 2;
        const req = try schema.encode_alloc(arena, schema.MarkEventsReadRequest{ .up_to_seq = seq });
        return call_and_print(arena, io, cl, "MarkEventsRead", req);
    }
    try print_usage(io);
    return 2;
}

fn cmd_envoy(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    default_as: ?[]const u8,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "token")) {
        const res = cl.call_raw(arena, "GetEnvoyToken", "{}") catch |err| {
            try render.print_out(io, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (json_out or res.status >= 300) {
            try render.print_error_or_raw(arena, io, res.status, res.body, json_out);
            return if (res.status < 300) 0 else 1;
        }
        const et = try schema.decode_arena(schema.EnvoyToken, arena, res.body);
        try render.print_out(io, "{s}\n", .{et.token});
        return 0;
    }
    if (std.mem.eql(u8, act, "send")) {
        var agent: ?[]const u8 = default_as;
        var msg_file: ?[]const u8 = null;
        var words: std.ArrayList([]const u8) = .empty;
        var idx: usize = 1;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--as") and idx + 1 < rest.len) {
                idx += 1;
                agent = rest[idx];
            } else if (std.mem.eql(u8, a, "--message-file") and idx + 1 < rest.len) {
                idx += 1;
                msg_file = rest[idx];
            } else {
                try words.append(arena, a);
            }
        }
        const text = if (msg_file) |mf|
            try read_message_file(arena, io, mf)
        else
            try std.mem.join(arena, " ", words.items);
        if (text.len == 0) return 2;
        const req = try schema.encode_alloc(arena, schema.EnvoySendRequest{
            .text = text,
            .agent = agent,
        });
        return call_and_print(arena, io, cl, "EnvoySend", req);
    }
    if (std.mem.eql(u8, act, "wait")) {
        var req = schema.EnvoyWaitRequest{};
        var idx: usize = 1;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--timeout") and idx + 1 < rest.len) {
                idx += 1;
                const secs = std.fmt.parseInt(u64, rest[idx], 10) catch 30;
                req.timeout_ms = secs *| 1000;
            } else if (req.request_id == null) {
                req.request_id = a;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        const res = cl.call_raw(arena, "EnvoyWait", body) catch |err| {
            try render.print_out(io, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (res.status >= 300) {
            try render.print_error_or_raw(arena, io, res.status, res.body, json_out);
            return 1;
        }
        const er = schema.decode_arena(schema.EnvoyReply, arena, res.body) catch {
            try render.print_out(io, "{s}\n", .{res.body});
            return 1;
        };
        if (json_out) {
            try render.print_out(io, "{s}\n", .{res.body});
        } else {
            try render.print_envoy_reply(arena, io, res.body);
        }
        return if (er.settled) 0 else 6;
    }
    if (std.mem.eql(u8, act, "read")) {
        var req = schema.EnvoyReadRequest{};
        var idx: usize = 1;
        while (idx < rest.len) : (idx += 1) {
            if (std.mem.eql(u8, rest[idx], "--from") and idx + 1 < rest.len) {
                idx += 1;
                req.from_seq = std.fmt.parseInt(u64, rest[idx], 10) catch 0;
            } else if (std.mem.eql(u8, rest[idx], "--limit") and idx + 1 < rest.len) {
                idx += 1;
                req.limit = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, io, cl, "EnvoyRead", body, json_out, render.print_transcript);
    }
    try print_usage(io);
    return 2;
}

fn cmd_history(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "rebuild")) {
        if (rest.len > 1 and reject_unknown_flags(io, rest[1..]) != 0) return 2;
        return call_and_render(arena, io, cl, "RebuildHistory", "{}", json_out, render.print_history_rebuild);
    }
    if (std.mem.eql(u8, act, "search") and rest.len >= 2) {
        var words: std.ArrayList([]const u8) = .empty;
        var sleeves: std.ArrayList([]const u8) = .empty;
        var roles: std.ArrayList(schema.HistoryRole) = .empty;
        var mode: schema.HistoryMode = .all;
        var harness: ?schema.Harness = null;
        var session: ?[]const u8 = null;
        var since_ms: ?schema.TimeMs = null;
        var until_ms: ?schema.TimeMs = null;
        var limit: ?u64 = null;
        const now_ms = std.Io.Clock.real.now(io).toMilliseconds();

        var idx: usize = 1;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--mode") and idx + 1 < rest.len) {
                idx += 1;
                mode = std.meta.stringToEnum(schema.HistoryMode, rest[idx]) orelse return 2;
            } else if (std.mem.eql(u8, a, "--sleeve") and idx + 1 < rest.len) {
                idx += 1;
                try sleeves.append(arena, rest[idx]);
            } else if (std.mem.eql(u8, a, "--harness") and idx + 1 < rest.len) {
                idx += 1;
                harness = parse_harness(rest[idx]) orelse return 2;
            } else if (std.mem.eql(u8, a, "--session") and idx + 1 < rest.len) {
                idx += 1;
                session = rest[idx];
            } else if (std.mem.eql(u8, a, "--role") and idx + 1 < rest.len) {
                idx += 1;
                const r_s = rest[idx];
                const role: schema.HistoryRole = if (std.mem.eql(u8, r_s, "user"))
                    .user
                else if (std.mem.eql(u8, r_s, "assistant"))
                    .assistant
                else if (std.mem.eql(u8, r_s, "tool-call") or std.mem.eql(u8, r_s, "tool_call"))
                    .tool_call
                else if (std.mem.eql(u8, r_s, "tool-error") or std.mem.eql(u8, r_s, "tool_error"))
                    .tool_error
                else if (std.mem.eql(u8, r_s, "compaction"))
                    .compaction
                else
                    return 2;
                try roles.append(arena, role);
            } else if (std.mem.eql(u8, a, "--since") and idx + 1 < rest.len) {
                idx += 1;
                if (parse_time_arg(rest[idx], now_ms)) |ms| since_ms = .{ .ms = ms };
            } else if (std.mem.eql(u8, a, "--until") and idx + 1 < rest.len) {
                idx += 1;
                if (parse_time_arg(rest[idx], now_ms)) |ms| until_ms = .{ .ms = ms };
            } else if (std.mem.eql(u8, a, "--limit") and idx + 1 < rest.len) {
                idx += 1;
                limit = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            } else {
                try words.append(arena, a);
            }
        }
        const query = try std.mem.join(arena, " ", words.items);
        if (query.len == 0) return 2;
        const req = try schema.encode_alloc(arena, schema.SearchHistoryRequest{
            .query = query,
            .mode = mode,
            .sleeves = sleeves.items,
            .harness = harness,
            .session = session,
            .since_ms = since_ms,
            .until_ms = until_ms,
            .roles = roles.items,
            .limit = limit,
        });
        return call_and_render(arena, io, cl, "SearchHistory", req, json_out, render.print_history_hits);
    }
    if (std.mem.eql(u8, act, "read") and rest.len >= 2) {
        var req = schema.ReadHistoryRequest{};
        var idx: usize = 1;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--doc") and idx + 1 < rest.len) {
                idx += 1;
                req.doc_id = std.fmt.parseInt(u64, rest[idx], 10) catch return 2;
            } else if (std.mem.eql(u8, a, "--from") and idx + 1 < rest.len) {
                idx += 1;
                req.from_turn = std.fmt.parseInt(u64, rest[idx], 10) catch 0;
            } else if (std.mem.eql(u8, a, "--to") and idx + 1 < rest.len) {
                idx += 1;
                req.to_turn = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            } else if (std.mem.eql(u8, a, "--after") and idx + 1 < rest.len) {
                idx += 1;
                req.after_doc = std.fmt.parseInt(u64, rest[idx], 10) catch null;
            } else if (req.session == null) {
                req.session = a;
            }
        }
        const body = try schema.encode_alloc(arena, req);
        return call_and_render(arena, io, cl, "ReadHistory", body, json_out, render.print_history_read);
    }
    try print_usage(io);
    return 2;
}

fn cmd_device(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    const act = rest[0];
    if (std.mem.eql(u8, act, "list")) {
        return call_and_render(arena, io, cl, "ListDevices", "{}", json_out, render.print_device_list);
    }
    if (std.mem.eql(u8, act, "add") and rest.len >= 2) {
        return cmd_device_add(arena, io, cl, rest[1], json_out);
    }
    if (std.mem.eql(u8, act, "pair") and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.PairDeviceRequest{ .code = rest[1] });
        return call_and_print(arena, io, cl, "PairDevice", req);
    }
    if (std.mem.eql(u8, act, "revoke") and rest.len >= 2) {
        const req = try schema.encode_alloc(arena, schema.DeviceRef{ .device_id = rest[1] });
        return call_and_print(arena, io, cl, "RevokeDevice", req);
    }
    try print_usage(io);
    return 2;
}

fn cmd_device_add(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    name: []const u8,
    json_out: bool,
) !u8 {
    const req = try schema.encode_alloc(arena, schema.AddDeviceRequest{ .name = name });
    const res = cl.call_raw(arena, "AddDevice", req) catch |err| {
        try render.print_out(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (json_out or res.status >= 300) {
        try render.print_error_or_raw(arena, io, res.status, res.body, json_out);
        return if (res.status < 300) 0 else 1;
    }
    if (schema.decode_arena(schema.PairingCode, arena, res.body)) |pc| {
        try render.print_out(io, "device={s}  code={s}  expires_at_ms={d}\n", .{ pc.name, pc.code, pc.expires_at_ms.ms });
        if (qr.encode(pc.code, .medium)) |qcode| {
            const art = try qcode.to_terminal_alloc(arena, 2, false);
            try render.print_out(io, "{s}\n", .{art});
        } else |_| {}
    } else |_| {
        try render.print_out(io, "{s}\n", .{res.body});
    }
    return 0;
}

fn cmd_hub_update(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    var req = schema.UpdateHubRequest{};
    var idx: usize = 0;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (std.mem.eql(u8, a, "--check")) {
            req.check = true;
        } else if (std.mem.eql(u8, a, "--rollback")) {
            req.rollback = true;
        } else if (std.mem.eql(u8, a, "--channel") and idx + 1 < rest.len) {
            idx += 1;
            req.channel = if (std.mem.eql(u8, rest[idx], "dev")) .dev else .stable;
        } else if (std.mem.eql(u8, a, "--version") and idx + 1 < rest.len) {
            idx += 1;
            req.version = rest[idx];
        }
    }
    const body = try schema.encode_alloc(arena, req);
    return call_and_render(arena, io, cl, "UpdateHub", body, json_out, render.print_hub_update);
}

fn cmd_node_update(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    var req = schema.UpdateNodesRequest{};
    var node_list: std.ArrayList([]const u8) = .empty;
    var idx: usize = 0;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (std.mem.eql(u8, a, "--all")) {
            req.all = true;
        } else if (std.mem.eql(u8, a, "--no-wait")) {
            req.no_wait = true;
        } else if (std.mem.eql(u8, a, "--cancel") and idx + 1 < rest.len) {
            idx += 1;
            req.cancel = rest[idx];
        } else if (std.mem.eql(u8, a, "--version") and idx + 1 < rest.len) {
            idx += 1;
            req.version = rest[idx];
        } else if (std.mem.eql(u8, a, "--channel") and idx + 1 < rest.len) {
            idx += 1;
            req.channel = if (std.mem.eql(u8, rest[idx], "dev")) .dev else .stable;
        } else if (std.mem.eql(u8, a, "--probation") and idx + 1 < rest.len) {
            idx += 1;
            req.probation_secs = std.fmt.parseInt(u64, rest[idx], 10) catch null;
        } else {
            try node_list.append(arena, a);
        }
    }
    req.nodes = node_list.items;
    if (!req.all and req.cancel == null and req.nodes.len == 0) req.all = true;
    const body = try schema.encode_alloc(arena, req);
    return call_and_render(arena, io, cl, "UpdateNodes", body, json_out, render.print_node_updates);
}

fn parse_push_spec(raw: []const u8) ?struct { local: []const u8, remote: []const u8 } {
    var search_from: usize = 0;
    if (raw.len >= 3 and std.ascii.isAlphabetic(raw[0]) and raw[1] == ':' and (raw[2] == '\\' or raw[2] == '/')) {
        search_from = 2;
    }
    const colon = std.mem.findScalarPos(u8, raw, search_from, ':') orelse return null;
    const local = raw[0..colon];
    const remote = raw[colon + 1 ..];
    if (local.len == 0 or remote.len == 0) return null;
    return .{ .local = local, .remote = remote };
}

fn cmd_job_run(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    var node_opt: ?[]const u8 = null;
    var arch_opt: ?[]const u8 = null;
    var cwd_opt: ?[]const u8 = null;
    var exclusive = false;
    var slots: u32 = 1;
    var long_slots: u32 = 0;
    var mem_bytes: u64 = 0;
    var parent_epoch: ?u64 = null;
    var ttl_ms: ?u64 = null;
    var wait_ms: ?u64 = null;
    var timeout_secs: ?u64 = null;
    var even_if_present = false;
    var on_present: schema.OnPresent = .idle;
    var maintenance = false;
    var wait_done = false;
    var with_logs = false;
    var arts: std.ArrayList([]const u8) = .empty;
    var pushes: std.ArrayList([]const u8) = .empty;
    var argv: std.ArrayList([]const u8) = .empty;

    var idx: usize = 0;
    var in_argv = false;
    while (idx < rest.len) : (idx += 1) {
        const a = rest[idx];
        if (in_argv) {
            try argv.append(arena, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            in_argv = true;
        } else if (std.mem.eql(u8, a, "--node") and idx + 1 < rest.len) {
            idx += 1;
            node_opt = rest[idx];
        } else if (std.mem.eql(u8, a, "--arch") and idx + 1 < rest.len) {
            idx += 1;
            arch_opt = rest[idx];
        } else if (std.mem.eql(u8, a, "--cwd") and idx + 1 < rest.len) {
            idx += 1;
            cwd_opt = rest[idx];
        } else if (std.mem.eql(u8, a, "--artifact") and idx + 1 < rest.len) {
            idx += 1;
            try arts.append(arena, rest[idx]);
        } else if (std.mem.eql(u8, a, "--push")) {
            const spec = require_flag_val(io, rest, &idx, a) orelse return 2;
            try pushes.append(arena, spec);
        } else if (std.mem.eql(u8, a, "--exclusive")) {
            exclusive = true;
        } else if (std.mem.eql(u8, a, "--slots") and idx + 1 < rest.len) {
            idx += 1;
            slots = std.fmt.parseInt(u32, rest[idx], 10) catch 1;
        } else if (std.mem.eql(u8, a, "--long-slots") and idx + 1 < rest.len) {
            idx += 1;
            long_slots = std.fmt.parseInt(u32, rest[idx], 10) catch 0;
        } else if (std.mem.eql(u8, a, "--mem-mib") and idx + 1 < rest.len) {
            idx += 1;
            const mib = std.fmt.parseInt(u64, rest[idx], 10) catch 0;
            mem_bytes = mib *| (1024 * 1024);
        } else if (std.mem.eql(u8, a, "--parent-epoch") and idx + 1 < rest.len) {
            idx += 1;
            parent_epoch = std.fmt.parseInt(u64, rest[idx], 10) catch null;
        } else if (std.mem.eql(u8, a, "--ttl-ms") and idx + 1 < rest.len) {
            idx += 1;
            ttl_ms = std.fmt.parseInt(u64, rest[idx], 10) catch null;
        } else if (std.mem.eql(u8, a, "--wait-ms") and idx + 1 < rest.len) {
            idx += 1;
            wait_ms = std.fmt.parseInt(u64, rest[idx], 10) catch null;
        } else if (std.mem.eql(u8, a, "--timeout") and idx + 1 < rest.len) {
            idx += 1;
            timeout_secs = std.fmt.parseInt(u64, rest[idx], 10) catch null;
        } else if (std.mem.eql(u8, a, "--even-if-present")) {
            even_if_present = true;
        } else if (std.mem.eql(u8, a, "--on-present") and idx + 1 < rest.len) {
            idx += 1;
            on_present = if (std.mem.eql(u8, rest[idx], "kill")) .kill else .idle;
        } else if (std.mem.eql(u8, a, "--maintenance")) {
            maintenance = true;
        } else if (std.mem.eql(u8, a, "--wait")) {
            wait_done = true;
        } else if (std.mem.eql(u8, a, "--logs")) {
            with_logs = true;
            wait_done = true;
        } else {
            in_argv = true;
            try argv.append(arena, a);
        }
    }
    if (argv.items.len == 0) {
        try render.print_out(io, "usage: protectorate job run [--node <id> | --arch <arch>] [--push <local:remote>]... [--exclusive] [--slots <n>] [--long-slots <n>] [--mem-mib <mib>] [--parent-epoch <ep>] [--wait] [--logs] -- <argv...>\n", .{});
        return 2;
    }

    if (pushes.items.len > 0) {
        if (arch_opt != null) {
            print_err(io, "--push cannot be used with --arch; specify --node <id>\n", .{});
            return 2;
        }
        const push_node = node_opt orelse {
            print_err(io, "--push requires --node <id>\n", .{});
            return 2;
        };
        for (pushes.items) |raw_spec| {
            const spec = parse_push_spec(raw_spec) orelse {
                print_err(io, "invalid --push spec '{s}' (expected LOCAL:REMOTE)\n", .{raw_spec});
                return 2;
            };
            const abs_local = std.Io.Dir.cwd().realPathFileAlloc(io, spec.local, arena) catch |err| {
                print_err(io, "cannot resolve local path '{s}': {s}\n", .{ spec.local, @errorName(err) });
                return 2;
            };
            const push_req = try schema.encode_alloc(arena, schema.PushNodeFileRequest{
                .node_id = push_node,
                .local_path = abs_local,
                .remote_path = spec.remote,
            });
            const pres = cl.call_raw(arena, "PushNodeFile", push_req) catch |err| {
                try render.print_out(io, "error pushing {s}: {s}\n", .{ spec.local, @errorName(err) });
                return 1;
            };
            if (pres.status >= 300) {
                try render.print_error_or_raw(arena, io, pres.status, pres.body, json_out);
                return 1;
            }
        }
    }

    const target: schema.JobTarget = if (node_opt) |n|
        .{ .node = .{ .node_id = n } }
    else
        .{ .arch = .{ .arch = arch_opt orelse "x86_64" } };

    const req = try schema.encode_alloc(arena, schema.RunJobRequest{
        .target = target,
        .argv = argv.items,
        .cwd = cwd_opt,
        .artifacts = arts.items,
        .even_if_present = even_if_present,
        .on_present = on_present,
        .maintenance = maintenance,
        .timeout_secs = timeout_secs,
        .exclusive = exclusive,
        .slots = slots,
        .long_slots = long_slots,
        .mem_bytes = mem_bytes,
        .wait_ms = wait_ms,
        .lease_ttl_ms = ttl_ms,
        .parent_epoch = parent_epoch,
    });

    const res = cl.call_raw(arena, "RunJob", req) catch |err| {
        try render.print_out(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (res.status >= 300) {
        if (json_out) {
            try render.print_out(io, "{s}\n", .{res.body});
        } else {
            try render.print_error_or_raw(arena, io, res.status, res.body, false);
        }
        return 1;
    }
    if (!wait_done) {
        if (json_out) {
            try render.print_out(io, "{s}\n", .{res.body});
        } else {
            try render.print_job_single(arena, io, res.body);
        }
        return 0;
    }

    var job = try schema.decode_arena(schema.Job, arena, res.body);
    var latest_body: []const u8 = res.body;
    const poll_req = try schema.encode_alloc(arena, schema.JobRef{ .job_id = job.id });
    var unreach_start: ?i64 = null;
    while (true) {
        const done = switch (job.state) {
            .succeeded, .failed, .interrupted, .lost, .cancelled, .abandoned => true,
            else => false,
        };
        if (done) break;
        io.sleep(.fromMilliseconds(250), .awake) catch break;
        const gres = cl.call_raw(arena, "GetJob", poll_req) catch {
            const now = std.Io.Clock.awake.now(io).toMilliseconds();
            if (unreach_start == null) unreach_start = now;
            if (now - unreach_start.? >= 60_000) return 6;
            continue;
        };
        if (gres.status >= 300) {
            const now = std.Io.Clock.awake.now(io).toMilliseconds();
            if (unreach_start == null) unreach_start = now;
            if (now - unreach_start.? >= 60_000) return 6;
            continue;
        }
        unreach_start = null;
        latest_body = gres.body;
        job = schema.decode_arena(schema.Job, arena, gres.body) catch continue;
    }

    if (!json_out) {
        try render.print_job_single(arena, io, latest_body);
    }
    if (with_logs) {
        const max_log_bytes: u64 = 4 * 1024 * 1024;
        var off: u64 = 0;
        var total_printed: u64 = 0;
        var out_buf: [4096]u8 = undefined;
        var out_w = std.Io.File.stdout().writer(io, &out_buf);
        var json_logs: std.ArrayList(u8) = .empty;
        while (total_printed < max_log_bytes) {
            const log_req = try schema.encode_alloc(arena, schema.GetJobLogRequest{
                .job_id = job.id,
                .offset = off,
                .limit = 256 * 1024,
            });
            const lres = cl.call_raw(arena, "GetJobLog", log_req) catch break;
            if (lres.status >= 300) break;
            const jl = schema.decode_arena(schema.JobLog, arena, lres.body) catch break;
            if (jl.text.len > 0) {
                const remain: usize = @intCast(max_log_bytes - total_printed);
                const chunk = jl.text[0..@min(jl.text.len, remain)];
                if (json_out) {
                    try json_logs.appendSlice(arena, chunk);
                } else {
                    try out_w.interface.writeAll(chunk);
                }
                total_printed += chunk.len;
            }
            if (jl.eof or jl.next_offset <= off) break;
            off = jl.next_offset;
        }
        if (json_out) {
            var aw: std.Io.Writer.Allocating = .init(arena);
            try aw.writer.print("{{\"job\":{s},\"logs\":", .{latest_body});
            try std.json.Stringify.encodeJsonString(json_logs.items, .{}, &aw.writer);
            try aw.writer.writeAll("}\n");
            try render.print_out(io, "{s}", .{aw.written()});
        } else if (total_printed > 0) {
            try out_w.interface.flush();
        }
    } else if (json_out) {
        try render.print_out(io, "{s}\n", .{latest_body});
    }
    return switch (job.state) {
        .succeeded => 0,
        .interrupted => 3,
        .lost => 5,
        .failed => if (job.exit_code) |ec| @intCast(@min(@as(i32, 255), @max(@as(i32, 1), ec))) else 1,
        else => 1,
    };
}

fn cmd_job_artifact(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    if (rest.len < 2) return 2;
    const job_id = rest[0];
    const rel_path = rest[1];
    var out_file: ?[]const u8 = null;
    var idx: usize = 2;
    while (idx < rest.len) : (idx += 1) {
        if (std.mem.eql(u8, rest[idx], "--out") and idx + 1 < rest.len) {
            idx += 1;
            out_file = rest[idx];
        }
    }

    if (json_out and out_file == null) {
        const req = try schema.encode_alloc(arena, schema.GetJobArtifactRequest{ .job_id = job_id, .path = rel_path });
        return call_and_print(arena, io, cl, "GetJobArtifact", req);
    }

    var all: std.ArrayList(u8) = .empty;
    var off: u64 = 0;
    while (true) {
        const req = try schema.encode_alloc(arena, schema.GetJobArtifactRequest{
            .job_id = job_id,
            .path = rel_path,
            .offset = off,
            .limit = 256 * 1024,
        });
        const res = cl.call_raw(arena, "GetJobArtifact", req) catch |err| {
            try render.print_out(io, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (res.status >= 300) {
            try render.print_error_or_raw(arena, io, res.status, res.body, false);
            return 1;
        }
        const chunk = try schema.decode_arena(schema.JobArtifactData, arena, res.body);
        if (chunk.hex.len > 0) {
            const raw = try arena.alloc(u8, chunk.hex.len / 2);
            _ = try std.fmt.hexToBytes(raw, chunk.hex);
            try all.appendSlice(arena, raw);
        }
        off = chunk.next_offset;
        if (chunk.eof or chunk.next_offset >= chunk.size_bytes) break;
    }

    if (out_file) |fp| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fp, .data = all.items });
        try render.print_out(io, "wrote {d} bytes to {s}\n", .{ all.items.len, fp });
    } else {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writer(io, &buf);
        try w.interface.writeAll(all.items);
        try w.interface.flush();
    }
    return 0;
}

fn cmd_lease(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    if (rest.len < 2) {
        try print_usage(io);
        return 2;
    }
    const act = rest[0];
    const node_id = rest[1];
    if (std.mem.eql(u8, act, "list")) {
        if (rest.len > 2 and reject_unknown_flags(io, rest[2..]) != 0) return 2;
        const req = try schema.encode_alloc(arena, schema.NodeRef{ .node_id = node_id });
        return call_and_render(arena, io, cl, "GetNodeAdmission", req, json_out, render.print_node_admission);
    }
    if (std.mem.eql(u8, act, "unquarantine")) {
        if (rest.len > 2 and reject_unknown_flags(io, rest[2..]) != 0) return 2;
        const req = try schema.encode_alloc(arena, schema.NodeRef{ .node_id = node_id });
        return call_and_print(arena, io, cl, "ClearNodeQuarantine", req);
    }
    if (std.mem.eql(u8, act, "acquire")) {
        var holder: []const u8 = "owner";
        var exclusive = false;
        var slots: u32 = 1;
        var long_slots: u32 = 0;
        var mem_bytes: u64 = 0;
        var ttl_ms: ?u64 = null;
        var wait_ms: ?u64 = null;
        var parent_epoch: ?u64 = null;
        var idx: usize = 2;
        while (idx < rest.len) : (idx += 1) {
            const a = rest[idx];
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--holder")) {
                holder = require_flag_val(io, rest, &idx, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--exclusive")) {
                exclusive = true;
            } else if (std.mem.eql(u8, a, "--slots")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                slots = parse_u32_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--long-slots")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                long_slots = parse_u32_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--mem-mib")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                const mib = parse_u64_flag(io, a, v) orelse return 2;
                mem_bytes = mib *| (1024 * 1024);
            } else if (std.mem.eql(u8, a, "--ttl-ms")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                ttl_ms = parse_u64_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--wait-ms")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                wait_ms = parse_u64_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--parent-epoch")) {
                const v = require_flag_val(io, rest, &idx, a) orelse return 2;
                parent_epoch = parse_u64_flag(io, a, v) orelse return 2;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            }
        }
        const req = try schema.encode_alloc(arena, schema.AcquireLeaseRequest{
            .node_id = node_id,
            .holder_id = holder,
            .exclusive = exclusive,
            .slots = slots,
            .long_slots = long_slots,
            .mem_bytes = mem_bytes,
            .ttl_ms = ttl_ms,
            .wait_ms = wait_ms,
            .parent_epoch = parent_epoch,
        });
        return call_and_print(arena, io, cl, "AcquireLease", req);
    }
    if (std.mem.eql(u8, act, "renew") and rest.len >= 4) {
        if (rest.len > 4 and reject_unknown_flags(io, rest[4..]) != 0) return 2;
        const ep = parse_u64_flag(io, "epoch", rest[3]) orelse return 2;
        const req = try schema.encode_alloc(arena, schema.RenewLeaseRequest{
            .node_id = node_id,
            .lease_id = rest[2],
            .epoch = ep,
        });
        return call_and_print(arena, io, cl, "RenewLease", req);
    }
    if (std.mem.eql(u8, act, "release") and rest.len >= 4) {
        if (rest.len > 4 and reject_unknown_flags(io, rest[4..]) != 0) return 2;
        const ep = parse_u64_flag(io, "epoch", rest[3]) orelse return 2;
        const req = try schema.encode_alloc(arena, schema.ReleaseLeaseRequest{
            .node_id = node_id,
            .lease_id = rest[2],
            .epoch = ep,
        });
        return call_and_print(arena, io, cl, "ReleaseLease", req);
    }
    if (std.mem.eql(u8, act, "verify") and rest.len >= 4) {
        if (rest.len > 4 and reject_unknown_flags(io, rest[4..]) != 0) return 2;
        const ep = parse_u64_flag(io, "epoch", rest[3]) orelse return 2;
        const req = try schema.encode_alloc(arena, schema.VerifyEpochRequest{
            .node_id = node_id,
            .boot_id = rest[2],
            .epoch = ep,
        });
        return call_and_print(arena, io, cl, "VerifyEpoch", req);
    }
    try print_usage(io);
    return 2;
}

fn call_and_print(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    method: []const u8,
    req_json: []const u8,
) !u8 {
    const res = cl.call_raw(arena, method, req_json) catch |err| {
        try render.print_out(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    try render.print_out(io, "{s}\n", .{res.body});
    return if (res.status < 300) 0 else 1;
}

fn call_and_render(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    method: []const u8,
    req_json: []const u8,
    json_out: bool,
    comptime formatter: anytype,
) !u8 {
    const res = cl.call_raw(arena, method, req_json) catch |err| {
        try render.print_out(io, "error: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (json_out) {
        try render.print_out(io, "{s}\n", .{res.body});
        return if (res.status < 300) 0 else 1;
    }
    if (res.status >= 300) {
        try render.print_error_or_raw(arena, io, res.status, res.body, false);
        return 1;
    }
    formatter(arena, io, res.body) catch {
        try render.print_out(io, "{s}\n", .{res.body});
    };
    return 0;
}

fn parse_harness(raw: []const u8) ?schema.Harness {
    if (std.mem.eql(u8, raw, "claude")) return .claude;
    if (std.mem.eql(u8, raw, "codex")) return .codex;
    if (std.mem.eql(u8, raw, "grok")) return .grok;
    if (std.mem.eql(u8, raw, "pi_vendor")) return .pi_vendor;
    if (std.mem.eql(u8, raw, "pi_local") or std.mem.eql(u8, raw, "pi")) return .pi_local;
    if (std.mem.eql(u8, raw, "antigravity") or std.mem.eql(u8, raw, "agy")) return .antigravity;
    return null;
}

fn parse_task_size(raw: []const u8) ?schema.TaskSize {
    const size = std.meta.stringToEnum(schema.TaskSize, raw) orelse return null;
    return if (size == .unknown) null else size;
}

fn parse_time_arg(raw: []const u8, now_ms: i64) ?i64 {
    if (raw.len == 0) return null;
    const last = raw[raw.len - 1];
    const mult: i64 = switch (last) {
        's' => 1_000,
        'm' => 60_000,
        'h' => 3_600_000,
        'd' => 86_400_000,
        else => 0,
    };
    if (mult > 0 and raw.len > 1) {
        const v = std.fmt.parseInt(i64, raw[0 .. raw.len - 1], 10) catch return null;
        return now_ms - (v *| mult);
    }
    return std.fmt.parseInt(i64, raw, 10) catch null;
}

fn read_message_file(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "-")) {
        var out: std.ArrayList(u8) = .empty;
        var tmp: [4096]u8 = undefined;
        const s: []u8 = &tmp;
        const bufs = [_][]u8{s};
        const st = std.Io.File.stdin();
        while (true) {
            const n = st.readStreaming(io, &bufs) catch break;
            if (n == 0) break;
            try out.appendSlice(arena, tmp[0..n]);
            if (out.items.len >= 4 << 20) break;
        }
        return out.items;
    }
    return try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20));
}

fn resolve_hub_home(arena: std.mem.Allocator, env: *const std.process.Environ.Map, override: ?[]const u8) ![]u8 {
    if (override) |o| return arena.dupe(u8, o);
    if (env.get("PROTECTORATE_HOME")) |e| return arena.dupe(u8, e);
    if (env.get("HOME")) |h| return std.fs.path.join(arena, &.{ h, ".local/share/protectorate" });
    if (env.get("USERPROFILE")) |h| return std.fs.path.join(arena, &.{ h, ".protectorate" });
    return arena.dupe(u8, ".protectorate");
}

fn print_err(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch {};
}

fn require_flag_val(io: std.Io, rest: []const []const u8, idx: *usize, flag: []const u8) ?[]const u8 {
    if (idx.* + 1 >= rest.len) {
        print_err(io, "missing value for {s}\n", .{flag});
        return null;
    }
    idx.* += 1;
    return rest[idx.*];
}

fn parse_u64_flag(io: std.Io, flag: []const u8, val: []const u8) ?u64 {
    return std.fmt.parseInt(u64, val, 10) catch {
        print_err(io, "invalid integer for {s}: '{s}'\n", .{ flag, val });
        return null;
    };
}

fn parse_u32_flag(io: std.Io, flag: []const u8, val: []const u8) ?u32 {
    return std.fmt.parseInt(u32, val, 10) catch {
        print_err(io, "invalid integer for {s}: '{s}'\n", .{ flag, val });
        return null;
    };
}

fn reject_unknown_flags(io: std.Io, args: []const []const u8) u8 {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) break;
        if (std.mem.startsWith(u8, a, "--")) {
            print_err(io, "unknown flag: {s}\n", .{a});
            return 2;
        }
    }
    return 0;
}

fn cmd_preview(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    if (rest.len == 0 or std.mem.eql(u8, rest[0], "list") or std.mem.eql(u8, rest[0], "ls")) {
        if (rest.len > 1 and reject_unknown_flags(io, rest[1..]) != 0) return 2;
        return try call_and_render(arena, io, cl, "ListPreviews", "{}", json_out, render.print_preview_list);
    }
    const verb = rest[0];
    if (std.mem.eql(u8, verb, "start") and rest.len >= 2) {
        const name = rest[1];
        var dir: ?[]const u8 = null;
        var cwd: ?[]const u8 = null;
        var port: ?u32 = null;
        var https = false;
        var coop = false;
        var app = false;
        var csp: ?[]const u8 = null;
        var sleeve_id: ?[]const u8 = null;
        var note: []const u8 = "";
        var argv: std.ArrayList([]const u8) = .empty;
        var i: usize = 2;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--")) {
                i += 1;
                while (i < rest.len) : (i += 1) try argv.append(arena, rest[i]);
                break;
            } else if (std.mem.eql(u8, a, "--dir")) {
                dir = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--cwd")) {
                cwd = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--port")) {
                const v = require_flag_val(io, rest, &i, a) orelse return 2;
                port = parse_u32_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--https")) {
                https = true;
            } else if (std.mem.eql(u8, a, "--coop")) {
                coop = true;
            } else if (std.mem.eql(u8, a, "--app")) {
                app = true;
            } else if (std.mem.eql(u8, a, "--csp")) {
                csp = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--sleeve")) {
                sleeve_id = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--note")) {
                note = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            }
        }
        // Resolve relative --dir from caller cwd when invoked from the owner shell.
        if (dir) |d| {
            if (!std.fs.path.isAbsolute(d)) {
                dir = std.Io.Dir.cwd().realPathFileAlloc(io, d, arena) catch d;
            }
        }
        if (cwd) |c| {
            if (!std.fs.path.isAbsolute(c)) {
                cwd = std.Io.Dir.cwd().realPathFileAlloc(io, c, arena) catch c;
            }
        }
        const body = try schema.encode_alloc(arena, schema.StartPreviewRequest{
            .name = name,
            .dir = dir,
            .argv = argv.items,
            .cwd = cwd,
            .port = port,
            .https = https,
            .coop = coop,
            .app = app,
            .csp = csp,
            .sleeve_id = sleeve_id,
            .note = note,
        });
        return try call_and_render(arena, io, cl, "StartPreview", body, json_out, render.print_preview);
    }
    if (std.mem.eql(u8, verb, "register") and rest.len >= 2) {
        const name = rest[1];
        var target_url: ?[]const u8 = null;
        var host: ?[]const u8 = null;
        var port: ?u32 = null;
        var https = false;
        var app = false;
        var csp: ?[]const u8 = null;
        var sleeve_id: ?[]const u8 = null;
        var node_id: ?[]const u8 = null;
        var note: []const u8 = "";
        var i: usize = 2;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--url") or std.mem.eql(u8, a, "--target")) {
                target_url = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--host")) {
                host = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--port")) {
                const v = require_flag_val(io, rest, &i, a) orelse return 2;
                port = parse_u32_flag(io, a, v) orelse return 2;
            } else if (std.mem.eql(u8, a, "--https")) {
                https = true;
            } else if (std.mem.eql(u8, a, "--app")) {
                app = true;
            } else if (std.mem.eql(u8, a, "--csp")) {
                csp = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--sleeve")) {
                sleeve_id = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--node")) {
                node_id = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--note")) {
                note = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            }
        }
        const body = try schema.encode_alloc(arena, schema.RegisterPreviewRequest{
            .name = name,
            .url = target_url,
            .host = host,
            .port = port,
            .https = https,
            .app = app,
            .csp = csp,
            .sleeve_id = sleeve_id,
            .node_id = node_id,
            .note = note,
        });
        return try call_and_render(arena, io, cl, "RegisterPreview", body, json_out, render.print_preview);
    }
    if ((std.mem.eql(u8, verb, "stop") or std.mem.eql(u8, verb, "rm")) and rest.len >= 2) {
        if (rest.len > 2 and reject_unknown_flags(io, rest[2..]) != 0) return 2;
        const body = try schema.encode_alloc(arena, schema.PreviewRef{ .id_or_name = rest[1] });
        return try call_and_render(arena, io, cl, "StopPreview", body, json_out, render.print_ok);
    }
    if (std.mem.eql(u8, verb, "check")) {
        var name: ?[]const u8 = null;
        for (rest[1..]) |a| {
            if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            } else if (name == null) {
                name = a;
            } else {
                print_err(io, "unexpected argument: {s}\n", .{a});
                return 2;
            }
        }
        const body = try schema.encode_alloc(arena, schema.CheckPreviewsRequest{ .name = name });
        return try call_and_render(arena, io, cl, "CheckPreviews", body, json_out, render.print_preview_health);
    }
    try render.print_out(io, "usage: protectorate preview (list | start <name> (--dir DIR | -- <argv...>) [--port N] [--https] [--coop] [--app] [--csp POLICY] [--sleeve S] [--note T] | register <name> (--url URL | --port N [--host H] [--https]) [--app] [--csp POLICY] [--node N] [--sleeve S] [--note T] | check [name] | stop <name|id>)\n", .{});
    return 2;
}

fn cmd_ext(
    arena: std.mem.Allocator,
    io: std.Io,
    cl: *const client.Client,
    rest: []const []const u8,
    json_out: bool,
) !u8 {
    if (rest.len == 0 or std.mem.eql(u8, rest[0], "list") or std.mem.eql(u8, rest[0], "ls")) {
        if (rest.len > 1 and reject_unknown_flags(io, rest[1..]) != 0) return 2;
        return try call_and_render(arena, io, cl, "ListExtensions", "{}", json_out, render.print_extension_list);
    }
    const verb = rest[0];
    if (std.mem.eql(u8, verb, "install") and rest.len >= 2) {
        const name = rest[1];
        var dir: ?[]const u8 = null;
        var no_ui = false;
        var i: usize = 2;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--dir")) {
                dir = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--no-ui")) {
                no_ui = true;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            } else {
                print_err(io, "unexpected argument: {s}\n", .{a});
                return 2;
            }
        }
        var source_dir = dir orelse {
            print_err(io, "--dir is required\n", .{});
            return 2;
        };
        if (!std.fs.path.isAbsolute(source_dir)) {
            source_dir = std.Io.Dir.cwd().realPathFileAlloc(io, source_dir, arena) catch source_dir;
        }
        const body = try schema.encode_alloc(arena, schema.InstallExtensionRequest{
            .name = name,
            .source_dir = source_dir,
            .start_ui = !no_ui,
        });
        return try call_and_render(arena, io, cl, "InstallExtension", body, json_out, render.print_extension_info);
    }
    if (std.mem.eql(u8, verb, "rm") and rest.len >= 2) {
        if (rest.len > 2 and reject_unknown_flags(io, rest[2..]) != 0) return 2;
        const body = try schema.encode_alloc(arena, schema.ExtensionRef{ .name = rest[1] });
        return try call_and_render(arena, io, cl, "RemoveExtension", body, json_out, render.print_ok);
    }
    if (std.mem.eql(u8, verb, "run") and rest.len >= 2) {
        const name = rest[1];
        var input_inline: ?[]const u8 = null;
        var input_file: ?[]const u8 = null;
        var i: usize = 2;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--")) {
                break;
            } else if (std.mem.eql(u8, a, "--input")) {
                input_inline = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.eql(u8, a, "--input-file")) {
                input_file = require_flag_val(io, rest, &i, a) orelse return 2;
            } else if (std.mem.startsWith(u8, a, "--")) {
                print_err(io, "unknown flag: {s}\n", .{a});
                return 2;
            } else {
                print_err(io, "unexpected argument: {s}\n", .{a});
                return 2;
            }
        }
        if (input_inline != null and input_file != null) {
            print_err(io, "--input and --input-file are mutually exclusive\n", .{});
            return 2;
        }
        const raw_json = if (input_file) |fp|
            try read_message_file(arena, io, fp)
        else
            input_inline orelse "{}";
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_json, .{}) catch |err| {
            print_err(io, "invalid JSON input: {s}\n", .{@errorName(err)});
            return 2;
        };
        const body = try schema.encode_alloc(arena, schema.RunExtensionRequest{
            .name = name,
            .input = .{ .val = parsed },
        });
        const res = cl.call_raw(arena, "RunExtension", body) catch |err| {
            try render.print_out(io, "error: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (res.status >= 300) {
            if (json_out) {
                try render.print_out(io, "{s}\n", .{res.body});
            } else {
                try render.print_error_or_raw(arena, io, res.status, res.body, false);
            }
            return 1;
        }
        const rr = schema.decode_arena(schema.RunExtensionResult, arena, res.body) catch {
            try render.print_out(io, "{s}\n", .{res.body});
            return 1;
        };
        if (json_out) {
            try render.print_out(io, "{s}\n", .{res.body});
            return if (rr.ok) 0 else 1;
        }
        render.print_extension_run(arena, io, res.body) catch {
            try render.print_out(io, "{s}\n", .{res.body});
        };
        return if (rr.ok) 0 else 1;
    }
    try render.print_out(io, "usage: protectorate ext (list | install <name> --dir <dir> [--no-ui] | rm <name> | run <name> [--input <json> | --input-file <path>])\n", .{});
    return 2;
}

fn print_usage(io: std.Io) !void {
    try render.print_out(
        io,
        \\protectorate - AI coding agent orchestrator & Noise_IK fleet hub
        \\
        \\usage:
        \\  protectorate serve [--home <dir>] [--listen <addr:port>] [--proxy-listen <addr:port>] [--trusted-proxy <ip>]... [--fleet-listen <addr:port>] [--no-sandbox] [--dev-token <tok>]
        \\  protectorate [--json] version | status | doctor [--refresh] | pair [<name>] | token | quota [list]
        \\  protectorate [--json] hub (info | state | prune [--dry-run] [--no-compact] | update [--check|--rollback] [--channel stable|dev] [--version <v>] | probation [--retry-rollback])
        \\  protectorate [--json] harness (update [<program>...] | login <claude|codex|grok|pi|agy> [-- <args...>])
        \\  protectorate [--json] sleeve (list | models [harness] | show <id> | spawn <name> [--harness <h|auto>] [opts] | send <id> <text> | inbox [<id>] [--drop] |
        \\                                inbox-mode <id> <open|replies> | interrupt <id> [--withdraw] | stop <id> | rm <id> | start <id> [opts] |
        \\                                resleeve <id> --harness <h> [opts] | takeover <id> [--shell] [--cols <n>] [--rows <n>] | takeover-close <id> [--resume] |
        \\                                attach <id> [--shell] | transcript <id> [opts] | wait <id>... [opts] | push <id> [opts] | diff <id> [--stat] [--base <ref>])
        \\                    spawn/start/resleeve selection: [--model <id>] [--provider <provider>] [--effort <level>]
        \\                    spawn/start Pi options: [--pi-tools <spec>]... [--pi-skill <path>]...
        \\  protectorate [--json] mail <id> <text> [--message-file <path>] (alias for sleeve send)
        \\  protectorate [--json] node (list | show <n> | set <n> --jobs any|owner|none [--note <txt>] | join-token |
        \\                              add <reg> | approve <id> [--name <n>] [--fingerprint <fp>] | rename <n> <new> | rm <n> |
        \\                              files <n> [path] [--max <n>] [--depth <d>] [--hidden] |
        \\                              push <n> <local> <remote> [--executable] | update [opts])
        \\  protectorate [--json] job (list [--node <n>] [--limit <k>] | get <id> | run [--wait] [--logs] [--push <local:remote>]... [opts] -- <argv...> | cancel <id> | logs <id> [opts] | artifact <id> <path> [--out <f>])
        \\  protectorate [--json] lease (list <node> | acquire <node> [opts] | renew <node> <lid> <ep> | release <node> <lid> <ep> | verify <node> <boot> <ep> | unquarantine <node>)
        \\  protectorate [--json] approval (list [--pending] | decide <id> allow|allow-once|allow-session|deny)
        \\  protectorate [--json] event (list [--from <seq>] [--limit <n>] | read <seq>)
        \\  protectorate [--json] envoy (send <text> [--as <name>] | wait [<rid>] [--timeout <s>] | read [opts] | token)
        \\  protectorate [--json] history (search <query> [opts] | read (--doc <id> | <session>) [opts] | rebuild)
        \\  protectorate [--json] device (list | add <name> | pair <code> | revoke <id>)
        \\  protectorate [--json] preview (list | start <name> (--dir <dir> | -- <argv...>) [--port <n>] [--https] [--coop] [--app] [--csp <policy>] | register <name> (--url <u> | --port <n>) [--app] [--csp <policy>] | check [name] | stop <name>)
        \\  protectorate [--json] ext (list | install <name> --dir <dir> [--no-ui] | rm <name> | run <name> [--input <json> | --input-file <path>])
        \\  protectorate rpc <Method> [<json>]
        \\  protectorate [--envoy] [--token-file <path>] [--as <name>] mcp
        \\
    ,
        .{},
    );
}
