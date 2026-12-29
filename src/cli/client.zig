const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const schema = @import("../api/schema.zig");

fn non_empty(val: ?[]const u8) ?[]const u8 {
    const s = val orelse return null;
    return if (s.len > 0) s else null;
}

fn resolve_home_path(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, override: ?[]const u8) ![]u8 {
    if (override) |o| return gpa.dupe(u8, o);
    if (env.get("PROTECTORATE_HOME")) |e| return gpa.dupe(u8, e);
    if (env.get("HOME")) |h| return std.fs.path.join(gpa, &.{ h, ".local/share/protectorate" });
    if (env.get("USERPROFILE")) |h| return std.fs.path.join(gpa, &.{ h, ".protectorate" });
    return gpa.dupe(u8, ".protectorate");
}

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    base_url: []const u8,
    token: ?[]const u8,

    pub const ResolveOpts = struct {
        url: ?[]const u8 = null,
        token: ?[]const u8 = null,
        token_file: ?[]const u8 = null,
        home: ?[]const u8 = null,
        prefer_envoy_token: bool = false,
    };

    pub fn resolve(
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        url_override: ?[]const u8,
        token_override: ?[]const u8,
        home_override: ?[]const u8,
    ) !Client {
        return resolve_opts(gpa, io, env, .{
            .url = url_override,
            .token = token_override,
            .home = home_override,
        });
    }

    pub fn resolve_opts(
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        opts: ResolveOpts,
    ) !Client {
        var arena_st = std.heap.ArenaAllocator.init(gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        var resolved_url: ?[]const u8 = non_empty(opts.url) orelse
            non_empty(env.get("PROTECTORATE_URL")) orelse
            non_empty(env.get("PROTECTORATE_HUB"));
        var resolved_tok: ?[]const u8 = opts.token orelse env.get("PROTECTORATE_TOKEN");
        if (resolved_tok == null) {
            if (opts.token_file) |tf| {
                if (std.Io.Dir.cwd().readFileAlloc(io, tf, a, .limited(64 * 1024))) |raw| {
                    const tr = std.mem.trim(u8, raw, " \t\r\n");
                    if (tr.len > 0) resolved_tok = tr;
                } else |_| {}
            }
        }

        if (resolved_url == null or resolved_tok == null) {
            const hp = try resolve_home_path(gpa, env, opts.home);
            defer gpa.free(hp);
            if (resolved_url == null) {
                const cfg_p = try std.fs.path.join(a, &.{ hp, "config.json" });
                if (std.Io.Dir.cwd().readFileAlloc(io, cfg_p, a, .limited(1 << 20))) |raw| {
                    if (std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})) |val| {
                        if (val == .object) {
                            if (val.object.get("listen_addr")) |la| {
                                if (la == .string) {
                                    resolved_url = try std.fmt.allocPrint(a, "http://{s}", .{la.string});
                                }
                            }
                        }
                    } else |_| {}
                } else |_| {}
            }
            if (resolved_tok == null) {
                const auth_p = try std.fs.path.join(a, &.{ hp, "auth.json" });
                if (std.Io.Dir.cwd().readFileAlloc(io, auth_p, a, .limited(1 << 20))) |raw| {
                    if (std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})) |val| {
                        if (val == .object) {
                            if (opts.prefer_envoy_token) {
                                if (val.object.get("envoy_token")) |et| {
                                    if (et == .string) resolved_tok = et.string;
                                }
                            }
                            if (resolved_tok == null) {
                                if (val.object.get("owner_token")) |ot| {
                                    if (ot == .string) resolved_tok = ot.string;
                                }
                            }
                        }
                    } else |_| {}
                } else |_| {}
            }
        }

        const final_url = std.mem.trimEnd(u8, resolved_url orelse "http://127.0.0.1:7470", "/");
        return .{
            .gpa = gpa,
            .io = io,
            .base_url = try gpa.dupe(u8, final_url),
            .token = if (resolved_tok) |t| try gpa.dupe(u8, t) else null,
        };
    }

    pub fn deinit(self: *Client) void {
        self.gpa.free(self.base_url);
        if (self.token) |t| self.gpa.free(t);
    }

    fn timeout_secs_for(method: []const u8) i64 {
        if (std.mem.eql(u8, method, "InstallExtension") or std.mem.eql(u8, method, "RemoveExtension")) {
            return 330;
        }
        if (std.mem.eql(u8, method, "RebuildHistory")) {
            return 180;
        }
        if (std.mem.eql(u8, method, "ListNodeFiles")) {
            return 45;
        }
        if (std.mem.eql(u8, method, "TakeoverTerminal") or
            std.mem.eql(u8, method, "ReadTerminal") or
            std.mem.eql(u8, method, "CloseTerminal"))
        {
            return 30;
        }
        const long_methods = [_][]const u8{
            "Wait",
            "EnvoyWait",
            "RunJob",
            "RunExtension",
            "SpawnSleeve",
            "UpdateHub",
            "UpdateNodes",
            "UpdateHarnesses",
            "GetDoctor",
            "AcquireLease",
            "GitPush",
            "RemoveSleeve",
            "StartSleeve",
            "Resleeve",
        };
        for (long_methods) |m| {
            if (std.mem.eql(u8, method, m)) return 90;
        }
        return 15;
    }

    fn apply_socket_timeout(fd: std.Io.net.Socket.Handle, secs: i64) void {
        if (comptime builtin.os.tag == .windows) {
            const win_ws = struct {
                extern "ws2_32" fn setsockopt(
                    s: usize,
                    level: c_int,
                    optname: c_int,
                    optval: *const anyopaque,
                    optlen: c_int,
                ) callconv(.winapi) c_int;
            };
            const sock: usize = switch (@typeInfo(std.Io.net.Socket.Handle)) {
                .pointer => @intFromPtr(fd),
                .int => @intCast(fd),
                else => return,
            };
            const sol_socket: c_int = 0xffff;
            const so_sndtimeo: c_int = 0x1005;
            const so_rcvtimeo: c_int = 0x1006;
            const ms_i64 = secs *| 1000;
            const ms: u32 = @intCast(@min(@as(i64, std.math.maxInt(u32)), @max(@as(i64, 1), ms_i64)));
            _ = win_ws.setsockopt(sock, sol_socket, so_rcvtimeo, @ptrCast(&ms), @sizeOf(u32));
            _ = win_ws.setsockopt(sock, sol_socket, so_sndtimeo, @ptrCast(&ms), @sizeOf(u32));
            return;
        }
        const tv: std.posix.timeval = .{
            .sec = @intCast(secs),
            .usec = 0,
        };
        if (comptime @hasDecl(std.posix.SO, "RCVTIMEO")) {
            std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
        }
        if (comptime @hasDecl(std.posix.SO, "SNDTIMEO")) {
            std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
        }
    }

    pub fn call_raw(
        self: *const Client,
        arena: std.mem.Allocator,
        method: []const u8,
        req_json: []const u8,
    ) !struct { status: u16, body: []u8 } {
        const url = try std.fmt.allocPrint(arena, "{s}/api/{s}", .{ self.base_url, method });
        const uri = try std.Uri.parse(url);
        var client: std.http.Client = .{ .allocator = arena, .io = self.io };
        defer client.deinit();

        var hdrs_buf: [2]std.http.Header = undefined;
        var hdr_n: usize = 1;
        hdrs_buf[0] = .{ .name = "content-type", .value = "application/json" };
        if (self.token) |tok| {
            hdrs_buf[1] = .{
                .name = "authorization",
                .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{tok}),
            };
            hdr_n = 2;
        }

        var req = try client.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = hdrs_buf[0..hdr_n],
            .keep_alive = false,
        });
        defer req.deinit();

        if (req.connection) |conn| {
            apply_socket_timeout(conn.stream_reader.stream.socket.handle, timeout_secs_for(method));
        }

        req.transfer_encoding = .{ .content_length = req_json.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(req_json);
        try body.end();
        try req.connection.?.flush();

        var response = try req.receiveHead(&.{});

        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        var transfer_buffer: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

        var out: std.Io.Writer.Allocating = .init(arena);
        _ = reader.streamRemaining(&out.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr().?,
            else => |e| return e,
        };

        return .{
            .status = @backingInt(response.head.status),
            .body = try arena.dupe(u8, out.written()),
        };
    }

    pub fn call(
        self: *const Client,
        arena: std.mem.Allocator,
        comptime Resp: type,
        method: []const u8,
        req_val: anytype,
    ) !Resp {
        const req_json = try schema.encode_alloc(arena, req_val);
        const res = try self.call_raw(arena, method, req_json);
        if (res.status < 200 or res.status > 299) return error.RpcError;
        return schema.decode_arena(Resp, arena, res.body);
    }
};
