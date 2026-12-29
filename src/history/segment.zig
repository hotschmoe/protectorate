const std = @import("std");
const tiger = @import("../tiger.zig");
const token = @import("token.zig");
const extract = @import("extract.zig");

pub const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
pub const seg_magic = "PTHISTSG";
pub const footer_magic = "PTHX";
pub const seg_version: u32 = 1;
pub const seg_header_len: usize = 64;
pub const seg_footer_len: usize = 16;

pub const snippet_max_bytes: usize = 240;
pub const max_section_bytes: usize = 128 << 20;
pub const max_segment_bytes: u64 = 128 << 20;
pub const bm25_k1: f64 = 1.2;
pub const bm25_b: f64 = 0.75;
pub const brief_max_terms: usize = 12;

pub const SegmentHeader = struct {
    nstr: usize,
    ndocs: usize,
    nterms: usize,
    syms_off: u64,
    syms_len: u64,
    docs_off: u64,
    docs_len: u64,
    dict_off: u64,
    dict_len: u64,
    post_off: u64,
    post_len: u64,
    text_off: u64,
    text_len: u64,
    file_len: u64,
};

pub const QueryTermMatch = struct {
    term: []const u8,
    entry: PostEntry,
};

pub const StringsAndDocs = struct {
    strings: [][]const u8,
    docs: []SegMeta,
    total_doc_len: u64,
};

pub const SegMeta = struct {
    id: u64,
    time_ms: u64,
    offset: u64,
    turn: u32,
    len: u32,
    text_off: u64,
    text_len: u32,
    session_sym: u32,
    sleeve_sym: ?u32,
    source_sym: u32,
    tool_sym: ?u32,
    harness: ?extract.Harness,
    role: extract.Role,
    file_syms: []const u32,
};

pub const PostEntry = struct {
    off: u64,
    len: u32,
    df: u32,
};

pub const PostingHit = struct {
    doc_idx: u32,
    positions: []const u32,
};

pub const Segment = struct {
    strings: [][]const u8,
    docs: []SegMeta,
    terms: [][]const u8,
    posts: []PostEntry,
    postings_bytes: []const u8,
    texts_bytes: []const u8,

    pub fn deinit(self: *Segment, gpa: std.mem.Allocator) void {
        for (self.strings) |s| gpa.free(s);
        gpa.free(self.strings);
        for (self.docs) |d| gpa.free(d.file_syms);
        gpa.free(self.docs);
        for (self.terms) |t| gpa.free(t);
        gpa.free(self.terms);
        gpa.free(self.posts);
        gpa.free(self.postings_bytes);
        gpa.free(self.texts_bytes);
    }

    pub fn sym(self: *const Segment, id: u32) []const u8 {
        return self.strings[id];
    }

    pub fn doc_text(self: *const Segment, d: SegMeta) []const u8 {
        const start: usize = @intCast(d.text_off);
        return self.texts_bytes[start .. start + d.text_len];
    }

    pub fn find_term(self: *const Segment, term: []const u8) ?PostEntry {
        var lo: usize = 0;
        var hi: usize = self.terms.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.terms[mid], term)) {
                .eq => return self.posts[mid],
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    pub fn postings_slice(self: *const Segment, p: PostEntry) []const u8 {
        const start: usize = @intCast(p.off);
        return self.postings_bytes[start .. start + p.len];
    }
};

pub const SegmentInputDoc = struct {
    id: u64,
    time_ms: u64,
    offset: u64,
    turn: u32,
    session: []const u8,
    sleeve: ?[]const u8,
    source: []const u8,
    tool: ?[]const u8,
    harness: ?extract.Harness,
    role: extract.Role,
    files: []const []const u8,
    text: []const u8,
};

fn put_uvar(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v_init: u64) !void {
    var v = v_init;
    while (true) {
        const b: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v == 0) {
            try out.append(gpa, b);
            break;
        }
        try out.append(gpa, b | 0x80);
    }
}

fn put_u32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try out.appendSlice(gpa, &buf);
}

fn harness_to_code(h: ?extract.Harness) u64 {
    return if (h) |hv| @as(u64, @backingInt(hv)) + 1 else 0;
}

fn code_to_harness(c: u64) !?extract.Harness {
    return switch (c) {
        0 => null,
        1 => .claude,
        2 => .codex,
        3 => .grok,
        4 => .pi_vendor,
        5 => .pi_local,
        6 => .antigravity,
        else => error.CorruptSegment,
    };
}

const SymIntern = struct {
    list: std.ArrayList([]const u8) = .empty,
    map: std.StringHashMapUnmanaged(u32) = .empty,

    fn deinit(self: *SymIntern, gpa: std.mem.Allocator) void {
        self.list.deinit(gpa);
        self.map.deinit(gpa);
    }

    fn intern(self: *SymIntern, gpa: std.mem.Allocator, s: []const u8) !u32 {
        if (self.map.get(s)) |id| return id;
        const id: u32 = @intCast(self.list.items.len);
        try self.list.append(gpa, s);
        try self.map.put(gpa, s, id);
        return id;
    }
};

