const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const schema = @import("../api/schema.zig");
const listening_ports = @import("../listening_ports.zig");

pub const default_app_csp = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'";
const max_preview_persist_bytes: usize = 1 << 20;

pub const StartResult = struct {
    preview: schema.Preview,
    displaced_id: ?[]const u8 = null,
};

fn validate_csp(csp: []const u8) bool {
    if (csp.len == 0 or csp.len > 1024) return false;
    if (std.mem.trim(u8, csp, " \t").len == 0) return false;
    for (csp) |c| {
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

const tls_helper_py =
    \\import http.client, http.server, mimetypes, os, ssl, sys
    \\
    \\mimetypes.add_type("application/wasm", ".wasm")
    \\mimetypes.add_type("application/javascript", ".mjs")
    \\mimetypes.add_type("text/plain; charset=utf-8", ".wgsl")
    \\
    \\mode = sys.argv[1]
    \\port = int(sys.argv[2])
    \\cert = sys.argv[3]
    \\key = sys.argv[4]
    \\coop = sys.argv[5] == "1"
    \\target = sys.argv[6]
    \\csp = sys.argv[7] if len(sys.argv) > 7 else ""
    \\
    \\def add_headers(h):
    \\    h.send_header("Cache-Control", "no-store")
    \\    h.send_header("X-Content-Type-Options", "nosniff")
    \\    h.send_header("Referrer-Policy", "no-referrer")
    \\    if csp:
    \\        h.send_header("Content-Security-Policy", csp)
    \\    if coop:
    \\        h.send_header("Cross-Origin-Opener-Policy", "same-origin")
    \\        h.send_header("Cross-Origin-Embedder-Policy", "require-corp")
    \\
    \\if mode == "static":
    \\    class StaticHandler(http.server.SimpleHTTPRequestHandler):
    \\        def __init__(self, *args, **kwargs):
    \\            super().__init__(*args, directory=target, **kwargs)
    \\        def end_headers(self):
    \\            add_headers(self)
    \\            super().end_headers()
    \\        def log_message(self, fmt, *args):
    \\            pass
    \\    handler = StaticHandler
    \\else:
    \\    up_port = int(target)
    \\    class ProxyHandler(http.server.BaseHTTPRequestHandler):
    \\        def _proxy(self):
    \\            length = int(self.headers.get("Content-Length", "0") or "0")
    \\            body = self.rfile.read(length) if length > 0 else None
    \\            conn = http.client.HTTPConnection("127.0.0.1", up_port, timeout=30)
    \\            try:
    \\                hdrs = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "connection")}
    \\                conn.request(self.command, self.path, body=body, headers=hdrs)
    \\                resp = conn.getresponse()
    \\                data = resp.read()
    \\                self.send_response(resp.status, resp.reason)
    \\                skip = ("transfer-encoding", "connection", "content-length", "cache-control", "x-content-type-options", "referrer-policy")
    \\                for k, v in resp.getheaders():
    \\                    kl = k.lower()
    \\                    if kl in skip or (csp and kl == "content-security-policy"):
    \\                        continue
    \\                    self.send_header(k, v)
    \\                self.send_header("Content-Length", str(len(data)))
    \\                add_headers(self)
    \\                self.end_headers()
    \\                if self.command != "HEAD":
    \\                    self.wfile.write(data)
    \\            except Exception as e:
    \\                msg = ("upstream error: " + str(e)).encode("utf-8")
    \\                self.send_response(502)
    \\                self.send_header("Content-Length", str(len(msg)))
    \\                self.end_headers()
    \\                self.wfile.write(msg)
    \\            finally:
    \\                conn.close()
    \\        do_GET = _proxy
    \\        do_HEAD = _proxy
    \\        do_POST = _proxy
    \\        do_PUT = _proxy
    \\        do_DELETE = _proxy
    \\        do_PATCH = _proxy
    \\        do_OPTIONS = _proxy
    \\        def log_message(self, fmt, *args):
    \\            pass
    \\    handler = ProxyHandler
    \\
    \\class ReuseServer(http.server.ThreadingHTTPServer):
    \\    allow_reuse_address = True
    \\    daemon_threads = True
    \\
    \\srv = ReuseServer(("0.0.0.0", port), handler)
    \\ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    \\ctx.load_cert_chain(certfile=cert, keyfile=key)
    \\srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    \\srv.serve_forever()
;

const StaticServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    port: u16,
    coop: bool,
    csp: ?[]const u8 = null,
    server: std.Io.net.Server,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    active_conns: usize = 0,
    thread: ?std.Thread = null,

    fn create(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8, port: u16, coop: bool, csp: ?[]const u8) !*StaticServer {
        const addr = try std.Io.net.IpAddress.parse("0.0.0.0", port);
        var srv = try addr.listen(io, .{ .reuse_address = true });
        errdefer srv.deinit(io);
        const self = try gpa.create(StaticServer);
        errdefer gpa.destroy(self);
        const dir_dup = try gpa.dupe(u8, dir_path);
        errdefer gpa.free(dir_dup);
        const csp_dup = if (csp) |c| try gpa.dupe(u8, c) else null;
        errdefer if (csp_dup) |c| gpa.free(c);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .dir_path = dir_dup,
            .port = port,
            .coop = coop,
            .csp = csp_dup,
            .server = srv,
        };
        self.thread = try std.Thread.spawn(.{}, serve_loop, .{self});
        return self;
    }

    fn conn_done(self: *StaticServer) void {
        self.mu.lockUncancelable(self.io);
        tiger.assert(self.active_conns > 0);
        self.active_conns -= 1;
        if (self.active_conns == 0) self.cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    fn stop_and_destroy(self: *StaticServer) void {
        self.stopping.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", self.port)) |wake_addr| {
            if (wake_addr.connect(self.io, .{ .mode = .stream })) |st| {
                st.close(self.io);
            } else |_| {}
        } else |_| {}
        if (self.thread) |t| t.join();
        self.server.deinit(self.io);
        // Wait for all active connection threads before freeing shared server state.
        self.mu.lockUncancelable(self.io);
        while (self.active_conns > 0) self.cond.waitUncancelable(self.io, &self.mu);
        self.mu.unlock(self.io);
        if (self.csp) |c| self.gpa.free(c);
        self.gpa.free(self.dir_path);
        self.gpa.destroy(self);
    }

    fn serve_loop(self: *StaticServer) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.server.accept(self.io) catch {
                if (self.stopping.load(.acquire)) break;
                continue;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.mu.lockUncancelable(self.io);
            if (self.stopping.load(.acquire) or self.active_conns >= 16) {
                self.mu.unlock(self.io);
                stream.close(self.io);
                continue;
            }
            self.active_conns += 1;
            self.mu.unlock(self.io);
            if (std.Thread.spawn(.{}, handle_conn_thread, .{ self, stream })) |t| {
                t.detach();
            } else |_| {
                handle_http_conn(self, stream);
                self.conn_done();
            }
        }
    }
};

fn handle_conn_thread(srv: *StaticServer, stream: std.Io.net.Stream) void {
    defer srv.conn_done();
    handle_http_conn(srv, stream);
}

