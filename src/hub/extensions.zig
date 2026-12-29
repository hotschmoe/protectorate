const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const child_process = @import("../child_process.zig");
const model = @import("../core/model.zig");
const ext_manifest = @import("../core/extension_manifest.zig");
const schema = @import("../api/schema.zig");
const s_spec = @import("../sandbox/spec.zig");
const s_exec = @import("../sandbox/exec.zig");
const home = @import("home.zig");

pub const max_concurrent_runs: usize = 8;

const max_tree_depth: u8 = 32;
const max_ext_entries: usize = 1024;
const max_registry_bytes: usize = 4 << 20;
const max_input_bytes: usize = 256 * 1024;
const max_json_depth: usize = 64;
const max_json_elements: usize = 16_384;
const max_stdout_bytes: usize = 1024 * 1024;
const max_stderr_bytes: usize = 64 * 1024;
const max_timeout_clamp_ms: u64 = std.math.maxInt(i64) / 2;
const post_exec_grace_ms: i64 = 2000;
const max_fence_budget_ms: i64 = 1500;
const max_preview_name_len: usize = 64;

const RegistryEntry = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8 = "",
    sha256: []const u8,
    generation: u64 = 0,
    timeout_ms: u64,
    memory_max_bytes: u64,
    allow_sleeves: bool = false,
    network: bool = false,
    scopes: []const []const u8 = &.{},
    ui_dir: ?[]const u8 = null,
    preview_name: ?[]const u8 = null,
    installed_at_ms: i64 = 0,
    installed_by: []const u8 = "owner",
};

const StoredEntry = struct {
    name: []u8,
    version: []u8,
    description: []u8,
    sha256: [64]u8,
    generation: u64,
    timeout_ms: u64,
    memory_max_bytes: u64,
    allow_sleeves: bool,
    network: bool,
    scopes: [][]u8,
    ui_dir: ?[]u8,
    preview_name: ?[]u8,
    installed_at_ms: i64,
    installed_by: []u8,

    fn clone_from_staged(
        gpa: std.mem.Allocator,
        staged: *const StagedInstall,
        installed_by: []const u8,
        preview_name: ?[]const u8,
        installed_at_ms: i64,
    ) !StoredEntry {
        const name_dup = try gpa.dupe(u8, staged.manifest.name);
        errdefer gpa.free(name_dup);
        const ver_dup = try gpa.dupe(u8, staged.manifest.version);
        errdefer gpa.free(ver_dup);
        const desc_dup = try gpa.dupe(u8, staged.manifest.description);
        errdefer gpa.free(desc_dup);
        const scopes_dup = try clone_scopes_gpa(gpa, staged.manifest.scopes);
        errdefer free_scopes_gpa(gpa, scopes_dup);
        const ui_dup = if (staged.manifest.ui_dir) |u| try gpa.dupe(u8, u) else null;
        errdefer if (ui_dup) |u| gpa.free(u);
        const prev_dup = if (preview_name) |p| try gpa.dupe(u8, p) else null;
        errdefer if (prev_dup) |p| gpa.free(p);
        const by_dup = try gpa.dupe(u8, installed_by);
        errdefer gpa.free(by_dup);
        return .{
            .name = name_dup,
            .version = ver_dup,
            .description = desc_dup,
            .sha256 = staged.sha256,
            .generation = 0,
            .timeout_ms = staged.manifest.timeout_ms,
            .memory_max_bytes = staged.manifest.memory_max_bytes,
            .allow_sleeves = staged.manifest.allow_sleeves,
            .network = staged.manifest.network,
            .scopes = scopes_dup,
            .ui_dir = ui_dup,
            .preview_name = prev_dup,
            .installed_at_ms = installed_at_ms,
            .installed_by = by_dup,
        };
    }

    fn from_registry(gpa: std.mem.Allocator, item: RegistryEntry) !StoredEntry {
        if (!ext_manifest.is_valid_name(item.name)) return error.InvalidName;
        if (!is_hex_sha256(item.sha256)) return error.InvalidDigest;
        try ext_manifest.validate_scopes(item.scopes, item.network);
        if (item.ui_dir) |u| {
            if (!ext_manifest.is_clean_rel_path(u)) return error.InvalidManifest;
        }
        var digest: [64]u8 = undefined;
        @memcpy(&digest, item.sha256);

        const name_dup = try gpa.dupe(u8, item.name);
        errdefer gpa.free(name_dup);
        const ver_dup = try gpa.dupe(u8, item.version);
        errdefer gpa.free(ver_dup);
        const desc_dup = try gpa.dupe(u8, item.description);
        errdefer gpa.free(desc_dup);
        const scopes_dup = try clone_scopes_gpa(gpa, item.scopes);
        errdefer free_scopes_gpa(gpa, scopes_dup);
        const ui_dup = if (item.ui_dir) |u| try gpa.dupe(u8, u) else null;
        errdefer if (ui_dup) |u| gpa.free(u);
        const prev_dup = if (item.preview_name) |p| try gpa.dupe(u8, p) else null;
        errdefer if (prev_dup) |p| gpa.free(p);
        const by_dup = try gpa.dupe(u8, item.installed_by);
        errdefer gpa.free(by_dup);

        return .{
            .name = name_dup,
            .version = ver_dup,
            .description = desc_dup,
            .sha256 = digest,
            .generation = item.generation,
            .timeout_ms = item.timeout_ms,
            .memory_max_bytes = item.memory_max_bytes,
            .allow_sleeves = item.allow_sleeves,
            .network = item.network,
            .scopes = scopes_dup,
            .ui_dir = ui_dup,
            .preview_name = prev_dup,
            .installed_at_ms = item.installed_at_ms,
            .installed_by = by_dup,
        };
    }

    fn free(self: *StoredEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.version);
        gpa.free(self.description);
        free_scopes_gpa(gpa, self.scopes);
        if (self.ui_dir) |u| gpa.free(u);
        if (self.preview_name) |p| gpa.free(p);
        gpa.free(self.installed_by);
    }

    fn to_schema(self: *const StoredEntry, arena: std.mem.Allocator) !schema.ExtensionInfo {
        return .{
            .name = try arena.dupe(u8, self.name),
            .version = try arena.dupe(u8, self.version),
            .description = try arena.dupe(u8, self.description),
            .sha256 = try arena.dupe(u8, &self.sha256),
            .timeout_ms = self.timeout_ms,
            .memory_max_bytes = self.memory_max_bytes,
            .allow_sleeves = self.allow_sleeves,
            .network = self.network,
            .scopes = try clone_scopes_arena(arena, self.scopes),
            .generation = self.generation,
            .ui_dir = if (self.ui_dir) |u| try arena.dupe(u8, u) else null,
            .preview_name = if (self.preview_name) |p| try arena.dupe(u8, p) else null,
            .installed_at_ms = .{ .ms = self.installed_at_ms },
            .installed_by = try arena.dupe(u8, self.installed_by),
        };
    }
};

const ExtSync = struct {
    active_runs: usize = 0,
    writer_active: bool = false,
    pending_writers: usize = 0,
};

const RunTarget = struct {
    sha256: [64]u8,
    generation: u64,
};

