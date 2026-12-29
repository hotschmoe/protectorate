const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const json_util = @import("../json_util.zig");
const version = @import("version.zig");

pub const Component = enum {
    hub,
    node,
};

pub const ClientAsset = struct {
    name: []const u8,
    url: []const u8,
};

pub const ReleaseInfo = struct {
    tag: []const u8,
    version: version.Version,
    asset_url: []const u8,
    asset_name: []const u8,
    sums_url: []const u8,
    clients: []const ClientAsset = &.{},
};

pub const Probation = struct {
    active: []const u8,
    previous: ?[]const u8 = null,
    healthy: bool = false,
    attempts: u32 = 0,
};

pub const ProbationOutcome = union(enum) {
    none,
    invalid,
    healthy: struct { active: []const u8 },
    launch_pending: struct { active: []const u8, attempts: u32 },
    rolled_back: struct { from: []const u8, to: []const u8 },
    unhealthy_no_previous: struct { active: []const u8 },
};

pub const PruneReport = struct {
    removed_count: usize = 0,
    freed_bytes: u64 = 0,
    items: []const []const u8 = &.{},
};

pub fn has_version_dirs(io: std.Io, dir_path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "v")) continue;
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
        }
        if (kind == .directory) return true;
    }
    return false;
}

pub fn has_probation_file(io: std.Io, releases_dir_path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, releases_dir_path, .{}) catch return false;
    defer dir.close(io);
    _ = dir.statFile(io, "probation.json", .{ .follow_symlinks = false }) catch return false;
    return true;
}

pub fn kept_release_tags(
    arena: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    extra_keep_tags: []const []const u8,
) ![]const []const u8 {
    var rel_dir = std.Io.Dir.cwd().openDir(io, releases_dir_path, .{}) catch {
        return error.RetentionMetadataUnavailable;
    };
    defer rel_dir.close(io);

    var keep: std.ArrayList([]const u8) = .empty;
    var has_current = false;

    if (read_marker(arena, io, rel_dir, "current.txt")) |tag| {
        if (is_valid_release_tag(tag)) {
            try append_unique_tag(arena, &keep, tag);
            has_current = true;
        }
    }

    if (comptime builtin.os.tag != .windows) {
        var link_buf: [512]u8 = undefined;
        if (rel_dir.readLink(io, "current", &link_buf)) |n| {
            const target = std.fs.path.basename(std.mem.trim(u8, link_buf[0..n], " \t\r\n"));
            if (is_valid_release_tag(target)) {
                try append_unique_tag(arena, &keep, target);
                has_current = true;
            }
        } else |_| {}
    }

    if (!has_current) {
        return error.RetentionMetadataUnavailable;
    }

    if (read_marker(arena, io, rel_dir, "previous.txt")) |tag| {
        if (is_valid_release_tag(tag)) {
            try append_unique_tag(arena, &keep, tag);
        }
    }

    if (comptime builtin.os.tag != .windows) {
        var link_buf: [512]u8 = undefined;
        if (rel_dir.readLink(io, "previous", &link_buf)) |n| {
            const target = std.fs.path.basename(std.mem.trim(u8, link_buf[0..n], " \t\r\n"));
            if (is_valid_release_tag(target)) {
                try append_unique_tag(arena, &keep, target);
            }
        } else |_| {}
    }

    if (rel_dir.readFileAlloc(io, "probation.json", arena, .limited(64 * 1024))) |raw| {
        const val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
            return error.RetentionMetadataUnavailable;
        };
        if (val != .object) return error.RetentionMetadataUnavailable;
        if (val.object.get("active")) |av| {
            if (av == .string) {
                const tr = std.mem.trim(u8, av.string, " \t\r\n");
                if (is_valid_release_tag(tr)) try append_unique_tag(arena, &keep, tr);
            } else if (av != .null) {
                return error.RetentionMetadataUnavailable;
            }
        }
        if (val.object.get("previous")) |pv| {
            if (pv == .string) {
                const tr = std.mem.trim(u8, pv.string, " \t\r\n");
                if (is_valid_release_tag(tr)) try append_unique_tag(arena, &keep, tr);
            } else if (pv != .null) {
                return error.RetentionMetadataUnavailable;
            }
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.RetentionMetadataUnavailable,
    }

    for (extra_keep_tags) |extra| {
        const tr = std.mem.trim(u8, extra, " \t\r\n");
        if (tr.len > 0) try append_unique_tag(arena, &keep, tr);
    }

    return keep.items;
}

