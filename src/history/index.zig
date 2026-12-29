const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("../tiger.zig");
const json_util = @import("../json_util.zig");
const extract = @import("extract.zig");
const segment = @import("segment.zig");

pub const SourceKind = enum {
    claude,
    codex,
    pi,
    grok,
    hub,
};

pub const SourceEntry = struct {
    path: []const u8,
    source: []const u8,
    sleeve: ?[]const u8 = null,
    harness: ?extract.Harness = null,
    kind: SourceKind,
    offset: u64 = 0,
};

const compact_trigger_segs: usize = 64;
const compact_small_seg_bytes: u64 = 4 << 20;
const compact_target_seg_bytes: u64 = 8 << 20;
const compact_max_docs: u64 = 32_768;
const max_cached_sleeves: usize = 64;

const ManifestState = enum {
    missing,
    legacy,
    authoritative,
};

const ManifestView = struct {
    next_doc_id: u64,
    next_seg_id: u64,
    evicted_segments: u64,
    evicted_bytes: u64,
    segs: []const SegFile,
};

pub const SegFile = struct {
    id: u64,
    filename: []const u8,
    size_bytes: u64,
    doc_count: u32,
    meta_loaded: bool = false,
    min_time_ms: u64 = 0,
    max_time_ms: u64 = 0,
    harness_mask: u8 = 0,
    has_unassigned_harness: bool = false,
    sleeves: [][]const u8 = &.{},
    sleeves_overflow: bool = false,
};

pub const Hit = struct {
    doc_id: u64,
    sleeve_id: []const u8,
    sleeve: []const u8,
    harness: ?extract.Harness,
    session: []const u8,
    turn: u32,
    role: extract.Role,
    time_ms: u64,
    tool: ?[]const u8,
    files: []const []const u8,
    path: []const u8,
    offset: u64,
    score: f64,
    snippet: []const u8,
    highlights: []const segment.HighlightSpan,
};

pub const HitsResult = struct {
    hits: []const Hit,
    indexed_docs: u64,
};

pub const DocView = struct {
    doc_id: u64,
    sleeve_id: []const u8,
    sleeve: []const u8,
    harness: ?extract.Harness,
    session: []const u8,
    turn: u32,
    role: extract.Role,
    time_ms: u64,
    tool: ?[]const u8,
    files: []const []const u8,
    path: []const u8,
    offset: u64,
    text: []const u8,
};

pub const ReadResult = struct {
    docs: []const DocView,
    more: bool,
};

