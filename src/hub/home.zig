const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const json_util = @import("../json_util.zig");
const noise = @import("../net/noise.zig");
const schema = @import("../api/schema.zig");

pub const DeviceRecord = struct {
    id: []const u8,
    name: []const u8,
    token: []const u8,
    created_at_ms: i64,
    last_seen_ms: ?i64 = null,
};

pub const PairingRecord = struct {
    name: []const u8,
    code: []const u8,
    expires_at_ms: i64,
};

pub const ConfigFile = struct {
    hub_name: []const u8 = "protectorate",
    listen_addr: []const u8 = "127.0.0.1:7470",
    proxy_listen: ?[]const u8 = null,
    trusted_proxies: []const []const u8 = &.{},
    fleet_listen: []const u8 = "0.0.0.0:7475",
    advertise_addrs: []const []const u8 = &.{},
    no_sandbox: bool = false,
    update_repo: []const u8 = "hotschmoe/protectorate",
    update_channel: []const u8 = "stable",
    release_channel: ?[]const u8 = null,
    d9_spawn_limit: u32 = 3,
    d9_approval_timeout_secs: u64 = 300,
    sleeve_devices: []const []const u8 = &.{},
    sleeve_memory_max: u64 = 4 << 30,
    sleeve_memory_max_overrides: std.json.ArrayHashMap(u64) = .{},
    scopes: bool = true,
    quota_local_provider: ?[]const u8 = null,
    projects_dir: ?[]const u8 = null,
    max_artifacts_mb: u64 = 512,
    preview_port_min: u32 = 8100,
    preview_port_max: u32 = 8199,
    auto_start_envoy: bool = true,

    pub fn sleeve_memory_limit(self: *const ConfigFile, sleeve_name: []const u8) ?u64 {
        const limit = self.sleeve_memory_max_overrides.map.get(sleeve_name) orelse self.sleeve_memory_max;
        return if (limit == 0) null else limit;
    }
};

const AuthFile = struct {
    owner_token: []const u8,
    envoy_token: []const u8,
    hub_secret_hex: []const u8,
    devices: []const DeviceRecord = &.{},
    pairing_codes: []const PairingRecord = &.{},
};

pub const ExtensionPrincipal = struct {
    name: []const u8,
    scopes: []const []const u8,
};

pub const Principal = union(enum) {
    owner,
    envoy,
    device: []const u8,
    sleeve: []const u8,
    extension: ExtensionPrincipal,
};

const ExtTokenEntry = struct {
    name: []u8,
    scopes: [][]u8,
};