pub fn prune_releases(
    arena: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    extra_keep_tags: []const []const u8,
    dry_run: bool,
) !PruneReport {
    var rel_dir = std.Io.Dir.cwd().openDir(io, releases_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer rel_dir.close(io);

    const keep = try kept_release_tags(arena, io, releases_dir_path, extra_keep_tags);

    var candidates: std.ArrayList([]const u8) = .empty;
    var it = rel_dir.iterate();
    while (try it.next(io)) |entry| {
        if (is_release_control_name(entry.name)) continue;
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = rel_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
        }
        if (kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "v")) continue;
        if (contains_tag(keep, entry.name)) continue;
        if (!is_managed_release_dir(io, rel_dir, entry.name)) continue;
        try candidates.append(arena, try arena.dupe(u8, entry.name));
    }

    std.mem.sort([]const u8, candidates.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var items: std.ArrayList([]const u8) = .empty;
    var freed_bytes: u64 = 0;
    for (candidates.items) |name| {
        const bytes = dir_size_bytes(arena, io, rel_dir, name);
        if (!dry_run) {
            try rel_dir.deleteTree(io, name);
        }
        try items.append(arena, name);
        freed_bytes += bytes;
    }

    return .{
        .removed_count = items.items.len,
        .freed_bytes = freed_bytes,
        .items = items.items,
    };
}

pub fn prune_clients(
    arena: std.mem.Allocator,
    io: std.Io,
    clients_dir_path: []const u8,
    keep_tags: []const []const u8,
    dry_run: bool,
) !PruneReport {
    if (keep_tags.len == 0) return error.RetentionMetadataUnavailable;

    var clients_dir = std.Io.Dir.cwd().openDir(io, clients_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer clients_dir.close(io);

    var candidates: std.ArrayList([]const u8) = .empty;
    var it = clients_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "current")) continue;
        if (!std.mem.startsWith(u8, entry.name, "v")) continue;
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = clients_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            kind = st.kind;
        }
        if (kind != .directory) continue;
        if (!contains_tag(keep_tags, entry.name)) {
            try candidates.append(arena, try arena.dupe(u8, entry.name));
        }
    }

    std.mem.sort([]const u8, candidates.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var items: std.ArrayList([]const u8) = .empty;
    var freed_bytes: u64 = 0;
    for (candidates.items) |name| {
        const bytes = dir_size_bytes(arena, io, clients_dir, name);
        if (!dry_run) {
            try clients_dir.deleteTree(io, name);
        }
        try items.append(arena, name);
        freed_bytes += bytes;
    }

    return .{
        .removed_count = items.items.len,
        .freed_bytes = freed_bytes,
        .items = items.items,
    };
}

fn is_valid_release_tag(tag: []const u8) bool {
    if (tag.len == 0) return false;
    if (std.mem.eql(u8, tag, ".") or std.mem.eql(u8, tag, "..")) return false;
    for (tag) |c| {
        if (c == 0 or c == '/' or c == '\\') return false;
    }
    return true;
}

fn is_managed_release_dir(io: std.Io, rel_dir: std.Io.Dir, name: []const u8) bool {
    var sub = rel_dir.openDir(io, name, .{ .follow_symlinks = false }) catch return false;
    defer sub.close(io);
    const binaries = [_][]const u8{
        "protectorate",
        "protectorate.exe",
        "protectorate-node",
        "protectorate-node.exe",
    };
    for (binaries) |bin_name| {
        const st = sub.statFile(io, bin_name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .file) return true;
    }
    return false;
}

fn is_release_control_name(name: []const u8) bool {
    return std.mem.eql(u8, name, "current") or
        std.mem.eql(u8, name, "previous") or
        std.mem.eql(u8, name, "current.txt") or
        std.mem.eql(u8, name, "previous.txt") or
        std.mem.eql(u8, name, "probation.json");
}

fn contains_tag(tags: []const []const u8, needle: []const u8) bool {
    for (tags) |t| {
        if (std.mem.eql(u8, t, needle)) return true;
    }
    return false;
}

fn append_unique_tag(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), raw: []const u8) !void {
    const tr = std.mem.trim(u8, raw, " \t\r\n");
    if (tr.len == 0) return;
    if (contains_tag(list.items, tr)) return;
    try list.append(arena, try arena.dupe(u8, tr));
}