fn handle_http_conn(srv: *StaticServer, stream: std.Io.net.Stream) void {
    defer stream.close(srv.io);
    apply_probe_timeout(stream.socket.handle, 5);
    const deadline_ms = std.Io.Clock.awake.now(srv.io).toMilliseconds() + 10_000;
    var rbuf: [8192]u8 = undefined;
    var wbuf: [16384]u8 = undefined;
    var r = stream.reader(srv.io, &rbuf);
    var w = stream.writer(srv.io, &wbuf);

    const req_line = r.interface.takeDelimiter('\n') catch return orelse return;
    const trimmed = std.mem.trimEnd(u8, req_line, "\r");
    var parts = std.mem.splitScalar(u8, trimmed, ' ');
    const method = parts.next() orelse return;
    const raw_target = parts.next() orelse return;
    // Drain headers with bounded wall-clock deadline.
    while (true) {
        if (srv.stopping.load(.acquire) or std.Io.Clock.awake.now(srv.io).toMilliseconds() >= deadline_ms) return;
        const hline = r.interface.takeDelimiter('\n') catch break orelse break;
        if (std.mem.trimEnd(u8, hline, "\r").len == 0) break;
    }

    const is_head = std.mem.eql(u8, method, "HEAD");
    if (!std.mem.eql(u8, method, "GET") and !is_head) {
        write_simple_resp(&w.interface, "405 Method Not Allowed", "method not allowed\n", srv.coop, srv.csp, is_head);
        return;
    }

    const path_only = if (std.mem.findScalar(u8, raw_target, '?')) |q| raw_target[0..q] else raw_target;
    var rel_buf: [1024]u8 = undefined;
    const rel = sanitize_url_path(path_only, &rel_buf) orelse {
        write_simple_resp(&w.interface, "400 Bad Request", "bad path\n", srv.coop, srv.csp, is_head);
        return;
    };

    var arena_st = std.heap.ArenaAllocator.init(srv.gpa);
    defer arena_st.deinit();
    const a = arena_st.allocator();

    var dir = std.Io.Dir.cwd().openDir(srv.io, srv.dir_path, .{}) catch {
        write_simple_resp(&w.interface, "500 Internal Server Error", "dir unavailable\n", srv.coop, srv.csp, is_head);
        return;
    };
    defer dir.close(srv.io);

    var target_rel: []const u8 = if (rel.len == 0) "index.html" else rel;
    var file = dir.openFile(srv.io, target_rel, .{}) catch |err| switch (err) {
        error.IsDir => blk: {
            target_rel = std.fmt.allocPrint(a, "{s}/index.html", .{target_rel}) catch {
                write_simple_resp(&w.interface, "404 Not Found", "not found\n", srv.coop, srv.csp, is_head);
                return;
            };
            break :blk dir.openFile(srv.io, target_rel, .{}) catch {
                write_simple_resp(&w.interface, "404 Not Found", "not found\n", srv.coop, srv.csp, is_head);
                return;
            };
        },
        else => {
            // Check if rel is a directory (some platforms return FileNotFound or NotDir on openFile)
            if (dir.openDir(srv.io, target_rel, .{})) |sub_val| {
                var sub = sub_val;
                sub.close(srv.io);
                target_rel = std.fmt.allocPrint(a, "{s}/index.html", .{target_rel}) catch {
                    write_simple_resp(&w.interface, "404 Not Found", "not found\n", srv.coop, srv.csp, is_head);
                    return;
                };
                if (dir.openFile(srv.io, target_rel, .{})) |idx_f| {
                    // opened index.html inside subdir
                    serve_open_file(srv.io, idx_f, target_rel, &w.interface, srv.coop, srv.csp, is_head, &srv.stopping, deadline_ms);
                    return;
                } else |_| {}
            } else |_| {}
            write_simple_resp(&w.interface, "404 Not Found", "not found\n", srv.coop, srv.csp, is_head);
            return;
        },
    };
    if (file.stat(srv.io)) |st| {
        if (st.kind == .directory) {
            file.close(srv.io);
            target_rel = std.fmt.allocPrint(a, "{s}/index.html", .{target_rel}) catch {
                write_simple_resp(&w.interface, "404 Not Found", "not found\n", srv.coop, srv.csp, is_head);
                return;
            };
            file = dir.openFile(srv.io, target_rel, .{}) catch {
                write_simple_resp(&w.interface, "404 Not Found", "not found\n", srv.coop, srv.csp, is_head);
                return;
            };
        }
    } else |_| {}
    serve_open_file(srv.io, file, target_rel, &w.interface, srv.coop, srv.csp, is_head, &srv.stopping, deadline_ms);
}

fn serve_open_file(
    io: std.Io,
    file_in: std.Io.File,
    rel_name: []const u8,
    out: anytype,
    coop: bool,
    csp: ?[]const u8,
    is_head: bool,
    stopping: *const std.atomic.Value(bool),
    deadline_ms: i64,
) void {
    var file = file_in;
    defer file.close(io);
    const len = file.length(io) catch {
        write_simple_resp(out, "500 Internal Server Error", "stat failed\n", coop, csp, is_head);
        return;
    };
    const mime = mime_for_path(rel_name);
    out.print(
        "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n",
        .{ mime, len },
    ) catch return;
    if (csp) |c| {
        if (c.len > 0) {
            out.print("Content-Security-Policy: {s}\r\n", .{c}) catch return;
        }
    }
    if (coop) {
        out.writeAll("Cross-Origin-Opener-Policy: same-origin\r\nCross-Origin-Embedder-Policy: require-corp\r\n") catch return;
    }
    out.writeAll("\r\n") catch return;
    if (!is_head) {
        var fbuf: [16384]u8 = undefined;
        var off: u64 = 0;
        while (off < len) {
            if (stopping.load(.acquire) or std.Io.Clock.awake.now(io).toMilliseconds() >= deadline_ms) break;
            const want: usize = @intCast(@min(@as(u64, fbuf.len), len - off));
            const n = file.readPositionalAll(io, fbuf[0..want], off) catch break;
            if (n == 0) break;
            out.writeAll(fbuf[0..n]) catch break;
            off += n;
        }
    }
    out.flush() catch {};
}

fn write_simple_resp(out: anytype, status: []const u8, body: []const u8, coop: bool, csp: ?[]const u8, is_head: bool) void {
    out.print(
        "HTTP/1.1 {s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n",
        .{ status, body.len },
    ) catch return;
    if (csp) |c| {
        if (c.len > 0) {
            out.print("Content-Security-Policy: {s}\r\n", .{c}) catch return;
        }
    }
    if (coop) {
        out.writeAll("Cross-Origin-Opener-Policy: same-origin\r\nCross-Origin-Embedder-Policy: require-corp\r\n") catch return;
    }
    out.writeAll("\r\n") catch return;
    if (!is_head) out.writeAll(body) catch {};
    out.flush() catch {};
}

fn sanitize_url_path(raw: []const u8, buf: []u8) ?[]const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        var c = raw[i];
        if (c == '%' and i + 2 < raw.len) {
            const hi = hex_nibble(raw[i + 1]) orelse return null;
            const lo = hex_nibble(raw[i + 2]) orelse return null;
            c = (hi << 4) | lo;
            i += 3;
        } else {
            i += 1;
        }
        if (c == 0 or c == '\\') return null;
        if (out_len >= buf.len) return null;
        buf[out_len] = c;
        out_len += 1;
    }
    const decoded = std.mem.trim(u8, buf[0..out_len], "/");
    var segs = std.mem.splitScalar(u8, decoded, '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return null;
    }
    return decoded;
}

fn hex_nibble(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn mime_for_path(p: []const u8) []const u8 {
    if (std.mem.endsWith(u8, p, ".html") or std.mem.endsWith(u8, p, ".htm")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, p, ".js") or std.mem.endsWith(u8, p, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, p, ".wasm")) return "application/wasm";
    if (std.mem.endsWith(u8, p, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, p, ".json")) return "application/json; charset=utf-8";
    if (std.mem.endsWith(u8, p, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, p, ".png")) return "image/png";
    if (std.mem.endsWith(u8, p, ".jpg") or std.mem.endsWith(u8, p, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, p, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, p, ".ico")) return "image/x-icon";
    if (std.mem.endsWith(u8, p, ".woff2")) return "font/woff2";
    if (std.mem.endsWith(u8, p, ".ttf")) return "font/ttf";
    if (std.mem.endsWith(u8, p, ".wgsl") or std.mem.endsWith(u8, p, ".txt") or std.mem.endsWith(u8, p, ".md")) return "text/plain; charset=utf-8";
    return "application/octet-stream";
}

const PgidType = if (builtin.os.tag != .windows) std.posix.pid_t else i32;

