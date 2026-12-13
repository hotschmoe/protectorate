const std = @import("std");
const tiger = @import("../tiger.zig");
const schema = @import("../api/schema.zig");

pub const RecentCosts = struct {
    const sample_count_max = 9;

    samples: tiger.BoundedArray(Sample, sample_count_max) = .{},

    const Sample = struct {
        at_ms: i64,
        cost: f64,
    };

    fn add(self: *RecentCosts, sample: Sample) void {
        const samples = self.samples.slice();
        var index: usize = 0;
        while (index < samples.len and
            (samples[index].at_ms > sample.at_ms or
                (samples[index].at_ms == sample.at_ms and samples[index].cost >= sample.cost))) : (index += 1)
        {}
        if (index == self.samples.buffer.len) return;
        if (self.samples.len < self.samples.buffer.len) self.samples.len += 1;
        @memmove(self.samples.buffer[index + 1 .. self.samples.len], self.samples.buffer[index .. self.samples.len - 1]);
        self.samples.buffer[index] = sample;
    }

    pub fn median(self: *RecentCosts) ?f64 {
        const samples = self.samples.slice_mut();
        if (samples.len == 0) return null;
        std.mem.sort(Sample, samples, {}, struct {
            fn less_than(_: void, lhs: Sample, rhs: Sample) bool {
                return lhs.cost < rhs.cost;
            }
        }.less_than);
        return samples[(samples.len - 1) / 2].cost / 2 + samples[samples.len / 2].cost / 2;
    }
};

const FileEntry = struct {
    mu: std.Io.Mutex = .init,
    next_seq: u64 = 1,
    path: []const u8,
};

const tail_window_bytes: u64 = 4 << 20;
const read_tail_window_bytes: u64 = 8 << 20;
const max_line_bytes: usize = 16 << 20;

const TailSlice = struct {
    buf: []u8,
    slice: []const u8,
};

fn read_tail_buf(io: std.Io, alloc: std.mem.Allocator, path: []const u8, max_bytes: u64) !?TailSlice {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer f.close(io);
    const len = try f.length(io);
    if (len == 0) return null;
    const start: u64 = if (len > max_bytes) len - max_bytes else 0;
    const want: usize = @intCast(len - start);
    const buf = try alloc.alloc(u8, want);
    errdefer alloc.free(buf);
    const got = try f.readPositionalAll(io, buf, start);
    if (start > 0) {
        const nl = std.mem.findScalar(u8, buf[0..got], '\n') orelse {
            alloc.free(buf);
            return null;
        };
        return .{ .buf = buf, .slice = buf[nl + 1 .. got] };
    }
    return .{ .buf = buf, .slice = buf[0..got] };
}

fn is_delta_entry(entry: schema.Entry) bool {
    return switch (entry) {
        .assistant_text => |a| a.delta,
        .reasoning => |r| r.delta,
        .unknown => |u| u.val == .object and
            if (u.val.object.get("delta")) |dv| (dv == .bool and dv.bool) else false,
        else => false,
    };
}

