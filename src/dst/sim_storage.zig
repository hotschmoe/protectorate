const std = @import("std");
const tiger = @import("../tiger.zig");
const jcodec = @import("../journal/codec.zig");
const ccodec = @import("../core/codec.zig");
const event = @import("../core/event.zig");
const state = @import("../core/state.zig");
const snapshot = @import("../core/snapshot.zig");
const hseg = @import("../history/segment.zig");
const extract = @import("../history/extract.zig");

pub const SimDisk = struct {
    synced: std.ArrayList(u8) = .empty,
    dirty: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *SimDisk, gpa: std.mem.Allocator) void {
        self.synced.deinit(gpa);
        self.dirty.deinit(gpa);
    }

    pub fn append(self: *SimDisk, gpa: std.mem.Allocator, bytes: []const u8, sync_now: bool) !void {
        if (sync_now) {
            try self.synced.appendSlice(gpa, self.dirty.items);
            self.dirty.clearRetainingCapacity();
            try self.synced.appendSlice(gpa, bytes);
        } else {
            try self.dirty.appendSlice(gpa, bytes);
        }
    }

    pub fn crash_power_loss(self: *SimDisk, rng: std.Random) void {
        if (self.dirty.items.len == 0) return;
        const mode = rng.uintLessThan(u8, 3);
        switch (mode) {
            0 => self.dirty.clearRetainingCapacity(),
            1 => {
                const cut = rng.uintLessThan(usize, self.dirty.items.len);
                self.dirty.items.len = cut;
            },
            2 => {
                const idx = rng.uintLessThan(usize, self.dirty.items.len);
                self.dirty.items[idx] ^= (@as(u8, 1) << rng.int(u3));
            },
            else => unreachable,
        }
    }

    pub fn view_alloc(self: *const SimDisk, gpa: std.mem.Allocator) ![]u8 {
        var out = try gpa.alloc(u8, self.synced.items.len + self.dirty.items.len);
        @memcpy(out[0..self.synced.items.len], self.synced.items);
        @memcpy(out[self.synced.items.len..], self.dirty.items);
        return out;
    }
};