fn dir_size_bytes(arena: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, sub_path: []const u8) u64 {
    var sub = parent.openDir(io, sub_path, .{ .iterate = true, .follow_symlinks = false }) catch return 0;
    defer sub.close(io);
    var walker = sub.walk(arena) catch return 0;
    defer walker.deinit();
    var total: u64 = 0;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const st = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch continue;
        total += st.size;
    }
    return total;
}

pub const DownloadedAsset = struct {
    bytes: []u8,
    sha256_hex: [64]u8,
};

pub const known_client_assets = [_][]const u8{
    "protectorate-android.apk",
    "protectorate-desktop-windows-amd64.zip",
    "protectorate-desktop-windows-arm64.zip",
};

/// Initialize an HTTP client with CA roots populated on Android/Termux as well.
pub fn init_http_client(gpa: std.mem.Allocator, io: std.Io) std.http.Client {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    if (comptime builtin.os.tag == .linux and !std.http.Client.disable_tls) {
        const now = std.Io.Clock.real.now(io);
        client.ca_bundle.rescan(gpa, io, now) catch {
            client.ca_bundle.bytes.clearRetainingCapacity();
            client.ca_bundle.map.clearRetainingCapacity();
        };
        if (client.ca_bundle.map.size == 0) {
            client.ca_bundle.addCertsFromFilePathAbsolute(
                gpa,
                io,
                now,
                "/data/data/com.termux/files/usr/etc/tls/cert.pem",
            ) catch {};
        }
        if (client.ca_bundle.map.size == 0) {
            client.ca_bundle.addCertsFromDirPathAbsolute(
                gpa,
                io,
                now,
                "/apex/com.android.conscrypt/cacerts",
            ) catch {};
        }
        if (client.ca_bundle.map.size > 0) {
            client.now = now;
        }
    }
    return client;
}

/// Canonical GitHub release asset filename for an arbitrary target OS/arch pair.
pub fn asset_name_for(component: Component, os: []const u8, arch: []const u8) ?[]const u8 {
    const is_arm64 = std.mem.eql(u8, arch, "aarch64") or std.mem.eql(u8, arch, "arm64");
    const is_amd64 = std.mem.eql(u8, arch, "x86_64") or std.mem.eql(u8, arch, "amd64");
    if (!is_arm64 and !is_amd64) return null;

    if (std.mem.eql(u8, os, "linux")) {
        return switch (component) {
            .hub => if (is_arm64) "protectorate-linux-arm64" else "protectorate-linux-amd64",
            .node => if (is_arm64) "protectorate-node-linux-arm64" else "protectorate-node-linux-amd64",
        };
    } else if (std.mem.eql(u8, os, "macos") or std.mem.eql(u8, os, "darwin")) {
        if (!is_arm64) return null;
        return switch (component) {
            .hub => "protectorate-macos-arm64",
            .node => "protectorate-node-macos-arm64",
        };
    } else if (std.mem.eql(u8, os, "windows")) {
        return switch (component) {
            .hub => if (is_arm64) "protectorate-windows-arm64.exe" else "protectorate-windows-amd64.exe",
            .node => if (is_arm64) "protectorate-node-windows-arm64.exe" else "protectorate-node-windows-amd64.exe",
        };
    }
    return null;
}

/// Canonical GitHub release asset filename for the running target and component.
pub fn host_asset_name(component: Component) []const u8 {
    return switch (component) {
        .hub => switch (builtin.os.tag) {
            .linux => switch (builtin.cpu.arch) {
                .aarch64 => "protectorate-linux-arm64",
                else => "protectorate-linux-amd64",
            },
            .macos => "protectorate-macos-arm64",
            .windows => switch (builtin.cpu.arch) {
                .aarch64 => "protectorate-windows-arm64.exe",
                else => "protectorate-windows-amd64.exe",
            },
            else => "unknown",
        },
        .node => switch (builtin.os.tag) {
            .linux => switch (builtin.cpu.arch) {
                .aarch64 => "protectorate-node-linux-arm64",
                else => "protectorate-node-linux-amd64",
            },
            .macos => "protectorate-node-macos-arm64",
            .windows => switch (builtin.cpu.arch) {
                .aarch64 => "protectorate-node-windows-arm64.exe",
                else => "protectorate-node-windows-amd64.exe",
            },
            else => "unknown",
        },
    };
}