pub fn preview_name_for(arena: std.mem.Allocator, name: []const u8) ![]u8 {
    if (!ext_manifest.is_valid_name(name)) return error.InvalidName;
    if (name.len <= max_preview_name_len - 4) {
        return std.fmt.allocPrint(arena, "ext-{s}", .{name});
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    // "ext-" (4) + prefix (50) + "-" (1) + hash (8) = 63 bytes (<= 64).
    const prefix_len = @min(name.len, 50);
    return std.fmt.allocPrint(arena, "ext-{s}-{s}", .{ name[0..prefix_len], hex[0..8] });
}

pub const ExtSnapshot = struct {
    name: []u8,
    version: []u8,
    sha256: [64]u8,
    generation: u64,
    network: bool = false,
    scopes: []const []const u8 = &.{},
    preview_name: ?[]u8,
};

pub const CommitResult = struct {
    info: schema.ExtensionInfo,
    generation: u64,
    old_preview_name: ?[]const u8 = null,
};

pub const StagedInstall = struct {
    name: []u8,
    stage_dir: []u8,
    manifest: ext_manifest.Manifest,
    sha256: [64]u8,
    arena_state: std.heap.ArenaAllocator,
    committed: bool = false,
};

pub const RemoveResult = struct {
    found: bool,
    preview_name: ?[]const u8 = null,
};

pub const ExtensionManager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    extensions_dir: []u8,
    hub_root: []u8,
    host_home: ?[]u8,
    no_sandbox: bool,
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    total_active_ops: usize = 0,
    total_active_runs: usize = 0,
    next_generation: u64 = 1,
    ext_sync: std.StringHashMapUnmanaged(ExtSync) = .empty,
    entries: std.ArrayList(StoredEntry) = .empty,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        extensions_dir: []const u8,
        hub_root: []const u8,
        host_home: ?[]const u8,
        no_sandbox: bool,
    ) !ExtensionManager {
        tiger.assert(extensions_dir.len > 0);
        tiger.assert(hub_root.len > 0);
        try std.Io.Dir.cwd().createDirPath(io, extensions_dir);

        var init_arena = std.heap.ArenaAllocator.init(gpa);
        defer init_arena.deinit();
        const ia = init_arena.allocator();

        const ext_resolved = std.Io.Dir.cwd().realPathFileAlloc(io, extensions_dir, ia) catch extensions_dir;
        const ext_canon = try gpa.dupe(u8, ext_resolved);
        errdefer gpa.free(ext_canon);

        const hub_resolved = std.Io.Dir.cwd().realPathFileAlloc(io, hub_root, ia) catch hub_root;
        const hub_canon = try gpa.dupe(u8, hub_resolved);
        errdefer gpa.free(hub_canon);

        const home_opt: ?[]u8 = if (host_home) |hh| blk: {
            if (hh.len == 0) break :blk null;
            const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, hh, ia) catch hh;
            break :blk try gpa.dupe(u8, resolved);
        } else null;
        errdefer if (home_opt) |h| gpa.free(h);

        var mgr = ExtensionManager{
            .gpa = gpa,
            .io = io,
            .extensions_dir = ext_canon,
            .hub_root = hub_canon,
            .host_home = home_opt,
            .no_sandbox = no_sandbox,
        };
        const loaded_ok = mgr.load_registry();
        mgr.reconcile_disk_locked(loaded_ok);
        return mgr;
    }

    pub fn deinit(self: *ExtensionManager) void {
        self.mu.lockUncancelable(self.io);
        while (self.total_active_ops > 0) self.cond.waitUncancelable(self.io, &self.mu);
        tiger.assert(self.total_active_runs == 0);
        for (self.entries.items) |*e| e.free(self.gpa);
        self.entries.deinit(self.gpa);
        var it = self.ext_sync.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.ext_sync.deinit(self.gpa);
        self.mu.unlock(self.io);
        self.gpa.free(self.extensions_dir);
        self.gpa.free(self.hub_root);
        if (self.host_home) |h| self.gpa.free(h);
    }

    pub fn ext_dir_path(self: *const ExtensionManager, arena: std.mem.Allocator, name: []const u8) ![]u8 {
        if (!ext_manifest.is_valid_name(name)) return error.InvalidName;
        const mu = @constCast(&self.mu);
        mu.lockUncancelable(self.io);
        defer mu.unlock(self.io);
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                return alloc_active_dir_path(arena, self.extensions_dir, name, e.generation);
            }
        }
        return std.fs.path.join(arena, &.{ self.extensions_dir, name });
    }

    pub fn list(self: *ExtensionManager, arena: std.mem.Allocator) ![]schema.ExtensionInfo {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const out = try arena.alloc(schema.ExtensionInfo, self.entries.items.len);
        for (self.entries.items, 0..) |*e, i| {
            out[i] = try e.to_schema(arena);
        }
        return out;
    }

    pub fn get_info(self: *ExtensionManager, arena: std.mem.Allocator, name: []const u8) !?schema.ExtensionInfo {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                return try e.to_schema(arena);
            }
        }
        return null;
    }

    pub fn get_snapshot(self: *ExtensionManager, arena: std.mem.Allocator, name: []const u8) !?ExtSnapshot {
        if (!ext_manifest.is_valid_name(name)) return error.InvalidName;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                return .{
                    .name = try arena.dupe(u8, e.name),
                    .version = try arena.dupe(u8, e.version),
                    .sha256 = e.sha256,
                    .generation = e.generation,
                    .network = e.network,
                    .scopes = try clone_scopes_arena(arena, e.scopes),
                    .preview_name = if (e.preview_name) |p| try arena.dupe(u8, p) else null,
                };
            }
        }
        return null;
    }

    pub fn set_preview_name(self: *ExtensionManager, name: []const u8, preview_name: ?[]const u8) !void {
        return self.set_preview_name_inner(name, null, preview_name);
    }

    pub fn set_preview_name_checked(
        self: *ExtensionManager,
        name: []const u8,
        expected_generation: u64,
        preview_name: ?[]const u8,
    ) !void {
        return self.set_preview_name_inner(name, expected_generation, preview_name);
    }

    fn set_preview_name_inner(
        self: *ExtensionManager,
        name: []const u8,
        expected_generation: ?u64,
        preview_name: ?[]const u8,
    ) !void {
        if (!ext_manifest.is_valid_name(name)) return error.InvalidName;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (self.entries.items) |*e| {
            if (!std.mem.eql(u8, e.name, name)) continue;
            if (expected_generation) |exp_gen| {
                if (e.generation != exp_gen) return error.Conflict;
            }
            const new_prev: ?[]u8 = if (preview_name) |p| try self.gpa.dupe(u8, p) else null;
            var new_prev_owned = true;
            errdefer if (new_prev_owned) {
                if (new_prev) |p| self.gpa.free(p);
            };
            const old_prev = e.preview_name;
            e.preview_name = new_prev;
            self.save_registry_locked() catch |err| {
                e.preview_name = old_prev;
                return err;
            };
            new_prev_owned = false;
            if (old_prev) |p| self.gpa.free(p);
            return;
        }
        return if (expected_generation != null) error.Conflict else error.NotFound;
    }

    pub fn stage_and_hash(self: *ExtensionManager, name: []const u8, source_dir: []const u8) !StagedInstall {
        if (!ext_manifest.is_valid_name(name)) return error.InvalidName;
        if (source_dir.len == 0) return error.SourceDirNotFound;

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena_state.deinit();
        const a = arena_state.allocator();

        const real_source = std.Io.Dir.cwd().realPathFileAlloc(self.io, source_dir, a) catch return error.SourceDirNotFound;
        if (canon_path_within(real_source, self.extensions_dir) or canon_path_within(self.extensions_dir, real_source)) {
            return error.InvalidSourceDir;
        }

        var src_dir = std.Io.Dir.cwd().openDir(self.io, real_source, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return error.SourceDirNotFound;
        defer src_dir.close(self.io);

        var nonce: [8]u8 = undefined;
        self.io.random(&nonce);
        const nonce_hex = hex8(nonce);
        const stage_base = try std.fmt.allocPrint(a, ".stage-{s}-{s}", .{ name, &nonce_hex });
        const stage_dir_path = try std.fs.path.join(a, &.{ self.extensions_dir, stage_base });

        try std.Io.Dir.cwd().createDirPath(self.io, self.extensions_dir);
        var ext_root = try std.Io.Dir.cwd().openDir(self.io, self.extensions_dir, .{ .iterate = true });
        defer ext_root.close(self.io);

        try ext_root.createDir(self.io, stage_base, .default_dir);
        errdefer ext_root.deleteTree(self.io, stage_base) catch {};

        var stage_dir = try ext_root.openDir(self.io, stage_base, .{
            .iterate = true,
            .follow_symlinks = false,
        });
        defer stage_dir.close(self.io);

        var entry_count: usize = 0;
        var file_count: usize = 0;
        var total_bytes: u64 = 0;
        try copy_tree_strict(self.gpa, self.io, src_dir, stage_dir, &entry_count, &file_count, &total_bytes);
        try sync_dir(ext_root);

        const manifest_raw = try read_regular_file_limited(
            a,
            self.io,
            stage_dir,
            "manifest.json",
            ext_manifest.max_manifest_bytes,
        );
        const manifest = try ext_manifest.parse_and_validate(a, manifest_raw);
        if (!std.mem.eql(u8, manifest.name, name)) return error.ManifestNameMismatch;
        if (manifest.entry.len == 0) return error.InvalidManifest;

        const real_stage = try std.Io.Dir.cwd().realPathFileAlloc(self.io, stage_dir_path, a);

        const entry_abs = try std.fs.path.join(a, &.{ real_stage, manifest.entry[0] });
        const real_entry = std.Io.Dir.cwd().realPathFileAlloc(self.io, entry_abs, a) catch return error.EntryNotFound;
        if (!canon_path_within(real_entry, real_stage)) return error.InvalidManifest;
        const entry_st = std.Io.Dir.cwd().statFile(self.io, real_entry, .{ .follow_symlinks = false }) catch return error.EntryNotFound;
        if (entry_st.kind != .file) return error.InvalidManifest;
        if (comptime builtin.os.tag != .windows) {
            if ((entry_st.permissions.toMode() & 0o111) == 0) return error.EntryNotExecutable;
        }

        if (manifest.ui_dir) |ui_rel| {
            const ui_abs = try std.fs.path.join(a, &.{ real_stage, ui_rel });
            const real_ui = std.Io.Dir.cwd().realPathFileAlloc(self.io, ui_abs, a) catch return error.UiDirNotFound;
            if (!canon_path_within(real_ui, real_stage)) return error.InvalidManifest;
            const ui_st = std.Io.Dir.cwd().statFile(self.io, real_ui, .{ .follow_symlinks = false }) catch return error.UiDirNotFound;
            if (ui_st.kind != .directory) return error.InvalidManifest;
        }

        const digest = try compute_tree_sha256(self.gpa, self.io, real_stage);
        const name_dup = try a.dupe(u8, name);
        const stage_dup = try a.dupe(u8, stage_dir_path);

        return .{
            .name = name_dup,
            .stage_dir = stage_dup,
            .manifest = manifest,
            .sha256 = digest,
            .arena_state = arena_state,
            .committed = false,
        };
    }

    pub fn discard_staged(self: *ExtensionManager, staged: *StagedInstall) void {
        if (!staged.committed and staged.stage_dir.len > 0) {
            std.Io.Dir.cwd().deleteTree(self.io, staged.stage_dir) catch {};
        }
        staged.committed = true;
        staged.arena_state.deinit();
    }

    pub fn commit_staged(
        self: *ExtensionManager,
        arena: std.mem.Allocator,
        staged: *StagedInstall,
        installed_by: []const u8,
        preview_name: ?[]const u8,
    ) !CommitResult {
        tiger.assert(!staged.committed);
        if (!ext_manifest.is_valid_name(staged.name)) return error.InvalidName;
        if (!std.mem.eql(u8, staged.manifest.name, staged.name)) return error.ManifestNameMismatch;

        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        var new_entry = try StoredEntry.clone_from_staged(self.gpa, staged, installed_by, preview_name, now_ms);
        var new_entry_owned = true;
        errdefer if (new_entry_owned) new_entry.free(self.gpa);

        const stage_base = std.fs.path.basename(staged.stage_dir);

        self.mu.lockUncancelable(self.io);
        var mu_locked = true;
        defer if (mu_locked) self.mu.unlock(self.io);

        try self.acquire_writer_locked(staged.name);
        defer {
            if (!mu_locked) {
                self.mu.lockUncancelable(self.io);
                mu_locked = true;
            }
            self.release_writer_locked(staged.name);
        }

        if (self.next_generation == std.math.maxInt(u64)) return error.GenerationOverflow;
        const gen = self.next_generation;
        self.next_generation += 1;
        new_entry.generation = gen;

        // Release registry mutex while moving and syncing the immutable generation directory.
        self.mu.unlock(self.io);
        mu_locked = false;

        try self.move_stage_to_gen(staged.name, stage_base, gen);

        self.mu.lockUncancelable(self.io);
        mu_locked = true;

        var existing_idx: ?usize = null;
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, staged.name)) {
                existing_idx = i;
                break;
            }
        }

        const old_preview_dup: ?[]const u8 = if (existing_idx) |idx|
            if (self.entries.items[idx].preview_name) |p|
                arena.dupe(u8, p) catch |err| {
                    self.mu.unlock(self.io);
                    mu_locked = false;
                    self.move_gen_to_stage(staged.name, stage_base, gen);
                    return err;
                }
            else
                null
        else
            null;

        var replaced_old: ?StoredEntry = null;
        if (existing_idx) |idx| {
            replaced_old = self.entries.items[idx];
            self.entries.items[idx] = new_entry;
            new_entry_owned = false;
        } else {
            self.entries.append(self.gpa, new_entry) catch |err| {
                self.mu.unlock(self.io);
                mu_locked = false;
                self.move_gen_to_stage(staged.name, stage_base, gen);
                return err;
            };
            new_entry_owned = false;
        }

        self.save_registry_locked() catch |err| {
            if (existing_idx) |idx| {
                var reverted = self.entries.items[idx];
                self.entries.items[idx] = replaced_old.?;
                reverted.free(self.gpa);
            } else {
                var popped = self.entries.pop().?;
                popped.free(self.gpa);
            }
            self.mu.unlock(self.io);
            mu_locked = false;
            self.move_gen_to_stage(staged.name, stage_base, gen);
            return err;
        };

        // Keep prior generation directory on disk until restart reconciliation so active UI previews stay valid.
        staged.committed = true;
        if (replaced_old) |*old_e| old_e.free(self.gpa);

        const target_idx = existing_idx orelse (self.entries.items.len - 1);
        return .{
            .info = try self.entries.items[target_idx].to_schema(arena),
            .generation = gen,
            .old_preview_name = old_preview_dup,
        };
    }

    pub fn remove(self: *ExtensionManager, arena: std.mem.Allocator, name: []const u8) !RemoveResult {
        return self.remove_checked(arena, name, null, null);
    }

    pub fn remove_checked(
        self: *ExtensionManager,
        arena: std.mem.Allocator,
        name: []const u8,
        expected_sha256: ?[64]u8,
        expected_generation: ?u64,
    ) !RemoveResult {
        if (!ext_manifest.is_valid_name(name)) return error.InvalidName;

        self.mu.lockUncancelable(self.io);
        var mu_locked = true;
        defer if (mu_locked) self.mu.unlock(self.io);

        try self.acquire_writer_locked(name);
        defer {
            if (!mu_locked) {
                self.mu.lockUncancelable(self.io);
                mu_locked = true;
            }
            self.release_writer_locked(name);
        }

        var found_idx: ?usize = null;
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) {
                found_idx = i;
                break;
            }
        }
        const idx = found_idx orelse return .{ .found = false, .preview_name = null };
        if (expected_sha256) |exp_sha| {
            if (!std.crypto.timing_safe.eql([64]u8, self.entries.items[idx].sha256, exp_sha)) {
                return error.Conflict;
            }
        }
        if (expected_generation) |exp_gen| {
            if (self.entries.items[idx].generation != exp_gen) {
                return error.Conflict;
            }
        }

        const prev_preview: ?[]const u8 = if (self.entries.items[idx].preview_name) |p|
            try arena.dupe(u8, p)
        else
            null;

        var removed = self.entries.orderedRemove(idx);
        self.save_registry_locked() catch |err| {
            self.entries.insertAssumeCapacity(idx, removed);
            return err;
        };
        removed.free(self.gpa);

        self.mu.unlock(self.io);
        mu_locked = false;

        if (std.Io.Dir.cwd().openDir(self.io, self.extensions_dir, .{ .iterate = true })) |dir_val| {
            var ext_root = dir_val;
            defer ext_root.close(self.io);
            ext_root.deleteTree(self.io, name) catch |err| {
                std.log.warn("extensions remove '{s}' deleteTree failed: {s}", .{ name, @errorName(err) });
            };
            sync_dir(ext_root) catch |err| {
                std.log.warn("extensions remove '{s}' sync_dir failed: {s}", .{ name, @errorName(err) });
            };
        } else |err| {
            std.log.warn("extensions remove '{s}' openDir failed: {s}", .{ name, @errorName(err) });
        }

        return .{ .found = true, .preview_name = prev_preview };
    }

    pub fn run(
        self: *ExtensionManager,
        arena: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        name: []const u8,
        input_opt: ?schema.JsonValue,
        caller_is_sleeve: bool,
        hub_url: ?[]const u8,
        hub_home: ?*home.HubHome,
    ) !schema.RunExtensionResult {
        if (!ext_manifest.is_valid_name(name)) return error.InvalidName;

        const target = try self.acquire_run(name, caller_is_sleeve);
        defer self.release_run(name);

        const ext_dir_joined = try alloc_active_dir_path(arena, self.extensions_dir, name, target.generation);
        const dir_st = std.Io.Dir.cwd().statFile(self.io, ext_dir_joined, .{ .follow_symlinks = false }) catch return error.NotFound;
        if (dir_st.kind != .directory) return error.InvalidManifest;
        const real_ext_dir = std.Io.Dir.cwd().realPathFileAlloc(self.io, ext_dir_joined, arena) catch return error.NotFound;
        if (!canon_path_within(real_ext_dir, self.extensions_dir)) return error.InvalidManifest;

        const actual_sha256 = try compute_tree_sha256(self.gpa, self.io, real_ext_dir);
        if (!std.crypto.timing_safe.eql([64]u8, actual_sha256, target.sha256)) {
            return error.DigestMismatch;
        }

        var ext_dir = try std.Io.Dir.cwd().openDir(self.io, real_ext_dir, .{ .follow_symlinks = false });
        defer ext_dir.close(self.io);
        const manifest_raw = try read_regular_file_limited(
            arena,
            self.io,
            ext_dir,
            "manifest.json",
            ext_manifest.max_manifest_bytes,
        );
        const manifest = try ext_manifest.parse_and_validate(arena, manifest_raw);
        if (!std.mem.eql(u8, manifest.name, name) or manifest.entry.len == 0) return error.InvalidManifest;

        const entry_abs = try std.fs.path.join(arena, &.{ real_ext_dir, manifest.entry[0] });
        const real_entry = std.Io.Dir.cwd().realPathFileAlloc(self.io, entry_abs, arena) catch return error.InvalidManifest;
        if (!canon_path_within(real_entry, real_ext_dir)) return error.InvalidManifest;
        const entry_st = std.Io.Dir.cwd().statFile(self.io, real_entry, .{ .follow_symlinks = false }) catch return error.InvalidManifest;
        if (entry_st.kind != .file) return error.InvalidManifest;
        if (comptime builtin.os.tag != .windows) {
            if ((entry_st.permissions.toMode() & 0o111) == 0) return error.EntryNotExecutable;
        }

        const inner_argv = try arena.alloc([]const u8, manifest.entry.len);
        inner_argv[0] = real_entry;
        for (manifest.entry[1..], 1..) |arg, idx| inner_argv[idx] = arg;

        const input_json: []const u8 = if (input_opt) |inp| blk: {
            validate_json_value(self.gpa, inp.val) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooDeep, error.TooManyElements => return error.InputTooLarge,
            };
            const input_buf = try arena.alloc(u8, max_input_bytes);
            var fw = std.Io.Writer.fixed(input_buf);
            std.json.Stringify.value(inp.val, .{}, &fw) catch return error.InputTooLarge;
            break :blk fw.buffered();
        } else "{}";
        if (std.mem.findScalar(u8, input_json, '\n') != null) return error.InvalidInput;
        const stdin_payload = try std.fmt.allocPrint(arena, "{s}\n", .{input_json});

        const use_bwrap = (comptime builtin.os.tag == .linux) and !self.no_sandbox;

        var clean_env = std.process.Environ.Map.init(arena);
        var env_set: std.ArrayList(s_spec.EnvVar) = .empty;
        for ([_][]const u8{ "PATH", "LANG", "LC_ALL", "TZ" }) |k| {
            if (env.get(k)) |v| {
                try clean_env.put(k, v);
                try env_set.append(arena, .{ .key = k, .value = v });
            }
        }
        if (use_bwrap) {
            try clean_env.put("TMPDIR", "/tmp");
            try env_set.append(arena, .{ .key = "TMPDIR", .value = "/tmp" });
        } else if (env.get("TMPDIR")) |td| {
            try clean_env.put("TMPDIR", td);
            try env_set.append(arena, .{ .key = "TMPDIR", .value = td });
        } else if (comptime builtin.os.tag != .windows) {
            try clean_env.put("TMPDIR", "/tmp");
            try env_set.append(arena, .{ .key = "TMPDIR", .value = "/tmp" });
        }
        const ext_vars = [_]s_spec.EnvVar{
            .{ .key = "PROTECTORATE_EXT_NAME", .value = name },
            .{ .key = "PROTECTORATE_EXT_VERSION", .value = manifest.version },
            .{ .key = "PROTECTORATE_EXT_DIR", .value = real_ext_dir },
        };
        for (ext_vars) |ev| {
            try clean_env.put(ev.key, ev.value);
            try env_set.append(arena, ev);
        }

        // Only mint and inject callback credentials when scopes are explicitly declared.
        var minted_tok: ?[]const u8 = null;
        defer if (minted_tok) |tok| {
            if (hub_home) |hh| hh.revoke_extension_token(tok);
        };
        if (manifest.scopes.len > 0) {
            const hh = hub_home orelse return error.CallbackUnavailable;
            const url = hub_url orelse return error.CallbackUnavailable;
            if (url.len == 0) return error.CallbackUnavailable;
            tiger.assert(manifest.network);
            const tok = try hh.mint_extension_token(arena, manifest.name, manifest.scopes);
            minted_tok = tok;
            const cb_vars = [_]s_spec.EnvVar{
                .{ .key = "PROTECTORATE_TOKEN", .value = tok },
                .{ .key = "PROTECTORATE_HUB", .value = url },
                .{ .key = "PROTECTORATE_URL", .value = url },
            };
            for (cb_vars) |ev| {
                try clean_env.put(ev.key, ev.value);
                try env_set.append(arena, ev);
            }
        }

        var spawn_argv: []const []const u8 = inner_argv;
        if (comptime builtin.os.tag == .linux) {
            if (!self.no_sandbox) {
                if (!s_exec.probe_bwrap(self.gpa, self.io)) {
                    return error.SandboxUnavailable;
                }
                var masks: std.ArrayList(s_spec.Mount) = .empty;
                if (self.host_home) |hh| {
                    if (s_spec.is_clean_abs(hh)) {
                        const def_masks = try s_spec.default_masks(arena, hh);
                        for (def_masks) |m| {
                            if (path_exists_no_follow(self.io, m.path)) {
                                try masks.append(arena, m);
                            }
                        }
                    }
                }
                if (s_spec.is_clean_abs(self.hub_root) and path_exists_no_follow(self.io, self.hub_root)) {
                    try masks.append(arena, .{ .path = self.hub_root, .kind = .mask_dir });
                }
                const spec: s_spec.SandboxSpec = .{
                    .workspace = real_ext_dir,
                    .readonly = true,
                    .unshare_net = !manifest.network,
                    .masks = masks.items,
                    .env_set = env_set.items,
                    .memory_max_bytes = manifest.memory_max_bytes,
                };
                spawn_argv = try s_spec.build_bwrap_argv(arena, spec, inner_argv);
            }
        }

        const outcome = try exec_extension_child(
            self.gpa,
            self.io,
            name,
            real_ext_dir,
            spawn_argv,
            &clean_env,
            stdin_payload,
            manifest.timeout_ms,
            manifest.memory_max_bytes,
        );
        defer self.gpa.free(outcome.stdout_bytes);
        defer self.gpa.free(outcome.stderr_bytes);

        // Parse first non-empty LF-delimited stdout line as JSON (never U+2028/U+2029).
        var parsed_output: ?schema.JsonValue = null;
        var lines = std.mem.splitScalar(u8, outcome.stdout_bytes, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (line[0] == '{' or line[0] == '[') {
                try scan_json_depth(line, max_json_depth);
            }
            if (std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{})) |val| {
                validate_json_value(self.gpa, val) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooDeep, error.TooManyElements => return error.InvalidOutput,
                };
                parsed_output = .{ .val = val };
            } else |_| {}
            break;
        }

        const trimmed_stdout = std.mem.trimEnd(u8, outcome.stdout_bytes, "\r\n");
        const raw_stdout = try normalize_utf8_alloc(arena, trimmed_stdout, max_stdout_bytes);
        const stderr_out = try normalize_utf8_alloc(arena, outcome.stderr_bytes, max_stderr_bytes);

        return .{
            .ok = !outcome.timed_out and outcome.exit_code == 0,
            .exit_code = outcome.exit_code,
            .timed_out = outcome.timed_out,
            .duration_ms = outcome.duration_ms,
            .output = parsed_output,
            .raw_stdout = raw_stdout,
            .stderr = stderr_out,
        };
    }

    fn acquire_run(self: *ExtensionManager, name: []const u8, caller_is_sleeve: bool) !RunTarget {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        if (self.total_active_runs >= max_concurrent_runs) return error.TooManyConcurrentRuns;

        while (true) {
            if (self.ext_sync.get(name)) |st| {
                if (st.writer_active or st.pending_writers > 0) {
                    self.cond.waitUncancelable(self.io, &self.mu);
                    continue;
                }
            }
            break;
        }

        if (self.total_active_runs >= max_concurrent_runs) return error.TooManyConcurrentRuns;

        var found: ?*const StoredEntry = null;
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                found = e;
                break;
            }
        }
        const entry = found orelse return error.NotFound;
        if (caller_is_sleeve and !entry.allow_sleeves) return error.Forbidden;

        const st = try self.get_or_create_sync_locked(name);
        st.active_runs += 1;
        self.total_active_runs += 1;
        self.total_active_ops += 1;
        return .{ .sha256 = entry.sha256, .generation = entry.generation };
    }

    fn release_run(self: *ExtensionManager, name: []const u8) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const st = self.ext_sync.getPtr(name) orelse unreachable;
        tiger.assert(st.active_runs > 0);
        tiger.assert(self.total_active_runs > 0);
        tiger.assert(self.total_active_ops > 0);
        st.active_runs -= 1;
        self.total_active_runs -= 1;
        self.total_active_ops -= 1;
        self.gc_sync_locked(name);
        self.cond.broadcast(self.io);
    }

    fn acquire_writer_locked(self: *ExtensionManager, name: []const u8) !void {
        const initial = try self.get_or_create_sync_locked(name);
        initial.pending_writers += 1;
        self.total_active_ops += 1;
        while (true) {
            const st = self.ext_sync.getPtr(name) orelse unreachable;
            if (!st.writer_active and st.active_runs == 0) {
                tiger.assert(st.pending_writers > 0);
                st.pending_writers -= 1;
                st.writer_active = true;
                return;
            }
            self.cond.waitUncancelable(self.io, &self.mu);
        }
    }

    fn release_writer_locked(self: *ExtensionManager, name: []const u8) void {
        const st = self.ext_sync.getPtr(name) orelse unreachable;
        tiger.assert(st.writer_active);
        tiger.assert(self.total_active_ops > 0);
        st.writer_active = false;
        self.total_active_ops -= 1;
        self.gc_sync_locked(name);
        self.cond.broadcast(self.io);
    }

    fn get_or_create_sync_locked(self: *ExtensionManager, name: []const u8) !*ExtSync {
        if (self.ext_sync.getPtr(name)) |ptr| return ptr;
        const key_dup = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(key_dup);
        try self.ext_sync.put(self.gpa, key_dup, .{});
        return self.ext_sync.getPtr(name).?;
    }

    fn gc_sync_locked(self: *ExtensionManager, name: []const u8) void {
        const st = self.ext_sync.getPtr(name) orelse return;
        if (st.active_runs == 0 and !st.writer_active and st.pending_writers == 0) {
            if (self.ext_sync.fetchRemove(name)) |kv| {
                self.gpa.free(kv.key);
            }
        }
    }

    fn move_stage_to_gen(self: *ExtensionManager, name: []const u8, stage_base: []const u8, gen: u64) !void {
        var ext_root = try std.Io.Dir.cwd().openDir(self.io, self.extensions_dir, .{ .iterate = true });
        defer ext_root.close(self.io);

        ext_root.createDir(self.io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        var name_dir = try ext_root.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false });
        defer name_dir.close(self.io);

        var gen_buf: [32]u8 = undefined;
        const gen_base = try std.fmt.bufPrint(&gen_buf, "g-{d}", .{gen});
        try std.Io.Dir.rename(ext_root, stage_base, name_dir, gen_base, self.io);
        errdefer {
            std.Io.Dir.rename(name_dir, gen_base, ext_root, stage_base, self.io) catch {};
        }
        try sync_dir(name_dir);
        try sync_dir(ext_root);
    }

    fn move_gen_to_stage(self: *ExtensionManager, name: []const u8, stage_base: []const u8, gen: u64) void {
        var ext_root = std.Io.Dir.cwd().openDir(self.io, self.extensions_dir, .{ .iterate = true }) catch |err| {
            std.log.warn("extensions rollback openDir failed for '{s}': {s}", .{ name, @errorName(err) });
            return;
        };
        defer ext_root.close(self.io);
        var name_dir = ext_root.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            std.log.warn("extensions rollback openDir failed for '{s}': {s}", .{ name, @errorName(err) });
            return;
        };
        defer name_dir.close(self.io);
        var gen_buf: [32]u8 = undefined;
        const gen_base = std.fmt.bufPrint(&gen_buf, "g-{d}", .{gen}) catch return;
        std.Io.Dir.rename(name_dir, gen_base, ext_root, stage_base, self.io) catch |err| {
            std.log.warn("extensions rollback rename failed for '{s}' {s}: {s}", .{ name, gen_base, @errorName(err) });
            return;
        };
        sync_dir(name_dir) catch |err| {
            std.log.warn("extensions rollback sync_dir failed for '{s}': {s}", .{ name, @errorName(err) });
        };
        sync_dir(ext_root) catch |err| {
            std.log.warn("extensions rollback sync_dir failed for root: {s}", .{@errorName(err)});
        };
    }

    fn save_registry_locked(self: *ExtensionManager) !void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        const list_out = try a.alloc(RegistryEntry, self.entries.items.len);
        for (self.entries.items, 0..) |*e, i| {
            list_out[i] = .{
                .name = e.name,
                .version = e.version,
                .description = e.description,
                .sha256 = &e.sha256,
                .generation = e.generation,
                .timeout_ms = e.timeout_ms,
                .memory_max_bytes = e.memory_max_bytes,
                .allow_sleeves = e.allow_sleeves,
                .network = e.network,
                .scopes = try clone_scopes_arena(a, e.scopes),
                .ui_dir = e.ui_dir,
                .preview_name = e.preview_name,
                .installed_at_ms = e.installed_at_ms,
                .installed_by = e.installed_by,
            };
        }

        const bytes = try std.json.Stringify.valueAlloc(a, list_out, .{ .whitespace = .indent_2 });
        if (bytes.len > max_registry_bytes) return error.RegistryTooLarge;
        try write_file_atomic(self.io, self.extensions_dir, "registry.json.tmp", "registry.json", bytes);
    }

    fn load_registry(self: *ExtensionManager) bool {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();
        const p = std.fs.path.join(a, &.{ self.extensions_dir, "registry.json" }) catch return false;
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, p, a, .limited(max_registry_bytes)) catch |err| switch (err) {
            error.FileNotFound => return true,
            error.StreamTooLong => {
                std.log.warn("extensions registry.json exceeds {d} bytes; ignoring", .{max_registry_bytes});
                return false;
            },
            else => {
                std.log.warn("extensions registry.json unreadable: {s}", .{@errorName(err)});
                return false;
            },
        };
        const parsed = std.json.parseFromSliceLeaky([]RegistryEntry, a, raw, .{ .ignore_unknown_fields = true }) catch |err| {
            std.log.warn("extensions registry.json corrupt: {s}", .{@errorName(err)});
            return false;
        };
        for (parsed) |item| {
            var stored = StoredEntry.from_registry(self.gpa, item) catch |err| {
                std.log.warn("extensions entry '{s}' skipped: {s}", .{ item.name, @errorName(err) });
                continue;
            };
            var duplicate = false;
            for (self.entries.items) |existing| {
                if (std.mem.eql(u8, existing.name, stored.name)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) {
                std.log.warn("extensions duplicate registry entry '{s}' skipped", .{stored.name});
                stored.free(self.gpa);
                continue;
            }
            if (stored.generation >= self.next_generation) {
                self.next_generation = stored.generation +| 1;
            }
            self.entries.append(self.gpa, stored) catch {
                stored.free(self.gpa);
                return false;
            };
        }
        return true;
    }

    fn reconcile_disk_locked(self: *ExtensionManager, registry_loaded_ok: bool) void {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const a = arena_st.allocator();

        var registry_dirty = false;
        if (registry_loaded_ok) {
            var idx: usize = 0;
            while (idx < self.entries.items.len) {
                const e = self.entries.items[idx];
                const active_path = alloc_active_dir_path(a, self.extensions_dir, e.name, e.generation) catch {
                    idx += 1;
                    continue;
                };
                const st = std.Io.Dir.cwd().statFile(self.io, active_path, .{ .follow_symlinks = false }) catch |err| {
                    std.log.warn("extensions entry '{s}' gen {d} missing ({s}); dropping", .{ e.name, e.generation, @errorName(err) });
                    var dropped = self.entries.orderedRemove(idx);
                    dropped.free(self.gpa);
                    registry_dirty = true;
                    continue;
                };
                if (st.kind != .directory) {
                    std.log.warn("extensions entry '{s}' gen {d} is not a directory; dropping", .{ e.name, e.generation });
                    var dropped = self.entries.orderedRemove(idx);
                    dropped.free(self.gpa);
                    registry_dirty = true;
                    continue;
                }
                idx += 1;
            }
        }

        var ext_root = std.Io.Dir.cwd().openDir(self.io, self.extensions_dir, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| {
            std.log.warn("extensions reconcile openDir failed: {s}", .{@errorName(err)});
            return;
        };
        defer ext_root.close(self.io);

        var deleted_any = false;
        var it = ext_root.iterate();
        while (it.next(self.io) catch null) |child| {
            if (std.mem.eql(u8, child.name, "registry.json.tmp")) {
                ext_root.deleteFile(self.io, child.name) catch |err| {
                    std.log.warn("extensions cleanup failed for '{s}': {s}", .{ child.name, @errorName(err) });
                };
                deleted_any = true;
                continue;
            }
            if (std.mem.startsWith(u8, child.name, ".stage-") or
                std.mem.startsWith(u8, child.name, ".old-"))
            {
                ext_root.deleteTree(self.io, child.name) catch |err| {
                    std.log.warn("extensions cleanup failed for '{s}': {s}", .{ child.name, @errorName(err) });
                };
                deleted_any = true;
                continue;
            }
            if (std.mem.eql(u8, child.name, "registry.json")) continue;
            if (!registry_loaded_ok) continue;

            const st = ext_root.statFile(self.io, child.name, .{ .follow_symlinks = false }) catch continue;
            if (st.kind != .directory) continue;
            if (!ext_manifest.is_valid_name(child.name)) continue;

            var active_gen: ?u64 = null;
            for (self.entries.items) |e| {
                if (std.mem.eql(u8, e.name, child.name)) {
                    active_gen = e.generation;
                    break;
                }
            }
            if (active_gen == null) {
                std.log.warn("extensions removing orphaned dir '{s}'", .{child.name});
                ext_root.deleteTree(self.io, child.name) catch |err| {
                    std.log.warn("extensions orphan cleanup failed for '{s}': {s}", .{ child.name, @errorName(err) });
                };
                deleted_any = true;
                continue;
            }
            self.reconcile_ext_subdir(ext_root, child.name, active_gen.?);
        }

        if (deleted_any) {
            sync_dir(ext_root) catch |err| {
                std.log.warn("extensions reconcile sync_dir failed: {s}", .{@errorName(err)});
            };
        }
        if (registry_dirty and registry_loaded_ok) {
            self.save_registry_locked() catch |err| {
                std.log.warn("extensions reconcile failed to persist cleaned registry: {s}", .{@errorName(err)});
            };
        }
    }

    fn reconcile_ext_subdir(self: *ExtensionManager, ext_root: std.Io.Dir, name: []const u8, active_gen: u64) void {
        var name_dir = ext_root.openDir(self.io, name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return;
        defer name_dir.close(self.io);

        var deleted_any = false;
        var it = name_dir.iterate();
        while (it.next(self.io) catch null) |sub| {
            if (std.mem.startsWith(u8, sub.name, ".stage-") or std.mem.startsWith(u8, sub.name, ".old-")) {
                name_dir.deleteTree(self.io, sub.name) catch |err| {
                    std.log.warn("extensions temp cleanup failed for '{s}/{s}': {s}", .{ name, sub.name, @errorName(err) });
                };
                deleted_any = true;
                continue;
            }
            if (std.mem.startsWith(u8, sub.name, "g-")) {
                const g = std.fmt.parseInt(u64, sub.name[2..], 10) catch continue;
                if (g >= self.next_generation) self.next_generation = g +| 1;
                if (active_gen > 0 and g != active_gen) {
                    name_dir.deleteTree(self.io, sub.name) catch |err| {
                        std.log.warn("extensions stale gen cleanup failed for '{s}/{s}': {s}", .{ name, sub.name, @errorName(err) });
                    };
                    deleted_any = true;
                }
            }
        }
        if (deleted_any) {
            sync_dir(name_dir) catch |err| {
                std.log.warn("extensions reconcile subdir sync_dir failed for '{s}': {s}", .{ name, @errorName(err) });
            };
        }
    }
};

const ExecOutcome = struct {
    exit_code: i32,
    timed_out: bool,
    duration_ms: u64,
    stdout_bytes: []u8,
    stderr_bytes: []u8,
};

fn exec_extension_child(
    gpa: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    cwd_path: []const u8,
    spawn_argv: []const []const u8,
    clean_env: *const std.process.Environ.Map,
    stdin_payload: []const u8,
    timeout_ms: u64,
    memory_max_bytes: u64,
) !ExecOutcome {
    var tag_buf: [128]u8 = undefined;
    const tag = std.fmt.bufPrint(&tag_buf, "ext-{s}", .{name}) catch "ext";
    var guard = s_exec.ProcessGuard.init_fenced(gpa, io, tag, memory_max_bytes);
    defer guard.deinit();

    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    const clamped_timeout: i64 = @intCast(@min(timeout_ms, max_timeout_clamp_ms));
    const exec_deadline_ms = t0 + clamped_timeout;
    const hard_deadline_ms = exec_deadline_ms + post_exec_grace_ms;

    var child = try std.process.spawn(io, .{
        .argv = spawn_argv,
        .cwd = .{ .path = cwd_path },
        .environ_map = clean_env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (builtin.os.tag == .windows) null else 0,
        .create_no_window = true,
    });
    guard.attach_with_io(io, child.id);

    // Track pipe handle ownership independently so each fd closes at most once.
    var stdin_file: ?std.Io.File = child.stdin;
    child.stdin = null;
    var stdout_file: ?std.Io.File = child.stdout;
    child.stdout = null;
    var stderr_file: ?std.Io.File = child.stderr;
    child.stderr = null;
    defer {
        if (stdin_file) |f| f.close(io);
        if (stdout_file) |f| f.close(io);
        if (stderr_file) |f| f.close(io);
    }

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(gpa);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(gpa);

    var stdout_overflow = std.atomic.Value(bool).init(false);
    var pipe_stop = std.atomic.Value(bool).init(false);
    var stdin_stop = std.atomic.Value(bool).init(false);

    var stdin_thread: ?std.Thread = null;
    var stdout_thread: ?std.Thread = null;
    var stderr_thread: ?std.Thread = null;
    var child_reaped = false;
    var cleanup_fenced = false;
    defer {
        pipe_stop.store(true, .release);
        stdin_stop.store(true, .release);
        if (!child_reaped and !cleanup_fenced) {
            const budget: i64 = @max(@as(i64, 100), @min(max_fence_budget_ms, hard_deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds()));
            const fenced = guard.fence_and_confirm(io, budget);
            if (!fenced) {
                std.log.warn("extension '{s}' cleanup fence failed within {d}ms", .{ name, budget });
            }
            if (fenced or child_has_exited(child.id)) {
                _ = child.wait(io) catch {};
                child_reaped = true;
            }
        }
        if (stdin_thread) |t| t.join();
        if (stdout_thread) |t| t.join();
        if (stderr_thread) |t| t.join();
    }

    if (comptime builtin.os.tag != .windows) {
        if (stdin_file) |*f| try set_nonblocking(f);
        if (stdout_file) |*f| try set_nonblocking(f);
        if (stderr_file) |*f| try set_nonblocking(f);
    }

    var stdin_ctx = StdinCtx{
        .io = io,
        .file = stdin_file.?,
        .payload = stdin_payload,
        .stop = &stdin_stop,
        .deadline_ms = hard_deadline_ms,
    };
    var stdout_ctx = PipeReadCtx{
        .gpa = gpa,
        .io = io,
        .file = stdout_file.?,
        .out = &stdout_buf,
        .cap = max_stdout_bytes,
        .overflow = &stdout_overflow,
        .stop = &pipe_stop,
        .deadline_ms = hard_deadline_ms,
    };
    var stderr_ctx = PipeReadCtx{
        .gpa = gpa,
        .io = io,
        .file = stderr_file.?,
        .out = &stderr_buf,
        .cap = max_stderr_bytes,
        .overflow = null,
        .stop = &pipe_stop,
        .deadline_ms = hard_deadline_ms,
    };

    const st_t = try std.Thread.spawn(.{}, write_stdin_thread, .{&stdin_ctx});
    stdin_file = null;
    stdin_thread = st_t;

    const so_t = try std.Thread.spawn(.{}, read_pipe_thread, .{&stdout_ctx});
    stdout_file = null;
    stdout_thread = so_t;

    const se_t = try std.Thread.spawn(.{}, read_pipe_thread, .{&stderr_ctx});
    stderr_file = null;
    stderr_thread = se_t;

    var timed_out = false;
    var overflowed = false;
    while (true) {
        if (stdout_overflow.load(.acquire)) {
            overflowed = true;
            break;
        }
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= exec_deadline_ms) {
            timed_out = true;
            break;
        }
        if (child_has_exited(child.id)) break;
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }

    if (overflowed) {
        pipe_stop.store(true, .release);
    }
    stdin_stop.store(true, .release);

    const fence_now = std.Io.Clock.awake.now(io).toMilliseconds();
    const fence_budget: i64 = @max(@as(i64, 100), @min(max_fence_budget_ms, hard_deadline_ms - fence_now));
    const fenced = guard.fence_and_confirm(io, fence_budget);
    cleanup_fenced = true;
    if (!fenced) {
        std.log.warn("extension '{s}' fence did not confirm exit within {d}ms", .{ name, fence_budget });
        while (!child_has_exited(child.id)) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= hard_deadline_ms) {
                pipe_stop.store(true, .release);
                return error.FenceFailed;
            }
            io.sleep(.fromMilliseconds(20), .awake) catch break;
        }
        if (!child_has_exited(child.id)) {
            pipe_stop.store(true, .release);
            return error.FenceFailed;
        }
    }

    const term = try child.wait(io);
    child_reaped = true;
    const duration_ms: u64 = @intCast(@max(@as(i64, 0), std.Io.Clock.awake.now(io).toMilliseconds() - t0));

    stdin_thread.?.join();
    stdin_thread = null;
    stdout_thread.?.join();
    stdout_thread = null;
    stderr_thread.?.join();
    stderr_thread = null;

    if (overflowed or stdout_overflow.load(.acquire)) {
        return error.OutputTooLarge;
    }

    const exit_code: i32 = switch (term) {
        .exited => |c| @intCast(c),
        .signal => |sig| if (comptime builtin.os.tag == .windows)
            -1
        else
            -@as(i32, @intCast(@backingInt(sig))),
        else => -1,
    };

    const stdout_bytes = try stdout_buf.toOwnedSlice(gpa);
    errdefer gpa.free(stdout_bytes);
    const stderr_bytes = try stderr_buf.toOwnedSlice(gpa);

    return .{
        .exit_code = exit_code,
        .timed_out = timed_out,
        .duration_ms = duration_ms,
        .stdout_bytes = stdout_bytes,
        .stderr_bytes = stderr_bytes,
    };
}