const ManagedEntry = struct {
    id: []u8,
    name: []u8,
    kind: schema.PreviewKind,
    url: []u8,
    host: []u8,
    port: u32,
    app_port: ?u16 = null,
    https: bool,
    coop: bool,
    app: bool = false,
    csp: ?[]u8 = null,
    sleeve_id: ?[]u8 = null,
    node_id: ?[]u8 = null,
    dir: ?[]u8 = null,
    command: [][]u8 = &.{},
    started_at_ms: i64,
    note: []u8,
    static_srv: ?*StaticServer = null,
    child: ?std.process.Child = null,
    child_pgid: ?PgidType = null,
    proxy_child: ?std.process.Child = null,
    proxy_pgid: ?PgidType = null,

    fn stop_runtime(self: *ManagedEntry, io: std.Io) void {
        if (self.static_srv) |srv| {
            srv.stop_and_destroy();
            self.static_srv = null;
        }
        kill_child_pgid(io, &self.proxy_child, &self.proxy_pgid);
        kill_child_pgid(io, &self.child, &self.child_pgid);
    }

    fn free_fields(self: *ManagedEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.url);
        gpa.free(self.host);
        if (self.csp) |c| gpa.free(c);
        if (self.sleeve_id) |s| gpa.free(s);
        if (self.node_id) |n| gpa.free(n);
        if (self.dir) |d| gpa.free(d);
        for (self.command) |c| gpa.free(c);
        if (self.command.len > 0) gpa.free(self.command);
        gpa.free(self.note);
    }

    fn is_alive_local(self: *ManagedEntry, io: std.Io) bool {
        switch (self.kind) {
            .static => {
                if (self.static_srv != null) return true;
                if (self.proxy_child) |*pc| return child_alive(io, pc);
                return false;
            },
            .command => {
                if (self.child) |*ch| {
                    if (!child_alive(io, ch)) return false;
                } else return false;
                if (self.proxy_child) |*pc| {
                    if (!child_alive(io, pc)) return false;
                }
                return true;
            },
            .external, .unknown => return false,
        }
    }

    fn to_schema_with_alive(self: *ManagedEntry, arena: std.mem.Allocator, alive: bool) !schema.Preview {
        const cmd = try arena.alloc([]const u8, self.command.len);
        for (self.command, 0..) |c, i| cmd[i] = try arena.dupe(u8, c);
        return .{
            .id = try arena.dupe(u8, self.id),
            .name = try arena.dupe(u8, self.name),
            .kind = self.kind,
            .url = try arena.dupe(u8, self.url),
            .host = try arena.dupe(u8, self.host),
            .port = self.port,
            .https = self.https,
            .coop = self.coop,
            .app = self.app,
            .csp = if (self.csp) |c| try arena.dupe(u8, c) else null,
            .alive = alive,
            .sleeve_id = if (self.sleeve_id) |s| try arena.dupe(u8, s) else null,
            .node_id = if (self.node_id) |n| try arena.dupe(u8, n) else null,
            .dir = if (self.dir) |d| try arena.dupe(u8, d) else null,
            .command = cmd,
            .started_at_ms = .{ .ms = self.started_at_ms },
            .note = try arena.dupe(u8, self.note),
        };
    }
};

fn kill_child(io: std.Io, ch: *std.process.Child) void {
    if (ch.id) |id| {
        if (comptime builtin.os.tag != .windows) {
            std.posix.kill(-id, .TERM) catch {};
            std.posix.kill(-id, .KILL) catch {};
        }
        ch.kill(io);
    }
}

fn kill_child_pgid(io: std.Io, ch_opt: *?std.process.Child, pgid_opt: *?PgidType) void {
    if (ch_opt.*) |*ch| {
        kill_child(io, ch);
        ch_opt.* = null;
    }
    if (comptime builtin.os.tag != .windows) {
        if (pgid_opt.*) |pgid| {
            std.posix.kill(-pgid, .TERM) catch {};
            std.posix.kill(-pgid, .KILL) catch {};
        }
    }
    pgid_opt.* = null;
}

fn child_alive(io: std.Io, ch: *std.process.Child) bool {
    const id = ch.id orelse return false;
    if (comptime builtin.os.tag == .linux) {
        var status: i32 = 0;
        while (true) {
            const rc = std.os.linux.waitpid(id, &status, std.os.linux.W.NOHANG);
            const signed: isize = @bitCast(rc);
            if (signed == 0) return true;
            if (signed < 0 and std.os.linux.errno(rc) == .INTR) continue;
            ch.id = null;
            return false;
        }
    }
    _ = io;
    return true;
}

fn probe_external_alive(io: std.Io, host_in: []const u8, port: u32) bool {
    if (port == 0 or port > 65535) return false;
    const port16: u16 = @intCast(port);
    const addr = resolve_probe_address(io, host_in, port16) orelse return false;
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const family: u32 = switch (addr) {
            .ip4 => linux.AF.INET,
            .ip6 => linux.AF.INET6,
        };
        const sock_rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(sock_rc) != .SUCCESS) return false;
        const fd: i32 = @intCast(sock_rc);
        defer _ = linux.close(fd);
        const conn_rc = switch (addr) {
            .ip4 => |v4| blk: {
                const sa = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, v4.port), .addr = @bitCast(v4.bytes) };
                break :blk linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in));
            },
            .ip6 => |v6| blk: {
                const sa = linux.sockaddr.in6{ .family = linux.AF.INET6, .port = std.mem.nativeToBig(u16, v6.port), .flowinfo = 0, .addr = v6.bytes, .scope_id = 0 };
                break :blk linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in6));
            },
        };
        const err = linux.errno(conn_rc);
        if (err == .SUCCESS) return true;
        if (err != .INPROGRESS and err != .ALREADY and err != .INTR) return false;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
        const prc = std.posix.poll(&fds, 250) catch return false;
        if (prc == 0) return false;
        var sock_err: c_int = 0;
        var sz: linux.socklen_t = @sizeOf(c_int);
        const gsrc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&sock_err).ptr, &sz);
        if (linux.errno(gsrc) != .SUCCESS) return false;
        return sock_err == 0;
    }
    if (addr.connect(io, .{ .mode = .stream })) |st| {
        st.close(io);
        return true;
    } else |_| return false;
}

const HttpProbeResult = struct {
    alive: bool,
    status: ?u16 = null,
    err: ?[]const u8 = null,
};

fn normalize_probe_host(host_in: []const u8) []const u8 {
    if (std.mem.eql(u8, host_in, "0.0.0.0")) return "127.0.0.1";
    if (std.mem.eql(u8, host_in, "::")) return "::1";
    if (std.mem.eql(u8, host_in, "localhost")) return "127.0.0.1";
    return std.mem.trim(u8, host_in, "[]");
}

fn resolve_probe_address(io: std.Io, host_in: []const u8, port: u16) ?std.Io.net.IpAddress {
    const probe_host = normalize_probe_host(host_in);
    if (std.Io.net.IpAddress.parse(probe_host, port)) |addr| return addr else |_| {}
    const host = std.Io.net.HostName.init(probe_host) catch return null;
    var buffer: [32]std.Io.net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buffer);
    host.lookup(io, &queue, .{ .port = port }) catch return null;
    while (queue.getOneUncancelable(io)) |item| switch (item) {
        .address => |addr| return addr,
        .canonical_name => {},
    } else |_| {}
    return null;
}

fn parse_http_status(bytes: []const u8) ?u16 {
    const line_end = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
    const line = std.mem.trimEnd(u8, bytes[0..line_end], "\r");
    if (!std.mem.startsWith(u8, line, "HTTP/")) return null;
    const sp = std.mem.findScalar(u8, line, ' ') orelse return null;
    const rest = std.mem.trimStart(u8, line[sp + 1 ..], " ");
    if (rest.len < 3) return null;
    const code = std.fmt.parseInt(u16, rest[0..3], 10) catch return null;
    if (code < 100 or code > 599) return null;
    return code;
}