/// On-disk binary name inside `<home>/releases/<version>/`.
pub fn host_binary_name(component: Component) []const u8 {
    return switch (component) {
        .hub => if (builtin.os.tag == .windows) "protectorate.exe" else "protectorate",
        .node => if (builtin.os.tag == .windows) "protectorate-node.exe" else "protectorate-node",
    };
}

fn is_known_client_asset(name: []const u8) bool {
    for (known_client_assets) |c| {
        if (std.mem.eql(u8, name, c)) return true;
    }
    return false;
}

pub fn check_latest(
    arena: std.mem.Allocator,
    io: std.Io,
    repo: []const u8,
    channel: version.Channel,
    current_str: []const u8,
    component: Component,
    want_tag_opt: ?[]const u8,
) !?ReleaseInfo {
    return check_latest_for_asset(
        arena,
        io,
        repo,
        channel,
        current_str,
        host_asset_name(component),
        want_tag_opt,
    );
}

const max_asset_bytes: usize = 256 << 20;
const max_api_bytes: usize = 16 << 20;
const max_sums_bytes: usize = 1 << 20;
const http_timeout_secs: i64 = 30;
const release_pages_max: usize = 4;
const release_per_page: usize = 50;

fn set_conn_timeouts(conn_opt: ?*std.http.Client.Connection, secs: i64) void {
    if (comptime builtin.os.tag == .windows) return;
    const conn = conn_opt orelse return;
    const fd = conn.stream_writer.stream.socket.handle;
    const tv: std.posix.timeval = .{ .sec = @intCast(secs), .usec = 0 };
    const bytes = std.mem.asBytes(&tv);
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes) catch {};
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes) catch {};
}

const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,
};

fn http_get_bounded(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    url: []const u8,
    extra_headers: []const std.http.Header,
    max_bytes: usize,
    timeout_secs: i64,
) !HttpResponse {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .redirect_behavior = .init(5),
        .headers = .{ .user_agent = .{ .override = "protectorate" } },
        .extra_headers = extra_headers,
    });
    defer req.deinit();

    set_conn_timeouts(req.connection, timeout_secs);
    try req.sendBodiless();

    const redirect_buffer = try gpa.alloc(u8, 8 * 1024);
    defer gpa.free(redirect_buffer);

    var response = try req.receiveHead(redirect_buffer);
    set_conn_timeouts(req.connection, timeout_secs);

    if (response.head.status != .ok) {
        req.payload_pending = true;
        return .{ .status = response.head.status, .body = &.{} };
    }
    if (response.head.content_length) |cl| {
        if (cl > max_bytes) {
            req.payload_pending = true;
            return error.StreamTooLong;
        }
    }

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => {
            req.payload_pending = true;
            return error.UnsupportedCompressionMethod;
        },
    };
    defer if (decompress_buffer.len > 0) gpa.free(decompress_buffer);

    var transfer_buffer: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

    const bytes = reader.allocRemaining(gpa, .limited(max_bytes)) catch |err| {
        req.payload_pending = true;
        switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        }
    };
    return .{ .status = response.head.status, .body = bytes };
}

fn extract_release_info(
    arena: std.mem.Allocator,
    rel: std.json.Value,
    want_asset: []const u8,
    tag: []const u8,
    parsed_v: version.Version,
) !?ReleaseInfo {
    const assets = json_util.value_array(rel, "assets") orelse return null;
    var asset_url: ?[]const u8 = null;
    var asset_name: ?[]const u8 = null;
    var sums_url: ?[]const u8 = null;
    var clients_list: std.ArrayList(ClientAsset) = .empty;
    for (assets) |a| {
        const name = json_util.value_str(a, "name") orelse continue;
        const dl = json_util.value_str(a, "browser_download_url") orelse continue;
        if (std.mem.eql(u8, name, "SHA256SUMS")) {
            sums_url = dl;
        } else if (std.mem.eql(u8, name, want_asset)) {
            asset_url = dl;
            asset_name = name;
        } else if (is_known_client_asset(name)) {
            try clients_list.append(arena, .{
                .name = try arena.dupe(u8, name),
                .url = try arena.dupe(u8, dl),
            });
        }
    }
    if (asset_url == null or sums_url == null or asset_name == null) return null;
    return .{
        .tag = try arena.dupe(u8, tag),
        .version = parsed_v,
        .asset_url = try arena.dupe(u8, asset_url.?),
        .asset_name = try arena.dupe(u8, asset_name.?),
        .sums_url = try arena.dupe(u8, sums_url.?),
        .clients = clients_list.items,
    };
}