fn child_has_exited(id: ?std.process.Child.Id) bool {
    const pid = id orelse return true;
    return child_process.has_exited(pid) catch false;
}

fn set_nonblocking(file: *std.Io.File) !void {
    if (comptime builtin.os.tag == .windows) return;
    const flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
    const rc = std.posix.system.fcntl(file.handle, std.posix.F.SETFL, flags);
    if (std.posix.errno(rc) != .SUCCESS) return error.PipeSetupFailed;
    file.flags.nonblocking = true;
}

const StdinCtx = struct {
    io: std.Io,
    file: std.Io.File,
    payload: []const u8,
    stop: *const std.atomic.Value(bool),
    deadline_ms: i64,
};

fn write_stdin_thread(ctx: *StdinCtx) void {
    defer ctx.file.close(ctx.io);
    if (comptime builtin.os.tag == .windows) {
        ctx.file.writeStreamingAll(ctx.io, ctx.payload) catch {};
        return;
    }
    var off: usize = 0;
    while (off < ctx.payload.len) {
        if (ctx.stop.load(.acquire)) break;
        if (std.Io.Clock.awake.now(ctx.io).toMilliseconds() >= ctx.deadline_ms) break;
        var fds = [_]std.posix.pollfd{.{ .fd = ctx.file.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
        const prc = std.posix.poll(&fds, 50) catch break;
        if (prc == 0) continue;
        if ((fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) break;
        const n = ctx.file.writeStreaming(ctx.io, &.{}, &.{ctx.payload[off..]}, 1) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => break,
        };
        if (n == 0) break;
        off += n;
    }
}

const PipeReadCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    out: *std.ArrayList(u8),
    cap: usize,
    overflow: ?*std.atomic.Value(bool),
    stop: *const std.atomic.Value(bool),
    deadline_ms: i64,
};

fn read_pipe_thread(ctx: *PipeReadCtx) void {
    defer ctx.file.close(ctx.io);
    var buf: [8192]u8 = undefined;
    while (true) {
        if (ctx.stop.load(.acquire)) break;
        if (comptime builtin.os.tag != .windows) {
            if (std.Io.Clock.awake.now(ctx.io).toMilliseconds() >= ctx.deadline_ms) break;
            var fds = [_]std.posix.pollfd{.{ .fd = ctx.file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const prc = std.posix.poll(&fds, 50) catch break;
            if (prc == 0) continue;
            if ((fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) == 0) continue;
        }
        var vec = [_][]u8{&buf};
        const n = ctx.file.readStreaming(ctx.io, &vec) catch |err| switch (err) {
            error.WouldBlock => continue,
            error.EndOfStream => break,
            else => break,
        };
        if (n == 0) break;
        const chunk = buf[0..n];
        const remaining = ctx.cap -| ctx.out.items.len;
        if (remaining > 0) {
            const take = @min(remaining, chunk.len);
            ctx.out.appendSlice(ctx.gpa, chunk[0..take]) catch {
                if (ctx.overflow) |ov| ov.store(true, .release);
                break;
            };
            if (take < chunk.len) {
                if (ctx.overflow) |ov| {
                    ov.store(true, .release);
                    break;
                }
            }
        } else if (ctx.overflow) |ov| {
            ov.store(true, .release);
            break;
        }
    }
}

const CopyFrame = struct {
    src_dir: std.Io.Dir,
    dst_dir: std.Io.Dir,
    iter: std.Io.Dir.Iterator,
    depth: u8,
};

fn copy_tree_strict(
    gpa: std.mem.Allocator,
    io: std.Io,
    src_root: std.Io.Dir,
    dst_root: std.Io.Dir,
    entry_count: *usize,
    file_count: *usize,
    total_bytes: *u64,
) anyerror!void {
    const stack = try gpa.alloc(CopyFrame, max_tree_depth + 1);
    defer gpa.free(stack);
    const copy_buf = try gpa.alloc(u8, 32 * 1024);
    defer gpa.free(copy_buf);

    var sp: usize = 1;
    stack[0] = .{
        .src_dir = src_root,
        .dst_dir = dst_root,
        .iter = src_root.iterate(),
        .depth = 0,
    };
    defer while (sp > 1) {
        sp -= 1;
        stack[sp].dst_dir.close(io);
        stack[sp].src_dir.close(io);
    };

    while (sp > 0) {
        const frame = &stack[sp - 1];
        const maybe_entry = try frame.iter.next(io);
        const entry = maybe_entry orelse {
            try sync_dir(frame.dst_dir);
            if (sp == 1) break;
            sp -= 1;
            stack[sp].dst_dir.close(io);
            stack[sp].src_dir.close(io);
            continue;
        };

        tiger.assert(entry.name.len > 0);
        if (entry_count.* >= max_ext_entries) return error.TooManyEntries;
        const st = try frame.src_dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        switch (st.kind) {
            .sym_link => return error.SymlinkNotAllowed,
            .directory => {
                if (frame.depth >= max_tree_depth) return error.PathTooDeep;
                entry_count.* += 1;
                try frame.dst_dir.createDir(io, entry.name, .default_dir);
                var sub_src = try frame.src_dir.openDir(io, entry.name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                });
                errdefer sub_src.close(io);
                var sub_dst = try frame.dst_dir.openDir(io, entry.name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                });
                errdefer sub_dst.close(io);
                stack[sp] = .{
                    .src_dir = sub_src,
                    .dst_dir = sub_dst,
                    .iter = sub_src.iterate(),
                    .depth = frame.depth + 1,
                };
                sp += 1;
            },
            .file => {
                if (file_count.* >= ext_manifest.max_ext_files) return error.TooManyFiles;
                if (st.size > ext_manifest.max_ext_total_bytes -| total_bytes.*) return error.ExtensionTooLarge;

                var sf = try frame.src_dir.openFile(io, entry.name, .{ .follow_symlinks = false });
                defer sf.close(io);
                const f_st = try sf.stat(io);
                if (f_st.kind != .file) return error.UnsupportedFileType;

                var df = try frame.dst_dir.createFile(io, entry.name, .{ .read = false, .truncate = true, .exclusive = true });
                defer df.close(io);

                while (true) {
                    var vec = [_][]u8{copy_buf};
                    const n = sf.readStreaming(io, &vec) catch |err| switch (err) {
                        error.EndOfStream => break,
                        else => return err,
                    };
                    if (n == 0) break;
                    if (n > ext_manifest.max_ext_total_bytes -| total_bytes.*) return error.ExtensionTooLarge;
                    try df.writeStreamingAll(io, copy_buf[0..n]);
                    total_bytes.* += n;
                }

                if (comptime builtin.os.tag != .windows) {
                    const mode: std.posix.mode_t = if ((st.permissions.toMode() & 0o111) != 0) 0o755 else 0o644;
                    try df.setPermissions(io, .fromMode(mode));
                }
                try df.sync(io);
                entry_count.* += 1;
                file_count.* += 1;
            },
            else => return error.UnsupportedFileType,
        }
    }
}

const CollectFrame = struct {
    dir: std.Io.Dir,
    iter: std.Io.Dir.Iterator,
    prefix: []const u8,
    depth: u8,
};

fn collect_tree_files(
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    root_dir: std.Io.Dir,
    out: *std.ArrayList([]const u8),
    total_bytes: *u64,
) anyerror!void {
    const stack = try gpa.alloc(CollectFrame, max_tree_depth + 1);
    defer gpa.free(stack);

    var entry_count: usize = 0;
    var sp: usize = 1;
    stack[0] = .{
        .dir = root_dir,
        .iter = root_dir.iterate(),
        .prefix = "",
        .depth = 0,
    };
    defer while (sp > 1) {
        sp -= 1;
        stack[sp].dir.close(io);
    };

    while (sp > 0) {
        const frame = &stack[sp - 1];
        const maybe_entry = try frame.iter.next(io);
        const entry = maybe_entry orelse {
            if (sp == 1) break;
            sp -= 1;
            stack[sp].dir.close(io);
            continue;
        };

        tiger.assert(entry.name.len > 0);
        if (entry_count >= max_ext_entries) return error.TooManyEntries;
        const st = try frame.dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        const rel = if (frame.prefix.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ frame.prefix, entry.name });
        if (!ext_manifest.is_clean_rel_path(rel)) return error.InvalidFileName;
        switch (st.kind) {
            .sym_link => return error.SymlinkNotAllowed,
            .directory => {
                if (frame.depth >= max_tree_depth) return error.PathTooDeep;
                entry_count += 1;
                var sub = try frame.dir.openDir(io, entry.name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                });
                errdefer sub.close(io);
                stack[sp] = .{
                    .dir = sub,
                    .iter = sub.iterate(),
                    .prefix = rel,
                    .depth = frame.depth + 1,
                };
                sp += 1;
            },
            .file => {
                if (out.items.len >= ext_manifest.max_ext_files) return error.TooManyFiles;
                if (st.size > ext_manifest.max_ext_total_bytes -| total_bytes.*) return error.ExtensionTooLarge;
                total_bytes.* += st.size;
                entry_count += 1;
                try out.append(arena, rel);
            },
            else => return error.UnsupportedFileType,
        }
    }
}

