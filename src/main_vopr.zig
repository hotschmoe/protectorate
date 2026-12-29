const std = @import("std");
const builtin = @import("builtin");
const tiger = @import("tiger.zig");
const hseg = @import("history/segment.zig");
const htok = @import("history/token.zig");
const hidx = @import("history/index.zig");
const extract = @import("history/extract.zig");
const sim_storage = @import("dst/sim_storage.zig");
const vopr = @import("dst/vopr.zig");

pub const panic = std.debug.FullPanic(vopr.panic_handler);

pub fn main(init: std.process.Init) !u8 {
    vopr.history_sim_hook = verify_history_index_seed;
    return vopr.main(init);
}

fn create_exclusive_tmp_dir(gpa: std.mem.Allocator, io: std.Io, seed: u64, rng: std.Random) ![]u8 {
    const pid: i64 = if (comptime builtin.os.tag == .linux) @intCast(std.os.linux.getpid()) else 0;
    const ts_ms: u64 = @bitCast(std.Io.Clock.real.now(io).toMilliseconds());
    for (0..64) |attempt| {
        const rand_part = rng.int(u64) ^ ts_ms ^ (@as(u64, attempt) *% 0x9e3779b97f4a7c15);
        const path = try std.fmt.allocPrint(gpa, "/tmp/pt-dst-hist-{d}-{x:0>16}-{x}", .{ pid, rand_part, seed });
        errdefer gpa.free(path);
        std.Io.Dir.cwd().createDir(io, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                gpa.free(path);
                continue;
            },
            else => return err,
        };
        return path;
    }
    return error.TempDirExhausted;
}

fn append_hub_line(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    at_ms: u64,
    entry_type: []const u8,
    harness: ?extract.Harness,
    session: ?[]const u8,
    text: ?[]const u8,
    tool_name: ?[]const u8,
) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("at_ms");
    try jw.write(at_ms);
    try jw.objectField("entry");
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write(entry_type);
    if (std.mem.eql(u8, entry_type, "session_info")) {
        if (harness) |h| {
            try jw.objectField("harness");
            try jw.write(h.to_wire());
        }
        if (session) |s| {
            try jw.objectField("native_id");
            try jw.write(s);
        }
    } else if (std.mem.eql(u8, entry_type, "assistant_text")) {
        try jw.objectField("delta");
        try jw.write(false);
        if (text) |t| {
            try jw.objectField("text");
            try jw.write(t);
        }
    } else if (std.mem.eql(u8, entry_type, "user_message")) {
        if (text) |t| {
            try jw.objectField("text");
            try jw.write(t);
        }
    } else if (std.mem.eql(u8, entry_type, "tool_call")) {
        try jw.objectField("name");
        try jw.write(tool_name orelse "bash");
        try jw.objectField("summary");
        try jw.write(text orelse "");
        try jw.objectField("input");
        try jw.beginObject();
        try jw.objectField("command");
        try jw.write(text orelse "");
        try jw.endObject();
    }
    try jw.endObject();
    try jw.endObject();
    try out.appendSlice(gpa, aw.written());
    try out.append(gpa, '\n');
}

fn expect_idx_hits_eq_oracle(got: []const hidx.Hit, want: []const hseg.SearchHit) void {
    tiger.assert(got.len == want.len);
    for (got, want) |a, b| {
        tiger.assert(a.doc_id == b.doc_id);
        tiger.assert(@abs(a.score - b.score) <= 1e-9);
        tiger.assert(std.mem.eql(u8, a.snippet, b.snippet_text));
        tiger.assert(a.highlights.len == b.highlights.len);
        for (a.highlights, b.highlights) |ha, hb| {
            tiger.assert(ha.start == hb.start and ha.end == hb.end);
        }
    }
}

fn expect_search_hits_eq(a_list: []const hseg.SearchHit, b_list: []const hseg.SearchHit) void {
    tiger.assert(a_list.len == b_list.len);
    for (a_list, b_list) |a, b| {
        tiger.assert(a.doc_id == b.doc_id);
        tiger.assert(@abs(a.score - b.score) <= 1e-9);
        tiger.assert(std.mem.eql(u8, a.snippet_text, b.snippet_text));
        tiger.assert(a.highlights.len == b.highlights.len);
        for (a.highlights, b.highlights) |ha, hb| {
            tiger.assert(ha.start == hb.start and ha.end == hb.end);
        }
    }
}