pub const HubHome = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root_path: []const u8,
    journal_path: []const u8,
    transcripts_path: []const u8,
    history_path: []const u8,
    artifacts_path: []const u8,
    briefs_path: []const u8,
    releases_path: []const u8,
    clients_path: []const u8,
    cache_path: []const u8,
    guides_path: []const u8,
    previews_path: []const u8,
    extensions_path: []const u8,
    run_path: []const u8,
    auth_path: []const u8,
    jobs_meta_path: []const u8,
    inbox_policy_path: []const u8,
    sleeve_meta_path: []const u8,

    mu: std.Io.Mutex = .init,
    hub_keypair: noise.KeyPair,
    owner_token: []const u8,
    envoy_token: []const u8,
    hub_secret_hex: []const u8,
    devices: std.ArrayList(DeviceRecord) = .empty,
    pairing_codes: std.ArrayList(PairingRecord) = .empty,
    pairing_fails: [10]i64 = @splat(0),
    pairing_fail_head: usize = 0,
    pairing_fail_len: usize = 0,
    sleeve_tokens: std.StringHashMapUnmanaged([]const u8) = .empty,
    extension_tokens: std.StringHashMapUnmanaged(ExtTokenEntry) = .empty,
    config: ConfigFile,

    pub fn resolve_path(
        gpa: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        override: ?[]const u8,
    ) ![]u8 {
        if (override) |o| return gpa.dupe(u8, o);
        if (env.get("PROTECTORATE_HOME")) |e| return gpa.dupe(u8, e);
        if (env.get("HOME")) |h| return std.fs.path.join(gpa, &.{ h, ".local/share/protectorate" });
        if (env.get("USERPROFILE")) |h| return std.fs.path.join(gpa, &.{ h, ".protectorate" });
        return gpa.dupe(u8, ".protectorate");
    }

    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        root_path: []const u8,
        dev_token_override: ?[]const u8,
    ) !HubHome {
        var root_dir = try std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{});
        defer root_dir.close(io);

        const journal_path = try std.fs.path.join(gpa, &.{ root_path, "journal" });
        errdefer gpa.free(journal_path);
        const transcripts_path = try std.fs.path.join(gpa, &.{ root_path, "transcripts" });
        errdefer gpa.free(transcripts_path);
        const history_path = try std.fs.path.join(gpa, &.{ root_path, "history" });
        errdefer gpa.free(history_path);
        const artifacts_path = try std.fs.path.join(gpa, &.{ root_path, "artifacts" });
        errdefer gpa.free(artifacts_path);
        const briefs_path = try std.fs.path.join(gpa, &.{ root_path, "briefs" });
        errdefer gpa.free(briefs_path);
        const releases_path = try std.fs.path.join(gpa, &.{ root_path, "releases" });
        errdefer gpa.free(releases_path);
        const clients_path = try std.fs.path.join(gpa, &.{ root_path, "clients" });
        errdefer gpa.free(clients_path);
        const cache_path = try std.fs.path.join(gpa, &.{ root_path, "cache" });
        errdefer gpa.free(cache_path);
        const guides_path = try std.fs.path.join(gpa, &.{ root_path, "guides" });
        errdefer gpa.free(guides_path);
        const previews_path = try std.fs.path.join(gpa, &.{ root_path, "previews" });
        errdefer gpa.free(previews_path);
        const extensions_path = try std.fs.path.join(gpa, &.{ root_path, "extensions" });
        errdefer gpa.free(extensions_path);
        const run_path = try std.fs.path.join(gpa, &.{ root_path, "run" });
        errdefer gpa.free(run_path);
        const auth_path = try std.fs.path.join(gpa, &.{ root_path, "auth.json" });
        errdefer gpa.free(auth_path);
        const jobs_meta_path = try std.fs.path.join(gpa, &.{ root_path, "jobs-meta.json" });
        errdefer gpa.free(jobs_meta_path);
        const inbox_policy_path = try std.fs.path.join(gpa, &.{ root_path, "inbox-policy.json" });
        errdefer gpa.free(inbox_policy_path);
        const sleeve_meta_path = try std.fs.path.join(gpa, &.{ root_path, "sleeve-meta.json" });
        errdefer gpa.free(sleeve_meta_path);

        for ([_][]const u8{
            "journal",
            "transcripts",
            "history",
            "artifacts",
            "briefs",
            "releases",
            "clients",
            "guides",
            "previews",
            "extensions",
            "run",
            "cache/zig",
            "cache/cargo",
            "cache/go-build",
            "cache/go-mod",
            "cache/gopath",
            "cache/gopath/bin",
            "cache/gopath/pkg/sumdb",
            "cache/pub",
        }) |sub| {
            try root_dir.createDirPath(io, sub);
        }

        const cfg = load_or_create_config(gpa, io, root_dir);

        var home = HubHome{
            .gpa = gpa,
            .io = io,
            .root_path = try gpa.dupe(u8, root_path),
            .journal_path = journal_path,
            .transcripts_path = transcripts_path,
            .history_path = history_path,
            .artifacts_path = artifacts_path,
            .briefs_path = briefs_path,
            .releases_path = releases_path,
            .clients_path = clients_path,
            .cache_path = cache_path,
            .guides_path = guides_path,
            .previews_path = previews_path,
            .extensions_path = extensions_path,
            .run_path = run_path,
            .auth_path = auth_path,
            .jobs_meta_path = jobs_meta_path,
            .inbox_policy_path = inbox_policy_path,
            .sleeve_meta_path = sleeve_meta_path,
            .hub_keypair = undefined,
            .owner_token = "",
            .envoy_token = "",
            .hub_secret_hex = "",
            .config = cfg,
        };
        try home.load_or_create_auth(root_dir, dev_token_override);
        return home;
    }

    pub fn deinit(self: *HubHome) void {
        self.hub_keypair.zeroize();
        self.gpa.free(self.root_path);
        self.gpa.free(self.journal_path);
        self.gpa.free(self.transcripts_path);
        self.gpa.free(self.history_path);
        self.gpa.free(self.artifacts_path);
        self.gpa.free(self.briefs_path);
        self.gpa.free(self.releases_path);
        self.gpa.free(self.clients_path);
        self.gpa.free(self.cache_path);
        self.gpa.free(self.guides_path);
        self.gpa.free(self.previews_path);
        self.gpa.free(self.extensions_path);
        self.gpa.free(self.run_path);
        self.gpa.free(self.auth_path);
        self.gpa.free(self.jobs_meta_path);
        self.gpa.free(self.inbox_policy_path);
        self.gpa.free(self.sleeve_meta_path);
        self.gpa.free(self.owner_token);
        self.gpa.free(self.envoy_token);
        self.gpa.free(self.hub_secret_hex);
        for (self.devices.items) |d| {
            self.gpa.free(d.id);
            self.gpa.free(d.name);
            self.gpa.free(d.token);
        }
        self.devices.deinit(self.gpa);
        for (self.pairing_codes.items) |p| {
            self.gpa.free(p.name);
            self.gpa.free(p.code);
        }
        self.pairing_codes.deinit(self.gpa);
        var sit = self.sleeve_tokens.iterator();
        while (sit.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.*);
        }
        self.sleeve_tokens.deinit(self.gpa);
        var eit = self.extension_tokens.iterator();
        while (eit.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            free_ext_token_entry(self.gpa, e.value_ptr.*);
        }
        self.extension_tokens.deinit(self.gpa);
        self.gpa.free(self.config.hub_name);
        self.gpa.free(self.config.listen_addr);
        if (self.config.proxy_listen) |pl| self.gpa.free(pl);
        for (self.config.trusted_proxies) |tp| self.gpa.free(tp);
        self.gpa.free(self.config.trusted_proxies);
        self.gpa.free(self.config.fleet_listen);
        for (self.config.advertise_addrs) |a| self.gpa.free(a);
        self.gpa.free(self.config.advertise_addrs);
        self.gpa.free(self.config.update_repo);
        self.gpa.free(self.config.update_channel);
        if (self.config.release_channel) |rc| self.gpa.free(rc);
        for (self.config.sleeve_devices) |d| self.gpa.free(d);
        self.gpa.free(self.config.sleeve_devices);
        for (self.config.sleeve_memory_max_overrides.map.keys()) |name| self.gpa.free(name);
        self.config.sleeve_memory_max_overrides.deinit(self.gpa);
        if (self.config.quota_local_provider) |provider| self.gpa.free(provider);
        if (self.config.projects_dir) |pd| self.gpa.free(pd);
    }

    fn load_or_create_auth(self: *HubHome, root_dir: std.Io.Dir, dev_token: ?[]const u8) !void {
        if (root_dir.readFileAlloc(self.io, "auth.json", self.gpa, .limited(2 << 20))) |raw| {
            defer self.gpa.free(raw);
            var arena_st = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_st.deinit();
            if (std.json.parseFromSliceLeaky(std.json.Value, arena_st.allocator(), raw, .{})) |val| {
                if (std.json.parseFromValueLeaky(AuthFile, arena_st.allocator(), val, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                })) |af| {
                    if (af.hub_secret_hex.len == 64) {
                        var sec: [32]u8 = undefined;
                        if (std.fmt.hexToBytes(&sec, af.hub_secret_hex)) |_| {
                            self.hub_keypair = try noise.KeyPair.from_secret(sec);
                            self.hub_secret_hex = try self.gpa.dupe(u8, af.hub_secret_hex);
                            self.owner_token = if (dev_token) |dt| try self.gpa.dupe(u8, dt) else try self.gpa.dupe(u8, af.owner_token);
                            self.envoy_token = try self.gpa.dupe(u8, af.envoy_token);
                            for (af.devices) |d| {
                                try self.devices.append(self.gpa, .{
                                    .id = try self.gpa.dupe(u8, d.id),
                                    .name = try self.gpa.dupe(u8, d.name),
                                    .token = try self.gpa.dupe(u8, d.token),
                                    .created_at_ms = d.created_at_ms,
                                    .last_seen_ms = d.last_seen_ms,
                                });
                            }
                            for (af.pairing_codes) |p| {
                                try self.pairing_codes.append(self.gpa, .{
                                    .name = try self.gpa.dupe(u8, p.name),
                                    .code = try self.gpa.dupe(u8, p.code),
                                    .expires_at_ms = p.expires_at_ms,
                                });
                            }
                            return;
                        } else |_| {}
                    }
                } else |_| {}
            } else |_| {}
        } else |_| {}

        self.hub_keypair = noise.KeyPair.generate(self.io);
        const sec_hex = hex32(self.hub_keypair.secret);
        self.hub_secret_hex = try self.gpa.dupe(u8, &sec_hex);
        self.owner_token = if (dev_token) |dt| try self.gpa.dupe(u8, dt) else try random_token_alloc(self.gpa, self.io);
        self.envoy_token = try random_token_alloc(self.gpa, self.io);
        try self.save_auth_locked(root_dir);
    }

    fn save_auth_locked(self: *const HubHome, root_dir: std.Io.Dir) !void {
        const af: AuthFile = .{
            .owner_token = self.owner_token,
            .envoy_token = self.envoy_token,
            .hub_secret_hex = self.hub_secret_hex,
            .devices = self.devices.items,
            .pairing_codes = self.pairing_codes.items,
        };
        const json = try std.json.Stringify.valueAlloc(self.gpa, af, .{ .whitespace = .indent_2 });
        defer self.gpa.free(json);
        var f = try root_dir.createFile(self.io, "auth.json.tmp", .{ .read = true, .truncate = true });
        defer f.close(self.io);
        if (comptime builtin.os.tag != .windows) {
            f.setPermissions(self.io, .fromMode(0o600)) catch {};
        }
        try f.writePositionalAll(self.io, json, 0);
        try f.sync(self.io);
        try std.Io.Dir.rename(root_dir, "auth.json.tmp", root_dir, "auth.json", self.io);
    }

    pub fn save_auth(self: *HubHome) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var root_dir = try std.Io.Dir.cwd().openDir(self.io, self.root_path, .{});
        defer root_dir.close(self.io);
        try self.save_auth_locked(root_dir);
    }

    pub fn authorize(self: *HubHome, arena: std.mem.Allocator, token: []const u8) ?Principal {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (const_time_eql(token, self.owner_token)) return .owner;
        if (const_time_eql(token, self.envoy_token)) return .envoy;
        for (self.devices.items) |*d| {
            if (const_time_eql(token, d.token)) {
                d.last_seen_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
                const id_dup = arena.dupe(u8, d.id) catch return null;
                return .{ .device = id_dup };
            }
        }
        if (self.sleeve_tokens.get(token)) |sid| {
            const sid_dup = arena.dupe(u8, sid) catch return null;
            return .{ .sleeve = sid_dup };
        }
        var matched_ext: ?ExtTokenEntry = null;
        var eit = self.extension_tokens.iterator();
        while (eit.next()) |e| {
            if (const_time_eql(token, e.key_ptr.*)) {
                matched_ext = e.value_ptr.*;
            }
        }
        if (matched_ext) |ext| {
            const name_dup = arena.dupe(u8, ext.name) catch return null;
            const scopes_dup = arena.alloc([]const u8, ext.scopes.len) catch return null;
            for (ext.scopes, 0..) |sc, i| {
                scopes_dup[i] = arena.dupe(u8, sc) catch return null;
            }
            return .{ .extension = .{ .name = name_dup, .scopes = scopes_dup } };
        }
        return null;
    }

    /// Mints an ephemeral in-memory extension callback token (never persisted to auth.json).
    pub fn mint_extension_token(
        self: *HubHome,
        arena: std.mem.Allocator,
        ext_name: []const u8,
        scopes: []const []const u8,
    ) ![]const u8 {
        tiger.assert(ext_name.len > 0);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const tok = try random_token_alloc(self.gpa, self.io);
        errdefer self.gpa.free(tok);
        const name_dup = try self.gpa.dupe(u8, ext_name);
        errdefer self.gpa.free(name_dup);
        const scopes_dup = try self.gpa.alloc([]u8, scopes.len);
        var init_n: usize = 0;
        errdefer {
            for (scopes_dup[0..init_n]) |s| self.gpa.free(s);
            self.gpa.free(scopes_dup);
        }
        for (scopes, 0..) |sc, i| {
            scopes_dup[i] = try self.gpa.dupe(u8, sc);
            init_n += 1;
        }
        const arena_tok = try arena.dupe(u8, tok);
        try self.extension_tokens.put(self.gpa, tok, .{ .name = name_dup, .scopes = scopes_dup });
        return arena_tok;
    }

    pub fn revoke_extension_token(self: *HubHome, token: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.extension_tokens.fetchRemove(token)) |kv| {
            self.gpa.free(kv.key);
            free_ext_token_entry(self.gpa, kv.value);
        }
    }

    pub fn ensure_sleeve_token(self: *HubHome, arena: std.mem.Allocator, sleeve_id: []const u8) ![]const u8 {
        tiger.assert(sleeve_id.len > 0);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var it = self.sleeve_tokens.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.value_ptr.*, sleeve_id)) {
                return arena.dupe(u8, e.key_ptr.*);
            }
        }
        const tok = try random_token_alloc(self.gpa, self.io);
        errdefer self.gpa.free(tok);
        const sid_dup = try self.gpa.dupe(u8, sleeve_id);
        errdefer self.gpa.free(sid_dup);
        try self.sleeve_tokens.put(self.gpa, tok, sid_dup);
        return arena.dupe(u8, tok);
    }

    pub fn revoke_sleeve_token(self: *HubHome, sleeve_id: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var found_key: ?[]const u8 = null;
        var it = self.sleeve_tokens.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.value_ptr.*, sleeve_id)) {
                found_key = e.key_ptr.*;
                break;
            }
        }
        if (found_key) |k| {
            if (self.sleeve_tokens.fetchRemove(k)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
        }
    }

    pub fn create_pairing(self: *HubHome, arena: std.mem.Allocator, name: []const u8, now_ms: i64) !schema.PairingCode {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const code = try random_short_code_alloc(self.gpa, self.io);
        errdefer self.gpa.free(code);
        const n_dup = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(n_dup);
        const exp = now_ms + 10 * 60_000;
        try self.pairing_codes.append(self.gpa, .{
            .name = n_dup,
            .code = code,
            .expires_at_ms = exp,
        });
        errdefer {
            const popped = self.pairing_codes.pop();
            if (popped) |p| {
                self.gpa.free(p.name);
                self.gpa.free(p.code);
            }
        }
        var root_dir = try std.Io.Dir.cwd().openDir(self.io, self.root_path, .{});
        defer root_dir.close(self.io);
        try self.save_auth_locked(root_dir);
        return .{
            .name = try arena.dupe(u8, n_dup),
            .code = try arena.dupe(u8, code),
            .expires_at_ms = .{ .ms = exp },
        };
    }

    pub fn claim_pairing(self: *HubHome, arena: std.mem.Allocator, code: []const u8, now_ms: i64) !?schema.PairedDevice {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var recent_fails: usize = 0;
        for (0..self.pairing_fail_len) |idx| {
            const ts = self.pairing_fails[idx];
            if (now_ms >= ts and now_ms - ts < 60_000) recent_fails += 1;
        }
        if (recent_fails >= self.pairing_fails.len) {
            return error.RateLimited;
        }

        var found_idx: ?usize = null;
        for (self.pairing_codes.items, 0..) |p, idx| {
            if (p.expires_at_ms >= now_ms and const_time_eql(p.code, code)) {
                found_idx = idx;
                break;
            }
        }
        const idx = found_idx orelse {
            self.pairing_fails[self.pairing_fail_head] = now_ms;
            self.pairing_fail_head = (self.pairing_fail_head + 1) % self.pairing_fails.len;
            if (self.pairing_fail_len < self.pairing_fails.len) self.pairing_fail_len += 1;
            return null;
        };
        const p = self.pairing_codes.orderedRemove(idx);
        defer {
            self.gpa.free(p.name);
            self.gpa.free(p.code);
        }

        const dev_id = try std.fmt.allocPrint(self.gpa, "dev-{d}-{d}", .{ now_ms, self.devices.items.len + 1 });
        errdefer self.gpa.free(dev_id);
        const dev_tok = try random_token_alloc(self.gpa, self.io);
        errdefer self.gpa.free(dev_tok);
        const dev_name = try self.gpa.dupe(u8, p.name);
        errdefer self.gpa.free(dev_name);

        try self.devices.append(self.gpa, .{
            .id = dev_id,
            .name = dev_name,
            .token = dev_tok,
            .created_at_ms = now_ms,
            .last_seen_ms = now_ms,
        });

        var root_dir = try std.Io.Dir.cwd().openDir(self.io, self.root_path, .{});
        defer root_dir.close(self.io);
        try self.save_auth_locked(root_dir);

        return .{
            .device = .{
                .id = try arena.dupe(u8, dev_id),
                .name = try arena.dupe(u8, dev_name),
                .created_at_ms = .{ .ms = now_ms },
                .last_seen_ms = .{ .ms = now_ms },
            },
            .token = try arena.dupe(u8, dev_tok),
        };
    }

    pub fn revoke_device(self: *HubHome, device_id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.devices.items, 0..) |d, i| {
            if (std.mem.eql(u8, d.id, device_id)) {
                const rem = self.devices.orderedRemove(i);
                self.gpa.free(rem.id);
                self.gpa.free(rem.name);
                self.gpa.free(rem.token);
                var root_dir = try std.Io.Dir.cwd().openDir(self.io, self.root_path, .{});
                defer root_dir.close(self.io);
                try self.save_auth_locked(root_dir);
                return true;
            }
        }
        return false;
    }

    pub fn list_devices(self: *HubHome, arena: std.mem.Allocator) ![]schema.Device {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var out = try arena.alloc(schema.Device, self.devices.items.len);
        for (self.devices.items, 0..) |d, i| {
            out[i] = .{
                .id = try arena.dupe(u8, d.id),
                .name = try arena.dupe(u8, d.name),
                .created_at_ms = .{ .ms = d.created_at_ms },
                .last_seen_ms = if (d.last_seen_ms) |m| .{ .ms = m } else null,
            };
        }
        return out;
    }

    pub const PruneRunReport = struct {
        removed_count: usize = 0,
        freed_bytes: u64 = 0,
        items: []const []const u8 = &.{},
    };

    pub fn cleanup_sleeve_run_dir(self: *const HubHome, sleeve_id: []const u8) void {
        if (!is_valid_run_subdir(sleeve_id)) return;
        var run_dir = std.Io.Dir.cwd().openDir(self.io, self.run_path, .{}) catch return;
        defer run_dir.close(self.io);
        run_dir.deleteTree(self.io, sleeve_id) catch {};
    }

    pub fn prune_stale_run_dirs(
        self: *const HubHome,
        arena: std.mem.Allocator,
        keep_ids: []const []const u8,
        dry_run: bool,
        can_remove_ctx: ?*anyopaque,
        can_remove_fn: ?*const fn (?*anyopaque, []const u8) bool,
    ) !PruneRunReport {
        var run_dir = std.Io.Dir.cwd().openDir(self.io, self.run_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer run_dir.close(self.io);

        var items: std.ArrayList([]const u8) = .empty;
        var freed_bytes: u64 = 0;

        var it = run_dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (!is_valid_run_subdir(entry.name)) continue;
            var keep = false;
            for (keep_ids) |id| {
                if (std.mem.eql(u8, entry.name, id)) {
                    keep = true;
                    break;
                }
            }
            if (keep) continue;
            if (can_remove_fn) |check| {
                if (!check(can_remove_ctx, entry.name)) continue;
            }
            const sz = dir_bytes(self.io, run_dir, entry.name, 0);
            if (!dry_run) {
                if (can_remove_fn) |check| {
                    if (!check(can_remove_ctx, entry.name)) continue;
                }
                try run_dir.deleteTree(self.io, entry.name);
            }
            try items.append(arena, try arena.dupe(u8, entry.name));
            freed_bytes += sz;
        }

        std.mem.sort([]const u8, items.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);

        return .{
            .removed_count = items.items.len,
            .freed_bytes = freed_bytes,
            .items = try items.toOwnedSlice(arena),
        };
    }

    /// Enforce bounded disk usage for `artifacts/` by pruning oldest job logs/directories when
    /// total size exceeds `config.max_artifacts_mb` (0 disables pruning).
    pub fn prune_artifacts(self: *const HubHome) void {
        if (self.config.max_artifacts_mb == 0) return;
        const cap_bytes: u64 = self.config.max_artifacts_mb * (1 << 20);
        var adir = std.Io.Dir.cwd().openDir(self.io, self.artifacts_path, .{ .iterate = true }) catch return;
        defer adir.close(self.io);

        const EntryInfo = struct {
            name: []const u8,
            is_dir: bool,
            size: u64,
            mtime_ns: i96,
        };
        var entries: std.ArrayList(EntryInfo) = .empty;
        defer {
            for (entries.items) |e| self.gpa.free(e.name);
            entries.deinit(self.gpa);
        }

        var total: u64 = 0;
        var it = adir.iterate();
        while (it.next(self.io) catch null) |entry| {
            const name_dup = self.gpa.dupe(u8, entry.name) catch continue;
            if (entry.kind == .directory) {
                const sz = dir_bytes(self.io, adir, entry.name, 0);
                const st = adir.statFile(self.io, entry.name, .{}) catch {
                    self.gpa.free(name_dup);
                    continue;
                };
                total += sz;
                entries.append(self.gpa, .{
                    .name = name_dup,
                    .is_dir = true,
                    .size = sz,
                    .mtime_ns = st.mtime.nanoseconds,
                }) catch self.gpa.free(name_dup);
            } else if (entry.kind == .file) {
                const st = adir.statFile(self.io, entry.name, .{}) catch {
                    self.gpa.free(name_dup);
                    continue;
                };
                total += st.size;
                entries.append(self.gpa, .{
                    .name = name_dup,
                    .is_dir = false,
                    .size = st.size,
                    .mtime_ns = st.mtime.nanoseconds,
                }) catch self.gpa.free(name_dup);
            } else {
                self.gpa.free(name_dup);
            }
        }
        if (total <= cap_bytes) return;

        std.mem.sort(EntryInfo, entries.items, {}, struct {
            fn less(_: void, a: EntryInfo, b: EntryInfo) bool {
                if (a.mtime_ns != b.mtime_ns) return a.mtime_ns < b.mtime_ns;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);

        for (entries.items) |e| {
            if (total <= cap_bytes) break;
            if (e.is_dir) {
                adir.deleteTree(self.io, e.name) catch continue;
            } else {
                adir.deleteFile(self.io, e.name) catch continue;
            }
            total -|= e.size;
        }
    }
};

fn is_valid_run_subdir(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name, 0..) |c, i| {
        if (c == 0 or c == '/' or c == '\\') return false;
        if (c == '.' and i + 1 < name.len and name[i + 1] == '.') return false;
    }
    return true;
}