pub fn check_latest_for_asset(
    arena: std.mem.Allocator,
    io: std.Io,
    repo: []const u8,
    channel: version.Channel,
    current_str: []const u8,
    want_asset: []const u8,
    want_tag_opt: ?[]const u8,
) !?ReleaseInfo {
    const cur = version.Version.parse_tag(current_str) orelse version.Version{ .major = 0, .minor = 0, .patch = 0 };
    const api_headers = [_]std.http.Header{
        .{ .name = "accept", .value = "application/vnd.github+json" },
    };

    var client = init_http_client(arena, io);
    defer client.deinit();

    if (want_tag_opt) |want_tag| {
        const url = try std.fmt.allocPrint(arena, "https://api.github.com/repos/{s}/releases/tags/{s}", .{ repo, want_tag });
        const res = try http_get_bounded(&client, arena, url, &api_headers, max_api_bytes, http_timeout_secs);
        if (res.status == .not_found) return null;
        if (res.status != .ok) return error.HttpFailed;

        const rel = std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{}) catch return null;
        if (rel != .object) return null;
        if (json_util.value_bool(rel, "draft") == true) return null;
        const tag = json_util.value_str(rel, "tag_name") orelse return null;
        const parsed_v = version.Version.parse_tag(tag) orelse return null;
        return try extract_release_info(arena, rel, want_asset, tag, parsed_v);
    }

    var best: ?ReleaseInfo = null;
    var page: usize = 1;
    while (page <= release_pages_max) : (page += 1) {
        const url = try std.fmt.allocPrint(
            arena,
            "https://api.github.com/repos/{s}/releases?per_page={d}&page={d}",
            .{ repo, release_per_page, page },
        );
        const res = try http_get_bounded(&client, arena, url, &api_headers, max_api_bytes, http_timeout_secs);
        if (res.status != .ok) return error.HttpFailed;

        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{}) catch return best;
        if (root != .array) break;

        for (root.array.items) |rel| {
            if (json_util.value_bool(rel, "draft") == true) continue;
            const tag = json_util.value_str(rel, "tag_name") orelse continue;
            const parsed_v = version.Version.parse_tag(tag) orelse continue;
            const baseline = if (best) |b| b.version else cur;
            if (!parsed_v.is_newer(baseline, channel)) continue;
            if (try extract_release_info(arena, rel, want_asset, tag, parsed_v)) |info| {
                best = info;
            }
        }
        if (root.array.items.len < release_per_page) break;
    }
    return best;
}

fn fetch_sums(
    gpa: std.mem.Allocator,
    io: std.Io,
    sums_url: []const u8,
) ![]version.SumEntry {
    var client = init_http_client(gpa, io);
    defer client.deinit();

    const sums_res = try http_get_bounded(&client, gpa, sums_url, &.{}, max_sums_bytes, http_timeout_secs);
    if (sums_res.status != .ok) return error.HttpFailed;
    defer gpa.free(sums_res.body);
    return try version.parse_sha256sums(gpa, sums_res.body);
}

fn find_sum_hex(entries: []const version.SumEntry, filename: []const u8) ?[64]u8 {
    for (entries) |e| {
        if (std.mem.eql(u8, e.filename, filename)) return e.sha256_hex;
    }
    return null;
}

pub fn download_release_asset(
    gpa: std.mem.Allocator,
    io: std.Io,
    info: ReleaseInfo,
) !DownloadedAsset {
    const entries = try fetch_sums(gpa, io, info.sums_url);
    defer {
        for (entries) |e| gpa.free(e.filename);
        gpa.free(entries);
    }

    const want_hex = find_sum_hex(entries, info.asset_name) orelse return error.MissingChecksum;

    var client = init_http_client(gpa, io);
    defer client.deinit();

    const pkg_res = try http_get_bounded(&client, gpa, info.asset_url, &.{}, max_asset_bytes, http_timeout_secs);
    if (pkg_res.status != .ok) return error.HttpFailed;
    errdefer gpa.free(pkg_res.body);

    if (!version.verify_sha256(pkg_res.body, &want_hex)) {
        gpa.free(pkg_res.body);
        return error.ChecksumMismatch;
    }

    return .{
        .bytes = pkg_res.body,
        .sha256_hex = want_hex,
    };
}

