const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("tiger.zig");

pub const PortEntry = struct {
    port: u32,
    bind: []const u8,
    process: []const u8 = "",
};

const ignored_ports = [_]u32{
    111,   139,   445,   631,   2049,  3306,  5353,
    5357,  5432,  6379,  7470,  7475,  11211, 27017,
};

const ignored_processes = [_][]const u8{
    "smbd",
    "nmbd",
    "rpcbind",
    "mysqld",
    "mariadbd",
    "postgres",
    "redis-server",
    "wsdd",
    "nfsd",
    "cupsd",
    "avahi-daemon",
    "sshd",
};

fn is_ignored_process(name: []const u8) bool {
    if (name.len == 0) return false;
    for (ignored_processes) |p| {
        if (std.mem.eql(u8, name, p)) return true;
    }
    return false;
}

fn is_ignored_port(port: u32) bool {
    if (port < 80 or port > 32767) return true;
    for (ignored_ports) |p| {
        if (port == p) return true;
    }
    return false;
}

pub fn extract_host(addr: []const u8) []const u8 {
    const s = std.mem.trim(u8, addr, " \t\r\n");
    if (s.len == 0) return "";
    if (s[0] == '[') {
        if (std.mem.findScalar(u8, s, ']')) |close| return s[1..close];
        return s;
    }
    if (std.mem.findScalarLast(u8, s, ':')) |colon| {
        return s[0..colon];
    }
    return s;
}

pub fn is_non_loopback_host(host: []const u8) bool {
    if (host.len == 0) return false;
    if (std.mem.eql(u8, host, "0.0.0.0") or std.mem.eql(u8, host, "::")) return false;
    if (std.mem.startsWith(u8, host, "127.") or std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "localhost")) return false;
    return true;
}

fn read_proc_file(arena: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) ?[]const u8 {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var out: std.ArrayList(u8) = .empty;
    var tmp: [8192]u8 = undefined;
    var bufs = [_][]u8{&tmp};
    while (out.items.len < max_bytes) {
        const n = f.readStreaming(io, &bufs) catch break;
        if (n == 0) break;
        out.appendSlice(arena, tmp[0..n]) catch break;
    }
    if (out.items.len == 0) return null;
    return out.items;
}

fn default_route_ip_linux(arena: std.mem.Allocator) ?[]const u8 {
    if (comptime builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(@as(isize, @bitCast(rc)));
    defer _ = linux.close(fd);

    var remote: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, 53),
        .addr = @bitCast([4]u8{ 8, 8, 8, 8 }),
    };
    const crc = linux.connect(fd, @ptrCast(&remote), @sizeOf(linux.sockaddr.in));
    if (linux.errno(crc) != .SUCCESS) return null;

    var local: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    const grc = linux.getsockname(fd, @ptrCast(&local), &len);
    if (linux.errno(grc) != .SUCCESS) return null;
    if (local.family != linux.AF.INET or len < @sizeOf(linux.sockaddr.in)) return null;

    const bytes: *const [4]u8 = @ptrCast(&local.addr);
    if (bytes[0] == 0 or bytes[0] == 127) return null;
    if (bytes[0] == 169 and bytes[1] == 254) return null;
    return std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] }) catch null;
}

pub fn default_route_ip_windows(arena: std.mem.Allocator) ?[]const u8 {
    if (comptime builtin.os.tag != .windows) return null;
    const win_ws = std.os.windows.ws2_32;
    const SOCKET = usize;
    const invalid_socket: SOCKET = std.math.maxInt(usize);
    const ws2 = struct {
        extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
        extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
        extern "ws2_32" fn socket(af: c_int, kind: c_int, protocol: c_int) callconv(.winapi) SOCKET;
        extern "ws2_32" fn connect(s: SOCKET, name: *const anyopaque, len: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn getsockname(s: SOCKET, name: *anyopaque, len: *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) c_int;
    };

    var wsa_data: [512]u8 align(8) = undefined;
    if (ws2.WSAStartup(0x0202, &wsa_data) != 0) return null;
    defer _ = ws2.WSACleanup();

    const sock = ws2.socket(@intCast(win_ws.AF.INET), @intCast(win_ws.SOCK.DGRAM), @intCast(win_ws.IPPROTO.UDP));
    if (sock == invalid_socket) return null;
    defer _ = ws2.closesocket(sock);

    var remote: win_ws.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, 53),
        .addr = @bitCast([4]u8{ 8, 8, 8, 8 }),
    };
    if (ws2.connect(sock, @ptrCast(&remote), @sizeOf(win_ws.sockaddr.in)) != 0) return null;

    var local: win_ws.sockaddr.in = undefined;
    var len: c_int = @sizeOf(win_ws.sockaddr.in);
    if (ws2.getsockname(sock, @ptrCast(&local), &len) != 0) return null;
    if (local.family != win_ws.AF.INET or len < @sizeOf(win_ws.sockaddr.in)) return null;

    const bytes: *const [4]u8 = @ptrCast(&local.addr);
    if (bytes[0] == 0 or bytes[0] == 127) return null;
    if (bytes[0] == 169 and bytes[1] == 254) return null;
    return std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] }) catch null;
}