fn dir_bytes(io: std.Io, parent: std.Io.Dir, sub: []const u8, depth: u8) u64 {
    if (depth > 4) return 0;
    var d = parent.openDir(io, sub, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var total: u64 = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            total += dir_bytes(io, d, entry.name, depth + 1);
        } else if (entry.kind == .file) {
            const st = d.statFile(io, entry.name, .{}) catch continue;
            total += st.size;
        }
    }
    return total;
}

fn load_or_create_config(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir) ConfigFile {
    const def: ConfigFile = .{
        .hub_name = gpa.dupe(u8, "protectorate") catch "",
        .listen_addr = gpa.dupe(u8, "127.0.0.1:7470") catch "",
        .fleet_listen = gpa.dupe(u8, "0.0.0.0:7475") catch "",
        .advertise_addrs = gpa.alloc([]const u8, 0) catch &.{},
        .no_sandbox = false,
        .update_repo = gpa.dupe(u8, "hotschmoe/protectorate") catch "",
        .update_channel = gpa.dupe(u8, "stable") catch "",
    };

    const raw = root_dir.readFileAlloc(io, "config.json", gpa, .limited(1 << 20)) catch return def;
    defer gpa.free(raw);
    var arena_st = std.heap.ArenaAllocator.init(gpa);
    defer arena_st.deinit();
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena_st.allocator(), raw, .{}) catch return def;
    const cf = std.json.parseFromValueLeaky(ConfigFile, arena_st.allocator(), val, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return def;

    const adv = gpa.alloc([]const u8, cf.advertise_addrs.len) catch return def;
    for (cf.advertise_addrs, 0..) |a, i| adv[i] = gpa.dupe(u8, a) catch "";
    const proxies = gpa.alloc([]const u8, cf.trusted_proxies.len) catch return def;
    for (cf.trusted_proxies, 0..) |tp, i| proxies[i] = gpa.dupe(u8, tp) catch "";
    const devs = gpa.alloc([]const u8, cf.sleeve_devices.len) catch return def;
    for (cf.sleeve_devices, 0..) |d, i| devs[i] = gpa.dupe(u8, d) catch "";
    const memory_overrides = clone_memory_overrides(gpa, cf.sleeve_memory_max_overrides) catch return def;
    const eff_channel = if (cf.release_channel != null and std.mem.eql(u8, cf.update_channel, "stable"))
        cf.release_channel.?
    else
        cf.update_channel;

    gpa.free(def.hub_name);
    gpa.free(def.listen_addr);
    gpa.free(def.fleet_listen);
    gpa.free(def.advertise_addrs);
    gpa.free(def.update_repo);
    gpa.free(def.update_channel);

    return .{
        .hub_name = gpa.dupe(u8, cf.hub_name) catch "",
        .listen_addr = gpa.dupe(u8, cf.listen_addr) catch "",
        .proxy_listen = if (cf.proxy_listen) |pl| (gpa.dupe(u8, pl) catch null) else null,
        .trusted_proxies = proxies,
        .fleet_listen = gpa.dupe(u8, cf.fleet_listen) catch "",
        .advertise_addrs = adv,
        .no_sandbox = cf.no_sandbox,
        .update_repo = gpa.dupe(u8, cf.update_repo) catch "",
        .update_channel = gpa.dupe(u8, eff_channel) catch "",
        .release_channel = if (cf.release_channel) |rc| (gpa.dupe(u8, rc) catch null) else null,
        .d9_spawn_limit = cf.d9_spawn_limit,
        .d9_approval_timeout_secs = cf.d9_approval_timeout_secs,
        .sleeve_devices = devs,
        .sleeve_memory_max = cf.sleeve_memory_max,
        .sleeve_memory_max_overrides = memory_overrides,
        .scopes = cf.scopes,
        .quota_local_provider = if (cf.quota_local_provider) |provider| (gpa.dupe(u8, provider) catch null) else null,
        .projects_dir = if (cf.projects_dir) |pd| (gpa.dupe(u8, pd) catch null) else null,
        .max_artifacts_mb = cf.max_artifacts_mb,
        .preview_port_min = cf.preview_port_min,
        .preview_port_max = cf.preview_port_max,
        .auto_start_envoy = cf.auto_start_envoy,
    };
}