pub const HistoryIndex = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    dir_path: []const u8,
    mu: std.Io.Mutex = .init,
    next_doc_id: u64 = 1,
    next_seg_id: u64 = 1,
    max_bytes: u64 = 512 << 20,
    evicted_segments: u64 = 0,
    evicted_bytes: u64 = 0,
    total_seg_bytes: u64 = 0,
    manifest_dirty: bool = false,
    sources: std.StringHashMapUnmanaged(SourceEntry) = .empty,
    segs: std.ArrayList(SegFile) = .empty,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !HistoryIndex {
        try std.Io.Dir.cwd().createDirPath(io, dir_path);
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        errdefer dir.close(io);

        var idx = HistoryIndex{
            .gpa = gpa,
            .io = io,
            .dir = dir,
            .dir_path = try gpa.dupe(u8, dir_path),
        };
        errdefer idx.deinit();

        var manifest_segs: std.ArrayList([]const u8) = .empty;
        defer {
            for (manifest_segs.items) |n| gpa.free(n);
            manifest_segs.deinit(gpa);
        }
        const manifest_state = try idx.load_manifest(&manifest_segs);
        try idx.load_segments(manifest_state, manifest_segs.items);
        return idx;
    }

    pub fn deinit(self: *HistoryIndex) void {
        var it = self.sources.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.value_ptr.path);
            self.gpa.free(e.value_ptr.source);
            if (e.value_ptr.sleeve) |s| self.gpa.free(s);
        }
        self.sources.deinit(self.gpa);
        for (self.segs.items) |*sf| {
            self.gpa.free(sf.filename);
            free_seg_meta(self.gpa, sf);
        }
        self.segs.deinit(self.gpa);
        self.gpa.free(self.dir_path);
        self.dir.close(self.io);
    }

    fn load_manifest(
        self: *HistoryIndex,
        manifest_segs: *std.ArrayList([]const u8),
    ) !ManifestState {
        const raw = self.dir.readFileAlloc(self.io, "manifest.json", self.gpa, .limited(32 << 20)) catch return .missing;
        defer self.gpa.free(raw);
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, raw, .{}) catch return .missing;
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return .missing;
        if (json_util.value_u64(root, "next_doc_id")) |v| self.next_doc_id = @max(1, v);
        if (json_util.value_u64(root, "next_seg_id")) |v| self.next_seg_id = @max(1, v);
        if (json_util.value_u64(root, "evicted_segments")) |v| self.evicted_segments = v;
        if (json_util.value_u64(root, "evicted_bytes")) |v| self.evicted_bytes = v;

        var mstate: ManifestState = .legacy;
        if (json_util.value_array(root, "segments")) |seg_arr| {
            mstate = .authoritative;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(self.gpa);
            for (seg_arr) |item| {
                const name = switch (item) {
                    .string => |s| s,
                    else => {
                        self.manifest_dirty = true;
                        continue;
                    },
                };
                if (parse_seg_filename(name) == null) {
                    self.manifest_dirty = true;
                    continue;
                }
                const gop = try seen.getOrPut(self.gpa, name);
                if (gop.found_existing) {
                    self.manifest_dirty = true;
                    continue;
                }
                const dup = try self.gpa.dupe(u8, name);
                errdefer self.gpa.free(dup);
                try manifest_segs.append(self.gpa, dup);
            }
        }

        const arr = json_util.value_array(root, "sources") orelse return mstate;
        for (arr) |item| {
            const path = json_util.value_str(item, "path") orelse continue;
            const src = json_util.value_str(item, "source") orelse path;
            const slv = json_util.value_str(item, "sleeve");
            const h_str = json_util.value_str(item, "harness");
            const kind_str = json_util.value_str(item, "kind") orelse "hub";
            const off = json_util.value_u64(item, "offset") orelse 0;
            const k = std.meta.stringToEnum(SourceKind, kind_str) orelse .hub;
            if (should_skip_source(path, k)) {
                self.manifest_dirty = true;
                continue;
            }
            const path_d = self.gpa.dupe(u8, path) catch continue;
            const src_d = self.gpa.dupe(u8, src) catch {
                self.gpa.free(path_d);
                continue;
            };
            const slv_d = if (slv) |s| (self.gpa.dupe(u8, s) catch {
                self.gpa.free(path_d);
                self.gpa.free(src_d);
                continue;
            }) else null;
            const gop = self.sources.getOrPut(self.gpa, path_d) catch {
                self.gpa.free(path_d);
                self.gpa.free(src_d);
                if (slv_d) |s| self.gpa.free(s);
                continue;
            };
            if (gop.found_existing) {
                self.gpa.free(path_d);
                self.gpa.free(gop.value_ptr.source);
                if (gop.value_ptr.sleeve) |s| self.gpa.free(s);
                gop.value_ptr.source = src_d;
                gop.value_ptr.sleeve = slv_d;
                gop.value_ptr.offset = off;
            } else {
                gop.value_ptr.* = .{
                    .path = path_d,
                    .source = src_d,
                    .sleeve = slv_d,
                    .harness = if (h_str) |hs| extract.Harness.from_wire(hs) else null,
                    .kind = k,
                    .offset = off,
                };
            }
        }
        return mstate;
    }

    fn save_manifest(self: *HistoryIndex) !void {
        return self.save_manifest_view(.{
            .next_doc_id = self.next_doc_id,
            .next_seg_id = self.next_seg_id,
            .evicted_segments = self.evicted_segments,
            .evicted_bytes = self.evicted_bytes,
            .segs = self.segs.items,
        });
    }

    fn save_manifest_view(self: *HistoryIndex, view: ManifestView) !void {
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };
        try jw.beginObject();
        try jw.objectField("next_doc_id");
        try jw.write(view.next_doc_id);
        try jw.objectField("next_seg_id");
        try jw.write(view.next_seg_id);
        try jw.objectField("evicted_segments");
        try jw.write(view.evicted_segments);
        try jw.objectField("evicted_bytes");
        try jw.write(view.evicted_bytes);
        try jw.objectField("segments");
        try jw.beginArray();
        for (view.segs) |sf| {
            try jw.write(sf.filename);
        }
        try jw.endArray();
        try jw.objectField("sources");
        try jw.beginArray();
        var it = self.sources.iterator();
        while (it.next()) |e| {
            const s = e.value_ptr.*;
            try jw.beginObject();
            try jw.objectField("path");
            try jw.write(s.path);
            try jw.objectField("source");
            try jw.write(s.source);
            if (s.sleeve) |slv| {
                try jw.objectField("sleeve");
                try jw.write(slv);
            }
            if (s.harness) |h| {
                try jw.objectField("harness");
                try jw.write(h.to_wire());
            }
            try jw.objectField("kind");
            try jw.write(@tagName(s.kind));
            try jw.objectField("offset");
            try jw.write(s.offset);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();

        try write_file_atomic(self.dir, self.io, "manifest.json.tmp", "manifest.json", aw.written());
    }

    fn load_seg_entry(self: *HistoryIndex, name: []const u8) ?SegFile {
        var f = self.dir.openFile(self.io, name, .{}) catch return null;
        defer f.close(self.io);
        const st = f.stat(self.io) catch return null;
        if (st.size < segment.seg_header_len + segment.seg_footer_len) return null;
        var hdr: [segment.seg_header_len]u8 = undefined;
        const n = f.readPositionalAll(self.io, &hdr, 0) catch return null;
        if (n < segment.seg_header_len) return null;
        const doc_count = segment.peek_doc_count(&hdr) catch return null;
        const id = parse_seg_filename(name) orelse return null;
        const name_dup = self.gpa.dupe(u8, name) catch return null;
        return .{
            .id = id,
            .filename = name_dup,
            .size_bytes = st.size,
            .doc_count = doc_count,
        };
    }

    fn load_segments(
        self: *HistoryIndex,
        manifest_state: ManifestState,
        manifest_segs: []const []const u8,
    ) !void {
        if (manifest_state == .authoritative) {
            var listed: std.StringHashMapUnmanaged(void) = .empty;
            defer listed.deinit(self.gpa);
            for (manifest_segs) |name| {
                try listed.put(self.gpa, name, {});
                // Cold boot: read only the 64-byte header per segment; never inflate segments into RAM at startup.
                const sf = self.load_seg_entry(name) orelse {
                    std.log.warn("history: manifest segment missing or unreadable: {s}", .{name});
                    self.manifest_dirty = true;
                    continue;
                };
                errdefer self.gpa.free(sf.filename);
                if (sf.id >= self.next_seg_id) self.next_seg_id = sf.id + 1;
                try self.segs.append(self.gpa, sf);
                self.total_seg_bytes +|= sf.size_bytes;
            }

            var orphan_count: usize = 0;
            var iter = self.dir.iterate();
            while (try iter.next(self.io)) |entry| {
                if (entry.kind != .file) continue;
                const id = parse_seg_filename(entry.name) orelse continue;
                if (!listed.contains(entry.name)) {
                    orphan_count += 1;
                    if (id >= self.next_seg_id) self.next_seg_id = id + 1;
                }
            }
            if (orphan_count > 0) {
                std.log.warn("history: ignoring {d} orphaned segment file(s) not in manifest", .{orphan_count});
            }
            return;
        }

        // One-time legacy discovery for v0.8.0-dev.13 manifests (no "segments" array) or missing manifest.
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |n| self.gpa.free(n);
            names.deinit(self.gpa);
        }
        var iter = self.dir.iterate();
        while (try iter.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (parse_seg_filename(entry.name) != null) {
                try names.append(self.gpa, try self.gpa.dupe(u8, entry.name));
            }
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);

        for (names.items) |name| {
            const sf = self.load_seg_entry(name) orelse continue;
            errdefer self.gpa.free(sf.filename);
            if (sf.id >= self.next_seg_id) self.next_seg_id = sf.id + 1;
            try self.segs.append(self.gpa, sf);
            self.total_seg_bytes +|= sf.size_bytes;
        }

        // Ensure next_doc_id is strictly greater than every existing doc ID before committing authoritative manifest.
        const orig_next_doc_id = self.next_doc_id;
        var i = self.segs.items.len;
        while (i > 0) {
            i -= 1;
            const sf = &self.segs.items[i];
            const raw = self.dir.readFileAlloc(self.io, sf.filename, self.gpa, .limited(128 << 20)) catch continue;
            defer self.gpa.free(raw);
            var seg = segment.decode_segment(self.gpa, raw) catch continue;
            defer seg.deinit(self.gpa);
            var seg_max_id: u64 = 0;
            for (seg.docs) |d| {
                if (d.id > seg_max_id) seg_max_id = d.id;
                if (d.id >= self.next_doc_id) self.next_doc_id = d.id + 1;
            }
            populate_meta_from_seg(self.gpa, sf, &seg);
            if (manifest_state == .legacy and seg.docs.len > 0 and seg_max_id < orig_next_doc_id) {
                break;
            }
        }
        self.manifest_dirty = true;
    }

    pub fn ingest_file(
        self: *HistoryIndex,
        file_path: []const u8,
        sleeve: ?[]const u8,
        harness_opt: ?extract.Harness,
        kind: SourceKind,
    ) !u64 {
        var dirty = false;
        return self.ingest_file_inner(file_path, sleeve, harness_opt, kind, false, &dirty);
    }

    fn ingest_file_inner(
        self: *HistoryIndex,
        file_path: []const u8,
        sleeve: ?[]const u8,
        harness_opt: ?extract.Harness,
        kind: SourceKind,
        defer_manifest: bool,
        dirty: *bool,
    ) !u64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        if (comptime builtin.os.tag == .linux) {
            var lb: [std.fs.max_path_bytes]u8 = undefined;
            if (std.Io.Dir.cwd().readLink(self.io, file_path, &lb)) |_| return 0 else |_| {}
        }
        var file = std.Io.Dir.cwd().openFile(self.io, file_path, .{}) catch return 0;
        defer file.close(self.io);
        const st = file.stat(self.io) catch return 0;

        var start_off: u64 = 0;
        if (self.sources.getPtr(file_path)) |prev| {
            if (st.size == prev.offset) return 0;
            if (st.size > prev.offset) start_off = prev.offset;
        }
        if (st.size <= start_off) return 0;

        const read_len: usize = @intCast(@min(st.size - start_off, 64 << 20));
        const buf = try self.gpa.alloc(u8, read_len);
        defer self.gpa.free(buf);
        const got = try file.readPositionalAll(self.io, buf, start_off);
        const slice = buf[0..got];
        const last_nl = std.mem.findScalarLast(u8, slice, '\n') orelse return 0;
        const complete = slice[0 .. last_nl + 1];
        const new_off = start_off + complete.len;

        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const arena = arena_st.allocator();

        var est: extract.ExtractState = .{
            .session = std.fs.path.stem(file_path),
            .harness = harness_opt,
        };
        var items: std.ArrayList(extract.Item) = .empty;
        var docs: std.ArrayList(segment.SegmentInputDoc) = .empty;

        const orig_next_doc_id = self.next_doc_id;
        const orig_next_seg_id = self.next_seg_id;
        var appended_seg = false;
        var source_updated = false;
        errdefer if (!source_updated) {
            if (appended_seg) {
                var popped = self.segs.pop().?;
                self.total_seg_bytes -|= popped.size_bytes;
                self.gpa.free(popped.filename);
                free_seg_meta(self.gpa, &popped);
            }
            self.next_doc_id = orig_next_doc_id;
            self.next_seg_id = orig_next_seg_id;
        };

        var lines = std.mem.splitScalar(u8, complete, '\n');
        var line_off = start_off;
        while (lines.next()) |raw_line| {
            const cur_off = line_off;
            line_off += raw_line.len + 1;
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            const val = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch continue;
            if (val != .object) continue;

            items.clearRetainingCapacity();
            const ok = switch (kind) {
                .claude => try extract.extract_claude_line(arena, val, &est, &items),
                .codex => try extract.extract_codex_line(arena, val, &est, &items),
                .pi => try extract.extract_pi_line(arena, val, &est, &items),
                .grok => try extract.extract_grok_line(arena, val, &est, &items),
                .hub => try extract.extract_hub_line(arena, val, &est, &items),
            };
            if (!ok) continue;

            for (items.items) |item| {
                switch (item) {
                    .doc => |d| {
                        const doc_id = self.next_doc_id;
                        self.next_doc_id += 1;
                        try docs.append(arena, .{
                            .id = doc_id,
                            .time_ms = d.time_ms,
                            .offset = cur_off,
                            .turn = d.turn,
                            .session = d.session,
                            .sleeve = sleeve,
                            .source = file_path,
                            .tool = d.tool,
                            .harness = d.harness,
                            .role = d.role,
                            .files = d.files,
                            .text = d.text,
                        });
                    },
                    else => {},
                }
            }
        }

        if (docs.items.len > 0) {
            const raw_seg = try segment.encode_segment(self.gpa, docs.items);
            defer self.gpa.free(raw_seg);

            const seg_id = self.next_seg_id;
            self.next_seg_id += 1;
            var fn_buf: [40]u8 = undefined;
            const final_name = std.fmt.bufPrint(&fn_buf, "seg-{d:0>12}.ptseg", .{seg_id}) catch unreachable;
            var tmp_buf: [48]u8 = undefined;
            const tmp_name = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{final_name}) catch unreachable;

            try write_file_atomic(self.dir, self.io, tmp_name, final_name, raw_seg);

            var sf: SegFile = .{
                .id = seg_id,
                .filename = try self.gpa.dupe(u8, final_name),
                .size_bytes = raw_seg.len,
                .doc_count = @intCast(docs.items.len),
            };
            errdefer if (!appended_seg) {
                self.gpa.free(sf.filename);
                free_seg_meta(self.gpa, &sf);
            };
            populate_meta_from_docs(self.gpa, &sf, docs.items);
            try self.segs.append(self.gpa, sf);
            self.total_seg_bytes +|= sf.size_bytes;
            appended_seg = true;
        }

        if (self.sources.getPtr(file_path)) |existing| {
            existing.offset = new_off;
        } else {
            const key_dup = try self.gpa.dupe(u8, file_path);
            errdefer self.gpa.free(key_dup);
            const src_dup = try self.gpa.dupe(u8, file_path);
            errdefer self.gpa.free(src_dup);
            const slv_dup = if (sleeve) |s| try self.gpa.dupe(u8, s) else null;
            errdefer if (slv_dup) |sd| self.gpa.free(sd);
            try self.sources.put(self.gpa, key_dup, .{
                .path = key_dup,
                .source = src_dup,
                .sleeve = slv_dup,
                .harness = harness_opt,
                .kind = kind,
                .offset = new_off,
            });
        }
        source_updated = true;

        // Commit manifest before unlinking evicted segments so sources, new segment, and eviction stay atomic.
        const evicted_committed = self.evict_over_budget() catch |err| blk: {
            std.log.warn("history: failed to commit manifest for eviction: {s}", .{@errorName(err)});
            if (!defer_manifest) return err;
            break :blk false;
        };
        if (evicted_committed) {
            dirty.* = false;
        } else if (defer_manifest) {
            dirty.* = true;
            self.manifest_dirty = true;
        } else {
            self.save_manifest() catch |err| {
                self.manifest_dirty = true;
                return err;
            };
            self.manifest_dirty = false;
        }
        return docs.items.len;
    }

    pub fn ingest_roots(self: *HistoryIndex, user_home: ?[]const u8, hub_transcripts_dir: ?[]const u8) u64 {
        return self.ingest_roots_cancellable(user_home, hub_transcripts_dir, null);
    }

    pub fn ingest_roots_cancellable(
        self: *HistoryIndex,
        user_home: ?[]const u8,
        hub_transcripts_dir: ?[]const u8,
        stop_flag: ?*const std.atomic.Value(bool),
    ) u64 {
        var added: u64 = 0;
        var dirty = false;
        if (stop_flag) |sf| {
            if (sf.load(.acquire)) return added;
        }
        if (hub_transcripts_dir) |dir_p| {
            added += self.scan_dir(dir_p, .hub, null, true, 0, stop_flag, &dirty);
        }
        if (user_home) |h| {
            var arena_st = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_st.deinit();
            const a = arena_st.allocator();
            const roots = [_]struct { sub: []const u8, kind: SourceKind, harness: extract.Harness }{
                .{ .sub = ".claude/projects", .kind = .claude, .harness = .claude },
                .{ .sub = ".codex/sessions", .kind = .codex, .harness = .codex },
                .{ .sub = ".pi/agent/sessions", .kind = .pi, .harness = .pi_local },
                .{ .sub = ".grok", .kind = .grok, .harness = .grok },
            };
            for (roots) |r| {
                if (stop_flag) |sf| {
                    if (sf.load(.acquire)) break;
                }
                const full = std.fs.path.join(a, &.{ h, r.sub }) catch continue;
                added += self.scan_dir(full, r.kind, r.harness, false, 0, stop_flag, &dirty);
            }
        }
        const stopped = if (stop_flag) |sf| sf.load(.acquire) else false;
        if (!stopped and user_home != null) {
            if (self.prune_sources(true, stop_flag)) {
                dirty = true;
            }
            if (self.seg_count() > compact_trigger_segs) {
                _ = self.compact_segments_cancellable(stop_flag) catch {};
            }
        }
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (dirty or self.manifest_dirty) {
            if (self.save_manifest()) |_| {
                self.manifest_dirty = false;
            } else |_| {
                self.manifest_dirty = true;
            }
        }
        return added;
    }

    fn scan_dir(
        self: *HistoryIndex,
        dir_path: []const u8,
        kind: SourceKind,
        harness: ?extract.Harness,
        stem_is_sleeve: bool,
        depth: u8,
        stop_flag: ?*const std.atomic.Value(bool),
        dirty: *bool,
    ) u64 {
        if (depth > 4) return 0;
        if (stop_flag) |sf| {
            if (sf.load(.acquire)) return 0;
        }
        var dir = std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return 0;
        defer dir.close(self.io);
        var added: u64 = 0;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (stop_flag) |sf| {
                if (sf.load(.acquire)) break;
            }
            const full = std.fs.path.join(self.gpa, &.{ dir_path, entry.name }) catch continue;
            defer self.gpa.free(full);
            if (entry.kind == .directory) {
                if (kind == .grok and std.mem.eql(u8, entry.name, "memtrace")) continue;
                added += self.scan_dir(full, kind, harness, stem_is_sleeve, depth + 1, stop_flag, dirty);
            } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".jsonl")) {
                if (kind == .grok and !std.mem.eql(u8, entry.name, "chat_history.jsonl")) continue;
                if (is_hub_owned_native_file(kind, entry.name)) continue;
                const slv = if (stem_is_sleeve) std.fs.path.stem(entry.name) else null;
                added += self.ingest_file_inner(full, slv, harness, kind, true, dirty) catch 0;
            }
        }
        return added;
    }

    fn prune_sources(
        self: *HistoryIndex,
        check_disk: bool,
        stop_flag: ?*const std.atomic.Value(bool),
    ) bool {
        var arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_st.deinit();
        const arena = arena_st.allocator();

        const Snap = struct { path: []const u8, offset: u64 };
        var snaps: std.ArrayList(Snap) = .empty;
        var pruned = false;

        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);

            var drop_filtered: std.ArrayList([]const u8) = .empty;
            var it = self.sources.iterator();
            while (it.next()) |e| {
                if (should_skip_source(e.value_ptr.path, e.value_ptr.kind)) {
                    const k_dup = arena.dupe(u8, e.key_ptr.*) catch continue;
                    drop_filtered.append(arena, k_dup) catch continue;
                } else if (check_disk) {
                    const p_dup = arena.dupe(u8, e.value_ptr.path) catch continue;
                    snaps.append(arena, .{ .path = p_dup, .offset = e.value_ptr.offset }) catch continue;
                }
            }
            for (drop_filtered.items) |k| {
                if (self.remove_source_locked(k)) pruned = true;
            }
        }

        if (!check_disk or snaps.items.len == 0) return pruned;

        var missing: std.ArrayList(Snap) = .empty;
        for (snaps.items) |snap| {
            if (stop_flag) |sf| {
                if (sf.load(.acquire)) break;
            }
            if (is_source_missing(self.io, snap.path)) {
                missing.append(arena, snap) catch break;
            }
        }
        if (missing.items.len == 0) return pruned;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (missing.items) |m| {
            const cur = self.sources.get(m.path) orelse continue;
            if (cur.offset != m.offset) continue;
            if (!is_source_missing(self.io, m.path)) continue;
            if (self.remove_source_locked(m.path)) pruned = true;
        }
        return pruned;
    }

    fn remove_source_locked(self: *HistoryIndex, key: []const u8) bool {
        if (self.sources.fetchRemove(key)) |kv| {
            self.gpa.free(kv.value.path);
            self.gpa.free(kv.value.source);
            if (kv.value.sleeve) |s| self.gpa.free(s);
            return true;
        }
        return false;
    }

    fn seg_count(self: *HistoryIndex) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.segs.items.len;
    }

    /// Merges adjacent small segments (< 4 MiB) into combined segments targeting ~8 MiB and
    /// at most 32,768 docs while preserving all document metadata and eviction order.
    /// Returns the number of old segments removed by merging.
    pub fn compact_segments(self: *HistoryIndex) !usize {
        return self.compact_segments_cancellable(null);
    }

    fn compact_segments_cancellable(
        self: *HistoryIndex,
        stop_flag: ?*const std.atomic.Value(bool),
    ) !usize {
        var removed: usize = 0;
        var after_id: ?u64 = null;
        var fallback_idx: usize = 0;

        while (true) {
            if (stop_flag) |sf| {
                if (sf.load(.acquire)) break;
            }
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);

            if (self.segs.items.len < 2) break;

            var cursor: usize = 0;
            if (after_id) |aid| {
                if (aid > 0) {
                    var found = false;
                    for (self.segs.items, 0..) |sf, i| {
                        if (sf.id == aid) {
                            cursor = i + 1;
                            found = true;
                            break;
                        }
                    }
                    if (!found) cursor = @min(fallback_idx, self.segs.items.len);
                } else {
                    cursor = @min(fallback_idx, self.segs.items.len);
                }
            }
            while (cursor < self.segs.items.len and self.segs.items[cursor].size_bytes >= compact_small_seg_bytes) : (cursor += 1) {}
            if (cursor >= self.segs.items.len) break;

            const start = cursor;
            var end = start;
            var est_bytes: u64 = 0;
            var est_docs: u64 = 0;
            while (end < self.segs.items.len) : (end += 1) {
                const sf = self.segs.items[end];
                if (sf.size_bytes >= compact_small_seg_bytes) break;
                if (end > start) {
                    if (est_bytes +| sf.size_bytes > compact_target_seg_bytes) break;
                    if (est_docs +| sf.doc_count > compact_max_docs) break;
                }
                est_bytes +|= sf.size_bytes;
                est_docs +|= sf.doc_count;
            }
            if (end - start < 2) {
                after_id = self.segs.items[end - 1].id;
                fallback_idx = end;
                continue;
            }

            const step = try self.compact_range_locked(start, end);
            removed += step.removed;
            after_id = step.after_id;
            fallback_idx = if (step.removed > 0) start + 1 else end;
        }
        return removed;
    }

    fn compact_range_locked(
        self: *HistoryIndex,
        start: usize,
        end: usize,
    ) !struct { removed: usize, after_id: u64 } {
        tiger.assert(end - start >= 2);
        tiger.assert(end <= self.segs.items.len);

        var loaded: std.ArrayList(segment.Segment) = .empty;
        defer {
            for (loaded.items) |*s| s.deinit(self.gpa);
            loaded.deinit(self.gpa);
        }

        var group_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer group_arena_st.deinit();
        const ga = group_arena_st.allocator();

        var docs_in: std.ArrayList(segment.SegmentInputDoc) = .empty;
        var prev_doc_id: ?u64 = null;
        var idx = start;
        while (idx < end) : (idx += 1) {
            const sf = self.segs.items[idx];
            const raw = self.dir.readFileAlloc(self.io, sf.filename, self.gpa, .limited(128 << 20)) catch break;
            defer self.gpa.free(raw);
            var seg = segment.decode_segment(self.gpa, raw) catch break;
            var seg_kept = false;
            defer if (!seg_kept) seg.deinit(self.gpa);

            const docs_before = docs_in.items.len;
            var ordered = true;
            var local_prev = prev_doc_id;
            for (seg.docs) |d| {
                if (local_prev) |pid| {
                    if (d.id <= pid) {
                        ordered = false;
                        break;
                    }
                }
                local_prev = d.id;
                const files = try ga.alloc([]const u8, d.file_syms.len);
                for (d.file_syms, 0..) |fs, fi| files[fi] = seg.sym(fs);
                try docs_in.append(ga, .{
                    .id = d.id,
                    .time_ms = d.time_ms,
                    .offset = d.offset,
                    .turn = d.turn,
                    .session = seg.sym(d.session_sym),
                    .sleeve = if (d.sleeve_sym) |ss| seg.sym(ss) else null,
                    .source = seg.sym(d.source_sym),
                    .tool = if (d.tool_sym) |ts| seg.sym(ts) else null,
                    .harness = d.harness,
                    .role = d.role,
                    .files = files,
                    .text = seg.doc_text(d),
                });
            }
            if (!ordered) {
                docs_in.items.len = docs_before;
                break;
            }
            try loaded.append(self.gpa, seg);
            seg_kept = true;
            prev_doc_id = local_prev;
        }

        if (loaded.items.len < 2 or docs_in.items.len == 0) {
            const skip_idx = if (idx < end) idx else end - 1;
            return .{ .removed = 0, .after_id = self.segs.items[skip_idx].id };
        }

        const actual_end = start + loaded.items.len;
        const raw_seg = try segment.encode_segment(self.gpa, docs_in.items);
        defer self.gpa.free(raw_seg);

        // Write merged output to a brand-new immutable segment file, commit manifest first, then unlink old files.
        const new_seg_id = self.next_seg_id;
        self.next_seg_id += 1;
        const final_name = try std.fmt.allocPrint(ga, "seg-{d:0>12}.ptseg", .{new_seg_id});
        const tmp_name = try std.fmt.allocPrint(ga, "{s}.tmp", .{final_name});

        var new_meta: SegFile = .{
            .id = new_seg_id,
            .filename = try self.gpa.dupe(u8, final_name),
            .size_bytes = raw_seg.len,
            .doc_count = @intCast(docs_in.items.len),
        };
        var owns_new_meta = true;
        errdefer if (owns_new_meta) {
            self.gpa.free(new_meta.filename);
            free_seg_meta(self.gpa, &new_meta);
        };
        populate_meta_from_docs(self.gpa, &new_meta, docs_in.items);

        try write_file_atomic(self.dir, self.io, tmp_name, final_name, raw_seg);

        const removed_count = actual_end - start - 1;
        const new_len = self.segs.items.len - removed_count;
        const proposed = try ga.alloc(SegFile, new_len);
        @memcpy(proposed[0..start], self.segs.items[0..start]);
        proposed[start] = new_meta;
        @memcpy(proposed[start + 1 ..], self.segs.items[actual_end..]);

        self.save_manifest_view(.{
            .next_doc_id = self.next_doc_id,
            .next_seg_id = self.next_seg_id,
            .evicted_segments = self.evicted_segments,
            .evicted_bytes = self.evicted_bytes,
            .segs = proposed,
        }) catch |err| {
            self.manifest_dirty = true;
            return err;
        };
        self.manifest_dirty = false;
        owns_new_meta = false;

        var old_bytes: u64 = 0;
        for (self.segs.items[start..actual_end]) |*old| {
            old_bytes +|= old.size_bytes;
            self.dir.deleteFile(self.io, old.filename) catch |err| {
                std.log.warn("history: failed to remove compacted segment {s}: {s}", .{ old.filename, @errorName(err) });
            };
            self.gpa.free(old.filename);
            free_seg_meta(self.gpa, old);
        }

        self.total_seg_bytes = (self.total_seg_bytes -| old_bytes) +| new_meta.size_bytes;
        self.segs.items[start] = new_meta;
        const tail = self.segs.items[actual_end..];
        std.mem.copyForwards(SegFile, self.segs.items[start + 1 .. start + 1 + tail.len], tail);
        self.segs.items.len -= removed_count;
        return .{ .removed = removed_count, .after_id = new_seg_id };
    }

    fn evict_over_budget(self: *HistoryIndex) !bool {
        var rem_bytes = self.total_seg_bytes;
        var evicted_bytes_delta: u64 = 0;
        var evict_count: usize = 0;
        while (rem_bytes > self.max_bytes and self.segs.items.len - evict_count > 1) {
            const sz = self.segs.items[evict_count].size_bytes;
            rem_bytes -|= sz;
            evicted_bytes_delta +|= sz;
            evict_count += 1;
        }
        if (evict_count == 0) return false;

        const new_evicted_segments = self.evicted_segments +| evict_count;
        const new_evicted_bytes = self.evicted_bytes +| evicted_bytes_delta;

        self.save_manifest_view(.{
            .next_doc_id = self.next_doc_id,
            .next_seg_id = self.next_seg_id,
            .evicted_segments = new_evicted_segments,
            .evicted_bytes = new_evicted_bytes,
            .segs = self.segs.items[evict_count..],
        }) catch |err| {
            self.manifest_dirty = true;
            return err;
        };
        self.manifest_dirty = false;

        for (self.segs.items[0..evict_count]) |*oldest| {
            self.dir.deleteFile(self.io, oldest.filename) catch |err| {
                std.log.warn("history: failed to remove evicted segment {s}: {s}", .{ oldest.filename, @errorName(err) });
            };
            self.gpa.free(oldest.filename);
            free_seg_meta(self.gpa, oldest);
        }
        const tail = self.segs.items[evict_count..];
        std.mem.copyForwards(SegFile, self.segs.items[0..tail.len], tail);
        self.segs.items.len = tail.len;
        self.total_seg_bytes = rem_bytes;
        self.evicted_segments = new_evicted_segments;
        self.evicted_bytes = new_evicted_bytes;
        return true;
    }

    pub fn capped_summary(self: *HistoryIndex, arena: std.mem.Allocator) ![]const []const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const total = self.total_seg_bytes;
        if (self.evicted_segments == 0 and total < self.max_bytes) return &.{};

        const budget_str = try fmt_bytes_summary(arena, self.max_bytes);
        const msg = if (self.evicted_segments > 0) blk: {
            const ev_str = try fmt_bytes_summary(arena, self.evicted_bytes);
            break :blk try std.fmt.allocPrint(
                arena,
                "global budget ({s}): evicted {d} segment(s) ({s})",
                .{ budget_str, self.evicted_segments, ev_str },
            );
        } else blk: {
            const total_str = try fmt_bytes_summary(arena, total);
            break :blk try std.fmt.allocPrint(
                arena,
                "global budget ({s}): at capacity ({s})",
                .{ budget_str, total_str },
            );
        };
        const out = try arena.alloc([]const u8, 1);
        out[0] = msg;
        return out;
    }

    pub fn indexed_doc_count(self: *HistoryIndex) u64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var total: u64 = 0;
        for (self.segs.items) |sf| total += sf.doc_count;
        return total;
    }

    pub fn search(
        self: *HistoryIndex,
        arena: std.mem.Allocator,
        query_text: []const u8,
        mode: segment.QueryMode,
        filters: segment.Filters,
        limit: usize,
    ) !HitsResult {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var total_docs_hint: u64 = 0;
        for (self.segs.items) |sf| total_docs_hint += sf.doc_count;
        if (limit == 0 or self.segs.items.len == 0) {
            return .{ .hits = &.{}, .indexed_docs = total_docs_hint };
        }
        const qterms = try segment.parse_query_terms(arena, query_text, mode);
        if (qterms.len == 0) {
            return .{ .hits = &.{}, .indexed_docs = total_docs_hint };
        }

        var words: std.ArrayList([]const u8) = .empty;
        for (qterms) |qt| {
            for (qt) |w| try words.append(arena, w);
        }

        const Candidate = struct {
            seg_idx: usize,
            doc_idx: u32,
            doc_id: u64,
            doc_len: u32,
            score: f64 = 0,
            tfs: []u32,
        };
        var candidates: std.ArrayList(Candidate) = .empty;
        const dfs = try arena.alloc(u64, qterms.len);
        @memset(dfs, 0);
        const need: usize = if (mode == .any) 1 else qterms.len;

        var total_docs: u64 = 0;
        var total_len: u64 = 0;
        var seg_arena_st = std.heap.ArenaAllocator.init(self.gpa);
        defer seg_arena_st.deinit();

        // Stream one cold segment from disk at a time; compute BM25 stats strictly over filtered docs.
        for (self.segs.items, 0..) |*sf, seg_idx| {
            if (!seg_can_match_filters(sf, filters)) continue;
            const raw = self.dir.readFileAlloc(self.io, sf.filename, self.gpa, .limited(128 << 20)) catch continue;
            defer self.gpa.free(raw);
            var seg = segment.decode_segment(self.gpa, raw) catch continue;
            defer seg.deinit(self.gpa);
            if (!sf.meta_loaded) populate_meta_from_seg(self.gpa, sf, &seg);

            _ = seg_arena_st.reset(.retain_capacity);
            const sa = seg_arena_st.allocator();

            const doc_pass = try sa.alloc(bool, seg.docs.len);
            var seg_pass_count: u64 = 0;
            for (seg.docs, 0..) |doc_meta, di| {
                const ok = segment.pass_filters(&seg, doc_meta, filters);
                doc_pass[di] = ok;
                if (ok) {
                    seg_pass_count += 1;
                    total_docs += 1;
                    total_len += doc_meta.len;
                }
            }
            if (seg_pass_count == 0) continue;

            const DocAcc = struct { tfs: []u32, matched: usize };
            var acc: std.AutoHashMapUnmanaged(u32, DocAcc) = .empty;

            for (qterms, 0..) |qt, qi| {
                const matches = try segment.match_qterm_in_seg(sa, &seg, qt);
                for (matches) |m| {
                    if (!doc_pass[m.doc_idx]) continue;
                    dfs[qi] += 1;
                    const gop = try acc.getOrPut(sa, m.doc_idx);
                    if (!gop.found_existing) {
                        const tf_buf = try sa.alloc(u32, qterms.len);
                        @memset(tf_buf, 0);
                        gop.value_ptr.* = .{ .tfs = tf_buf, .matched = 0 };
                    }
                    if (gop.value_ptr.tfs[qi] == 0) gop.value_ptr.matched += 1;
                    gop.value_ptr.tfs[qi] += m.tf;
                }
            }

            var it = acc.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.matched < need) continue;
                const d = seg.docs[e.key_ptr.*];
                const tfs_copy = try arena.dupe(u32, e.value_ptr.tfs);
                try candidates.append(arena, .{
                    .seg_idx = seg_idx,
                    .doc_idx = e.key_ptr.*,
                    .doc_id = d.id,
                    .doc_len = d.len,
                    .tfs = tfs_copy,
                });
            }
        }

        if (total_docs == 0 or candidates.items.len == 0) {
            return .{ .hits = &.{}, .indexed_docs = total_docs_hint };
        }

        const n_f: f64 = @floatFromInt(total_docs);
        const avgdl: f64 = @max(@as(f64, @floatFromInt(total_len)) / n_f, 1.0);
        for (candidates.items) |*cand| {
            var score: f64 = 0;
            const dl_f: f64 = @floatFromInt(cand.doc_len);
            const norm = segment.bm25_k1 * (1.0 - segment.bm25_b + segment.bm25_b * dl_f / avgdl);
            for (0..qterms.len) |qi| {
                const tf = cand.tfs[qi];
                if (tf == 0) continue;
                const df_f: f64 = @floatFromInt(dfs[qi]);
                const idf = @log(1.0 + (n_f - df_f + 0.5) / (df_f + 0.5));
                const tf_f: f64 = @floatFromInt(tf);
                score += idf * tf_f * (segment.bm25_k1 + 1.0) / (tf_f + norm);
            }
            cand.score = score;
        }

        std.mem.sort(Candidate, candidates.items, {}, struct {
            fn less(_: void, a: Candidate, b: Candidate) bool {
                if (a.score != b.score) return a.score > b.score;
                return a.doc_id > b.doc_id;
            }
        }.less);

        // Materialize snippets and strings only for the top-limit winners, reading each winning segment once.
        const out_n = @min(limit, candidates.items.len);
        const WinnerRef = struct {
            out_idx: usize,
            seg_idx: usize,
            doc_idx: u32,
            score: f64,
        };
        const winner_refs = try arena.alloc(WinnerRef, out_n);
        for (candidates.items[0..out_n], 0..) |c, i| {
            winner_refs[i] = .{
                .out_idx = i,
                .seg_idx = c.seg_idx,
                .doc_idx = c.doc_idx,
                .score = c.score,
            };
        }
        std.mem.sort(WinnerRef, winner_refs, {}, struct {
            fn less(_: void, a: WinnerRef, b: WinnerRef) bool {
                if (a.seg_idx != b.seg_idx) return a.seg_idx < b.seg_idx;
                return a.doc_idx < b.doc_idx;
            }
        }.less);

        var out_hits = try arena.alloc(Hit, out_n);
        const filled = try arena.alloc(bool, out_n);
        @memset(filled, false);
        var filled_count: usize = 0;

        var gi: usize = 0;
        while (gi < winner_refs.len) {
            const seg_idx = winner_refs[gi].seg_idx;
            var ge = gi + 1;
            while (ge < winner_refs.len and winner_refs[ge].seg_idx == seg_idx) : (ge += 1) {}
            const group = winner_refs[gi..ge];
            gi = ge;

            const sf = &self.segs.items[seg_idx];
            const raw = self.dir.readFileAlloc(self.io, sf.filename, self.gpa, .limited(128 << 20)) catch continue;
            defer self.gpa.free(raw);
            var seg = segment.decode_segment(self.gpa, raw) catch continue;
            defer seg.deinit(self.gpa);

            for (group) |wr| {
                if (wr.doc_idx >= seg.docs.len) continue;
                const d = seg.docs[wr.doc_idx];
                const txt = seg.doc_text(d);
                const snip = try segment.build_snippet(arena, txt, words.items);
                const files = try arena.alloc([]const u8, d.file_syms.len);
                for (d.file_syms, 0..) |fs, fi| files[fi] = try arena.dupe(u8, seg.sym(fs));
                const slv = if (d.sleeve_sym) |ss| try arena.dupe(u8, seg.sym(ss)) else "";
                out_hits[wr.out_idx] = .{
                    .doc_id = d.id,
                    .sleeve_id = slv,
                    .sleeve = slv,
                    .harness = d.harness,
                    .session = try arena.dupe(u8, seg.sym(d.session_sym)),
                    .turn = d.turn,
                    .role = d.role,
                    .time_ms = d.time_ms,
                    .tool = if (d.tool_sym) |ts| try arena.dupe(u8, seg.sym(ts)) else null,
                    .files = files,
                    .path = try arena.dupe(u8, seg.sym(d.source_sym)),
                    .offset = d.offset,
                    .score = wr.score,
                    .snippet = snip.text,
                    .highlights = snip.highlights,
                };
                filled[wr.out_idx] = true;
                filled_count += 1;
            }
        }

        if (filled_count < out_n) {
            var w: usize = 0;
            for (0..out_n) |i| {
                if (filled[i]) {
                    out_hits[w] = out_hits[i];
                    w += 1;
                }
            }
            out_hits = out_hits[0..w];
        }
        return .{ .hits = out_hits, .indexed_docs = total_docs_hint };
    }

    pub fn read_docs(
        self: *HistoryIndex,
        arena: std.mem.Allocator,
        doc_id: ?u64,
        session_filter: ?[]const u8,
        from_turn: u64,
        to_turn: ?u64,
        after_doc: ?u64,
        limit: usize,
        allowed_sleeves: ?[]const []const u8,
    ) !ReadResult {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var list: std.ArrayList(DocView) = .empty;
        var more = false;

        outer: for (self.segs.items) |*sf| {
            if (sf.doc_count == 0) continue;
            // Only prune by allowed_sleeves when doc_id is null so PermissionDenied stays exact.
            if (doc_id == null) {
                if (allowed_sleeves) |allowed| {
                    if (!seg_can_match_sleeves(sf, allowed)) continue;
                }
            }
            const raw = self.dir.readFileAlloc(self.io, sf.filename, self.gpa, .limited(128 << 20)) catch continue;
            defer self.gpa.free(raw);
            var seg = segment.decode_segment(self.gpa, raw) catch continue;
            defer seg.deinit(self.gpa);
            if (!sf.meta_loaded) populate_meta_from_seg(self.gpa, sf, &seg);

            const s = &seg;
            for (s.docs) |d| {
                if (doc_id) |want_id| {
                    if (d.id != want_id) continue;
                } else {
                    if (session_filter) |want_sess| {
                        if (!std.mem.eql(u8, s.sym(d.session_sym), want_sess)) continue;
                    }
                    if (d.turn < from_turn) continue;
                    if (to_turn) |tt| {
                        if (d.turn > tt) continue;
                    }
                    if (after_doc) |ad| {
                        if (d.id <= ad) continue;
                    }
                }
                if (allowed_sleeves) |allowed| {
                    const sl_ok = blk: {
                        const ss = d.sleeve_sym orelse break :blk false;
                        const sl_name = s.sym(ss);
                        for (allowed) |want| {
                            if (std.mem.eql(u8, sl_name, want)) break :blk true;
                        }
                        break :blk false;
                    };
                    if (!sl_ok) {
                        if (doc_id != null) return error.PermissionDenied;
                        continue;
                    }
                }
                if (list.items.len >= limit) {
                    more = true;
                    break :outer;
                }
                var files = try arena.alloc([]const u8, d.file_syms.len);
                for (d.file_syms, 0..) |fs, fi| files[fi] = try arena.dupe(u8, s.sym(fs));
                const slv = if (d.sleeve_sym) |ss| try arena.dupe(u8, s.sym(ss)) else "";
                try list.append(arena, .{
                    .doc_id = d.id,
                    .sleeve_id = slv,
                    .sleeve = slv,
                    .harness = d.harness,
                    .session = try arena.dupe(u8, s.sym(d.session_sym)),
                    .turn = d.turn,
                    .role = d.role,
                    .time_ms = d.time_ms,
                    .tool = if (d.tool_sym) |ts| try arena.dupe(u8, s.sym(ts)) else null,
                    .files = files,
                    .path = try arena.dupe(u8, s.sym(d.source_sym)),
                    .offset = d.offset,
                    .text = try arena.dupe(u8, s.doc_text(d)),
                });
                if (doc_id != null) break :outer;
            }
        }

        return .{ .docs = list.items, .more = more };
    }
};