fn sanitize_host_header(arena: std.mem.Allocator, host_in: []const u8, port: u16) ![]const u8 {
    const trimmed = std.mem.trim(u8, host_in, "[]");
    for (trimmed) |c| {
        if (c <= 0x20 or c >= 0x7f) return "127.0.0.1";
    }
    if (std.mem.findScalar(u8, trimmed, ':') != null) {
        return std.fmt.allocPrint(arena, "[{s}]:{d}", .{ trimmed, port });
    }
    return std.fmt.allocPrint(arena, "{s}:{d}", .{ trimmed, port });
}

fn apply_probe_timeout(fd: std.Io.net.Socket.Handle, secs: i64) void {
    if (comptime builtin.os.tag == .windows) return;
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

fn probe_http_head(
    arena: std.mem.Allocator,
    io: std.Io,
    host_in: []const u8,
    port: u32,
) HttpProbeResult {
    if (port == 0 or port > 65535) return .{ .alive = false, .err = "invalid port" };
    const port16: u16 = @intCast(port);
    const addr = resolve_probe_address(io, host_in, port16) orelse {
        return .{ .alive = false, .err = "unresolvable host" };
    };
    const host_hdr = sanitize_host_header(arena, host_in, port16) catch "127.0.0.1";
    var req_buf: [512]u8 = undefined;
    const req = std.fmt.bufPrint(
        &req_buf,
        "HEAD / HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n",
        .{host_hdr},
    ) catch return .{ .alive = false, .err = "host header too long" };

    var resp_buf: [512]u8 = undefined;

    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const family: u32 = switch (addr) {
            .ip4 => linux.AF.INET,
            .ip6 => linux.AF.INET6,
        };
        const sock_rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(sock_rc) != .SUCCESS) return .{ .alive = false, .err = "socket failed" };
        const fd: i32 = @intCast(sock_rc);
        defer _ = linux.close(fd);
        const conn_rc = switch (addr) {
            .ip4 => |v4| blk: {
                const sa = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, v4.port), .addr = @bitCast(v4.bytes) };
                break :blk linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in));
            },
            .ip6 => |v6| blk: {
                const sa = linux.sockaddr.in6{ .family = linux.AF.INET6, .port = std.mem.nativeToBig(u16, v6.port), .flowinfo = 0, .addr = v6.bytes, .scope_id = 0 };
                break :blk linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in6));
            },
        };
        const cerr = linux.errno(conn_rc);
        if (cerr != .SUCCESS) {
            if (cerr != .INPROGRESS and cerr != .ALREADY and cerr != .INTR) {
                return .{ .alive = false, .err = "connect failed" };
            }
            var pfds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            const prc = std.posix.poll(&pfds, 2000) catch return .{ .alive = false, .err = "connect timeout" };
            if (prc == 0) return .{ .alive = false, .err = "connect timeout" };
            var sock_err: c_int = 0;
            var sz: linux.socklen_t = @sizeOf(c_int);
            const gsrc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&sock_err).ptr, &sz);
            if (linux.errno(gsrc) != .SUCCESS or sock_err != 0) {
                return .{ .alive = false, .err = "connect failed" };
            }
        }
        const deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + 2000;
        var sent: usize = 0;
        while (sent < req.len) {
            const left = deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
            if (left <= 0) return .{ .alive = false, .err = "send timeout" };
            var wfds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            const prc = std.posix.poll(&wfds, @intCast(left)) catch return .{ .alive = false, .err = "send failed" };
            if (prc == 0) return .{ .alive = false, .err = "send timeout" };
            const rem = req[sent..];
            const wrc = linux.write(fd, rem.ptr, rem.len);
            const werr = linux.errno(wrc);
            if (werr == .AGAIN or werr == .INTR) continue;
            if (werr != .SUCCESS or wrc == 0) return .{ .alive = false, .err = "send failed" };
            sent += wrc;
        }
        var got: usize = 0;
        while (got < resp_buf.len) {
            const left = deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
            if (left <= 0) break;
            var rfds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const prc = std.posix.poll(&rfds, @intCast(left)) catch break;
            if (prc == 0) break;
            const dst = resp_buf[got..];
            const rrc = linux.read(fd, dst.ptr, dst.len);
            const rerr = linux.errno(rrc);
            if (rerr == .AGAIN or rerr == .INTR) continue;
            if (rerr != .SUCCESS or rrc == 0) break;
            got += rrc;
            if (std.mem.findScalar(u8, resp_buf[0..got], '\n') != null) break;
        }
        if (got == 0) return .{ .alive = false, .err = "empty response" };
        if (parse_http_status(resp_buf[0..got])) |code| {
            return .{ .alive = true, .status = code };
        }
        return .{ .alive = false, .err = "invalid http response" };
    }

    const stream = addr.connect(io, .{ .mode = .stream }) catch {
        return .{ .alive = false, .err = "connect failed" };
    };
    defer stream.close(io);
    apply_probe_timeout(stream.socket.handle, 2);

    var wbuf: [512]u8 = undefined;
    var rbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(req) catch return .{ .alive = false, .err = "send failed" };
    w.interface.flush() catch return .{ .alive = false, .err = "send failed" };

    var r = stream.reader(io, &rbuf);
    const line_opt = r.interface.takeDelimiter('\n') catch return .{ .alive = false, .err = "recv failed" };
    const line = line_opt orelse {
        return .{ .alive = false, .err = "empty response" };
    };
    if (parse_http_status(line)) |code| {
        return .{ .alive = true, .status = code };
    }
    return .{ .alive = false, .err = "invalid http response" };
}

pub const HealthCheck = struct {
    name: []const u8,
    url: []const u8,
    kind: schema.PreviewKind,
    alive: bool,
    http_status: ?u16 = null,
    latency_ms: u64 = 0,
    err: ?[]const u8 = null,
};

const ExternalPersist = struct {
    id: []const u8,
    name: []const u8,
    url: []const u8,
    host: []const u8,
    port: u32,
    https: bool = false,
    app: bool = false,
    csp: ?[]const u8 = null,
    sleeve_id: ?[]const u8 = null,
    node_id: ?[]const u8 = null,
    started_at_ms: i64 = 0,
    note: []const u8 = "",
};

const StaticAppPersist = struct {
    name: []const u8,
    dir: []const u8,
    port: u32,
    https: bool = false,
    coop: bool = false,
    csp: ?[]const u8 = null,
    sleeve_id: ?[]const u8 = null,
    note: []const u8 = "",
};