fn compute_tree_sha256(gpa: std.mem.Allocator, io: std.Io, root_path: []const u8) ![64]u8 {
    var arena_st = std.heap.ArenaAllocator.init(gpa);
    defer arena_st.deinit();
    const a = arena_st.allocator();

    var root_dir = try std.Io.Dir.cwd().openDir(io, root_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer root_dir.close(io);

    var rels: std.ArrayList([]const u8) = .empty;
    var est_bytes: u64 = 0;
    try collect_tree_files(gpa, io, a, root_dir, &rels, &est_bytes);

    std.mem.sort([]const u8, rels.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);

    var db = ext_manifest.DigestBuilder.init();
    var actual_total: u64 = 0;
    for (rels.items) |rel| {
        const remaining = ext_manifest.max_ext_total_bytes -| actual_total;
        const data = try read_regular_file_limited(gpa, io, root_dir, rel, remaining);
        defer gpa.free(data);
        actual_total += data.len;
        db.add_file(rel, data);
    }
    return db.final_hex();
}

fn read_regular_file_limited(
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    rel_path: []const u8,
    max_bytes: u64,
) ![]u8 {
    var f = try dir.openFile(io, rel_path, .{ .follow_symlinks = false });
    defer f.close(io);
    const st = try f.stat(io);
    if (st.kind != .file) return error.UnsupportedFileType;
    if (st.size > max_bytes) return error.FileTooBig;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [32 * 1024]u8 = undefined;
    while (true) {
        var vec = [_][]u8{&buf};
        const n = f.readStreaming(io, &vec) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        if (n > max_bytes -| out.items.len) return error.FileTooBig;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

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
    if (comptime builtin.os.tag != .windows) {
        f.setPermissions(io, .fromMode(0o600)) catch {};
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

fn alloc_active_dir_path(
    arena: std.mem.Allocator,
    extensions_dir: []const u8,
    name: []const u8,
    generation: u64,
) ![]u8 {
    if (generation == 0) {
        return std.fs.path.join(arena, &.{ extensions_dir, name });
    }
    var gen_buf: [32]u8 = undefined;
    const gen_base = try std.fmt.bufPrint(&gen_buf, "g-{d}", .{generation});
    return std.fs.path.join(arena, &.{ extensions_dir, name, gen_base });
}

fn scan_json_depth(bytes: []const u8, max_depth: usize) error{InvalidOutput}!void {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return error.InvalidOutput;
            },
            '}', ']' => depth -|= 1,
            else => {},
        }
    }
}

const JsonFrame = struct {
    val: std.json.Value,
    depth: usize,
};

fn validate_json_value(gpa: std.mem.Allocator, root: std.json.Value) error{ OutOfMemory, TooDeep, TooManyElements }!void {
    var stack: std.ArrayList(JsonFrame) = .empty;
    defer stack.deinit(gpa);

    var elements: usize = 0;
    try stack.append(gpa, .{ .val = root, .depth = 0 });
    while (stack.pop()) |frame| {
        elements += 1;
        if (elements > max_json_elements) return error.TooManyElements;
        switch (frame.val) {
            .array => |arr| {
                const next_depth = frame.depth + 1;
                if (next_depth > max_json_depth) return error.TooDeep;
                if (arr.items.len > max_json_elements -| elements) return error.TooManyElements;
                try stack.ensureUnusedCapacity(gpa, arr.items.len);
                for (arr.items) |item| {
                    stack.appendAssumeCapacity(.{ .val = item, .depth = next_depth });
                }
            },
            .object => |obj| {
                const next_depth = frame.depth + 1;
                if (next_depth > max_json_depth) return error.TooDeep;
                const count = obj.count();
                if (count > max_json_elements -| elements) return error.TooManyElements;
                try stack.ensureUnusedCapacity(gpa, count);
                for (obj.values()) |v| {
                    stack.appendAssumeCapacity(.{ .val = v, .depth = next_depth });
                }
            },
            else => {},
        }
    }
}

fn clip_utf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    if (end > 0) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[end - 1]) catch return s[0..end];
        if (seq_len > 1 and end - 1 + seq_len > max_bytes) {
            end -= 1;
        }
    }
    return s[0..end];
}