/// Downloads and extracts a release without activating it: no release state is touched, so callers need no lock.
pub fn stage_release(
    gpa: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    info: ReleaseInfo,
    component: Component,
) !void {
    const dl = try download_release_asset(gpa, io, info);
    defer gpa.free(dl.bytes);

    try stage_archive_only(gpa, io, releases_dir_path, info.tag, info.asset_name, &dl.sha256_hex, dl.bytes, component);
}

pub fn stage_and_apply(
    gpa: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    info: ReleaseInfo,
    component: Component,
) !void {
    const dl = try download_release_asset(gpa, io, info);
    defer gpa.free(dl.bytes);

    try stage_archive_bytes(gpa, io, releases_dir_path, info.tag, info.asset_name, &dl.sha256_hex, dl.bytes, component);
}

/// Download and verify release client bundles (APK / Windows desktop zips) into `<clients_dir>/<tag>/`.
pub fn cache_release_clients(
    gpa: std.mem.Allocator,
    io: std.Io,
    clients_dir_path: []const u8,
    info: ReleaseInfo,
) !void {
    if (info.clients.len == 0) return;

    const entries = try fetch_sums(gpa, io, info.sums_url);
    defer {
        for (entries) |e| gpa.free(e.filename);
        gpa.free(entries);
    }

    const tag_dir_path = try std.fs.path.join(gpa, &.{ clients_dir_path, info.tag });
    defer gpa.free(tag_dir_path);
    var tag_dir = try std.Io.Dir.cwd().createDirPathOpen(io, tag_dir_path, .{});
    defer tag_dir.close(io);

    var client = init_http_client(gpa, io);
    defer client.deinit();

    for (info.clients) |ca| {
        const want_hex = find_sum_hex(entries, ca.name) orelse continue;

        const dl_res = http_get_bounded(&client, gpa, ca.url, &.{}, max_asset_bytes, http_timeout_secs) catch continue;
        if (dl_res.status != .ok) continue;
        defer gpa.free(dl_res.body);
        if (!version.verify_sha256(dl_res.body, &want_hex)) continue;

        const tmp_name = try std.fmt.allocPrint(gpa, "{s}.tmp", .{ca.name});
        defer gpa.free(tmp_name);
        try tag_dir.writeFile(io, .{ .sub_path = tmp_name, .data = dl_res.body });
        try std.Io.Dir.rename(tag_dir, tmp_name, tag_dir, ca.name, io);
    }
}

pub fn stage_from_url(
    gpa: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    tag: []const u8,
    url: []const u8,
    expected_hex: []const u8,
    component: Component,
) !void {
    var client = init_http_client(gpa, io);
    defer client.deinit();

    const pkg_res = try http_get_bounded(&client, gpa, url, &.{}, max_asset_bytes, http_timeout_secs);
    if (pkg_res.status != .ok) return error.HttpFailed;
    defer gpa.free(pkg_res.body);

    const clean_url = std.mem.sliceTo(url, '?');
    const asset_name = std.fs.path.basename(clean_url);
    try stage_archive_bytes(gpa, io, releases_dir_path, tag, asset_name, expected_hex, pkg_res.body, component);
}

pub fn stage_archive_bytes(
    gpa: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    tag: []const u8,
    asset_name: []const u8,
    expected_hex: []const u8,
    bytes: []const u8,
    component: Component,
) !void {
    try stage_archive_only(gpa, io, releases_dir_path, tag, asset_name, expected_hex, bytes, component);
    _ = try activate_staged(gpa, io, releases_dir_path, tag);
}