pub fn primary_lan_ip(arena: std.mem.Allocator, io: std.Io) ?[]const u8 {
    if (comptime builtin.os.tag == .windows) return default_route_ip_windows(arena);
    if (comptime builtin.os.tag != .linux) return null;
    if (default_route_ip_linux(arena)) |ip| return ip;

    const raw = read_proc_file(arena, io, "/proc/net/fib_trie", 512 * 1024) orelse return null;
    var best_rfc1918: ?[]const u8 = null;
    var best_other: ?[]const u8 = null;
    var prev_ip: ?[]const u8 = null;

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "/32 host LOCAL") != null) {
            if (prev_ip) |ip| {
                if (!std.mem.startsWith(u8, ip, "127.") and
                    !std.mem.startsWith(u8, ip, "169.254.") and
                    !is_virtual_bridge(ip))
                {
                    if (std.mem.startsWith(u8, ip, "192.168.")) {
                        return arena.dupe(u8, ip) catch null;
                    }
                    if (std.mem.startsWith(u8, ip, "10.")) {
                        if (best_rfc1918 == null) best_rfc1918 = ip;
                    } else {
                        if (best_other == null) best_other = ip;
                    }
                }
            }
            prev_ip = null;
            continue;
        }
        if (std.mem.find(u8, line, "|-- ")) |pos| {
            const candidate = std.mem.trim(u8, line[pos + 4 ..], " \t\r");
            if (looks_like_ipv4(candidate)) {
                prev_ip = candidate;
            } else {
                prev_ip = null;
            }
        }
    }
    const chosen = best_rfc1918 orelse best_other orelse return null;
    return arena.dupe(u8, chosen) catch null;
}

fn looks_like_ipv4(s: []const u8) bool {
    if (s.len < 7 or s.len > 15) return false;
    var dots: usize = 0;
    for (s) |c| {
        if (c == '.') dots += 1 else if (c < '0' or c > '9') return false;
    }
    return dots == 3;
}

fn is_virtual_bridge(ip: []const u8) bool {
    if (std.mem.startsWith(u8, ip, "192.168.122.")) return true;
    if (!std.mem.startsWith(u8, ip, "172.")) return false;
    const rest = ip[4..];
    const dot = std.mem.findScalar(u8, rest, '.') orelse return false;
    const second = std.fmt.parseInt(u8, rest[0..dot], 10) catch return false;
    return second >= 16 and second <= 31;
}

const RawSock = struct {
    port: u32,
    bind: []const u8,
    inode: u64,
    is_v4: bool,
};

pub fn collect(arena: std.mem.Allocator, io: std.Io, max_entries: usize) []PortEntry {
    tiger.assert(max_entries > 0);
    if (comptime builtin.os.tag != .linux) return &.{};

    var socks: std.ArrayList(RawSock) = .empty;
    parse_proc_net_tcp(arena, io, "/proc/net/tcp", true, &socks);
    parse_proc_net_tcp(arena, io, "/proc/net/tcp6", false, &socks);
    if (socks.items.len == 0) return &.{};

    // Deduplicate by port (prefer IPv4 bind if both IPv4 and IPv6 exist).
    var dedup: std.ArrayList(RawSock) = .empty;
    for (socks.items) |s| {
        var found: ?usize = null;
        for (dedup.items, 0..) |d, idx| {
            if (d.port == s.port) {
                found = idx;
                break;
            }
        }
        if (found) |idx| {
            if (s.is_v4 and !dedup.items[idx].is_v4) dedup.items[idx] = s;
        } else {
            dedup.append(arena, s) catch break;
        }
    }

    std.mem.sort(RawSock, dedup.items, {}, struct {
        fn less(_: void, a: RawSock, b: RawSock) bool {
            return a.port < b.port;
        }
    }.less);

    var inode_names: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    for (dedup.items) |s| {
        if (s.inode != 0) {
            inode_names.put(arena, s.inode, "") catch {};
        }
    }
    if (inode_names.count() > 0) {
        resolve_socket_inodes(arena, io, &inode_names);
    }

    var out: std.ArrayList(PortEntry) = .empty;
    for (dedup.items) |s| {
        if (out.items.len >= max_entries) break;
        const proc = inode_names.get(s.inode) orelse "";
        if (is_ignored_process(proc)) continue;
        out.append(arena, .{
            .port = s.port,
            .bind = s.bind,
            .process = proc,
        }) catch break;
    }
    return out.items;
}