fn clone_memory_overrides(gpa: std.mem.Allocator, source: std.json.ArrayHashMap(u64)) !std.json.ArrayHashMap(u64) {
    var result: std.json.ArrayHashMap(u64) = .{};
    errdefer {
        for (result.map.keys()) |name| gpa.free(name);
        result.deinit(gpa);
    }
    try result.map.ensureTotalCapacity(gpa, source.map.count());
    for (source.map.keys(), source.map.values()) |name, limit| {
        result.map.putAssumeCapacityNoClobber(try gpa.dupe(u8, name), limit);
    }
    return result;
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

pub fn random_token_alloc(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    var raw: [32]u8 = undefined;
    io.random(&raw);
    const hex = hex32(raw);
    return gpa.dupe(u8, &hex);
}

fn random_short_code_alloc(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    var out = try gpa.alloc(u8, 8);
    for (0..8) |i| {
        out[i] = alphabet[raw[i] % alphabet.len];
    }
    return out;
}

fn free_ext_token_entry(gpa: std.mem.Allocator, entry: ExtTokenEntry) void {
    gpa.free(entry.name);
    for (entry.scopes) |s| gpa.free(s);
    if (entry.scopes.len > 0) gpa.free(entry.scopes);
}

fn const_time_eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |ca, cb| diff |= ca ^ cb;
    return diff == 0;
}