pub fn encode_segment(gpa: std.mem.Allocator, docs_in: []const SegmentInputDoc) ![]u8 {
    var syms = SymIntern{};
    defer syms.deinit(gpa);

    var s_docs: std.ArrayList(u8) = .empty;
    defer s_docs.deinit(gpa);
    var s_texts: std.ArrayList(u8) = .empty;
    defer s_texts.deinit(gpa);

    const DocPos = struct { doc_idx: u32, pos: u32 };
    var term_map: std.StringHashMapUnmanaged(std.ArrayList(DocPos)) = .empty;
    defer {
        var it = term_map.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(gpa);
        }
        term_map.deinit(gpa);
    }

    const TokAcc = struct {
        gpa: std.mem.Allocator,
        doc_idx: u32,
        base_pos: u32 = 0,
        map: *std.StringHashMapUnmanaged(std.ArrayList(DocPos)),
        fn on_tok(ctx: @This(), t: token.Tok) anyerror!void {
            const p = ctx.base_pos + t.pos;
            if (ctx.map.getPtr(t.term)) |lst| {
                try lst.append(ctx.gpa, .{ .doc_idx = ctx.doc_idx, .pos = p });
            } else {
                const k = try ctx.gpa.dupe(u8, t.term);
                errdefer ctx.gpa.free(k);
                var lst: std.ArrayList(DocPos) = .empty;
                try lst.append(ctx.gpa, .{ .doc_idx = ctx.doc_idx, .pos = p });
                try ctx.map.put(ctx.gpa, k, lst);
            }
        }
    };

    if (docs_in.len > max_segment_bytes) return error.SegmentTooLarge;
    var prev_id: ?u64 = null;
    for (docs_in, 0..) |d, di| {
        const doc_idx: u32 = @intCast(di);
        const id_delta = if (prev_id) |pid| blk: {
            tiger.assert(d.id > pid);
            break :blk d.id - pid;
        } else d.id;
        prev_id = d.id;

        var acc = TokAcc{ .gpa = gpa, .doc_idx = doc_idx, .base_pos = 0, .map = &term_map };
        const npos = try token.tokenize(d.text, acc, TokAcc.on_tok);
        acc.base_pos += npos + 1;

        for (d.files) |f| {
            const fnpos = try token.tokenize(f, acc, TokAcc.on_tok);
            acc.base_pos += fnpos + 1;
        }

        if (d.text.len > max_segment_bytes -| s_texts.items.len) return error.SegmentTooLarge;
        const text_len: u32 = @intCast(d.text.len);
        try s_texts.appendSlice(gpa, d.text);

        const s_session = try syms.intern(gpa, d.session);
        const s_sleeve: ?u32 = if (d.sleeve) |sl| try syms.intern(gpa, sl) else null;
        const s_source = try syms.intern(gpa, d.source);
        const s_tool: ?u32 = if (d.tool) |tl| try syms.intern(gpa, tl) else null;

        try put_uvar(gpa, &s_docs, id_delta);
        try put_uvar(gpa, &s_docs, d.time_ms);
        try put_uvar(gpa, &s_docs, d.offset);
        try put_u32(gpa, &s_docs, d.turn);
        try put_u32(gpa, &s_docs, @max(acc.base_pos, 1));
        try put_u32(gpa, &s_docs, text_len);
        try put_uvar(gpa, &s_docs, s_session + 1);
        try put_uvar(gpa, &s_docs, if (s_sleeve) |v| v + 1 else 0);
        try put_uvar(gpa, &s_docs, s_source + 1);
        try put_uvar(gpa, &s_docs, if (s_tool) |v| v + 1 else 0);
        try put_uvar(gpa, &s_docs, harness_to_code(d.harness));
        try put_uvar(gpa, &s_docs, @backingInt(d.role));
        try put_uvar(gpa, &s_docs, d.files.len);
        for (d.files) |f| {
            const sf = try syms.intern(gpa, f);
            try put_uvar(gpa, &s_docs, sf + 1);
        }
        if (s_docs.items.len > max_segment_bytes) return error.SegmentTooLarge;
        // Note: if npos == 0 with non-empty text, max(npos,1) keeps len valid for bounds.
        if (npos == 0 and d.text.len > 0) {
            const k = "empty";
            _ = k;
        }
    }

    var s_syms: std.ArrayList(u8) = .empty;
    defer s_syms.deinit(gpa);
    for (syms.list.items) |s| {
        try put_uvar(gpa, &s_syms, s.len);
        try s_syms.appendSlice(gpa, s);
        if (s_syms.items.len > max_segment_bytes) return error.SegmentTooLarge;
    }

    var sorted_terms: std.ArrayList([]const u8) = .empty;
    defer sorted_terms.deinit(gpa);
    var kit = term_map.keyIterator();
    while (kit.next()) |kp| {
        try sorted_terms.append(gpa, kp.*);
    }
    std.mem.sort([]const u8, sorted_terms.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    var s_dict: std.ArrayList(u8) = .empty;
    defer s_dict.deinit(gpa);
    var s_post: std.ArrayList(u8) = .empty;
    defer s_post.deinit(gpa);

    for (sorted_terms.items) |t| {
        const occs = term_map.get(t).?;
        const start_off = s_post.items.len;

        var df: u32 = 0;
        var idx: usize = 0;
        var prev_doc: ?u32 = null;
        while (idx < occs.items.len) {
            const d_id = occs.items[idx].doc_idx;
            var j = idx + 1;
            while (j < occs.items.len and occs.items[j].doc_idx == d_id) : (j += 1) {}

            // Deduplicate and sort positions for this doc.
            var doc_pos: std.ArrayList(u32) = .empty;
            defer doc_pos.deinit(gpa);
            for (occs.items[idx..j]) |o| {
                try doc_pos.append(gpa, o.pos);
            }
            std.mem.sort(u32, doc_pos.items, {}, std.sort.asc(u32));

            var uniq_len: usize = 0;
            for (doc_pos.items) |p| {
                if (uniq_len == 0 or doc_pos.items[uniq_len - 1] != p) {
                    doc_pos.items[uniq_len] = p;
                    uniq_len += 1;
                }
            }

            const delta_d: u32 = if (prev_doc) |pd| d_id - pd else d_id;
            prev_doc = d_id;
            df += 1;

            try put_u32(gpa, &s_post, delta_d);
            try put_u32(gpa, &s_post, @intCast(uniq_len));
            var prev_p: u32 = 0;
            for (doc_pos.items[0..uniq_len], 0..) |p, pi| {
                const pv: u32 = if (pi == 0) p else p - prev_p;
                try put_u32(gpa, &s_post, pv);
                prev_p = p;
            }
            if (s_post.items.len > max_segment_bytes) return error.SegmentTooLarge;
            idx = j;
        }

        const plen: u32 = @intCast(s_post.items.len - start_off);
        try put_uvar(gpa, &s_dict, t.len);
        try s_dict.appendSlice(gpa, t);
        try put_u32(gpa, &s_dict, df);
        try put_u32(gpa, &s_dict, plen);
        if (s_dict.items.len > max_segment_bytes) return error.SegmentTooLarge;
    }

    var total_body: u64 = seg_header_len;
    total_body = std.math.add(u64, total_body, s_syms.items.len) catch return error.SegmentTooLarge;
    total_body = std.math.add(u64, total_body, s_docs.items.len) catch return error.SegmentTooLarge;
    total_body = std.math.add(u64, total_body, s_dict.items.len) catch return error.SegmentTooLarge;
    total_body = std.math.add(u64, total_body, s_post.items.len) catch return error.SegmentTooLarge;
    total_body = std.math.add(u64, total_body, s_texts.items.len) catch return error.SegmentTooLarge;
    const total_size = std.math.add(u64, total_body, seg_footer_len) catch return error.SegmentTooLarge;
    if (total_size > max_segment_bytes) return error.SegmentTooLarge;
    const total_body_usize: usize = @intCast(total_body);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, total_body_usize + seg_footer_len);

    var hdr: [seg_header_len]u8 = @splat(0);
    @memcpy(hdr[0..8], seg_magic);
    std.mem.writeInt(u32, hdr[8..12], seg_version, .little);
    std.mem.writeInt(u32, hdr[12..16], @intCast(syms.list.items.len), .little);
    std.mem.writeInt(u32, hdr[16..20], @intCast(docs_in.len), .little);
    std.mem.writeInt(u32, hdr[20..24], @intCast(sorted_terms.items.len), .little);
    std.mem.writeInt(u64, hdr[24..32], s_syms.items.len, .little);
    std.mem.writeInt(u64, hdr[32..40], s_docs.items.len, .little);
    std.mem.writeInt(u64, hdr[40..48], s_dict.items.len, .little);
    std.mem.writeInt(u64, hdr[48..56], s_post.items.len, .little);
    std.mem.writeInt(u64, hdr[56..64], s_texts.items.len, .little);

    out.appendSliceAssumeCapacity(&hdr);
    out.appendSliceAssumeCapacity(s_syms.items);
    out.appendSliceAssumeCapacity(s_docs.items);
    out.appendSliceAssumeCapacity(s_dict.items);
    out.appendSliceAssumeCapacity(s_post.items);
    out.appendSliceAssumeCapacity(s_texts.items);

    const crc = Crc32c.hash(out.items);
    var ftr: [seg_footer_len]u8 = undefined;
    std.mem.writeInt(u64, ftr[0..8], total_body, .little);
    std.mem.writeInt(u32, ftr[8..12], crc, .little);
    @memcpy(ftr[12..16], footer_magic);
    out.appendSliceAssumeCapacity(&ftr);

    tiger.assert(out.items.len <= max_segment_bytes);
    return out.toOwnedSlice(gpa);
}