fn parse_proc_net_tcp(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    is_v4: bool,
    out: *std.ArrayList(RawSock),
) void {
    const raw = read_proc_file(arena, io, path, 512 * 1024) orelse return;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    _ = lines.next(); // header
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var cols = std.mem.tokenizeAny(u8, line, " \t");
        _ = cols.next() orelse continue; // sl
        const local = cols.next() orelse continue;
        _ = cols.next() orelse continue; // rem
        const st = cols.next() orelse continue;
        if (!std.mem.eql(u8, st, "0A")) continue; // TCP_LISTEN

        const colon = std.mem.findScalar(u8, local, ':') orelse continue;
        const addr_hex = local[0..colon];
        const port_hex = local[colon + 1 ..];
        const port = std.fmt.parseInt(u32, port_hex, 16) catch continue;
        if (is_ignored_port(port)) continue;

        const bind_opt = if (is_v4) parse_v4_bind(arena, addr_hex) else parse_v6_bind(arena, addr_hex);
        const bind = bind_opt orelse continue;

        // Skip tx:rx, tr:tm, retrnsmt, uid, timeout -> inode is col 9 (5 skips after st).
        var skip: usize = 0;
        var inode: u64 = 0;
        while (cols.next()) |tok| {
            if (skip == 5) {
                inode = std.fmt.parseInt(u64, tok, 10) catch 0;
                break;
            }
            skip += 1;
        }
        out.append(arena, .{
            .port = port,
            .bind = bind,
            .inode = inode,
            .is_v4 = is_v4,
        }) catch return;
    }
}

fn parse_v4_bind(arena: std.mem.Allocator, hex: []const u8) ?[]const u8 {
    if (hex.len != 8) return null;
    const raw = std.fmt.parseInt(u32, hex, 16) catch return null;
    const b0: u8 = @intCast(raw & 0xFF);
    const b1: u8 = @intCast((raw >> 8) & 0xFF);
    const b2: u8 = @intCast((raw >> 16) & 0xFF);
    const b3: u8 = @intCast((raw >> 24) & 0xFF);
    if (b0 == 127) return null; // loopback only
    return std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ b0, b1, b2, b3 }) catch null;
}

fn parse_v6_bind(arena: std.mem.Allocator, hex: []const u8) ?[]const u8 {
    if (hex.len != 32) return null;
    // :: (wildcard)
    if (std.mem.eql(u8, hex, "00000000000000000000000000000000")) {
        return arena.dupe(u8, "::") catch null;
    }
    // ::1 (loopback in Linux little-endian 32-bit words)
    if (std.mem.eql(u8, hex, "00000000000000000000000001000000")) return null;
    // ::ffff:a.b.c.d IPv4-mapped
    if (std.mem.startsWith(u8, hex, "0000000000000000FFFF0000") or
        std.mem.startsWith(u8, hex, "0000000000000000ffff0000"))
    {
        return parse_v4_bind(arena, hex[24..32]);
    }
    return arena.dupe(u8, "::") catch null;
}

fn resolve_socket_inodes(
    arena: std.mem.Allocator,
    io: std.Io,
    inodes: *std.AutoHashMapUnmanaged(u64, []const u8),
) void {
    var proc_dir = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return;
    defer proc_dir.close(io);

    var remaining = inodes.count();
    var it = proc_dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (remaining == 0) break;
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] < '0' or entry.name[0] > '9') continue;

        var fd_path_buf: [64]u8 = undefined;
        const fd_path = std.fmt.bufPrint(&fd_path_buf, "/proc/{s}/fd", .{entry.name}) catch continue;
        var fd_dir = std.Io.Dir.cwd().openDir(io, fd_path, .{ .iterate = true }) catch continue;
        defer fd_dir.close(io);

        var comm_cached: ?[]const u8 = null;
        var fd_it = fd_dir.iterate();
        while (fd_it.next(io) catch null) |fde| {
            var link_buf: [128]u8 = undefined;
            const n = fd_dir.readLink(io, fde.name, &link_buf) catch continue;
            const target = link_buf[0..n];
            if (!std.mem.startsWith(u8, target, "socket:[") or target[target.len - 1] != ']') continue;
            const ino = std.fmt.parseInt(u64, target["socket:[".len .. target.len - 1], 10) catch continue;
            const val_ptr = inodes.getPtr(ino) orelse continue;
            if (val_ptr.*.len > 0) continue;

            if (comm_cached == null) {
                var comm_path_buf: [64]u8 = undefined;
                const comm_path = std.fmt.bufPrint(&comm_path_buf, "/proc/{s}/comm", .{entry.name}) catch continue;
                if (read_proc_file(arena, io, comm_path, 256)) |raw_comm| {
                    comm_cached = std.mem.trim(u8, raw_comm, " \t\r\n");
                } else {
                    comm_cached = "";
                }
            }
            if (comm_cached) |cname| {
                if (cname.len > 0) {
                    val_ptr.* = cname;
                    remaining -= 1;
                }
            }
        }
    }
}