/// Verifies and extracts a release into releases/<tag> without touching current.txt or probation.json.
pub fn stage_archive_only(
    gpa: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    tag: []const u8,
    asset_name: []const u8,
    expected_hex: []const u8,
    bytes: []const u8,
    component: Component,
) !void {
    if (!version.verify_sha256(bytes, expected_hex)) {
        return error.ChecksumMismatch;
    }

    var rel_dir = try std.Io.Dir.cwd().createDirPathOpen(io, releases_dir_path, .{});
    defer rel_dir.close(io);

    const stage_name = try std.fmt.allocPrint(gpa, "{s}.staging", .{tag});
    defer gpa.free(stage_name);
    rel_dir.deleteTree(io, stage_name) catch {};
    var stage_dir = try rel_dir.createDirPathOpen(io, stage_name, .{});
    defer stage_dir.close(io);

    if (std.mem.endsWith(u8, asset_name, ".tar.gz") or std.mem.endsWith(u8, asset_name, ".tgz")) {
        var in_r = std.Io.Reader.fixed(bytes);
        var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
        var decomp: std.compress.flate.Decompress = .init(&in_r, .gzip, &flate_buf);
        try std.tar.extract(io, stage_dir, &decomp.reader, .{});
    } else if (std.mem.endsWith(u8, asset_name, ".zip")) {
        const tmp_zip = ".pt-stage.zip";
        try stage_dir.writeFile(io, .{ .sub_path = tmp_zip, .data = bytes });
        defer stage_dir.deleteFile(io, tmp_zip) catch {};
        var zf = try stage_dir.openFile(io, tmp_zip, .{});
        defer zf.close(io);
        var rbuf: [16 * 1024]u8 = undefined;
        var zfr = zf.reader(io, &rbuf);
        try std.zip.extract(stage_dir, &zfr, .{ .allow_backslashes = true });
    } else {
        const bin_name = host_binary_name(component);
        var bf = try stage_dir.createFile(io, bin_name, .{ .read = true, .truncate = true });
        defer bf.close(io);
        if (comptime builtin.os.tag != .windows) {
            bf.setPermissions(io, .fromMode(0o755)) catch {};
        }
        try bf.writePositionalAll(io, bytes, 0);
        try bf.sync(io);
    }

    rel_dir.deleteTree(io, tag) catch {};
    try std.Io.Dir.rename(rel_dir, stage_name, rel_dir, tag, io);
}

pub fn activate_staged(
    gpa: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    tag: []const u8,
) !bool {
    var rel_dir = std.Io.Dir.cwd().openDir(io, releases_dir_path, .{}) catch return false;
    defer rel_dir.close(io);

    var tag_dir = rel_dir.openDir(io, tag, .{}) catch return false;
    tag_dir.close(io);

    const prev_active = read_marker(gpa, io, rel_dir, "current.txt");
    defer if (prev_active) |p| gpa.free(p);

    if (prev_active) |p| {
        if (!std.mem.eql(u8, p, tag)) {
            try rel_dir.writeFile(io, .{ .sub_path = "previous.txt", .data = p });
        }
    }
    try rel_dir.writeFile(io, .{ .sub_path = "current.txt", .data = tag });

    if (builtin.os.tag != .windows) {
        rel_dir.deleteFile(io, "current") catch {};
        std.Io.Dir.symLink(rel_dir, io, tag, "current", .{ .is_directory = true }) catch {};
        if (prev_active) |p| {
            if (!std.mem.eql(u8, p, tag)) {
                rel_dir.deleteFile(io, "previous") catch {};
                std.Io.Dir.symLink(rel_dir, io, p, "previous", .{ .is_directory = true }) catch {};
            }
        }
        if (rel_dir.openDir(io, "previous", .{})) |d| {
            var dd = d;
            dd.close(io);
        } else |_| {
            std.Io.Dir.symLink(rel_dir, io, tag, "previous", .{ .is_directory = true }) catch {};
        }
    }

    try write_probation(gpa, io, rel_dir, .{
        .active = tag,
        .previous = prev_active,
        .healthy = false,
        .attempts = 0,
    });
    return true;
}

/// The release tag current.txt names right now; the caller frees it.
pub fn current_release(gpa: std.mem.Allocator, io: std.Io, releases_dir_path: []const u8) ?[]const u8 {
    var rel_dir = std.Io.Dir.cwd().openDir(io, releases_dir_path, .{}) catch return null;
    defer rel_dir.close(io);
    return read_marker(gpa, io, rel_dir, "current.txt");
}

pub fn mark_healthy(gpa: std.mem.Allocator, io: std.Io, releases_dir_path: []const u8) !void {
    return mark_healthy_if(gpa, io, releases_dir_path, null);
}

/// Marks the active release healthy, but only when it is the one the caller says it is running.
/// A different current.txt means an update arrived since the caller started: that release has not run yet.
pub fn mark_healthy_if(gpa: std.mem.Allocator, io: std.Io, releases_dir_path: []const u8, running: ?[]const u8) !void {
    var rel_dir = std.Io.Dir.cwd().openDir(io, releases_dir_path, .{}) catch return;
    defer rel_dir.close(io);
    const active = read_marker(gpa, io, rel_dir, "current.txt") orelse return;
    defer gpa.free(active);
    if (running) |tag| if (!std.mem.eql(u8, tag, active)) return;
    const prev = read_marker(gpa, io, rel_dir, "previous.txt");
    defer if (prev) |p| gpa.free(p);
    try write_probation(gpa, io, rel_dir, .{
        .active = active,
        .previous = prev,
        .healthy = true,
        .attempts = 0,
    });
}