const Reader = struct {
    b: []const u8,
    i: usize = 0,

    fn done(self: *const Reader) bool {
        return self.i >= self.b.len;
    }

    fn bytes(self: *Reader, n: usize) ![]const u8 {
        if (n > self.b.len - self.i) return error.CorruptSegment;
        const s = self.b[self.i .. self.i + n];
        self.i += n;
        return s;
    }

    fn u32_val(self: *Reader) !u32 {
        const s = try self.bytes(4);
        return std.mem.readInt(u32, s[0..4], .little);
    }

    fn var_u64(self: *Reader) !u64 {
        var out: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            const b = (try self.bytes(1))[0];
            out |= @as(u64, b & 0x7f) << shift;
            if ((b & 0x80) == 0) return out;
            if (shift >= 56) return error.CorruptSegment;
            shift += 7;
        }
    }

    fn sym(self: *Reader, nstr: u32, optional: bool) !?u32 {
        const v = try self.var_u64();
        if (v == 0) {
            return if (optional) null else error.CorruptSegment;
        }
        const idx = v - 1;
        if (idx >= nstr) return error.CorruptSegment;
        return @intCast(idx);
    }
};

pub fn walk_postings(
    gpa: std.mem.Allocator,
    post_bytes: []const u8,
    ndocs: u32,
) ![]PostingHit {
    var hits: std.ArrayList(PostingHit) = .empty;
    errdefer {
        for (hits.items) |h| gpa.free(h.positions);
        hits.deinit(gpa);
    }
    var r = Reader{ .b = post_bytes };
    var cur_doc: ?u32 = null;
    while (!r.done()) {
        const delta = try r.u32_val();
        const d: u32 = if (cur_doc) |pd| blk: {
            if (delta == 0) return error.CorruptSegment;
            break :blk std.math.add(u32, pd, delta) catch return error.CorruptSegment;
        } else delta;
        if (d >= ndocs) return error.CorruptSegment;
        const tf = try r.u32_val();
        if (tf == 0 or @as(usize, tf) > (r.b.len - r.i) / 4) return error.CorruptSegment;
        var pos_list = try gpa.alloc(u32, tf);
        errdefer gpa.free(pos_list);
        var cur_p: u32 = 0;
        for (0..tf) |k| {
            const v = try r.u32_val();
            cur_p = if (k == 0) v else blk: {
                if (v == 0) return error.CorruptSegment;
                break :blk std.math.add(u32, cur_p, v) catch return error.CorruptSegment;
            };
            pos_list[k] = cur_p;
        }
        try hits.append(gpa, .{ .doc_idx = d, .positions = pos_list });
        cur_doc = d;
    }
    return hits.toOwnedSlice(gpa);
}

pub fn peek_doc_count(hdr: *const [seg_header_len]u8) !u32 {
    if (!std.mem.eql(u8, hdr[0..8], seg_magic)) return error.CorruptSegment;
    if (std.mem.readInt(u32, hdr[8..12], .little) != seg_version) return error.CorruptSegment;
    return std.mem.readInt(u32, hdr[16..20], .little);
}

pub fn read_section_positional(
    alloc: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    off: u64,
    len: u64,
    max_bytes: usize,
) ![]u8 {
    if (len > max_bytes) return error.CorruptSegment;
    const n: usize = @intCast(len);
    const buf = try alloc.alloc(u8, n);
    errdefer alloc.free(buf);
    if (n == 0) return buf;
    const got = try file.readPositionalAll(io, buf, off);
    if (got != n) return error.CorruptSegment;
    return buf;
}

pub fn read_header_positional(io: std.Io, file: std.Io.File) !SegmentHeader {
    const st = try file.stat(io);
    const file_len = st.size;
    if (file_len < seg_header_len + seg_footer_len or file_len > max_segment_bytes) return error.CorruptSegment;
    const body = file_len - seg_footer_len;

    var hdr: [seg_header_len]u8 = undefined;
    const hdr_got = try file.readPositionalAll(io, &hdr, 0);
    if (hdr_got != seg_header_len) return error.CorruptSegment;
    if (!std.mem.eql(u8, hdr[0..8], seg_magic)) return error.CorruptSegment;
    if (std.mem.readInt(u32, hdr[8..12], .little) != seg_version) return error.CorruptSegment;

    const nstr = std.mem.readInt(u32, hdr[12..16], .little);
    const ndocs = std.mem.readInt(u32, hdr[16..20], .little);
    const nterms = std.mem.readInt(u32, hdr[20..24], .little);

    var offs: [5]u64 = undefined;
    var lens: [5]u64 = undefined;
    var at: u64 = seg_header_len;
    for (0..5) |k| {
        const l = std.mem.readInt(u64, hdr[24 + 8 * k ..][0..8], .little);
        const end = std.math.add(u64, at, l) catch return error.CorruptSegment;
        if (end > body) return error.CorruptSegment;
        offs[k] = at;
        lens[k] = l;
        at = end;
    }
    if (at != body) return error.CorruptSegment;
    if (nstr > lens[0] or ndocs > lens[1] or nterms > lens[2]) return error.CorruptSegment;

    var ftr: [seg_footer_len]u8 = undefined;
    const ftr_got = try file.readPositionalAll(io, &ftr, body);
    if (ftr_got != seg_footer_len) return error.CorruptSegment;
    if (!std.mem.eql(u8, ftr[12..16], footer_magic)) return error.CorruptSegment;
    if (std.mem.readInt(u64, ftr[0..8], .little) != body) return error.CorruptSegment;

    return .{
        .nstr = nstr,
        .ndocs = ndocs,
        .nterms = nterms,
        .syms_off = offs[0],
        .syms_len = lens[0],
        .docs_off = offs[1],
        .docs_len = lens[1],
        .dict_off = offs[2],
        .dict_len = lens[2],
        .post_off = offs[3],
        .post_len = lens[3],
        .text_off = offs[4],
        .text_len = lens[4],
        .file_len = file_len,
    };
}