fn format_reply_entries(arena: std.mem.Allocator, entries: []const schema.ChatEntry, reverse: bool) ![]const u8 {
    if (entries.len == 0) return "";
    var has_final = false;
    for (entries) |ce| {
        if (!ce.entry.assistant_text.delta) {
            has_final = true;
            break;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    if (reverse) {
        var i = entries.len;
        while (i > 0) {
            i -= 1;
            const at = entries[i].entry.assistant_text;
            if (has_final and at.delta) continue;
            if (has_final and out.items.len > 0) try out.appendSlice(arena, "\n\n");
            try out.appendSlice(arena, at.text);
        }
    } else {
        for (entries) |ce| {
            const at = ce.entry.assistant_text;
            if (has_final and at.delta) continue;
            if (has_final and out.items.len > 0) try out.appendSlice(arena, "\n\n");
            try out.appendSlice(arena, at.text);
        }
    }
    return out.items;
}

pub const TranscriptStore = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    map_mu: std.Io.Mutex = .init,
    entries: std.StringHashMapUnmanaged(*FileEntry) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !TranscriptStore {
        try std.Io.Dir.cwd().createDirPath(io, dir_path);
        return .{
            .gpa = gpa,
            .io = io,
            .dir_path = try gpa.dupe(u8, dir_path),
        };
    }

    pub fn deinit(self: *TranscriptStore) void {
        var it = self.entries.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.*.path);
            self.gpa.destroy(e.value_ptr.*);
        }
        self.entries.deinit(self.gpa);
        self.gpa.free(self.dir_path);
    }

    fn scan_max_seq(self: *TranscriptStore, path: []const u8) u64 {
        const tail = (read_tail_buf(self.io, self.gpa, path, tail_window_bytes) catch null) orelse
            (read_tail_buf(self.io, self.gpa, path, 32 << 20) catch return 0) orelse
            return 0;
        defer self.gpa.free(tail.buf);

        var line_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer line_arena.deinit();

        var pos: usize = tail.slice.len;
        while (pos > 0) {
            const nl = std.mem.lastIndexOfScalar(u8, tail.slice[0..pos], '\n');
            const line_start = if (nl) |idx| idx + 1 else 0;
            const tr = std.mem.trim(u8, tail.slice[line_start..pos], " \t\r");
            pos = nl orelse 0;
            if (tr.len == 0) continue;
            _ = line_arena.reset(.retain_capacity);
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, line_arena.allocator(), tr, .{}) catch continue;
            if (parsed == .object) {
                if (parsed.object.get("seq")) |sv| {
                    if (sv == .integer and sv.integer > 0) {
                        return @intCast(sv.integer);
                    }
                }
            }
        }
        return 0;
    }

    fn get_or_open(self: *TranscriptStore, sleeve_id: []const u8) !*FileEntry {
        {
            self.map_mu.lockUncancelable(self.io);
            defer self.map_mu.unlock(self.io);
            if (self.entries.get(sleeve_id)) |fe| return fe;
        }

        const path = try std.fmt.allocPrint(self.gpa, "{s}/{s}.jsonl", .{ self.dir_path, sleeve_id });
        var path_owned = true;
        errdefer if (path_owned) self.gpa.free(path);

        const max_seq = self.scan_max_seq(path);

        self.map_mu.lockUncancelable(self.io);
        defer self.map_mu.unlock(self.io);
        if (self.entries.get(sleeve_id)) |existing| {
            self.gpa.free(path);
            path_owned = false;
            return existing;
        }

        const fe = try self.gpa.create(FileEntry);
        errdefer self.gpa.destroy(fe);
        fe.* = .{
            .next_seq = max_seq + 1,
            .path = path,
        };
        const kdup = try self.gpa.dupe(u8, sleeve_id);
        errdefer self.gpa.free(kdup);
        try self.entries.put(self.gpa, kdup, fe);
        path_owned = false;
        return fe;
    }

    /// Return the next sequence number that will be assigned to the next persisted entry for
    /// `sleeve_id`, without incrementing or touching disk. Used so live `delta: true` stream
    /// chunks share the exact `seq` of the closing `delta: false` block.
    pub fn peek_seq(self: *TranscriptStore, sleeve_id: []const u8) !u64 {
        const fe = try self.get_or_open(sleeve_id);
        fe.mu.lockUncancelable(self.io);
        defer fe.mu.unlock(self.io);
        return fe.next_seq;
    }

    pub fn append(
        self: *TranscriptStore,
        sleeve_id: []const u8,
        g: u64,
        turn: u64,
        at_ms: i64,
        entry: schema.Entry,
    ) !schema.ChatEntry {
        const fe = try self.get_or_open(sleeve_id);
        fe.mu.lockUncancelable(self.io);
        defer fe.mu.unlock(self.io);

        const seq = fe.next_seq;
        fe.next_seq += 1;

        const chat_entry: schema.ChatEntry = .{
            .seq = seq,
            .g = g,
            .turn = turn,
            .at_ms = .{ .ms = at_ms },
            .entry = entry,
        };

        const line = try schema.encode_alloc(self.gpa, chat_entry);
        defer self.gpa.free(line);

        const with_nl = try self.gpa.alloc(u8, line.len + 1);
        defer self.gpa.free(with_nl);
        @memcpy(with_nl[0..line.len], line);
        with_nl[line.len] = '\n';

        var f = std.Io.Dir.cwd().openFile(self.io, fe.path, .{ .mode = .read_write }) catch
            try std.Io.Dir.cwd().createFile(self.io, fe.path, .{ .read = true, .truncate = false });
        defer f.close(self.io);
        const st = try f.stat(self.io);
        try f.writePositionalAll(self.io, with_nl, st.size);
        return chat_entry;
    }

    pub fn read(
        self: *TranscriptStore,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        from_seq: ?u64,
        limit: ?u64,
    ) !schema.Transcript {
        const fe = try self.get_or_open(sleeve_id);
        fe.mu.lockUncancelable(self.io);
        defer fe.mu.unlock(self.io);

        const max_n: usize = @intCast(@min(limit orelse 500, @as(u64, std.math.maxInt(usize))));
        var list: std.ArrayList(schema.ChatEntry) = .empty;
        var has_more = false;

        var scratch_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch_arena.deinit();

        if (from_seq) |min_seq| {
            var f = std.Io.Dir.cwd().openFile(self.io, fe.path, .{}) catch {
                return .{ .sleeve_id = try arena.dupe(u8, sleeve_id) };
            };
            defer f.close(self.io);

            var rbuf: [64 * 1024]u8 = undefined;
            var r = f.reader(self.io, &rbuf);
            var line_aw: std.Io.Writer.Allocating = .init(self.gpa);
            defer line_aw.deinit();

            while (true) {
                line_aw.clearRetainingCapacity();
                _ = r.interface.streamDelimiterLimit(&line_aw.writer, '\n', .limited(max_line_bytes)) catch |err| switch (err) {
                    error.StreamTooLong => {
                        _ = r.interface.discardDelimiterInclusive('\n') catch break;
                        continue;
                    },
                    else => break,
                };
                const at_eof = if (r.interface.peekByte()) |b| blk: {
                    if (b == '\n') r.interface.toss(1);
                    break :blk false;
                } else |_| true;

                const tr = std.mem.trim(u8, line_aw.written(), " \t\r");
                if (tr.len > 0) {
                    _ = scratch_arena.reset(.retain_capacity);
                    if (schema.decode_arena(schema.ChatEntry, scratch_arena.allocator(), tr)) |probe_ce| {
                        if (!is_delta_entry(probe_ce.entry) and probe_ce.seq >= min_seq) {
                            if (list.items.len >= max_n) {
                                has_more = true;
                                break;
                            }
                            if (schema.decode_arena(schema.ChatEntry, arena, tr)) |kept| {
                                try list.append(arena, kept);
                            } else |_| {}
                        }
                    } else |_| {}
                }
                if (at_eof) break;
            }
        } else {
            const tail = (read_tail_buf(self.io, arena, fe.path, read_tail_window_bytes) catch {
                return .{ .sleeve_id = try arena.dupe(u8, sleeve_id) };
            }) orelse {
                return .{ .sleeve_id = try arena.dupe(u8, sleeve_id) };
            };
            const raw = tail.slice;

            // Without an explicit cursor, return the most recent `max_n` entries in chronological order.
            var pos: usize = raw.len;
            while (pos > 0) {
                const nl = std.mem.lastIndexOfScalar(u8, raw[0..pos], '\n');
                const line_start = if (nl) |idx| idx + 1 else 0;
                const tr = std.mem.trim(u8, raw[line_start..pos], " \t\r");
                pos = nl orelse 0;
                if (tr.len == 0) continue;
                _ = scratch_arena.reset(.retain_capacity);
                const probe_ce = schema.decode_arena(schema.ChatEntry, scratch_arena.allocator(), tr) catch continue;
                if (is_delta_entry(probe_ce.entry)) continue;
                if (list.items.len >= max_n) {
                    has_more = true;
                    break;
                }
                const ce = schema.decode_arena(schema.ChatEntry, arena, tr) catch continue;
                try list.append(arena, ce);
            }
            std.mem.reverse(schema.ChatEntry, list.items);
        }

        return .{
            .sleeve_id = try arena.dupe(u8, sleeve_id),
            .entries = list.items,
            .more = has_more,
        };
    }

    /// Extract the assistant reply text for `request_id` (or the latest turn if null),
    /// scanning from a bounded tail window so long transcripts stay O(current turn) and never
    /// fail on >64 MiB files. Stops at turn/generation boundaries and deduplicates delta chunks.
    pub fn extract_reply(
        self: *TranscriptStore,
        arena: std.mem.Allocator,
        sleeve_id: []const u8,
        request_id: ?[]const u8,
    ) ![]const u8 {
        const fe = try self.get_or_open(sleeve_id);
        fe.mu.lockUncancelable(self.io);
        defer fe.mu.unlock(self.io);

        const tail = (read_tail_buf(self.io, arena, fe.path, tail_window_bytes) catch return "") orelse return "";
        const raw = tail.slice;
        if (raw.len == 0) return "";

        if (request_id) |want_id| {
            if (want_id.len > 0) {
                var anchor_end: ?usize = null;
                var anchor_g: u64 = 0;
                var pos: usize = raw.len;
                while (pos > 0) {
                    const line_end = pos;
                    const nl = std.mem.lastIndexOfScalar(u8, raw[0..pos], '\n');
                    const line_start = if (nl) |idx| idx + 1 else 0;
                    const tr = std.mem.trim(u8, raw[line_start..pos], " \t\r");
                    pos = nl orelse 0;
                    if (tr.len == 0) continue;
                    if (std.mem.find(u8, tr, "\"user_message\"") == null) continue;
                    const ce = schema.decode_arena(schema.ChatEntry, arena, tr) catch continue;
                    if (ce.entry == .user_message and std.mem.eql(u8, ce.entry.user_message.request_id, want_id)) {
                        anchor_end = line_end;
                        anchor_g = ce.g;
                        break;
                    }
                }
                const start_off = anchor_end orelse return "";
                var fwd_entries: std.ArrayList(schema.ChatEntry) = .empty;
                var lines = std.mem.splitScalar(u8, raw[start_off..], '\n');
                while (lines.next()) |raw_ln| {
                    const tr = std.mem.trim(u8, raw_ln, " \t\r");
                    if (tr.len == 0) continue;
                    const is_relevant =
                        std.mem.find(u8, tr, "\"assistant_text\"") != null or
                        std.mem.find(u8, tr, "\"user_message\"") != null or
                        std.mem.find(u8, tr, "\"turn_settled\"") != null or
                        std.mem.find(u8, tr, "\"exited\"") != null or
                        std.mem.find(u8, tr, "\"session_info\"") != null;
                    if (!is_relevant) continue;

                    const ce = schema.decode_arena(schema.ChatEntry, arena, tr) catch continue;
                    if (anchor_g != 0 and ce.g != anchor_g) break;
                    switch (ce.entry) {
                        .user_message, .turn_settled, .exited, .session_info => break,
                        .assistant_text => try fwd_entries.append(arena, ce),
                        else => {},
                    }
                }
                return format_reply_entries(arena, fwd_entries.items, false);
            }
        }

        var rev_entries: std.ArrayList(schema.ChatEntry) = .empty;
        var tail_g: ?u64 = null;
        var saw_settled = false;
        var saw_exited = false;
        var pos: usize = raw.len;
        while (pos > 0) {
            const nl = std.mem.lastIndexOfScalar(u8, raw[0..pos], '\n');
            const line_start = if (nl) |idx| idx + 1 else 0;
            const tr = std.mem.trim(u8, raw[line_start..pos], " \t\r");
            pos = nl orelse 0;
            if (tr.len == 0) continue;

            // Fast pre-filter before full JSON decode when scanning past reasoning/tool frames.
            const is_anchor_or_text =
                std.mem.find(u8, tr, "\"assistant_text\"") != null or
                std.mem.find(u8, tr, "\"user_message\"") != null or
                std.mem.find(u8, tr, "\"turn_started\"") != null or
                std.mem.find(u8, tr, "\"turn_settled\"") != null or
                std.mem.find(u8, tr, "\"exited\"") != null or
                std.mem.find(u8, tr, "\"session_info\"") != null;
            if (!is_anchor_or_text) continue;

            const ce = schema.decode_arena(schema.ChatEntry, arena, tr) catch continue;
            if (tail_g == null) {
                tail_g = ce.g;
            } else if (ce.g != tail_g.?) {
                break;
            }

            switch (ce.entry) {
                .session_info, .turn_started, .user_message => break,
                .turn_settled => {
                    if (rev_entries.items.len > 0 or saw_settled) break;
                    saw_settled = true;
                },
                .exited => {
                    if (rev_entries.items.len > 0 or saw_settled or saw_exited) break;
                    saw_exited = true;
                },
                .assistant_text => try rev_entries.append(arena, ce),
                else => {},
            }
        }

        return format_reply_entries(arena, rev_entries.items, true);
    }

    pub fn path_for(self: *TranscriptStore, arena: std.mem.Allocator, sleeve_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}.jsonl", .{ self.dir_path, sleeve_id });
    }

    pub fn collect_costs(self: *TranscriptStore, arena: std.mem.Allocator, sleeve_id: []const u8, costs: *RecentCosts) !void {
        const path = try self.path_for(arena, sleeve_id);
        var file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(self.io);
        var line_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer line_arena.deinit();
        var buffer: [16 * 1024]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        while (true) {
            const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    _ = reader.interface.discardDelimiterInclusive('\n') catch break;
                    continue;
                },
                else => return err,
            } orelse break;
            if (std.mem.find(u8, line, "\"turn_settled\"") == null) continue;
            defer _ = line_arena.reset(.retain_capacity);
            const chat = schema.decode_arena(schema.ChatEntry, line_arena.allocator(), line) catch continue;
            if (chat.entry != .turn_settled or chat.entry.turn_settled.stop != .end_turn) continue;
            const cost = chat.entry.turn_settled.usage.cost_usd orelse continue;
            if (std.math.isFinite(cost) and cost >= 0) costs.add(.{ .at_ms = chat.at_ms.ms, .cost = cost });
        }
    }
};