fn verify_history_index_seed(gpa: std.mem.Allocator, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x517cc1b727220a95);
    const rng = prng.random();

    var q_arena = std.heap.ArenaAllocator.init(gpa);
    defer q_arena.deinit();
    const qa = q_arena.allocator();

    const io = std.Io.Threaded.global_single_threaded.io();
    const tmp_root = try create_exclusive_tmp_dir(gpa, io, seed, rng);
    defer {
        std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
        gpa.free(tmp_root);
    }

    const index_dir = try std.fs.path.join(qa, &.{ tmp_root, "index" });
    const transcripts_dir = try std.fs.path.join(qa, &.{ tmp_root, "transcripts" });
    try std.Io.Dir.cwd().createDir(io, transcripts_dir, .default_dir);

    const sleeves = [_][]const u8{ "sl-a", "sl-b", "sl-c" };
    const harnesses = [_]extract.Harness{ .pi_local, .claude, .codex };
    const sessions = [_][]const u8{ "sess-1", "sess-2", "sess-3" };
    const vocab = [_][]const u8{
        "alpha",
        "bravo",
        "engine",
        "noiseHandshake",
        "snake_case_token",
        "zig build check",
        "搜索引擎",
        "搜索",
        "索引",
        "中文",
        "東京タワー",
        "한국어검색",
        "useRust语言fooBar",
    };

    // >200 byte consecutive Han paragraph (70 chars = 210 bytes) with a unique tail bigram.
    const long_cjk_para = "一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十龍鳳";
    tiger.assert(long_cjk_para.len > htok.max_run);

    var file_bufs: [sleeves.len]std.ArrayList(u8) = .{ .empty, .empty, .empty };
    defer for (&file_bufs) |*fb| fb.deinit(gpa);

    var expected_docs: u64 = 0;
    var ts_cursor: u64 = 1_700_000_000_000;

    for (sleeves, 0..) |_, si| {
        const h = harnesses[si % harnesses.len];
        const sess = sessions[rng.uintLessThan(usize, sessions.len)];
        ts_cursor += 100;
        try append_hub_line(gpa, &file_bufs[si], ts_cursor, "session_info", h, sess, null, null);
    }

    const inv_joined_si = rng.uintLessThan(usize, sleeves.len);
    const inv_spaced_si = (inv_joined_si + 1) % sleeves.len;
    const inv_single_si = rng.uintLessThan(usize, sleeves.len);
    const inv_long_si = rng.uintLessThan(usize, sleeves.len);

    ts_cursor += 500;
    try append_hub_line(gpa, &file_bufs[inv_joined_si], ts_cursor, "assistant_text", null, null, "marker_joined 搜索引擎技术 noiseHandshake", null);
    expected_docs += 1;

    ts_cursor += 500;
    try append_hub_line(gpa, &file_bufs[inv_spaced_si], ts_cursor, "user_message", null, null, "marker_spaced 搜索 索引 snake_case_token", null);
    expected_docs += 1;

    ts_cursor += 500;
    try append_hub_line(gpa, &file_bufs[inv_single_si], ts_cursor, "assistant_text", null, null, "marker_single 中文 東京タワー 한국어검색", null);
    expected_docs += 1;

    ts_cursor += 500;
    try append_hub_line(gpa, &file_bufs[inv_long_si], ts_cursor, "assistant_text", null, null, long_cjk_para, null);
    expected_docs += 1;

    const extra_docs = 6 + rng.uintLessThan(usize, 8);
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);
    for (0..extra_docs) |_| {
        const si = rng.uintLessThan(usize, sleeves.len);
        const role_pick = rng.uintLessThan(u8, 3);
        const n_words = 2 + rng.uintLessThan(usize, 4);
        line_buf.clearRetainingCapacity();
        for (0..n_words) |wi| {
            if (wi > 0) try line_buf.append(gpa, ' ');
            const tok = vocab[rng.uintLessThan(usize, vocab.len)];
            try line_buf.appendSlice(gpa, tok);
        }
        ts_cursor += 250 + rng.uintLessThan(u64, 500);
        switch (role_pick) {
            0 => try append_hub_line(gpa, &file_bufs[si], ts_cursor, "user_message", null, null, line_buf.items, null),
            1 => try append_hub_line(gpa, &file_bufs[si], ts_cursor, "assistant_text", null, null, line_buf.items, null),
            else => try append_hub_line(gpa, &file_bufs[si], ts_cursor, "tool_call", null, null, line_buf.items, "bash"),
        }
        expected_docs += 1;
    }

    var t_dir = try std.Io.Dir.cwd().openDir(io, transcripts_dir, .{});
    defer t_dir.close(io);
    for (sleeves, 0..) |slv, si| {
        const fname = try std.fmt.allocPrint(qa, "{s}.jsonl", .{slv});
        var f = try t_dir.createFile(io, fname, .{ .read = true, .truncate = true });
        defer f.close(io);
        try f.writePositionalAll(io, file_bufs[si].items, 0);
    }

    var idx = try hidx.HistoryIndex.open(gpa, io, index_dir);
    defer idx.deinit();

    const first_added = idx.ingest_roots(null, transcripts_dir);
    tiger.assert(first_added == expected_docs);
    tiger.assert(idx.indexed_doc_count() == expected_docs);

    ts_cursor += 1_000;
    try append_hub_line(gpa, &file_bufs[0], ts_cursor, "assistant_text", null, null, "tail_append_token alpha engine zig build check", null);
    expected_docs += 1;
    {
        const fname = "sl-a.jsonl";
        var f = try t_dir.createFile(io, fname, .{ .read = true, .truncate = true });
        defer f.close(io);
        try f.writePositionalAll(io, file_bufs[0].items, 0);
    }
    const tail_added = idx.ingest_roots(null, transcripts_dir);
    tiger.assert(tail_added == 1);
    tiger.assert(idx.indexed_doc_count() == expected_docs);

    const compacted = try idx.compact_segments();
    tiger.assert(compacted >= 1);
    tiger.assert(idx.indexed_doc_count() == expected_docs);

    const rb = try idx.rebuild_with_roots(null, transcripts_dir);
    tiger.assert(rb.indexed_docs == expected_docs);
    tiger.assert(rb.new_segments >= 1);
    tiger.assert(!idx.needs_rebuild());
    tiger.assert(idx.indexed_doc_count() == expected_docs);

    var ref_segs = try gpa.alloc(hseg.Segment, idx.segs.items.len);
    var ref_loaded: usize = 0;
    defer {
        for (ref_segs[0..ref_loaded]) |*s| s.deinit(gpa);
        gpa.free(ref_segs);
    }
    var i_dir = try std.Io.Dir.cwd().openDir(io, index_dir, .{});
    defer i_dir.close(io);
    for (idx.segs.items, 0..) |sf, si| {
        const raw = try i_dir.readFileAlloc(io, sf.filename, gpa, .limited(128 << 20));
        defer gpa.free(raw);
        ref_segs[si] = try hseg.decode_segment(gpa, raw);
        ref_loaded += 1;
    }

    {
        const phrase_res = try idx.search(qa, "搜索引", .phrase, .{}, 50);
        var saw_joined = false;
        for (phrase_res.hits) |h| {
            if (std.mem.find(u8, h.snippet, "marker_joined") != null) saw_joined = true;
            tiger.assert(std.mem.find(u8, h.snippet, "marker_spaced") == null);
        }
        tiger.assert(saw_joined);

        const single_res = try idx.search(qa, "中", .all, .{}, 50);
        var saw_single = false;
        for (single_res.hits) |h| {
            if (std.mem.find(u8, h.snippet, "marker_single") != null) saw_single = true;
        }
        tiger.assert(saw_single);

        const tail_res = try idx.search(qa, "龍鳳", .all, .{}, 50);
        tiger.assert(tail_res.hits.len == 1);
        const tail_phrase = try idx.search(qa, "龍鳳", .phrase, .{}, 50);
        tiger.assert(tail_phrase.hits.len == 1);
    }

    const q_pool = [_][]const u8{
        "alpha",
        "engine",
        "noiseHandshake",
        "snake_case_token",
        "zig build check",
        "check zig",
        "搜索",
        "索引",
        "搜索引",
        "搜索引擎",
        "中",
        "タワ",
        "어검",
        "龍鳳",
        "missingwordxyz",
        "tail_append_token",
    };
    const modes = [_]hseg.QueryMode{ .all, .any, .phrase };
    const roles_pool = [_]extract.Role{ .user, .assistant, .tool_call };
    for (0..24) |_| {
        const w1 = q_pool[rng.uintLessThan(usize, q_pool.len)];
        const q = if (rng.boolean())
            try std.fmt.allocPrint(qa, "{s} {s}", .{ w1, q_pool[rng.uintLessThan(usize, q_pool.len)] })
        else
            w1;
        const mode = modes[rng.uintLessThan(usize, modes.len)];
        var filters: hseg.Filters = .{};
        if (rng.uintLessThan(u8, 4) == 0) {
            const sl_one = try qa.alloc([]const u8, 1);
            sl_one[0] = sleeves[rng.uintLessThan(usize, sleeves.len)];
            filters.sleeves = sl_one;
        }
        if (rng.uintLessThan(u8, 4) == 0) {
            filters.harness = harnesses[rng.uintLessThan(usize, harnesses.len)];
        }
        if (rng.uintLessThan(u8, 5) == 0) {
            filters.session = sessions[rng.uintLessThan(usize, sessions.len)];
        }
        if (rng.uintLessThan(u8, 5) == 0) {
            const r_one = try qa.alloc(extract.Role, 1);
            r_one[0] = roles_pool[rng.uintLessThan(usize, roles_pool.len)];
            filters.roles = r_one;
        }
        if (rng.uintLessThan(u8, 4) == 0) {
            filters.since_ms = 1_700_000_000_000 + rng.uintLessThan(u64, 3_000);
            filters.until_ms = ts_cursor;
        }
        const limit = 1 + rng.uintLessThan(usize, 10);

        const got = try idx.search(qa, q, mode, filters, limit);
        tiger.assert(got.indexed_docs == expected_docs);
        const want = try sim_storage.full_decode_filtered_oracle(gpa, qa, ref_segs, q, mode, filters, limit);
        expect_idx_hits_eq_oracle(got.hits, want);

        const filters_active = filters.sleeves.len > 0 or
            filters.session != null or
            filters.harness != null or
            filters.since_ms != null or
            filters.until_ms != null or
            filters.roles.len > 0;
        if (!filters_active) {
            const bm = try hseg.bm25_search(qa, ref_segs, q, mode, filters, limit);
            expect_search_hits_eq(bm, want);
        }
    }

    tiger.assert(idx.segs.items.len > 0);
    const corrupt_si = rng.uintLessThan(usize, idx.segs.items.len);
    const corrupt_name = try qa.dupe(u8, idx.segs.items[corrupt_si].filename);
    const orig_bytes = try i_dir.readFileAlloc(io, corrupt_name, gpa, .limited(128 << 20));
    defer gpa.free(orig_bytes);
    tiger.assert(orig_bytes.len >= hseg.seg_header_len + hseg.seg_footer_len);

    var s4_off: u64 = hseg.seg_header_len;
    for (0..4) |k| {
        s4_off += std.mem.readInt(u64, orig_bytes[24 + 8 * k ..][0..8], .little);
    }
    const s4_len = std.mem.readInt(u64, orig_bytes[24 + 8 * 4 ..][0..8], .little);
    tiger.assert(s4_len > 0);

    const corrupt_bytes = try gpa.dupe(u8, orig_bytes);
    defer gpa.free(corrupt_bytes);
    const flip_at: usize = @intCast(s4_off + rng.uintLessThan(u64, s4_len));
    corrupt_bytes[flip_at] ^= 0x5a;
    tiger.assert(corrupt_bytes.len == orig_bytes.len);

    if (hseg.decode_segment(gpa, corrupt_bytes)) |*bad| {
        @constCast(bad).deinit(gpa);
        tiger.assert(false);
    } else |_| {}

    {
        var cf = try i_dir.createFile(io, corrupt_name, .{ .read = true, .truncate = true });
        defer cf.close(io);
        try cf.writePositionalAll(io, corrupt_bytes, 0);
    }
    {
        var fresh_idx = try hidx.HistoryIndex.open(gpa, io, index_dir);
        defer fresh_idx.deinit();
        const res = try fresh_idx.search(qa, "alpha engine 搜索 中文 龍鳳", .any, .{}, 50);
        for (res.hits) |h| {
            for (ref_segs[corrupt_si].docs) |cd| {
                tiger.assert(h.doc_id != cd.id);
            }
        }
    }
    {
        var rf = try i_dir.createFile(io, corrupt_name, .{ .read = true, .truncate = true });
        defer rf.close(io);
        try rf.writePositionalAll(io, orig_bytes, 0);
    }

    // Legacy v1 -> v2 tokenizer migration state machine check.
    {
        const migrate_dir = try std.fs.path.join(qa, &.{ tmp_root, "migrate_idx" });
        try std.Io.Dir.cwd().createDir(io, migrate_dir, .default_dir);
        var m_dir = try std.Io.Dir.cwd().openDir(io, migrate_dir, .{});
        defer m_dir.close(io);
        {
            var mf = try m_dir.createFile(io, "manifest.json", .{ .read = true, .truncate = true });
            defer mf.close(io);
            const legacy_manifest = "{\"next_doc_id\":1,\"next_seg_id\":1,\"segments\":[],\"sources\":[]}";
            try mf.writePositionalAll(io, legacy_manifest, 0);
        }
        var mig_idx = try hidx.HistoryIndex.open(gpa, io, migrate_dir);
        defer mig_idx.deinit();
        tiger.assert(mig_idx.needs_rebuild());
        const mrb = try mig_idx.rebuild_with_roots(null, transcripts_dir);
        tiger.assert(mrb.indexed_docs == expected_docs);
        tiger.assert(!mig_idx.needs_rebuild());
        tiger.assert(mig_idx.indexed_doc_count() == expected_docs);
    }

    // Budget-triggered eviction during incremental ingestion (HIST-08 regression guard).
    {
        const evict_dir = try std.fs.path.join(qa, &.{ tmp_root, "evict_idx" });
        const evict_tx_dir = try std.fs.path.join(qa, &.{ tmp_root, "evict_tx" });
        try std.Io.Dir.cwd().createDir(io, evict_tx_dir, .default_dir);
        var et_dir = try std.Io.Dir.cwd().openDir(io, evict_tx_dir, .{});
        defer et_dir.close(io);

        var ev_buf: std.ArrayList(u8) = .empty;
        defer ev_buf.deinit(gpa);
        var ev_ts: u64 = 1_710_000_000_000;
        var ev_idx = try hidx.HistoryIndex.open(gpa, io, evict_dir);
        defer ev_idx.deinit();
        ev_idx.max_bytes = 2048;

        for (0..4) |fi| {
            ev_buf.clearRetainingCapacity();
            ev_ts += 100;
            try append_hub_line(gpa, &ev_buf, ev_ts, "session_info", .claude, "ev-sess", null, null);
            for (0..12) |li| {
                ev_ts += 50;
                const txt = try std.fmt.allocPrint(qa, "evict_tok_{x}_{d}_{d}_{x}", .{
                    rng.int(u64),
                    fi,
                    li,
                    rng.int(u64),
                });
                try append_hub_line(gpa, &ev_buf, ev_ts, "assistant_text", null, null, txt, null);
            }
            const fname = try std.fmt.allocPrint(qa, "ev-{d}.jsonl", .{fi});
            var f = try et_dir.createFile(io, fname, .{ .read = true, .truncate = true });
            defer f.close(io);
            try f.writePositionalAll(io, ev_buf.items, 0);
            _ = ev_idx.ingest_roots(null, evict_tx_dir);
        }
        // Incremental append to push another segment through eviction.
        ev_buf.clearRetainingCapacity();
        {
            const prev = try et_dir.readFileAlloc(io, "ev-0.jsonl", gpa, .limited(4 << 20));
            defer gpa.free(prev);
            try ev_buf.appendSlice(gpa, prev);
        }
        for (0..12) |li| {
            ev_ts += 50;
            const txt = try std.fmt.allocPrint(qa, "evict_append_{x}_{d}_{x}", .{
                rng.int(u64),
                li,
                rng.int(u64),
            });
            try append_hub_line(gpa, &ev_buf, ev_ts, "assistant_text", null, null, txt, null);
        }
        {
            var f = try et_dir.createFile(io, "ev-0.jsonl", .{ .read = true, .truncate = true });
            defer f.close(io);
            try f.writePositionalAll(io, ev_buf.items, 0);
        }
        _ = ev_idx.ingest_roots(null, evict_tx_dir);

        tiger.assert(ev_idx.evicted_segments > 0);
        tiger.assert(ev_idx.total_seg_bytes <= ev_idx.max_bytes or ev_idx.segs.items.len == 1);

        var reopened = try hidx.HistoryIndex.open(gpa, io, evict_dir);
        defer reopened.deinit();
        tiger.assert(reopened.evicted_segments == ev_idx.evicted_segments);
        tiger.assert(reopened.segs.items.len == ev_idx.segs.items.len);
        tiger.assert(reopened.total_seg_bytes == ev_idx.total_seg_bytes);
        _ = try reopened.search(qa, "evict_tok", .any, .{}, 10);
    }
}