pub fn verify_segment_crc_streaming(io: std.Io, file: std.Io.File, hdr: SegmentHeader) !void {
    if (hdr.file_len < seg_header_len + seg_footer_len or hdr.file_len > max_segment_bytes) {
        return error.CorruptSegment;
    }
    const body = hdr.file_len - seg_footer_len;
    var crc = Crc32c.init();
    var buf: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (off < body) {
        const rem = body - off;
        const want: usize = @intCast(@min(rem, buf.len));
        const got = try file.readPositionalAll(io, buf[0..want], off);
        if (got != want) return error.CorruptSegment;
        crc.update(buf[0..got]);
        off += got;
    }
    var crc_bytes: [4]u8 = undefined;
    const ftr_got = try file.readPositionalAll(io, &crc_bytes, body + 8);
    if (ftr_got != crc_bytes.len) return error.CorruptSegment;
    const expected = std.mem.readInt(u32, &crc_bytes, .little);
    if (crc.final() != expected) return error.CorruptSegment;
}

/// Scans only section s2 for exact matches to `want_terms` (unsorted or duplicate entries allowed).
/// Returns a slice aligned 1-to-1 with `want_terms`, exiting early once all target terms are passed.
pub fn scan_dict_for_terms(
    arena: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    hdr: SegmentHeader,
    want_terms: []const []const u8,
) ![]?PostEntry {
    const out = try arena.alloc(?PostEntry, want_terms.len);
    @memset(out, null);
    if (want_terms.len == 0) return out;
    if (hdr.file_len < seg_header_len + seg_footer_len) return error.CorruptSegment;
    const body = hdr.file_len - seg_footer_len;
    const dict_end = std.math.add(u64, hdr.dict_off, hdr.dict_len) catch return error.CorruptSegment;
    if (dict_end > body) return error.CorruptSegment;

    if (hdr.nterms == 0) {
        if (hdr.dict_len != 0 or hdr.post_len != 0) return error.CorruptSegment;
        return out;
    }

    const order = try arena.alloc(usize, want_terms.len);
    for (order, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, order, want_terms, struct {
        fn less(terms: []const []const u8, a: usize, b: usize) bool {
            return std.mem.lessThan(u8, terms[a], terms[b]);
        }
    }.less);

    var cursor: usize = 0;
    while (cursor < order.len and want_terms[order[cursor]].len == 0) : (cursor += 1) {}
    if (cursor >= order.len) return out;

    const s2 = try read_section_positional(arena, io, file, hdr.dict_off, hdr.dict_len, max_section_bytes);
    if (hdr.nterms > s2.len) return error.CorruptSegment;

    var r2 = Reader{ .b = s2 };
    var post_off: u64 = 0;
    var prev_term: ?[]const u8 = null;
    var ti: usize = 0;
    while (ti < hdr.nterms) : (ti += 1) {
        const tlen = try r2.var_u64();
        if (tlen == 0 or tlen > s2.len) return error.CorruptSegment;
        const tb = try r2.bytes(@intCast(tlen));
        if (!std.unicode.utf8ValidateSlice(tb)) return error.CorruptSegment;
        if (prev_term) |pt| {
            if (!std.mem.lessThan(u8, pt, tb)) return error.CorruptSegment;
        }
        prev_term = tb;
        const df = try r2.u32_val();
        const plen = try r2.u32_val();
        if (df == 0) return error.CorruptSegment;
        const post_end = std.math.add(u64, post_off, plen) catch return error.CorruptSegment;
        if (post_end > hdr.post_len) return error.CorruptSegment;

        while (cursor < order.len and std.mem.order(u8, want_terms[order[cursor]], tb) == .lt) : (cursor += 1) {}
        if (cursor < order.len and std.mem.eql(u8, want_terms[order[cursor]], tb)) {
            const entry = PostEntry{ .off = post_off, .len = plen, .df = df };
            while (cursor < order.len and std.mem.eql(u8, want_terms[order[cursor]], tb)) : (cursor += 1) {
                out[order[cursor]] = entry;
            }
        }
        post_off = post_end;
        if (cursor >= order.len) break;
    }
    if (cursor < order.len and (!r2.done() or post_off != hdr.post_len)) {
        return error.CorruptSegment;
    }
    return out;
}

pub fn decode_strings_and_docs(
    gpa: std.mem.Allocator,
    s0: []const u8,
    s1: []const u8,
    hdr: SegmentHeader,
) !StringsAndDocs {
    if (s0.len != hdr.syms_len or s1.len != hdr.docs_len) return error.CorruptSegment;
    if (hdr.nstr > std.math.maxInt(u32) or hdr.ndocs > std.math.maxInt(u32)) return error.CorruptSegment;
    if (hdr.nstr > s0.len or hdr.ndocs > s1.len) return error.CorruptSegment;

    const nstr_u32: u32 = @intCast(hdr.nstr);
    var strings = try std.ArrayList([]const u8).initCapacity(gpa, hdr.nstr);
    errdefer {
        for (strings.items) |s| gpa.free(s);
        strings.deinit(gpa);
    }
    var r0 = Reader{ .b = s0 };
    for (0..hdr.nstr) |_| {
        const slen = try r0.var_u64();
        if (slen > s0.len) return error.CorruptSegment;
        const s = try r0.bytes(@intCast(slen));
        if (!std.unicode.utf8ValidateSlice(s)) return error.CorruptSegment;
        strings.appendAssumeCapacity(try gpa.dupe(u8, s));
    }
    if (!r0.done()) return error.CorruptSegment;

    var docs = try std.ArrayList(SegMeta).initCapacity(gpa, hdr.ndocs);
    errdefer {
        for (docs.items) |d| gpa.free(d.file_syms);
        docs.deinit(gpa);
    }
    var r1 = Reader{ .b = s1 };
    var text_off: u64 = 0;
    var total_doc_len: u64 = 0;
    for (0..hdr.ndocs) |_| {
        const delta = try r1.var_u64();
        const id = if (docs.items.len == 0) delta else blk: {
            if (delta == 0) return error.CorruptSegment;
            break :blk std.math.add(u64, docs.items[docs.items.len - 1].id, delta) catch return error.CorruptSegment;
        };
        const time_ms = try r1.var_u64();
        const offset = try r1.var_u64();
        const turn = try r1.u32_val();
        const doc_len = try r1.u32_val();
        const text_len = try r1.u32_val();
        const text_end = std.math.add(u64, text_off, text_len) catch return error.CorruptSegment;
        if (text_end > hdr.text_len) return error.CorruptSegment;
        const session_sym = (try r1.sym(nstr_u32, false)).?;
        const sleeve_sym = try r1.sym(nstr_u32, true);
        const source_sym = (try r1.sym(nstr_u32, false)).?;
        const tool_sym = try r1.sym(nstr_u32, true);
        const harness = try code_to_harness(try r1.var_u64());
        const role = extract.Role.from_code(try r1.var_u64()) orelse return error.CorruptSegment;
        const nfiles_u64 = try r1.var_u64();
        if (nfiles_u64 > r1.b.len - r1.i) return error.CorruptSegment;
        const nfiles: usize = @intCast(nfiles_u64);
        const files = try gpa.alloc(u32, nfiles);
        errdefer gpa.free(files);
        for (0..nfiles) |fi| {
            files[fi] = (try r1.sym(nstr_u32, false)).?;
        }
        total_doc_len = std.math.add(u64, total_doc_len, doc_len) catch return error.CorruptSegment;
        docs.appendAssumeCapacity(.{
            .id = id,
            .time_ms = time_ms,
            .offset = offset,
            .turn = turn,
            .len = doc_len,
            .text_off = text_off,
            .text_len = text_len,
            .session_sym = session_sym,
            .sleeve_sym = sleeve_sym,
            .source_sym = source_sym,
            .tool_sym = tool_sym,
            .harness = harness,
            .role = role,
            .file_syms = files,
        });
        text_off = text_end;
    }
    if (!r1.done() or text_off != hdr.text_len) return error.CorruptSegment;

    return .{
        .strings = try strings.toOwnedSlice(gpa),
        .docs = try docs.toOwnedSlice(gpa),
        .total_doc_len = total_doc_len,
    };
}