pub const PreviewManager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    previews_dir: []const u8,
    port_min: u32,
    port_max: u32,
    default_host: []u8,
    mu: std.Io.Mutex = .init,
    entries: std.ArrayList(*ManagedEntry) = .empty,
    next_id: u64 = 1,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        previews_dir: []const u8,
        port_min: u32,
        port_max: u32,
        default_host: []const u8,
    ) !PreviewManager {
        try std.Io.Dir.cwd().createDirPath(io, previews_dir);
        const pmin = if (port_min >= 1024 and port_min <= 65000) port_min else 8100;
        const pmax = if (port_max >= pmin and port_max <= 65535) port_max else pmin + 99;
        var pm = PreviewManager{
            .gpa = gpa,
            .io = io,
            .previews_dir = try gpa.dupe(u8, previews_dir),
            .port_min = pmin,
            .port_max = pmax,
            .default_host = try gpa.dupe(u8, if (default_host.len > 0) default_host else "127.0.0.1"),
        };
        pm.load_externals();
        return pm;
    }

    pub fn deinit(self: *PreviewManager) void {
        self.mu.lockUncancelable(self.io);
        for (self.entries.items) |e| {
            e.stop_runtime(self.io);
            e.free_fields(self.gpa);
            self.gpa.destroy(e);
        }
        self.entries.deinit(self.gpa);
        self.mu.unlock(self.io);
        self.gpa.free(self.previews_dir);
        self.gpa.free(self.default_host);
    }

    pub fn ca_cert_path(self: *const PreviewManager, arena: std.mem.Allocator) !?[]const u8 {
        const p = try std.fs.path.join(arena, &.{ self.previews_dir, "ca.crt" });
        if (std.Io.Dir.cwd().statFile(self.io, p, .{})) |st| {
            if (st.kind == .file) return p;
        } else |_| {}
        return null;
    }

    pub fn list(self: *PreviewManager, arena: std.mem.Allocator) ![]schema.Preview {
        const ExtTarget = struct { idx: usize, host: []const u8, port: u32 };
        var exts: std.ArrayList(ExtTarget) = .empty;
        const out = blk: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            const slice = try arena.alloc(schema.Preview, self.entries.items.len);
            for (self.entries.items, 0..) |e, i| {
                if (e.kind == .external) {
                    slice[i] = try e.to_schema_with_alive(arena, false);
                    try exts.append(arena, .{ .idx = i, .host = slice[i].host, .port = slice[i].port });
                } else {
                    slice[i] = try e.to_schema_with_alive(arena, e.is_alive_local(self.io));
                }
            }
            break :blk slice;
        };
        for (exts.items) |ext| {
            out[ext.idx].alive = probe_external_alive(self.io, ext.host, ext.port);
        }
        return out;
    }

    pub fn check_health(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        name_filter: ?[]const u8,
    ) ![]HealthCheck {
        const Snapshot = struct {
            name: []const u8,
            url: []const u8,
            host: []const u8,
            port: u32,
            app_port: ?u16,
            https: bool,
            kind: schema.PreviewKind,
            alive_local: bool,
        };
        var snaps: std.ArrayList(Snapshot) = .empty;
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (self.entries.items) |e| {
                if (name_filter) |nf| {
                    if (!std.mem.eql(u8, e.name, nf)) continue;
                }
                const alive_local = switch (e.kind) {
                    .static, .command => e.is_alive_local(self.io),
                    .external, .unknown => false,
                };
                try snaps.append(arena, .{
                    .name = try arena.dupe(u8, e.name),
                    .url = try arena.dupe(u8, e.url),
                    .host = try arena.dupe(u8, e.host),
                    .port = e.port,
                    .app_port = e.app_port,
                    .https = e.https,
                    .kind = e.kind,
                    .alive_local = alive_local,
                });
            }
        }

        const out = try arena.alloc(HealthCheck, snaps.items.len);
        for (snaps.items, 0..) |snap, i| {
            const is_managed = snap.kind == .static or snap.kind == .command;
            if (is_managed and !snap.alive_local) {
                out[i] = .{
                    .name = snap.name,
                    .url = snap.url,
                    .kind = snap.kind,
                    .alive = false,
                    .http_status = null,
                    .latency_ms = 0,
                    .err = "process exited",
                };
                continue;
            }
            const t0 = std.Io.Clock.awake.now(self.io).toMilliseconds();
            if (!snap.https) {
                const res = probe_http_head(arena, self.io, snap.host, snap.port);
                const lat: u64 = @intCast(@max(@as(i64, 0), std.Io.Clock.awake.now(self.io).toMilliseconds() - t0));
                out[i] = .{
                    .name = snap.name,
                    .url = snap.url,
                    .kind = snap.kind,
                    .alive = res.alive,
                    .http_status = res.status,
                    .latency_ms = lat,
                    .err = res.err,
                };
            } else if (snap.app_port) |ap| {
                const res = probe_http_head(arena, self.io, "127.0.0.1", ap);
                const lat: u64 = @intCast(@max(@as(i64, 0), std.Io.Clock.awake.now(self.io).toMilliseconds() - t0));
                out[i] = .{
                    .name = snap.name,
                    .url = snap.url,
                    .kind = snap.kind,
                    .alive = res.alive and snap.alive_local,
                    .http_status = res.status,
                    .latency_ms = lat,
                    .err = res.err,
                };
            } else {
                const connected = probe_external_alive(self.io, snap.host, snap.port);
                const lat: u64 = @intCast(@max(@as(i64, 0), std.Io.Clock.awake.now(self.io).toMilliseconds() - t0));
                out[i] = .{
                    .name = snap.name,
                    .url = snap.url,
                    .kind = snap.kind,
                    .alive = if (is_managed) (connected and snap.alive_local) else connected,
                    .http_status = null,
                    .latency_ms = lat,
                    .err = if (connected) "https tcp ok" else "connect failed",
                };
            }
        }
        return out;
    }

    pub fn has_port_on_hub(self: *PreviewManager, port: u32) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |e| {
            if (e.node_id == null and (e.port == port or (e.app_port != null and e.app_port.? == port))) return true;
        }
        return false;
    }

    pub fn start(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        req: schema.StartPreviewRequest,
        caller_sleeve: ?[]const u8,
    ) !schema.Preview {
        return (try self.start_replacing(arena, env, req, caller_sleeve)).preview;
    }

    pub fn start_replacing(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        req: schema.StartPreviewRequest,
        caller_sleeve: ?[]const u8,
    ) !StartResult {
        return self.start_impl(arena, env, req, caller_sleeve, true);
    }

    fn start_impl(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        req: schema.StartPreviewRequest,
        caller_sleeve: ?[]const u8,
        persist_static: bool,
    ) !StartResult {
        const clean_name = std.mem.trim(u8, req.name, " \t\r\n");
        if (!is_valid_preview_name(clean_name)) return error.InvalidName;
        if (caller_sleeve) |cs| {
            if (req.sleeve_id) |rs| {
                if (!std.mem.eql(u8, rs, cs)) return error.OwnershipMismatch;
            }
        }
        const has_dir = req.dir != null and req.dir.?.len > 0;
        const has_argv = req.argv.len > 0;
        if (!has_dir and !has_argv) return error.MissingTarget;
        if (has_dir and has_argv) return error.AmbiguousTarget;

        const effective_csp: ?[]const u8 = if (req.csp) |c| blk: {
            if (!validate_csp(c)) return error.InvalidCsp;
            if (!has_dir and !req.https) return error.InvalidCsp;
            break :blk c;
        } else if (has_dir and req.app)
            default_app_csp
        else
            null;

        if (has_dir) {
            var d = std.Io.Dir.cwd().openDir(self.io, req.dir.?, .{}) catch return error.DirNotFound;
            d.close(self.io);
        }

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        if (caller_sleeve) |cs| {
            if (!self.can_modify_name_locked(clean_name, cs)) return error.OwnershipMismatch;
        }

        const host = self.default_host;
        const cert_paths: ?CertPaths = if (req.https) try self.ensure_tls_cert(arena, host) else null;

        const displaced_id = try self.remove_by_name_locked_impl(arena, clean_name, persist_static);

        const public_port: u16 = try self.alloc_port_locked(req.port);
        const app_port: u16 = if (!has_dir and req.https) try self.alloc_port_locked_excluding(null, public_port) else public_port;
        const scheme: []const u8 = if (req.https) "https" else "http";
        const effective_sleeve = caller_sleeve orelse req.sleeve_id;
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        const entry = blk: {
            const url = try std.fmt.allocPrint(self.gpa, "{s}://{s}:{d}/", .{ scheme, host, public_port });
            errdefer self.gpa.free(url);
            const id = try std.fmt.allocPrint(self.gpa, "prv-{d}-{d}", .{ now_ms, self.next_id });
            errdefer self.gpa.free(id);
            const name_dup = try self.gpa.dupe(u8, clean_name);
            errdefer self.gpa.free(name_dup);
            const host_dup = try self.gpa.dupe(u8, host);
            errdefer self.gpa.free(host_dup);
            const csp_dup = if (effective_csp) |c| try self.gpa.dupe(u8, c) else null;
            errdefer if (csp_dup) |c| self.gpa.free(c);
            const sleeve_dup = if (effective_sleeve) |s| try self.gpa.dupe(u8, s) else null;
            errdefer if (sleeve_dup) |s| self.gpa.free(s);
            const dir_dup = if (req.dir) |d| try self.gpa.dupe(u8, d) else null;
            errdefer if (dir_dup) |d| self.gpa.free(d);
            const cmd_copy = try self.gpa.alloc([]u8, req.argv.len);
            var cmd_init: usize = 0;
            errdefer {
                for (cmd_copy[0..cmd_init]) |c| self.gpa.free(c);
                if (cmd_copy.len > 0) self.gpa.free(cmd_copy);
            }
            for (req.argv, 0..) |arg, idx| {
                cmd_copy[idx] = try self.gpa.dupe(u8, arg);
                cmd_init += 1;
            }
            const note_dup = try self.gpa.dupe(u8, req.note);
            errdefer self.gpa.free(note_dup);
            const e = try self.gpa.create(ManagedEntry);
            e.* = .{
                .id = id,
                .name = name_dup,
                .kind = if (has_dir) .static else .command,
                .url = url,
                .host = host_dup,
                .port = public_port,
                .app_port = if (!has_dir and req.https) app_port else null,
                .https = req.https,
                .coop = req.coop,
                .app = req.app,
                .csp = csp_dup,
                .sleeve_id = sleeve_dup,
                .node_id = null,
                .dir = dir_dup,
                .command = cmd_copy,
                .started_at_ms = now_ms,
                .note = note_dup,
            };
            break :blk e;
        };
        errdefer {
            entry.stop_runtime(self.io);
            entry.free_fields(self.gpa);
            self.gpa.destroy(entry);
        }
        self.next_id += 1;

        if (has_dir) {
            if (req.https) {
                const cp = cert_paths.?;
                entry.proxy_child = try self.spawn_tls_helper(
                    arena,
                    env,
                    "static",
                    public_port,
                    cp.cert,
                    cp.key,
                    req.coop,
                    req.dir.?,
                    effective_csp,
                );
                if (comptime builtin.os.tag != .windows) {
                    if (entry.proxy_child) |pc| entry.proxy_pgid = pc.id;
                }
            } else {
                entry.static_srv = try StaticServer.create(self.gpa, self.io, req.dir.?, public_port, req.coop, effective_csp);
            }
        } else {
            // Dynamic command mode.
            var child_env = try env.clone(arena);
            const port_str = try std.fmt.allocPrint(arena, "{d}", .{app_port});
            try child_env.put("PORT", port_str);
            try child_env.put("PROTECTORATE_PREVIEW_PORT", port_str);
            try child_env.put("HOST", if (req.https) "127.0.0.1" else "0.0.0.0");

            const log_name = try sanitize_log_filename(arena, clean_name);
            const log_path = try std.fmt.allocPrint(arena, "{s}/{s}.log", .{ self.previews_dir, log_name });
            var log_file = std.Io.Dir.cwd().createFile(self.io, log_path, .{ .truncate = true }) catch null;
            defer if (log_file) |*lf| lf.close(self.io);

            entry.child = try std.process.spawn(self.io, .{
                .argv = req.argv,
                .cwd = if (req.cwd) |c| .{ .path = c } else .inherit,
                .environ_map = &child_env,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = if (log_file) |lf| .{ .file = lf } else .ignore,
                .pgid = if (builtin.os.tag == .windows) null else 0,
                .create_no_window = true,
            });
            if (comptime builtin.os.tag != .windows) {
                if (entry.child) |ch| entry.child_pgid = ch.id;
            }

            if (req.https) {
                const cp = cert_paths.?;
                entry.proxy_child = try self.spawn_tls_helper(
                    arena,
                    env,
                    "proxy",
                    public_port,
                    cp.cert,
                    cp.key,
                    req.coop,
                    port_str,
                    effective_csp,
                );
                if (comptime builtin.os.tag != .windows) {
                    if (entry.proxy_child) |pc| entry.proxy_pgid = pc.id;
                }
            }
        }

        try self.entries.append(self.gpa, entry);
        if (persist_static and entry.kind == .static and entry.app) {
            self.save_static_apps_locked();
        }
        return .{
            .preview = try entry.to_schema_with_alive(arena, true),
            .displaced_id = displaced_id,
        };
    }

    pub fn restore_static_apps(self: *PreviewManager, env: *const std.process.Environ.Map) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        const p = std.fs.path.join(a, &.{ self.previews_dir, "static-apps.json" }) catch return;
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, p, a, .limited(max_preview_persist_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            error.StreamTooLong => {
                std.log.warn("preview restore ignored static-apps.json exceeding {d} bytes", .{max_preview_persist_bytes});
                return;
            },
            else => {
                std.log.warn("preview restore could not read static-apps.json: {s}", .{@errorName(err)});
                return;
            },
        };
        const parsed = std.json.parseFromSliceLeaky([]StaticAppPersist, a, raw, .{ .ignore_unknown_fields = true }) catch |err| {
            std.log.warn("preview restore skipped invalid static-apps.json: {s}", .{@errorName(err)});
            return;
        };
        for (parsed) |item| {
            if (item.csp) |c| {
                if (!validate_csp(c)) {
                    std.log.warn("preview restore skipped '{s}' due to invalid csp", .{item.name});
                    continue;
                }
            }
            _ = self.start_impl(a, env, .{
                .name = item.name,
                .dir = item.dir,
                .port = if (item.port >= 1024 and item.port <= 65535) item.port else null,
                .https = item.https,
                .coop = item.coop,
                .app = true,
                .csp = item.csp,
                .sleeve_id = item.sleeve_id,
                .note = item.note,
            }, null, false) catch |err| {
                std.log.warn("preview restore skipped '{s}': {s}", .{ item.name, @errorName(err) });
                continue;
            };
        }
    }

    pub fn register(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        req: schema.RegisterPreviewRequest,
        caller_sleeve: ?[]const u8,
    ) !schema.Preview {
        return (try self.register_replacing(arena, req, caller_sleeve)).preview;
    }

    pub fn register_replacing(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        req: schema.RegisterPreviewRequest,
        caller_sleeve: ?[]const u8,
    ) !StartResult {
        const clean_name = std.mem.trim(u8, req.name, " \t\r\n");
        if (!is_valid_preview_name(clean_name)) return error.InvalidName;
        if (caller_sleeve) |cs| {
            if (req.sleeve_id) |rs| {
                if (!std.mem.eql(u8, rs, cs)) return error.OwnershipMismatch;
            }
        }

        var host: []const u8 = req.host orelse self.default_host;
        var port: u32 = req.port orelse 0;
        var https: bool = req.https;
        var final_url: []const u8 = "";

        if (req.url) |u| {
            const trimmed = std.mem.trim(u8, u, " \t\r\n");
            if (trimmed.len == 0) return error.InvalidUrl;
            final_url = trimmed;
            if (std.mem.startsWith(u8, trimmed, "https://")) {
                https = true;
                const rest = trimmed["https://".len..];
                const authority = if (std.mem.findScalar(u8, rest, '/')) |s| rest[0..s] else rest;
                host = listening_ports.extract_host(authority);
                if (std.mem.findScalarLast(u8, authority, ':')) |c| {
                    port = std.fmt.parseInt(u32, authority[c + 1 ..], 10) catch 443;
                } else if (port == 0) {
                    port = 443;
                }
            } else if (std.mem.startsWith(u8, trimmed, "http://")) {
                https = false;
                const rest = trimmed["http://".len..];
                const authority = if (std.mem.findScalar(u8, rest, '/')) |s| rest[0..s] else rest;
                host = listening_ports.extract_host(authority);
                if (std.mem.findScalarLast(u8, authority, ':')) |c| {
                    port = std.fmt.parseInt(u32, authority[c + 1 ..], 10) catch 80;
                } else if (port == 0) {
                    port = 80;
                }
            } else {
                return error.InvalidUrl;
            }
        } else {
            if (port == 0 or port > 65535) return error.InvalidPort;
            const scheme: []const u8 = if (https) "https" else "http";
            final_url = try std.fmt.allocPrint(arena, "{s}://{s}:{d}/", .{ scheme, host, port });
        }

        if (req.csp != null) return error.InvalidCsp;

        const effective_sleeve = caller_sleeve orelse req.sleeve_id;
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        const displaced_id: ?[]const u8 = blk_reg: {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);

            if (caller_sleeve) |cs| {
                if (!self.can_modify_name_locked(clean_name, cs)) return error.OwnershipMismatch;
            }

            const entry = blk: {
                const id = try std.fmt.allocPrint(self.gpa, "prv-{d}-{d}", .{ now_ms, self.next_id });
                errdefer self.gpa.free(id);
                const name_dup = try self.gpa.dupe(u8, clean_name);
                errdefer self.gpa.free(name_dup);
                const url_dup = try self.gpa.dupe(u8, final_url);
                errdefer self.gpa.free(url_dup);
                const host_dup = try self.gpa.dupe(u8, host);
                errdefer self.gpa.free(host_dup);
                const sleeve_dup = if (effective_sleeve) |s| try self.gpa.dupe(u8, s) else null;
                errdefer if (sleeve_dup) |s| self.gpa.free(s);
                const node_dup = if (req.node_id) |n| try self.gpa.dupe(u8, n) else null;
                errdefer if (node_dup) |n| self.gpa.free(n);
                const note_dup = try self.gpa.dupe(u8, req.note);
                errdefer self.gpa.free(note_dup);
                const e = try self.gpa.create(ManagedEntry);
                e.* = .{
                    .id = id,
                    .name = name_dup,
                    .kind = .external,
                    .url = url_dup,
                    .host = host_dup,
                    .port = port,
                    .https = https,
                    .coop = false,
                    .app = req.app,
                    .csp = null,
                    .sleeve_id = sleeve_dup,
                    .node_id = node_dup,
                    .dir = null,
                    .command = &.{},
                    .started_at_ms = now_ms,
                    .note = note_dup,
                };
                break :blk e;
            };
            errdefer {
                entry.free_fields(self.gpa);
                self.gpa.destroy(entry);
            }
            self.next_id += 1;

            const old_id = try self.remove_by_name_locked_impl(arena, clean_name, true);
            try self.entries.append(self.gpa, entry);
            self.save_externals_locked();
            break :blk_reg old_id;
        };
        const alive = probe_external_alive(self.io, host, port);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.name, clean_name)) {
                return .{
                    .preview = try e.to_schema_with_alive(arena, alive),
                    .displaced_id = displaced_id,
                };
            }
        }
        return error.NotFound;
    }

    pub fn stop(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        id_or_name: []const u8,
        caller_sleeve: ?[]const u8,
    ) !?[]const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.id, id_or_name) or std.mem.eql(u8, e.name, id_or_name)) {
                if (caller_sleeve) |cs| {
                    if (e.sleeve_id == null or !std.mem.eql(u8, e.sleeve_id.?, cs)) {
                        return error.OwnershipMismatch;
                    }
                }
                const removed_id = try arena.dupe(u8, e.id);
                const was_ext = e.kind == .external;
                const was_static_app = e.kind == .static and e.app;
                _ = self.entries.orderedRemove(i);
                e.stop_runtime(self.io);
                e.free_fields(self.gpa);
                self.gpa.destroy(e);
                if (was_ext) self.save_externals_locked();
                if (was_static_app) self.save_static_apps_locked();
                return removed_id;
            }
        }
        return null;
    }

    fn can_modify_name_locked(self: *const PreviewManager, name: []const u8, caller_sleeve: []const u8) bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.name, name)) {
                if (e.sleeve_id == null or !std.mem.eql(u8, e.sleeve_id.?, caller_sleeve)) return false;
            }
        }
        return true;
    }

    fn remove_by_name_locked_impl(
        self: *PreviewManager,
        arena: ?std.mem.Allocator,
        name: []const u8,
        persist_static: bool,
    ) !?[]const u8 {
        var i: usize = 0;
        var removed_ext = false;
        var removed_static_app = false;
        var displaced_id: ?[]const u8 = null;
        while (i < self.entries.items.len) {
            const e = self.entries.items[i];
            if (std.mem.eql(u8, e.name, name)) {
                if (arena) |a| {
                    displaced_id = try a.dupe(u8, e.id);
                }
                if (e.kind == .external) removed_ext = true;
                if (e.kind == .static and e.app) removed_static_app = true;
                _ = self.entries.orderedRemove(i);
                e.stop_runtime(self.io);
                e.free_fields(self.gpa);
                self.gpa.destroy(e);
            } else {
                i += 1;
            }
        }
        if (removed_ext) self.save_externals_locked();
        if (persist_static and removed_static_app) self.save_static_apps_locked();
        return displaced_id;
    }

    fn port_in_use_locked(self: *const PreviewManager, port: u16) bool {
        for (self.entries.items) |e| {
            if (e.node_id == null and (e.port == port or (e.app_port != null and e.app_port.? == port))) return true;
        }
        const addr = std.Io.net.IpAddress.parse("0.0.0.0", port) catch return true;
        if (addr.listen(self.io, .{ .reuse_address = true })) |srv_val| {
            var srv = srv_val;
            srv.deinit(self.io);
            return false;
        } else |_| {
            return true;
        }
    }

    fn alloc_port_locked(self: *const PreviewManager, preferred: ?u32) !u16 {
        return self.alloc_port_locked_excluding(preferred, 0);
    }

    fn alloc_port_locked_excluding(self: *const PreviewManager, preferred: ?u32, exclude: u16) !u16 {
        if (preferred) |p| {
            if (p < 1024 or p > 65535) return error.InvalidPort;
            const p16: u16 = @intCast(p);
            if (p16 == exclude or self.port_in_use_locked(p16)) return error.PortInUse;
            return p16;
        }
        var p: u32 = self.port_min;
        while (p <= self.port_max) : (p += 1) {
            const p16: u16 = @intCast(p);
            if (p16 != exclude and !self.port_in_use_locked(p16)) return p16;
        }
        return error.NoFreePort;
    }

    const CertPaths = struct {
        cert: []const u8,
        key: []const u8,
    };

    fn ensure_tls_cert(self: *PreviewManager, arena: std.mem.Allocator, host: []const u8) !CertPaths {
        const ca_key = try std.fs.path.join(arena, &.{ self.previews_dir, "ca.key" });
        const ca_crt = try std.fs.path.join(arena, &.{ self.previews_dir, "ca.crt" });
        const srv_key = try std.fs.path.join(arena, &.{ self.previews_dir, "server.key" });
        const srv_crt = try std.fs.path.join(arena, &.{ self.previews_dir, "server.crt" });
        const srv_csr = try std.fs.path.join(arena, &.{ self.previews_dir, "server.csr" });
        const ext_file = try std.fs.path.join(arena, &.{ self.previews_dir, "server.ext" });

        const have_ca = file_exists(self.io, ca_key) and file_exists(self.io, ca_crt);
        if (!have_ca) {
            const res = try std.process.run(arena, self.io, .{
                .argv = &.{
                    "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-keyout", ca_key, "-out", ca_crt, "-days", "3650",
                    "-subj", "/CN=Protectorate Local Preview CA",
                },
            });
            if (!res.term.success()) return error.TlsCertGenFailed;
        }

        const have_srv = file_exists(self.io, srv_key) and file_exists(self.io, srv_crt);
        if (!have_srv) {
            const san = if (is_ipv4_literal(host))
                try std.fmt.allocPrint(arena, "subjectAltName=IP:127.0.0.1,DNS:localhost,IP:{s}\n", .{host})
            else
                try std.fmt.allocPrint(arena, "subjectAltName=IP:127.0.0.1,DNS:localhost,DNS:{s}\n", .{host});
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = ext_file, .data = san });

            const r1 = try std.process.run(arena, self.io, .{
                .argv = &.{
                    "openssl", "req", "-newkey", "rsa:2048", "-nodes",
                    "-keyout", srv_key, "-out", srv_csr,
                    "-subj", "/CN=Protectorate Local Preview",
                },
            });
            if (!r1.term.success()) return error.TlsCertGenFailed;

            const r2 = try std.process.run(arena, self.io, .{
                .argv = &.{
                    "openssl", "x509", "-req", "-in", srv_csr,
                    "-CA", ca_crt, "-CAkey", ca_key, "-CAcreateserial",
                    "-out", srv_crt, "-days", "825", "-extfile", ext_file,
                },
            });
            if (!r2.term.success()) return error.TlsCertGenFailed;
        }

        return .{ .cert = srv_crt, .key = srv_key };
    }

    fn spawn_tls_helper(
        self: *PreviewManager,
        arena: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        mode: []const u8,
        port: u16,
        cert: []const u8,
        key: []const u8,
        coop: bool,
        target: []const u8,
        csp: ?[]const u8,
    ) !std.process.Child {
        const script_path = try std.fs.path.join(arena, &.{ self.previews_dir, "preview_server.py" });
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = script_path, .data = tls_helper_py });
        const port_str = try std.fmt.allocPrint(arena, "{d}", .{port});
        const py_bin: []const u8 = if (builtin.os.tag == .windows) "python" else "python3";
        return try std.process.spawn(self.io, .{
            .argv = &.{
                py_bin,
                script_path,
                mode,
                port_str,
                cert,
                key,
                if (coop) "1" else "0",
                target,
                csp orelse "",
            },
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = if (builtin.os.tag == .windows) null else 0,
            .create_no_window = true,
        });
    }

    fn save_static_apps_locked(self: *PreviewManager) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        var items: std.ArrayList(StaticAppPersist) = .empty;
        for (self.entries.items) |e| {
            if (e.kind != .static or !e.app) continue;
            const d = e.dir orelse continue;
            items.append(a, .{
                .name = e.name,
                .dir = d,
                .port = e.port,
                .https = e.https,
                .coop = e.coop,
                .csp = e.csp,
                .sleeve_id = e.sleeve_id,
                .note = e.note,
            }) catch continue;
        }
        const bytes = std.json.Stringify.valueAlloc(a, items.items, .{}) catch |err| {
            std.log.warn("preview static-apps.json encode failed: {s}", .{@errorName(err)});
            return;
        };
        if (bytes.len > max_preview_persist_bytes) {
            std.log.warn("preview static-apps.json exceeds {d} byte limit ({d}); not saved", .{ max_preview_persist_bytes, bytes.len });
            return;
        }
        write_file_atomic(self.io, self.previews_dir, "static-apps.json.tmp", "static-apps.json", bytes) catch |err| {
            std.log.warn("preview static-apps.json save failed: {s}", .{@errorName(err)});
        };
    }

    fn save_externals_locked(self: *PreviewManager) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        var items: std.ArrayList(ExternalPersist) = .empty;
        for (self.entries.items) |e| {
            if (e.kind != .external) continue;
            items.append(a, .{
                .id = e.id,
                .name = e.name,
                .url = e.url,
                .host = e.host,
                .port = e.port,
                .https = e.https,
                .app = e.app,
                .csp = e.csp,
                .sleeve_id = e.sleeve_id,
                .node_id = e.node_id,
                .started_at_ms = e.started_at_ms,
                .note = e.note,
            }) catch continue;
        }
        const bytes = std.json.Stringify.valueAlloc(a, items.items, .{}) catch |err| {
            std.log.warn("preview external.json encode failed: {s}", .{@errorName(err)});
            return;
        };
        if (bytes.len > max_preview_persist_bytes) {
            std.log.warn("preview external.json exceeds {d} byte limit ({d}); not saved", .{ max_preview_persist_bytes, bytes.len });
            return;
        }
        write_file_atomic(self.io, self.previews_dir, "external.json.tmp", "external.json", bytes) catch |err| {
            std.log.warn("preview external.json save failed: {s}", .{@errorName(err)});
        };
    }

    fn load_externals(self: *PreviewManager) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        const p = std.fs.path.join(a, &.{ self.previews_dir, "external.json" }) catch return;
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, p, a, .limited(max_preview_persist_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            error.StreamTooLong => {
                std.log.warn("preview load ignored external.json exceeding {d} bytes", .{max_preview_persist_bytes});
                return;
            },
            else => {
                std.log.warn("preview load could not read external.json: {s}", .{@errorName(err)});
                return;
            },
        };
        const parsed = std.json.parseFromSliceLeaky([]ExternalPersist, a, raw, .{ .ignore_unknown_fields = true }) catch |err| {
            std.log.warn("preview load skipped invalid external.json: {s}", .{@errorName(err)});
            return;
        };
        for (parsed) |item| {
            if (!is_valid_preview_name(item.name) or item.port == 0 or item.port > 65535) {
                std.log.warn("preview load skipped invalid external entry '{s}'", .{item.name});
                continue;
            }
            if (item.csp) |c| {
                if (!validate_csp(c)) {
                    std.log.warn("preview load skipped external entry '{s}' due to invalid csp", .{item.name});
                    continue;
                }
            }
            const entry = self.build_external_entry(item) catch continue;
            self.entries.append(self.gpa, entry) catch {
                entry.free_fields(self.gpa);
                self.gpa.destroy(entry);
            };
        }
    }

    fn build_external_entry(self: *PreviewManager, item: ExternalPersist) !*ManagedEntry {
        const id_dup = try self.gpa.dupe(u8, item.id);
        errdefer self.gpa.free(id_dup);
        const name_dup = try self.gpa.dupe(u8, item.name);
        errdefer self.gpa.free(name_dup);
        const url_dup = try self.gpa.dupe(u8, item.url);
        errdefer self.gpa.free(url_dup);
        const host_dup = try self.gpa.dupe(u8, item.host);
        errdefer self.gpa.free(host_dup);
        const csp_dup: ?[]u8 = if (item.csp) |c| try self.gpa.dupe(u8, c) else null;
        errdefer if (csp_dup) |c| self.gpa.free(c);
        const sleeve_dup: ?[]u8 = if (item.sleeve_id) |s| try self.gpa.dupe(u8, s) else null;
        errdefer if (sleeve_dup) |s| self.gpa.free(s);
        const node_dup: ?[]u8 = if (item.node_id) |n| try self.gpa.dupe(u8, n) else null;
        errdefer if (node_dup) |n| self.gpa.free(n);
        const note_dup = try self.gpa.dupe(u8, item.note);
        errdefer self.gpa.free(note_dup);
        const entry = try self.gpa.create(ManagedEntry);
        entry.* = .{
            .id = id_dup,
            .name = name_dup,
            .kind = .external,
            .url = url_dup,
            .host = host_dup,
            .port = item.port,
            .https = item.https,
            .coop = false,
            .app = item.app,
            .csp = csp_dup,
            .sleeve_id = sleeve_dup,
            .node_id = node_dup,
            .started_at_ms = item.started_at_ms,
            .note = note_dup,
        };
        return entry;
    }
};

