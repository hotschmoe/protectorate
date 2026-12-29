//! Strict extension manifest schema (unknown keys rejected) and SHA-256 digest builder.
const std = @import("std");
const tiger = @import("../tiger.zig");

pub const max_manifest_bytes: usize = 16 * 1024;
pub const max_name_len: usize = 64;
pub const max_version_len: usize = 64;
pub const max_desc_len: usize = 512;
pub const max_entry_args: usize = 32;
pub const min_timeout_ms: u64 = 100;
pub const default_timeout_ms: u64 = 15_000;
pub const max_timeout_ms: u64 = 60_000;
pub const min_memory_bytes: u64 = 16 << 20;
pub const default_memory_bytes: u64 = 256 << 20;
pub const max_memory_bytes: u64 = 1 << 30;
pub const max_ext_files: usize = 512;
pub const max_ext_total_bytes: u64 = 64 << 20;
pub const max_scopes: usize = 8;

pub const allowed_scopes = [_][]const u8{
    "read_sleeves",
    "read_nodes",
    "read_history",
    "read_previews",
    "read_quotas",
    "read_events",
    "read_extensions",
    "send_mail",
    "manage_previews",
};

pub const Manifest = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8 = "",
    entry: []const []const u8,
    timeout_ms: u64 = default_timeout_ms,
    memory_max_bytes: u64 = default_memory_bytes,
    allow_sleeves: bool = false,
    network: bool = false,
    scopes: []const []const u8 = &.{},
    ui_dir: ?[]const u8 = null,
};

pub fn is_allowed_scope(scope: []const u8) bool {
    for (allowed_scopes) |s| {
        if (std.mem.eql(u8, s, scope)) return true;
    }
    return false;
}

pub fn validate_scopes(scopes: []const []const u8, network: bool) error{ InvalidScope, ScopesRequireNetwork }!void {
    if (scopes.len > max_scopes) return error.InvalidScope;
    for (scopes, 0..) |s, i| {
        if (!is_allowed_scope(s)) return error.InvalidScope;
        for (scopes[0..i]) |prev| {
            if (std.mem.eql(u8, prev, s)) return error.InvalidScope;
        }
    }
    // Fail-closed: callback scopes require explicit network access for loopback hub calls.
    if (scopes.len > 0 and !network) return error.ScopesRequireNetwork;
}

pub fn scope_allows_method(scopes: []const []const u8, method: []const u8) bool {
    for (scopes) |s| {
        if (std.mem.eql(u8, s, "read_sleeves")) {
            if (std.mem.eql(u8, method, "ListSleeves") or
                std.mem.eql(u8, method, "GetInbox") or
                std.mem.eql(u8, method, "GetTranscript") or
                std.mem.eql(u8, method, "GetSleeveDiff")) return true;
        } else if (std.mem.eql(u8, s, "read_nodes")) {
            if (std.mem.eql(u8, method, "ListNodes") or
                std.mem.eql(u8, method, "GetNode") or
                std.mem.eql(u8, method, "ListNodeFiles") or
                std.mem.eql(u8, method, "ListJobs") or
                std.mem.eql(u8, method, "GetJob") or
                std.mem.eql(u8, method, "GetJobLog")) return true;
        } else if (std.mem.eql(u8, s, "read_history")) {
            if (std.mem.eql(u8, method, "SearchHistory") or
                std.mem.eql(u8, method, "ReadHistory")) return true;
        } else if (std.mem.eql(u8, s, "read_previews")) {
            if (std.mem.eql(u8, method, "ListPreviews") or
                std.mem.eql(u8, method, "CheckPreviews")) return true;
        } else if (std.mem.eql(u8, s, "read_quotas")) {
            if (std.mem.eql(u8, method, "ListQuotas") or
                std.mem.eql(u8, method, "GetHubInfo") or
                std.mem.eql(u8, method, "GetDoctor")) return true;
        } else if (std.mem.eql(u8, s, "read_events")) {
            if (std.mem.eql(u8, method, "ListEvents")) return true;
        } else if (std.mem.eql(u8, s, "read_extensions")) {
            if (std.mem.eql(u8, method, "ListExtensions")) return true;
        } else if (std.mem.eql(u8, s, "send_mail")) {
            if (std.mem.eql(u8, method, "SendMessage")) return true;
        } else if (std.mem.eql(u8, s, "manage_previews")) {
            if (std.mem.eql(u8, method, "StartPreview") or
                std.mem.eql(u8, method, "RegisterPreview") or
                std.mem.eql(u8, method, "StopPreview")) return true;
        }
    }
    return false;
}

pub fn is_valid_name(s: []const u8) bool {
    if (s.len == 0 or s.len > max_name_len) return false;
    const c0 = s[0];
    if (!((c0 >= 'a' and c0 <= 'z') or (c0 >= '0' and c0 <= '9'))) return false;
    for (s[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn is_clean_rel_path(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/' or p[p.len - 1] == '/') return false;
    for (p) |c| {
        if (c == '\\' or c == 0 or c == '\r' or c == '\n') return false;
    }
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return false;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn has_control_char(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

pub fn parse_and_validate(arena: std.mem.Allocator, raw: []const u8) !Manifest {
    if (raw.len > max_manifest_bytes) return error.ManifestTooLarge;
    const m = std.json.parseFromSliceLeaky(Manifest, arena, raw, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidManifest,
    };

    if (!is_valid_name(m.name)) return error.InvalidManifest;
    if (m.version.len == 0 or m.version.len > max_version_len or has_control_char(m.version)) {
        return error.InvalidManifest;
    }
    if (m.description.len > max_desc_len or std.mem.findScalar(u8, m.description, 0) != null) {
        return error.InvalidManifest;
    }
    if (m.entry.len == 0 or m.entry.len > max_entry_args) return error.InvalidManifest;
    if (!is_clean_rel_path(m.entry[0])) return error.InvalidManifest;
    for (m.entry) |arg| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidManifest;
    }
    if (m.timeout_ms < min_timeout_ms or m.timeout_ms > max_timeout_ms) {
        return error.InvalidManifest;
    }
    if (m.memory_max_bytes < min_memory_bytes or m.memory_max_bytes > max_memory_bytes) {
        return error.InvalidManifest;
    }
    try validate_scopes(m.scopes, m.network);
    if (m.ui_dir) |ud| {
        if (!is_clean_rel_path(ud)) return error.InvalidManifest;
    }
    return m;
}

/// Domain-framed SHA-256 hex digest over files fed in sorted relative-path order.
pub const DigestBuilder = struct {
    hasher: std.crypto.hash.sha2.Sha256,

    pub fn init() DigestBuilder {
        return .{ .hasher = std.crypto.hash.sha2.Sha256.init(.{}) };
    }

    pub fn add_file(self: *DigestBuilder, rel_path: []const u8, bytes: []const u8) void {
        tiger.assert(is_clean_rel_path(rel_path));
        tiger.assert(rel_path.len <= std.math.maxInt(u32));
        var path_len_le: [4]u8 = undefined;
        std.mem.writeInt(u32, &path_len_le, @intCast(rel_path.len), .little);
        self.hasher.update(&path_len_le);
        self.hasher.update(rel_path);
        self.hasher.update(&.{0x00});
        var bytes_len_le: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes_len_le, @intCast(bytes.len), .little);
        self.hasher.update(&bytes_len_le);
        self.hasher.update(bytes);
    }

    pub fn final_hex(self: *DigestBuilder) [64]u8 {
        var digest: [32]u8 = undefined;
        self.hasher.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }
};