fn has_path_component(path: []const u8, want: []const u8) bool {
    var i: usize = 0;
    while (i < path.len) {
        while (i < path.len and (path[i] == '/' or path[i] == '\\')) : (i += 1) {}
        if (i >= path.len) break;
        const start = i;
        while (i < path.len and path[i] != '/' and path[i] != '\\') : (i += 1) {}
        if (std.mem.eql(u8, path[start..i], want)) return true;
    }
    return false;
}

fn is_hub_owned_native_file(kind: SourceKind, base: []const u8) bool {
    if (kind == .hub) return false;
    const stem = std.fs.path.stem(base);
    if (std.mem.startsWith(u8, stem, "slv-") or std.mem.startsWith(u8, stem, "envoy-")) {
        return true;
    }
    if (kind == .pi) {
        // Pi session files follow <timestamp>_<session-id>.jsonl.
        if (std.mem.findScalar(u8, stem, '_')) |us| {
            const sid = stem[us + 1 ..];
            if (std.mem.startsWith(u8, sid, "slv-") or std.mem.startsWith(u8, sid, "envoy-")) {
                return true;
            }
        }
    }
    return false;
}

fn should_skip_source(path: []const u8, kind: SourceKind) bool {
    const base = std.fs.path.basename(path);
    if (kind == .grok) {
        if (has_path_component(path, "memtrace")) return true;
        if (!std.mem.eql(u8, base, "chat_history.jsonl")) return true;
    }
    return is_hub_owned_native_file(kind, base);
}