pub fn free_strings_and_docs(gpa: std.mem.Allocator, sd: *StringsAndDocs) void {
    for (sd.strings) |s| gpa.free(s);
    gpa.free(sd.strings);
    for (sd.docs) |d| gpa.free(d.file_syms);
    gpa.free(sd.docs);
}

pub fn read_doc_text_positional(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    hdr: SegmentHeader,
    text_off: u64,
    text_len: u32,
) ![]u8 {
    if (hdr.file_len < seg_header_len + seg_footer_len) return error.CorruptSegment;
    const body = hdr.file_len - seg_footer_len;
    const text_end = std.math.add(u64, text_off, text_len) catch return error.CorruptSegment;
    if (text_end > hdr.text_len) return error.CorruptSegment;
    const file_off = std.math.add(u64, hdr.text_off, text_off) catch return error.CorruptSegment;
    const file_end = std.math.add(u64, file_off, text_len) catch return error.CorruptSegment;
    if (file_end > body) return error.CorruptSegment;
    const buf = try read_section_positional(gpa, io, file, file_off, text_len, max_section_bytes);
    errdefer gpa.free(buf);
    if (!std.unicode.utf8ValidateSlice(buf)) return error.CorruptSegment;
    return buf;
}

pub fn decode_matching_postings(
    gpa: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    hdr: SegmentHeader,
    entry: PostEntry,
) ![]PostingHit {
    if (hdr.file_len < seg_header_len + seg_footer_len) return error.CorruptSegment;
    if (hdr.ndocs > std.math.maxInt(u32)) return error.CorruptSegment;
    if (entry.df == 0) return error.CorruptSegment;
    const body = hdr.file_len - seg_footer_len;
    const post_end = std.math.add(u64, entry.off, entry.len) catch return error.CorruptSegment;
    if (post_end > hdr.post_len) return error.CorruptSegment;
    const file_off = std.math.add(u64, hdr.post_off, entry.off) catch return error.CorruptSegment;
    const file_end = std.math.add(u64, file_off, entry.len) catch return error.CorruptSegment;
    if (file_end > body) return error.CorruptSegment;
    const raw = try read_section_positional(gpa, io, file, file_off, entry.len, max_section_bytes);
    defer gpa.free(raw);
    const hits = try walk_postings(gpa, raw, @intCast(hdr.ndocs));
    errdefer {
        for (hits) |h| gpa.free(h.positions);
        gpa.free(hits);
    }
    if (hits.len != entry.df) return error.CorruptSegment;
    return hits;
}

pub fn decode_segment(gpa: std.mem.Allocator, b: []const u8) !Segment {
    if (b.len < seg_header_len + seg_footer_len or b.len > max_segment_bytes) return error.CorruptSegment;
    const body = b.len - seg_footer_len;
    if (!std.mem.eql(u8, b[b.len - 4 ..], footer_magic)) return error.CorruptSegment;
    if (std.mem.readInt(u64, b[body..][0..8], .little) != body) return error.CorruptSegment;
    if (Crc32c.hash(b[0..body]) != std.mem.readInt(u32, b[body + 8 ..][0..4], .little)) {
        return error.CorruptSegment;
    }
    if (!std.mem.eql(u8, b[0..8], seg_magic)) return error.CorruptSegment;
    if (std.mem.readInt(u32, b[8..12], .little) != seg_version) return error.CorruptSegment;

    const nstr = std.mem.readInt(u32, b[12..16], .little);
    const ndocs = std.mem.readInt(u32, b[16..20], .little);
    const nterms = std.mem.readInt(u32, b[20..24], .little);

    var starts: [5]usize = undefined;
    var ends: [5]usize = undefined;
    var at: u64 = seg_header_len;
    for (0..5) |k| {
        const l = std.mem.readInt(u64, b[24 + 8 * k ..][0..8], .little);
        const end = std.math.add(u64, at, l) catch return error.CorruptSegment;
        if (end > body) return error.CorruptSegment;
        starts[k] = @intCast(at);
        ends[k] = @intCast(end);
        at = end;
    }
    if (at != body) return error.CorruptSegment;

    const s0 = b[starts[0]..ends[0]];
    const s1 = b[starts[1]..ends[1]];
    const s2 = b[starts[2]..ends[2]];
    const s3 = b[starts[3]..ends[3]];
    const s4 = b[starts[4]..ends[4]];

    if (nstr > s0.len) return error.CorruptSegment;
    var strings = try std.ArrayList([]const u8).initCapacity(gpa, nstr);
    errdefer {
        for (strings.items) |s| gpa.free(s);
        strings.deinit(gpa);
    }
    var r0 = Reader{ .b = s0 };
    for (0..nstr) |_| {
        const slen = try r0.var_u64();
        if (slen > s0.len) return error.CorruptSegment;
        const s = try r0.bytes(@intCast(slen));
        if (!std.unicode.utf8ValidateSlice(s)) return error.CorruptSegment;
        strings.appendAssumeCapacity(try gpa.dupe(u8, s));
    }
    if (!r0.done()) return error.CorruptSegment;

    if (ndocs > s1.len) return error.CorruptSegment;
    var docs = try std.ArrayList(SegMeta).initCapacity(gpa, ndocs);
    errdefer {
        for (docs.items) |d| gpa.free(d.file_syms);
        docs.deinit(gpa);
    }
    var r1 = Reader{ .b = s1 };
    var text_off: u64 = 0;
    for (0..ndocs) |_| {
        const delta = try r1.var_u64();
        const id = if (docs.items.len == 0) delta else blk: {
            if (delta == 0) return error.CorruptSegment;
            break :blk std.math.add(u64, docs.items[docs.items.len - 1].id, delta) catch return error.CorruptSegment;
        };
        const time_ms = try r1.var_u64();
        const offset = try r1.var_u64();
        const turn = try r1.u32_val();
        const doc_len = try r1.u32_val();
        const text_len = try r1.u32_val();
        const text_end = std.math.add(u64, text_off, text_len) catch return error.CorruptSegment;
        if (text_end > s4.len) return error.CorruptSegment;
        const txt = s4[@intCast(text_off)..@intCast(text_end)];
        if (!std.unicode.utf8ValidateSlice(txt)) return error.CorruptSegment;
        const session_sym = (try r1.sym(nstr, false)).?;
        const sleeve_sym = try r1.sym(nstr, true);
        const source_sym = (try r1.sym(nstr, false)).?;
        const tool_sym = try r1.sym(nstr, true);
        const harness = try code_to_harness(try r1.var_u64());
        const role = extract.Role.from_code(try r1.var_u64()) orelse return error.CorruptSegment;
        const nfiles_u64 = try r1.var_u64();
        if (nfiles_u64 > r1.b.len - r1.i) return error.CorruptSegment;
        const nfiles: usize = @intCast(nfiles_u64);
        const files = try gpa.alloc(u32, nfiles);
        errdefer gpa.free(files);
        for (0..nfiles) |fi| {
            files[fi] = (try r1.sym(nstr, false)).?;
        }
        docs.appendAssumeCapacity(.{
            .id = id,
            .time_ms = time_ms,
            .offset = offset,
            .turn = turn,
            .len = doc_len,
            .text_off = text_off,
            .text_len = text_len,
            .session_sym = session_sym,
            .sleeve_sym = sleeve_sym,
            .source_sym = source_sym,
            .tool_sym = tool_sym,
            .harness = harness,
            .role = role,
            .file_syms = files,
        });
        text_off = text_end;
    }
    if (!r1.done() or text_off != s4.len) return error.CorruptSegment;

    if (nterms > s2.len) return error.CorruptSegment;
    var terms = try std.ArrayList([]const u8).initCapacity(gpa, nterms);
    errdefer {
        for (terms.items) |t| gpa.free(t);
        terms.deinit(gpa);
    }
    var posts = try std.ArrayList(PostEntry).initCapacity(gpa, nterms);
    errdefer posts.deinit(gpa);

    var r2 = Reader{ .b = s2 };
    var post_off: u64 = 0;
    for (0..nterms) |ti| {
        const tlen = try r2.var_u64();
        if (tlen == 0 or tlen > s2.len) return error.CorruptSegment;
        const tb = try r2.bytes(@intCast(tlen));
        if (!std.unicode.utf8ValidateSlice(tb)) return error.CorruptSegment;
        if (ti > 0 and !std.mem.lessThan(u8, terms.items[ti - 1], tb)) return error.CorruptSegment;
        const df = try r2.u32_val();
        const plen = try r2.u32_val();
        if (df == 0) return error.CorruptSegment;
        const post_end = std.math.add(u64, post_off, plen) catch return error.CorruptSegment;
        if (post_end > s3.len) return error.CorruptSegment;
        const phits = try walk_postings(gpa, s3[@intCast(post_off)..@intCast(post_end)], ndocs);
        defer {
            for (phits) |ph| gpa.free(ph.positions);
            gpa.free(phits);
        }
        if (phits.len != df) return error.CorruptSegment;
        terms.appendAssumeCapacity(try gpa.dupe(u8, tb));
        posts.appendAssumeCapacity(.{ .off = post_off, .len = plen, .df = df });
        post_off = post_end;
    }
    if (!r2.done() or post_off != s3.len) return error.CorruptSegment;

    return .{
        .strings = try strings.toOwnedSlice(gpa),
        .docs = try docs.toOwnedSlice(gpa),
        .terms = try terms.toOwnedSlice(gpa),
        .posts = try posts.toOwnedSlice(gpa),
        .postings_bytes = try gpa.dupe(u8, s3),
        .texts_bytes = try gpa.dupe(u8, s4),
    };
}