fn normalize_utf8_alloc(arena: std.mem.Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    const clipped = clip_utf8(raw, max_bytes);
    if (std.unicode.utf8ValidateSlice(clipped)) {
        return arena.dupe(u8, clipped);
    }
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, clipped.len);
    var i: usize = 0;
    while (i < clipped.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(clipped[i]) catch {
            try out.append(arena, '?');
            i += 1;
            continue;
        };
        if (i + seq_len <= clipped.len) {
            if (std.unicode.utf8Decode(clipped[i .. i + seq_len])) |_| {
                try out.appendSlice(arena, clipped[i .. i + seq_len]);
                i += seq_len;
                continue;
            } else |_| {}
        }
        try out.append(arena, '?');
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

fn path_exists_no_follow(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn canon_path_within(child: []const u8, parent: []const u8) bool {
    if (comptime builtin.os.tag != .windows) {
        return model.path_within(child, parent);
    }
    if (child.len == 0 or parent.len == 0) return false;
    if (child.len < parent.len) return false;
    if (!std.ascii.eqlIgnoreCase(child[0..parent.len], parent)) return false;
    if (child.len == parent.len) return true;
    const sep = child[parent.len];
    return sep == '\\' or sep == '/';
}

fn hex8(bytes: [8]u8) [16]u8 {
    const chars = "0123456789abcdef";
    var out: [16]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = chars[b >> 4];
        out[i * 2 + 1] = chars[b & 0x0f];
    }
    return out;
}

fn clone_scopes_gpa(gpa: std.mem.Allocator, scopes: []const []const u8) error{OutOfMemory}![][]u8 {
    if (scopes.len == 0) return &.{};
    const out = try gpa.alloc([]u8, scopes.len);
    var init_n: usize = 0;
    errdefer {
        for (out[0..init_n]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (scopes, 0..) |s, i| {
        out[i] = try gpa.dupe(u8, s);
        init_n += 1;
    }
    return out;
}

fn free_scopes_gpa(gpa: std.mem.Allocator, scopes: [][]u8) void {
    for (scopes) |s| gpa.free(s);
    if (scopes.len > 0) gpa.free(scopes);
}

fn clone_scopes_arena(arena: std.mem.Allocator, scopes: []const []u8) error{OutOfMemory}![]const []const u8 {
    if (scopes.len == 0) return &.{};
    const out = try arena.alloc([]const u8, scopes.len);
    for (scopes, 0..) |s, i| {
        out[i] = try arena.dupe(u8, s);
    }
    return out;
}

fn is_hex_sha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
        if (!ok) return false;
    }
    return true;
}