fn write_file_atomic(
    io: std.Io,
    dir_path: []const u8,
    tmp_name: []const u8,
    final_name: []const u8,
    data: []const u8,
) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var f = try dir.createFile(io, tmp_name, .{ .read = true, .truncate = true });
    var f_open = true;
    errdefer {
        if (f_open) f.close(io);
        dir.deleteFile(io, tmp_name) catch {};
    }
    try f.writePositionalAll(io, data, 0);
    try f.sync(io);
    f.close(io);
    f_open = false;
    try std.Io.Dir.rename(dir, tmp_name, dir, final_name, io);
    try sync_dir(dir);
}

fn sync_dir(dir: std.Io.Dir) !void {
    if (comptime builtin.os.tag == .windows) return;
    while (true) {
        switch (std.posix.errno(std.posix.system.fsync(dir.handle))) {
            .SUCCESS => return,
            .INTR => continue,
            .INVAL, .ROFS, .OPNOTSUPP => return,
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn is_valid_preview_name(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (std.mem.findPosLinear(u8, name, 0, "..") != null) return false;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or c == '/' or c == '\\') return false;
    }
    return true;
}

fn sanitize_log_filename(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const buf = try arena.alloc(u8, name.len);
    for (name, 0..) |c, i| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '.' or c == '_' or c == '-';
        buf[i] = if (ok) c else '_';
    }
    return buf;
}

fn file_exists(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

fn is_ipv4_literal(s: []const u8) bool {
    if (s.len < 7 or s.len > 15) return false;
    var dots: usize = 0;
    for (s) |c| {
        if (c == '.') dots += 1 else if (c < '0' or c > '9') return false;
    }
    return dots == 3;
}