fn is_source_missing(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return false,
    };
    return false;
}

fn free_seg_meta(gpa: std.mem.Allocator, sf: *SegFile) void {
    if (sf.sleeves.len > 0) {
        for (sf.sleeves) |s| gpa.free(s);
        gpa.free(sf.sleeves);
    }
    sf.sleeves = &.{};
    sf.sleeves_overflow = false;
    sf.meta_loaded = false;
    sf.min_time_ms = 0;
    sf.max_time_ms = 0;
    sf.harness_mask = 0;
    sf.has_unassigned_harness = false;
}

fn record_meta_sleeve(
    gpa: std.mem.Allocator,
    sleeves: *std.ArrayList([]const u8),
    overflow: *bool,
    name: []const u8,
) void {
    if (overflow.*) return;
    for (sleeves.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    if (sleeves.items.len >= max_cached_sleeves) {
        overflow.* = true;
        return;
    }
    const dup = gpa.dupe(u8, name) catch {
        overflow.* = true;
        return;
    };
    sleeves.append(gpa, dup) catch {
        gpa.free(dup);
        overflow.* = true;
    };
}

fn populate_meta_from_docs(
    gpa: std.mem.Allocator,
    sf: *SegFile,
    docs: []const segment.SegmentInputDoc,
) void {
    free_seg_meta(gpa, sf);
    var sleeves: std.ArrayList([]const u8) = .empty;
    var overflow = false;
    var min_t: u64 = 0;
    var max_t: u64 = 0;
    var mask: u8 = 0;
    var unassigned = false;

    for (docs, 0..) |d, i| {
        if (i == 0 or d.time_ms < min_t) min_t = d.time_ms;
        if (i == 0 or d.time_ms > max_t) max_t = d.time_ms;
        if (d.harness) |h| {
            const hb = @backingInt(h);
            if (hb < 8) mask |= @as(u8, 1) << @intCast(hb);
        } else {
            unassigned = true;
        }
        if (d.sleeve) |sl| record_meta_sleeve(gpa, &sleeves, &overflow, sl);
    }

    finish_seg_meta(gpa, sf, min_t, max_t, mask, unassigned, &sleeves, overflow);
}

fn populate_meta_from_seg(
    gpa: std.mem.Allocator,
    sf: *SegFile,
    seg: *const segment.Segment,
) void {
    free_seg_meta(gpa, sf);
    var sleeves: std.ArrayList([]const u8) = .empty;
    var overflow = false;
    var min_t: u64 = 0;
    var max_t: u64 = 0;
    var mask: u8 = 0;
    var unassigned = false;

    for (seg.docs, 0..) |d, i| {
        if (i == 0 or d.time_ms < min_t) min_t = d.time_ms;
        if (i == 0 or d.time_ms > max_t) max_t = d.time_ms;
        if (d.harness) |h| {
            const hb = @backingInt(h);
            if (hb < 8) mask |= @as(u8, 1) << @intCast(hb);
        } else {
            unassigned = true;
        }
        if (d.sleeve_sym) |ss| record_meta_sleeve(gpa, &sleeves, &overflow, seg.sym(ss));
    }

    finish_seg_meta(gpa, sf, min_t, max_t, mask, unassigned, &sleeves, overflow);
}

fn finish_seg_meta(
    gpa: std.mem.Allocator,
    sf: *SegFile,
    min_t: u64,
    max_t: u64,
    mask: u8,
    unassigned: bool,
    sleeves: *std.ArrayList([]const u8),
    overflow: bool,
) void {
    sf.min_time_ms = min_t;
    sf.max_time_ms = max_t;
    sf.harness_mask = mask;
    sf.has_unassigned_harness = unassigned;
    if (overflow) {
        for (sleeves.items) |s| gpa.free(s);
        sleeves.deinit(gpa);
        sf.sleeves = &.{};
        sf.sleeves_overflow = true;
    } else if (sleeves.items.len == 0) {
        sleeves.deinit(gpa);
        sf.sleeves = &.{};
        sf.sleeves_overflow = false;
    } else {
        sf.sleeves = sleeves.toOwnedSlice(gpa) catch {
            for (sleeves.items) |s| gpa.free(s);
            sleeves.deinit(gpa);
            sf.sleeves = &.{};
            sf.sleeves_overflow = true;
            sf.meta_loaded = true;
            return;
        };
        sf.sleeves_overflow = false;
    }
    sf.meta_loaded = true;
}

fn seg_can_match_sleeves(sf: *const SegFile, want_sleeves: []const []const u8) bool {
    if (sf.doc_count == 0) return false;
    if (want_sleeves.len == 0) return false;
    if (!sf.meta_loaded or sf.sleeves_overflow) return true;
    if (sf.sleeves.len == 0) return false;
    for (want_sleeves) |want| {
        for (sf.sleeves) |have| {
            if (std.mem.eql(u8, want, have)) return true;
        }
    }
    return false;
}

fn seg_can_match_filters(sf: *const SegFile, filters: segment.Filters) bool {
    if (sf.doc_count == 0) return false;
    if (!sf.meta_loaded) return true;
    if (filters.since_ms) |since| {
        if (sf.max_time_ms < since) return false;
    }
    if (filters.until_ms) |until| {
        if (sf.min_time_ms > until) return false;
    }
    if (filters.harness) |h| {
        const hb = @backingInt(h);
        if (hb < 8 and (sf.harness_mask & (@as(u8, 1) << @intCast(hb))) == 0) return false;
    }
    if (filters.sleeves.len > 0) {
        if (!seg_can_match_sleeves(sf, filters.sleeves)) return false;
    }
    return true;
}

fn fmt_bytes_summary(arena: std.mem.Allocator, bytes: u64) ![]const u8 {
    if (bytes >= 1024 * 1024) {
        return std.fmt.allocPrint(arena, "{d} MiB", .{bytes / (1024 * 1024)});
    }
    if (bytes >= 1024) {
        return std.fmt.allocPrint(arena, "{d} KiB", .{bytes / 1024});
    }
    return std.fmt.allocPrint(arena, "{d} B", .{bytes});
}

fn write_file_durable(dir: std.Io.Dir, io: std.Io, sub_path: []const u8, data: []const u8) !void {
    var f = try dir.createFile(io, sub_path, .{ .read = true, .truncate = true });
    errdefer dir.deleteFile(io, sub_path) catch {};
    errdefer f.close(io);
    try f.writePositionalAll(io, data, 0);
    try f.sync(io);
    f.close(io);
}

fn write_file_atomic(
    dir: std.Io.Dir,
    io: std.Io,
    tmp_name: []const u8,
    final_name: []const u8,
    data: []const u8,
) !void {
    try write_file_durable(dir, io, tmp_name, data);
    var renamed = false;
    errdefer if (!renamed) dir.deleteFile(io, tmp_name) catch {};
    try std.Io.Dir.rename(dir, tmp_name, dir, final_name, io);
    renamed = true;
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
            else => return,
        }
    }
}

fn parse_seg_filename(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "seg-") or !std.mem.endsWith(u8, name, ".ptseg")) return null;
    const mid = name["seg-".len .. name.len - ".ptseg".len];
    if (mid.len == 0) return null;
    for (mid) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(u64, mid, 10) catch null;
}