pub const QueryMode = enum {
    all,
    any,
    phrase,
};

pub const Filters = struct {
    sleeves: []const []const u8 = &.{},
    session: ?[]const u8 = null,
    harness: ?extract.Harness = null,
    since_ms: ?u64 = null,
    until_ms: ?u64 = null,
    roles: []const extract.Role = &.{},
};

pub const HighlightSpan = struct {
    start: usize,
    end: usize,
};

pub const SearchHit = struct {
    doc_id: u64,
    seg_idx: usize,
    doc_idx: u32,
    score: f64,
    snippet_text: []const u8,
    highlights: []const HighlightSpan,
};

pub const QWord = struct {
    term: []const u8,
    offset: u32,
};

pub fn parse_query_terms(arena: std.mem.Allocator, text: []const u8, mode: QueryMode) ![]const []const QWord {
    const RawWord = struct { term: []const u8, pos: u32 };
    const RunAcc = struct {
        arena: std.mem.Allocator,
        runs: *std.ArrayList(std.ArrayList(RawWord)),
        fn cb(ctx: @This(), tok: token.Tok) anyerror!void {
            if (tok.whole) return;
            while (ctx.runs.items.len <= tok.run) {
                try ctx.runs.append(ctx.arena, .empty);
            }
            try ctx.runs.items[tok.run].append(ctx.arena, .{
                .term = try ctx.arena.dupe(u8, tok.term),
                .pos = tok.pos,
            });
        }
    };

    if (mode == .phrase) {
        var runs: std.ArrayList(std.ArrayList(RawWord)) = .empty;
        const acc = RunAcc{ .arena = arena, .runs = &runs };
        _ = try token.tokenize(text, acc, RunAcc.cb);

        var phrase: std.ArrayList(QWord) = .empty;
        var base_pos: ?u32 = null;
        for (runs.items) |r| {
            for (r.items) |w| {
                const bp = base_pos orelse blk: {
                    base_pos = w.pos;
                    break :blk w.pos;
                };
                tiger.assert(w.pos >= bp);
                try phrase.append(arena, .{
                    .term = w.term,
                    .offset = w.pos - bp,
                });
            }
        }
        if (phrase.items.len == 0) return &.{};
        const single = try arena.alloc([]const QWord, 1);
        single[0] = phrase.items;
        return single;
    }

    var out: std.ArrayList([]const QWord) = .empty;
    var quote_idx: usize = 0;
    var chunks = std.mem.splitScalar(u8, text, '"');
    while (chunks.next()) |chunk| : (quote_idx += 1) {
        const quoted = (quote_idx % 2) == 1;
        var runs: std.ArrayList(std.ArrayList(RawWord)) = .empty;
        const acc = RunAcc{ .arena = arena, .runs = &runs };
        _ = try token.tokenize(chunk, acc, RunAcc.cb);

        if (quoted) {
            var phrase: std.ArrayList(QWord) = .empty;
            var base_pos: ?u32 = null;
            for (runs.items) |r| {
                for (r.items) |w| {
                    const bp = base_pos orelse blk: {
                        base_pos = w.pos;
                        break :blk w.pos;
                    };
                    tiger.assert(w.pos >= bp);
                    try phrase.append(arena, .{
                        .term = w.term,
                        .offset = w.pos - bp,
                    });
                }
            }
            if (phrase.items.len > 0) try out.append(arena, phrase.items);
        } else {
            for (runs.items) |r| {
                if (r.items.len == 0) continue;
                const bp = r.items[0].pos;
                const qwords = try arena.alloc(QWord, r.items.len);
                for (r.items, 0..) |w, wi| {
                    tiger.assert(w.pos >= bp);
                    qwords[wi] = .{
                        .term = w.term,
                        .offset = w.pos - bp,
                    };
                }
                try out.append(arena, qwords);
            }
        }
    }

    return out.items;
}

