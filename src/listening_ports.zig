const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("tiger.zig");

pub const PortEntry = struct {
    port: u32,
    bind: []const u8,
    process: []const u8 = "",
};

const ignored_ports = [_]u32{ 111, 631, 5353, 7470, 7475 };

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

pub fn primary_lan_ip(arena: std.mem.Allocator, io: std.Io) ?[]const u8 {
    if (comptime builtin.os.tag != .linux) return null;
    const raw = read_proc_file(arena, io, "/proc/net/fib_trie", 512 * 1024) orelse return null;
    var best_rfc1918: ?[]const u8 = null;
    var best_other: ?[]const u8 = null;
    var prev_ip: ?[]const u8 = null;

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "/32 host LOCAL") != null) {
            if (prev_ip) |ip| {
                if (!std.mem.startsWith(u8, ip, "127.") and !std.mem.startsWith(u8, ip, "169.254.")) {
                    if (std.mem.startsWith(u8, ip, "192.168.")) {
                        return arena.dupe(u8, ip) catch null;
                    }
                    if (std.mem.startsWith(u8, ip, "10.")) {
                        if (best_rfc1918 == null) best_rfc1918 = ip;
                    } else if (!is_docker_bridge(ip)) {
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

fn is_docker_bridge(ip: []const u8) bool {
    if (!std.mem.startsWith(u8, ip, "172.")) return false;
    const rest = ip[4..];
    const dot = std.mem.findScalar(u8, rest, '.') orelse return false;
    const second = std.fmt.parseInt(u8, rest[0..dot], 10) catch return false;
    return second >= 17 and second <= 31;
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

    const n = @min(dedup.items.len, max_entries);
    var inode_names: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    for (dedup.items[0..n]) |s| {
        if (s.inode != 0) {
            inode_names.put(arena, s.inode, "") catch {};
        }
    }
    if (inode_names.count() > 0) {
        resolve_socket_inodes(arena, io, &inode_names);
    }

    const out = arena.alloc(PortEntry, n) catch return &.{};
    for (dedup.items[0..n], 0..) |s, i| {
        out[i] = .{
            .port = s.port,
            .bind = s.bind,
            .process = inode_names.get(s.inode) orelse "",
        };
    }
    return out;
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
                var cbuf: [64]u8 = undefined;
                const cf = std.Io.Dir.cwd().openFile(io, comm_path, .{}) catch continue;
                defer cf.close(io);
                const cn = cf.readPositionalAll(io, &cbuf, 0) catch continue;
                const trimmed = std.mem.trim(u8, cbuf[0..cn], " \t\r\n");
                comm_cached = arena.dupe(u8, trimmed) catch "";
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