pub fn run_storage_sim(gpa: std.mem.Allocator, seed: u64, steps: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var disk = SimDisk{};
    defer disk.deinit(gpa);

    var synced_count: usize = 0;
    var ev_buf: std.ArrayList(u8) = .empty;
    defer ev_buf.deinit(gpa);
    var frame_buf: std.ArrayList(u8) = .empty;
    defer frame_buf.deinit(gpa);

    const n_frames = @max(@as(usize, 4), @min(steps / 10, 64));
    for (0..n_frames) |i| {
        ev_buf.clearRetainingCapacity();
        frame_buf.clearRetainingCapacity();

        const se = event.StampedEvent{
            .seq = i + 1,
            .ts_ms = @intCast(1_700_000_000_000 + i * 100),
            .event = if ((i % 2) == 0) .{ .stopped = .{ .sleeve_id = "sl-1" } } else .{ .tick = .{} },
        };
        try ccodec.encode_stamped(gpa, se, &ev_buf);
        try jcodec.encode_frame(gpa, ev_buf.items, &frame_buf);

        const do_sync = rng.boolean();
        try disk.append(gpa, frame_buf.items, do_sync);
        if (do_sync) {
            synced_count += 1;
        }
        if ((i % 5) == 4) {
            // Simulate sudden crash on unsynced buffer.
            disk.crash_power_loss(rng);
            const raw = try disk.view_alloc(gpa);
            defer gpa.free(raw);

            const dec = try jcodec.decode_frames(gpa, raw);
            defer gpa.free(dec.frames);
            tiger.assert(dec.frames.len >= synced_count);

            const rec = jcodec.recovery(dec.valid_len, dec.stop, false);
            switch (rec) {
                .clean => |n| tiger.assert(n == raw.len),
                .torn => |t| {
                    tiger.assert(t.prefix == dec.valid_len);
                    tiger.assert(t.prefix >= disk.synced.items.len or t.stop != .crc_mismatch);
                },
                .corrupt => tiger.assert(false),
            }

            // Simulate truncation recovery on torn tail.
            disk.synced.items.len = @min(disk.synced.items.len, dec.valid_len);
            if (dec.valid_len > disk.synced.items.len) {
                try disk.synced.appendSlice(gpa, raw[disk.synced.items.len..dec.valid_len]);
            }
            disk.dirty.clearRetainingCapacity();
            synced_count = dec.frames.len;

            var arena_st = std.heap.ArenaAllocator.init(gpa);
            defer arena_st.deinit();
            for (dec.frames) |payload| {
                _ = try ccodec.decode_stamped(arena_st.allocator(), payload);
            }
        }
    }

    // Also test mid-log corruption detection (valid header + intact frame after corrupted CRC frame).
    var two_frames: std.ArrayList(u8) = .empty;
    defer two_frames.deinit(gpa);
    try jcodec.encode_frame(gpa, "alpha-frame", &two_frames);
    const second_off = two_frames.items.len;
    try jcodec.encode_frame(gpa, "beta-frame-ok", &two_frames);
    two_frames.items[second_off - 2] ^= 0xff; // flip payload byte in frame 1 before frame 2
    const dec2 = try jcodec.decode_frames(gpa, two_frames.items);
    defer gpa.free(dec2.frames);
    tiger.assert(dec2.stop == .crc_mismatch);
    const rec2 = jcodec.recovery(dec2.valid_len, dec2.stop, true);
    switch (rec2) {
        .corrupt => {},
        else => tiger.assert(false),
    }

    // History segment roundtrip + corruption resilience.
    const docs = [_]hseg.SegmentInputDoc{
        .{
            .id = 10,
            .time_ms = 1_700_000_000_100,
            .offset = 0,
            .turn = 1,
            .session = "sess-a",
            .sleeve = "sl-root",
            .source = "/tmp/sess.jsonl",
            .tool = null,
            .harness = .pi_local,
            .role = .assistant,
            .files = &.{"src/core/apply.zig"},
            .text = "Implementing noiseHandshake and history BM25 index in protectorate.",
        },
        .{
            .id = 11,
            .time_ms = 1_700_000_000_200,
            .offset = 128,
            .turn = 2,
            .session = "sess-a",
            .sleeve = "sl-child",
            .source = "/tmp/sess.jsonl",
            .tool = "bash",
            .harness = .claude,
            .role = .tool_call,
            .files = &.{"build.zig"},
            .text = "zig build check-levels",
        },
    };
    const encoded = try hseg.encode_segment(gpa, &docs);
    defer gpa.free(encoded);

    var seg = try hseg.decode_segment(gpa, encoded);
    defer seg.deinit(gpa);
    tiger.assert(seg.docs.len == 2);

    // Mutate random positions inside a copy of segment and assert zero panics and proper rejection.
    const mutated = try gpa.dupe(u8, encoded);
    defer gpa.free(mutated);
    for (0..8) |_| {
        const flip_at = rng.uintLessThan(usize, mutated.len);
        const orig = mutated[flip_at];
        mutated[flip_at] ^= 0x5a;
        if (hseg.decode_segment(gpa, mutated)) |*bad_seg| {
            @constCast(bad_seg).deinit(gpa);
        } else |_| {}
        mutated[flip_at] = orig;
    }
    if (mutated.len > 4) {
        if (hseg.decode_segment(gpa, mutated[0 .. mutated.len - 3])) |*trunc_seg| {
            @constCast(trunc_seg).deinit(gpa);
            tiger.assert(false);
        } else |_| {}
    }

    // BM25 & Phrase query verification on decoded segment.
    var q_arena = std.heap.ArenaAllocator.init(gpa);
    defer q_arena.deinit();
    const qa = q_arena.allocator();
    const seg_slice = [_]hseg.Segment{seg};
    const hits_all = try hseg.bm25_search(qa, &seg_slice, "noiseHandshake", .all, .{}, 10);
    tiger.assert(hits_all.len == 1 and hits_all[0].doc_id == 10);
    const hits_phrase = try hseg.bm25_search(qa, &seg_slice, "zig build check", .phrase, .{ .sleeves = &.{"sl-child"} }, 10);
    tiger.assert(hits_phrase.len == 1 and hits_phrase[0].doc_id == 11);
    const hits_file = try hseg.bm25_search(qa, &seg_slice, "build zig", .phrase, .{}, 10);
    tiger.assert(hits_file.len == 1 and hits_file[0].doc_id == 11);
    const hits_boundary = try hseg.bm25_search(qa, &seg_slice, "levels build", .phrase, .{}, 10);
    tiger.assert(hits_boundary.len == 0);
    const hits_miss = try hseg.bm25_search(qa, &seg_slice, "check zig", .phrase, .{}, 10);
    tiger.assert(hits_miss.len == 0);

    // Header-only peek matches full decode doc count without inflating segment into RAM.
    tiger.assert(try hseg.peek_doc_count(encoded[0..hseg.seg_header_len]) == 2);

    // Deterministic word-boundary snippet checks (leading/trailing cut, ellipses, highlight span offset).
    {
        const long_prefix = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo ";
        const needle = "needletoken";
        const long_suffix = " sierra tango uniform victor whiskey xray yankee zulu alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu";
        const full_txt = long_prefix ++ needle ++ long_suffix;
        const snip = try hseg.build_snippet(qa, full_txt, &.{needle});
        tiger.assert(snip.text.len <= hseg.snippet_max_bytes);
        tiger.assert(std.mem.startsWith(u8, snip.text, "..."));
        tiger.assert(std.mem.endsWith(u8, snip.text, "..."));
        const inner = snip.text[3 .. snip.text.len - 3];
        tiger.assert(inner.len > 0);
        // Leading/trailing boundaries must not slice mid-word against full_txt.
        tiger.assert(!std.ascii.isWhitespace(inner[0]));
        tiger.assert(!std.ascii.isWhitespace(inner[inner.len - 1]));
        const inner_pos = std.mem.findPos(u8, full_txt, 0, inner) orelse unreachable;
        tiger.assert(inner_pos > 0 and std.ascii.isWhitespace(full_txt[inner_pos - 1]));
        const inner_end = inner_pos + inner.len;
        tiger.assert(inner_end < full_txt.len and std.ascii.isWhitespace(full_txt[inner_end]));
        tiger.assert(snip.highlights.len == 1);
        const sp = snip.highlights[0];
        tiger.assert(sp.start < sp.end and sp.end <= snip.text.len);
        tiger.assert(std.mem.eql(u8, snip.text[sp.start..sp.end], needle));

        // Boundary check: start == 0 with text 1 byte over budget must reserve space for trailing "...".
        const over_txt = "leadword " ++ full_txt[0 .. hseg.snippet_max_bytes - 8];
        tiger.assert(over_txt.len == hseg.snippet_max_bytes + 1);
        const over_snip = try hseg.build_snippet(qa, over_txt, &.{"leadword"});
        tiger.assert(over_snip.text.len <= hseg.snippet_max_bytes);
        tiger.assert(!std.mem.startsWith(u8, over_snip.text, "..."));
        tiger.assert(std.mem.endsWith(u8, over_snip.text, "..."));
        tiger.assert(over_snip.highlights.len == 1);
        const osp = over_snip.highlights[0];
        tiger.assert(std.mem.eql(u8, over_snip.text[osp.start..osp.end], "leadword"));
    }

    // Snapshot codec corruption & truncation resilience.
    var snap_st = state.State.init(gpa);
    defer snap_st.deinit();
    snap_st.event_seq = 7;
    const snap_raw = try snapshot.encode_state(gpa, &snap_st);
    defer gpa.free(snap_raw);
    var snap_dec = try snapshot.decode_state(gpa, snap_raw);
    defer snap_dec.deinit();
    tiger.assert(snap_dec.event_seq == 7);

    const snap_mut = try gpa.dupe(u8, snap_raw);
    defer gpa.free(snap_mut);
    for (0..8) |_| {
        const flip = rng.uintLessThan(usize, snap_mut.len);
        const orig = snap_mut[flip];
        snap_mut[flip] ^= 0x3c;
        if (snapshot.decode_state(gpa, snap_mut)) |*bad| {
            @constCast(bad).deinit();
            tiger.assert(false);
        } else |_| {}
        snap_mut[flip] = orig;
    }
    if (snapshot.decode_state(gpa, snap_mut[0 .. snap_mut.len - 2])) |*bad| {
        @constCast(bad).deinit();
        tiger.assert(false);
    } else |_| {}
}