pub fn pass_filters_meta(strings: []const []const u8, m: SegMeta, f: Filters) bool {
    if (f.sleeves.len > 0) {
        const s_sym = m.sleeve_sym orelse return false;
        const sl_name = strings[s_sym];
        var ok = false;
        for (f.sleeves) |want| {
            if (std.mem.eql(u8, sl_name, want)) {
                ok = true;
                break;
            }
        }
        if (!ok) return false;
    }
    if (f.session) |want_sess| {
        if (!std.mem.eql(u8, strings[m.session_sym], want_sess)) return false;
    }
    if (f.harness) |h| {
        if (m.harness != h) return false;
    }
    if (f.since_ms) |since| {
        if (m.time_ms < since) return false;
    }
    if (f.until_ms) |until| {
        if (m.time_ms > until) return false;
    }
    if (f.roles.len > 0) {
        var ok = false;
        for (f.roles) |r| {
            if (m.role == r) {
                ok = true;
                break;
            }
        }
        if (!ok) return false;
    }
    return true;
}

pub fn pass_filters(seg: *const Segment, m: SegMeta, f: Filters) bool {
    return pass_filters_meta(seg.strings, m, f);
}

pub const DocTf = struct { doc_idx: u32, tf: u32 };

pub fn match_qterm_from_postings(
    arena: std.mem.Allocator,
    term_hits: []const ?[]const PostingHit,
    offsets: []const u32,
) ![]const DocTf {
    tiger.assert(term_hits.len == offsets.len);
    if (term_hits.len == 0) return &.{};
    const first_hits = term_hits[0] orelse return &.{};
    if (first_hits.len == 0) return &.{};
    var res: std.ArrayList(DocTf) = .empty;
    if (term_hits.len == 1) {
        for (first_hits) |ph| {
            try res.append(arena, .{ .doc_idx = ph.doc_idx, .tf = @intCast(ph.positions.len) });
        }
        return res.items;
    }
    for (term_hits[1..]) |opt| {
        if (opt == null) return &.{};
    }
    const base_off = offsets[0];
    for (first_hits) |fh| {
        var matched_count: u32 = 0;
        for (fh.positions) |p0| {
            var all_ok = true;
            for (1..term_hits.len) |k| {
                tiger.assert(offsets[k] >= base_off);
                const rel = offsets[k] - base_off;
                const want: u32 = std.math.add(u32, p0, rel) catch {
                    all_ok = false;
                    break;
                };
                if (!has_doc_pos(term_hits[k].?, fh.doc_idx, want)) {
                    all_ok = false;
                    break;
                }
            }
            if (all_ok) matched_count += 1;
        }
        if (matched_count > 0) {
            try res.append(arena, .{ .doc_idx = fh.doc_idx, .tf = matched_count });
        }
    }
    return res.items;
}

pub fn match_qterm_in_seg(
    arena: std.mem.Allocator,
    seg: *const Segment,
    qterm: []const QWord,
) ![]const DocTf {
    if (qterm.len == 0) return &.{};
    const first_pe = seg.find_term(qterm[0].term) orelse return &.{};
    const first_hits = try walk_postings(arena, seg.postings_slice(first_pe), @intCast(seg.docs.len));
    if (first_hits.len == 0) return &.{};

    var part_hits = try arena.alloc(?[]const PostingHit, qterm.len);
    var offsets = try arena.alloc(u32, qterm.len);
    part_hits[0] = first_hits;
    offsets[0] = qterm[0].offset;
    for (qterm[1..], 1..) |qw, k| {
        const pe = seg.find_term(qw.term) orelse return &.{};
        part_hits[k] = try walk_postings(arena, seg.postings_slice(pe), @intCast(seg.docs.len));
        offsets[k] = qw.offset;
    }
    return match_qterm_from_postings(arena, part_hits, offsets);
}

fn has_doc_pos(hits: []const PostingHit, doc_idx: u32, want_pos: u32) bool {
    var lo: usize = 0;
    var hi: usize = hits.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (hits[mid].doc_idx == doc_idx) {
            var plo: usize = 0;
            var phi: usize = hits[mid].positions.len;
            while (plo < phi) {
                const pm = plo + (phi - plo) / 2;
                const pv = hits[mid].positions[pm];
                if (pv == want_pos) return true;
                if (pv < want_pos) plo = pm + 1 else phi = pm;
            }
            return false;
        } else if (hits[mid].doc_idx < doc_idx) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return false;
}