pub fn rollback(gpa: std.mem.Allocator, io: std.Io, releases_dir_path: []const u8) ![]const u8 {
    var rel_dir = try std.Io.Dir.cwd().openDir(io, releases_dir_path, .{});
    defer rel_dir.close(io);
    const prev = read_marker(gpa, io, rel_dir, "previous.txt") orelse return error.NoPreviousRelease;
    errdefer gpa.free(prev);
    try rel_dir.writeFile(io, .{ .sub_path = "current.txt", .data = prev });
    if (builtin.os.tag != .windows) {
        rel_dir.deleteFile(io, "current") catch {};
        std.Io.Dir.symLink(rel_dir, io, prev, "current", .{ .is_directory = true }) catch {};
    }
    try write_probation(gpa, io, rel_dir, .{ .active = prev, .previous = null, .healthy = true, .attempts = 0 });
    return prev;
}

/// Evaluate probation.json before launching a release, allowing 1 startup attempt when attempts == 0.
pub fn check_probation(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    releases_dir_path: []const u8,
    force_rollback: bool,
) !ProbationOutcome {
    const prob_path = try std.fs.path.join(arena, &.{ releases_dir_path, "probation.json" });
    const raw = std.Io.Dir.cwd().readFileAlloc(io, prob_path, arena, .limited(64 * 1024)) catch {
        return .none;
    };
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
        return .invalid;
    };
    if (val != .object) return .invalid;

    const active_raw = if (val.object.get("active")) |av| (if (av == .string) av.string else "-") else "-";
    const active = try arena.dupe(u8, active_raw);
    const prev_json = if (val.object.get("previous")) |pv| (if (pv == .string) pv.string else null) else null;
    const healthy = if (val.object.get("healthy")) |hv| (if (hv == .bool) hv.bool else true) else true;
    const attempts: u32 = if (val.object.get("attempts")) |atv|
        (if (atv == .integer) @intCast(@max(@as(i64, 0), atv.integer)) else 1)
    else
        1;

    if (force_rollback) {
        if (rollback(gpa, io, releases_dir_path)) |target| {
            defer gpa.free(target);
            return .{ .rolled_back = .{
                .from = active,
                .to = try arena.dupe(u8, target),
            } };
        } else |_| {
            return .{ .unhealthy_no_previous = .{ .active = active } };
        }
    }

    if (healthy) {
        return .{ .healthy = .{ .active = active } };
    }

    if (attempts == 0) {
        var rel_dir = std.Io.Dir.cwd().openDir(io, releases_dir_path, .{}) catch {
            return .{ .unhealthy_no_previous = .{ .active = active } };
        };
        defer rel_dir.close(io);
        const prev_disk = if (prev_json == null) read_marker(gpa, io, rel_dir, "previous.txt") else null;
        defer if (prev_disk) |p| gpa.free(p);
        try write_probation(gpa, io, rel_dir, .{
            .active = active,
            .previous = prev_json orelse prev_disk,
            .healthy = false,
            .attempts = 1,
        });
        return .{ .launch_pending = .{ .active = active, .attempts = 1 } };
    }

    if (rollback(gpa, io, releases_dir_path)) |target| {
        defer gpa.free(target);
        return .{ .rolled_back = .{
            .from = active,
            .to = try arena.dupe(u8, target),
        } };
    } else |_| {
        return .{ .unhealthy_no_previous = .{ .active = active } };
    }
}

fn read_marker(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) ?[]const u8 {
    const raw = dir.readFileAlloc(io, name, gpa, .limited(4096)) catch return null;
    defer gpa.free(raw);
    const tr = std.mem.trim(u8, raw, " \t\r\n");
    if (tr.len == 0) return null;
    return gpa.dupe(u8, tr) catch null;
}

fn write_probation(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, p: Probation) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("active");
    try jw.write(p.active);
    if (p.previous) |pr| {
        try jw.objectField("previous");
        try jw.write(pr);
    }
    try jw.objectField("healthy");
    try jw.write(p.healthy);
    try jw.objectField("attempts");
    try jw.write(p.attempts);
    try jw.endObject();
    try dir.writeFile(io, .{ .sub_path = "probation.json.tmp", .data = aw.written() });
    try std.Io.Dir.rename(dir, "probation.json.tmp", dir, "probation.json", io);
}