pub fn full_decode_filtered_oracle(
    gpa: std.mem.Allocator,
    qa: std.mem.Allocator,
    segs: []const hseg.Segment,
    query_text: []const u8,
    mode: hseg.QueryMode,
    filters: hseg.Filters,
    limit: usize,
) ![]hseg.SearchHit {
    if (limit == 0 or segs.len == 0) return &.{};
    const qterms = try hseg.parse_query_terms(qa, query_text, mode);
    if (qterms.len == 0) return &.{};

    var words: std.ArrayList([]const u8) = .empty;
    for (qterms) |qt| {
        for (qt) |qw| try words.append(qa, qw.term);
    }

    const Cand = struct {
        si: usize,
        di: u32,
        doc_id: u64,
        doc_len: u32,
        score: f64 = 0,
        tfs: []u32,
    };
    var cands: std.ArrayList(Cand) = .empty;
    const dfs = try qa.alloc(u64, qterms.len);
    @memset(dfs, 0);
    const need: usize = if (mode == .any) 1 else qterms.len;

    var total_docs: u64 = 0;
    var total_len: u64 = 0;
    var seg_arena_st = std.heap.ArenaAllocator.init(gpa);
    defer seg_arena_st.deinit();

    for (segs, 0..) |*s, si| {
        _ = seg_arena_st.reset(.retain_capacity);
        const sa = seg_arena_st.allocator();

        const doc_pass = try sa.alloc(bool, s.docs.len);
        var seg_pass_count: u64 = 0;
        for (s.docs, 0..) |dm, di| {
            const ok = hseg.pass_filters(s, dm, filters);
            doc_pass[di] = ok;
            if (ok) {
                seg_pass_count += 1;
                total_docs += 1;
                total_len += dm.len;
            }
        }
        if (seg_pass_count == 0) continue;

        const Acc = struct { tfs: []u32, matched: usize };
        var acc: std.AutoHashMapUnmanaged(u32, Acc) = .empty;
        for (qterms, 0..) |qt, qi| {
            const matches = try hseg.match_qterm_in_seg(sa, s, qt);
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
            const d = s.docs[e.key_ptr.*];
            try cands.append(qa, .{
                .si = si,
                .di = e.key_ptr.*,
                .doc_id = d.id,
                .doc_len = d.len,
                .tfs = try qa.dupe(u32, e.value_ptr.tfs),
            });
        }
    }

    if (total_docs == 0 or cands.items.len == 0) return &.{};
    const n_f: f64 = @floatFromInt(total_docs);
    const avgdl: f64 = @max(@as(f64, @floatFromInt(total_len)) / n_f, 1.0);
    for (cands.items) |*c| {
        var score: f64 = 0;
        const dl_f: f64 = @floatFromInt(c.doc_len);
        const norm = hseg.bm25_k1 * (1.0 - hseg.bm25_b + hseg.bm25_b * dl_f / avgdl);
        for (0..qterms.len) |qi| {
            const tf = c.tfs[qi];
            if (tf == 0) continue;
            const df_f: f64 = @floatFromInt(dfs[qi]);
            const idf = @log(1.0 + (n_f - df_f + 0.5) / (df_f + 0.5));
            const tf_f: f64 = @floatFromInt(tf);
            score += idf * tf_f * (hseg.bm25_k1 + 1.0) / (tf_f + norm);
        }
        c.score = score;
    }

    std.mem.sort(Cand, cands.items, {}, struct {
        fn less(_: void, a: Cand, b: Cand) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.doc_id > b.doc_id;
        }
    }.less);

    const out_n = @min(limit, cands.items.len);
    const out = try qa.alloc(hseg.SearchHit, out_n);
    for (cands.items[0..out_n], 0..) |c, idx| {
        const d = segs[c.si].docs[c.di];
        const snip = try hseg.build_snippet(qa, segs[c.si].doc_text(d), words.items);
        out[idx] = .{
            .doc_id = d.id,
            .seg_idx = c.si,
            .doc_idx = c.di,
            .score = c.score,
            .snippet_text = snip.text,
            .highlights = snip.highlights,
        };
    }
    return out;
}