pub fn build_snippet(
    arena: std.mem.Allocator,
    text: []const u8,
    words: []const []const u8,
) !struct { text: []const u8, highlights: []const HighlightSpan } {
    var spans: std.ArrayList(HighlightSpan) = .empty;
    const Acc = struct {
        arena: std.mem.Allocator,
        words: []const []const u8,
        spans: *std.ArrayList(HighlightSpan),
        fn cb(ctx: @This(), tok: token.Tok) anyerror!void {
            for (ctx.words) |w| {
                if (std.mem.eql(u8, w, tok.term)) {
                    try ctx.spans.append(ctx.arena, .{ .start = tok.start, .end = tok.end });
                    break;
                }
            }
        }
    };
    _ = try token.tokenize(text, Acc{ .arena = arena, .words = words, .spans = &spans }, Acc.cb);

    std.mem.sort(HighlightSpan, spans.items, {}, struct {
        fn less(_: void, a: HighlightSpan, b: HighlightSpan) bool {
            return a.start < b.start;
        }
    }.less);

    var merged: std.ArrayList(HighlightSpan) = .empty;
    for (spans.items) |sp| {
        if (merged.items.len > 0 and sp.start <= merged.items[merged.items.len - 1].end) {
            merged.items[merged.items.len - 1].end = @max(merged.items[merged.items.len - 1].end, sp.end);
        } else {
            try merged.append(arena, sp);
        }
    }

    const lead = snippet_max_bytes / 6;
    var start: usize = 0;
    var best_n: usize = 0;
    for (merged.items, 0..) |m, i| {
        const from = m.start -| lead;
        const from_prefix_len: usize = if (from > 0) 3 else 0;
        const from_max_no_suffix = snippet_max_bytes -| from_prefix_len;
        const from_win_max = if (text.len - from <= from_max_no_suffix) from_max_no_suffix else from_max_no_suffix -| 3;
        var cnt: usize = 0;
        for (merged.items[i..]) |m2| {
            if (m2.end <= from + from_win_max) cnt += 1 else break;
        }
        if (cnt > best_n) {
            best_n = cnt;
            start = from;
        }
    }
    while (start > 0 and (text[start] & 0xc0) == 0x80) start -= 1;
    if (start > 0) {
        const init_max_no_suffix = snippet_max_bytes -| 3;
        const init_win_max = if (text.len - start <= init_max_no_suffix) init_max_no_suffix else init_max_no_suffix -| 3;
        var first_hl_start: usize = text.len;
        for (merged.items) |m| {
            if (m.start >= start and m.end <= start + init_win_max) {
                first_hl_start = m.start;
                break;
            }
        }
        const snap_limit = @min(start + 24, first_hl_start);
        var s = start;
        if (std.ascii.isWhitespace(text[s])) {
            while (s < first_hl_start and std.ascii.isWhitespace(text[s])) : (s += 1) {}
            if (s < text.len) start = s;
        } else if (!std.ascii.isWhitespace(text[s - 1])) {
            while (s < snap_limit and !std.ascii.isWhitespace(text[s])) : (s += 1) {}
            if (s < text.len and std.ascii.isWhitespace(text[s])) {
                while (s < first_hl_start and std.ascii.isWhitespace(text[s])) : (s += 1) {}
                if (s < text.len) start = s;
            }
        }
    }

    // Reserve bytes for leading/trailing "..." so total snippet length never exceeds snippet_max_bytes.
    const prefix_len: usize = if (start > 0) 3 else 0;
    const max_no_suffix = snippet_max_bytes -| prefix_len;
    var end: usize = if (text.len - start <= max_no_suffix)
        text.len
    else
        start + (max_no_suffix -| 3);
    if (end < text.len) {
        while (end > start and (text[end] & 0xc0) == 0x80) end -= 1;
    }
    if (end < text.len) {
        var last_hl_end: usize = start;
        for (merged.items) |m| {
            if (m.start >= start and m.end <= end) {
                last_hl_end = @max(last_hl_end, m.end);
            }
        }
        var e = end;
        if (!std.ascii.isWhitespace(text[end])) {
            const back_floor = @max(end -| 24, @max(start, last_hl_end));
            while (e > back_floor and !std.ascii.isWhitespace(text[e - 1])) : (e -= 1) {}
            if (e > start and (e > back_floor or std.ascii.isWhitespace(text[e - 1]))) {
                while (e > start and e > last_hl_end and std.ascii.isWhitespace(text[e - 1])) : (e -= 1) {}
                if (e > start) end = e;
            }
        } else {
            while (e > start and e > last_hl_end and std.ascii.isWhitespace(text[e - 1])) : (e -= 1) {}
            if (e > start) end = e;
        }
    }

    const prefix: []const u8 = if (start > 0) "..." else "";
    const suffix: []const u8 = if (end < text.len) "..." else "";
    const window = text[start..end];
    var flat = try arena.alloc(u8, prefix.len + window.len + suffix.len);
    tiger.assert(flat.len <= snippet_max_bytes);
    if (prefix.len > 0) @memcpy(flat[0..prefix.len], prefix);
    for (window, 0..) |c, idx| {
        flat[prefix.len + idx] = if (c < 0x20 or c == ' ') ' ' else c;
    }
    if (suffix.len > 0) @memcpy(flat[prefix.len + window.len ..], suffix);

    var hl: std.ArrayList(HighlightSpan) = .empty;
    for (merged.items) |m| {
        if (m.start >= start and m.end <= end) {
            try hl.append(arena, .{
                .start = prefix.len + (m.start - start),
                .end = prefix.len + (m.end - start),
            });
        }
    }
    return .{ .text = flat, .highlights = hl.items };
}

pub fn bm25_search(
    arena: std.mem.Allocator,
    segs: []const Segment,
    query_text: []const u8,
    mode: QueryMode,
    filters: Filters,
    limit: usize,
) ![]SearchHit {
    if (limit == 0 or segs.len == 0) return &.{};
    const qterms = try parse_query_terms(arena, query_text, mode);
    if (qterms.len == 0) return &.{};

    var total_docs: u64 = 0;
    var total_len: u64 = 0;
    for (segs) |*s| {
        total_docs += s.docs.len;
        for (s.docs) |d| total_len += d.len;
    }
    if (total_docs == 0) return &.{};
    const n_f: f64 = @floatFromInt(total_docs);
    const avgdl: f64 = @max(@as(f64, @floatFromInt(total_len)) / n_f, 1.0);

    var per = try arena.alloc([]const []const DocTf, qterms.len);
    var dfs = try arena.alloc(u64, qterms.len);
    for (qterms, 0..) |qt, qi| {
        const seg_row = try arena.alloc([]const DocTf, segs.len);
        var df_sum: u64 = 0;
        for (segs, 0..) |*s, si| {
            seg_row[si] = try match_qterm_in_seg(arena, s, qt);
            df_sum += seg_row[si].len;
        }
        per[qi] = seg_row;
        dfs[qi] = df_sum;
    }

    const need: usize = if (mode == .any) 1 else qterms.len;
    var ranked: std.ArrayList(struct { score: f64, id: u64, si: usize, d: u32 }) = .empty;

    for (segs, 0..) |*s, si| {
        var acc: std.AutoHashMapUnmanaged(u32, struct { score: f64, hits: usize }) = .empty;
        for (0..qterms.len) |qi| {
            const df_f: f64 = @floatFromInt(dfs[qi]);
            const idf = @log(1.0 + (n_f - df_f + 0.5) / (df_f + 0.5));
            for (per[qi][si]) |m| {
                const doc_meta = s.docs[m.doc_idx];
                if (!pass_filters(s, doc_meta, filters)) continue;
                const tf_f: f64 = @floatFromInt(m.tf);
                const dl_f: f64 = @floatFromInt(doc_meta.len);
                const norm = bm25_k1 * (1.0 - bm25_b + bm25_b * dl_f / avgdl);
                const contrib = idf * tf_f * (bm25_k1 + 1.0) / (tf_f + norm);
                const gop = try acc.getOrPut(arena, m.doc_idx);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .score = contrib, .hits = 1 };
                } else {
                    gop.value_ptr.score += contrib;
                    gop.value_ptr.hits += 1;
                }
            }
        }
        var it = acc.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.hits >= need) {
                const di = e.key_ptr.*;
                try ranked.append(arena, .{
                    .score = e.value_ptr.score,
                    .id = s.docs[di].id,
                    .si = si,
                    .d = di,
                });
            }
        }
    }

    std.mem.sort(@TypeOf(ranked.items[0]), ranked.items, {}, struct {
        fn less(_: void, a: @TypeOf(ranked.items[0]), b: @TypeOf(ranked.items[0])) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.id > b.id;
        }
    }.less);

    const out_n = @min(limit, ranked.items.len);
    var words: std.ArrayList([]const u8) = .empty;
    for (qterms) |qt| {
        for (qt) |w| try words.append(arena, w.term);
    }

    var hits = try arena.alloc(SearchHit, out_n);
    for (ranked.items[0..out_n], 0..) |r, idx| {
        const meta = segs[r.si].docs[r.d];
        const txt = segs[r.si].doc_text(meta);
        const snip = try build_snippet(arena, txt, words.items);
        hits[idx] = .{
            .doc_id = meta.id,
            .seg_idx = r.si,
            .doc_idx = r.d,
            .score = r.score,
            .snippet_text = snip.text,
            .highlights = snip.highlights,
        };
    }
    return hits;
}
