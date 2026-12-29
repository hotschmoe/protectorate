const std = @import("std");
const tiger = @import("../tiger.zig");

pub const max_grants: usize = 256;

pub const Mode = enum {
    open,
    replies,
};

pub const Grant = struct {
    from: []u8,
    to: []u8,
};

/// Inter-sleeve inbox policy table; `.replies` consumes a 1-shot grant and issues a reciprocal grant.
pub const PolicyTable = struct {
    modes: std.StringHashMapUnmanaged(Mode) = .empty,
    grants: std.ArrayList(Grant) = .empty,

    pub fn deinit(self: *PolicyTable, gpa: std.mem.Allocator) void {
        var it = self.modes.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
        }
        self.modes.deinit(gpa);
        for (self.grants.items) |g| {
            gpa.free(g.from);
            gpa.free(g.to);
        }
        self.grants.deinit(gpa);
        self.* = .{};
    }

    pub fn set_mode(self: *PolicyTable, gpa: std.mem.Allocator, sleeve_id: []const u8, mode: Mode) error{OutOfMemory}!void {
        if (self.modes.getPtr(sleeve_id)) |ptr| {
            ptr.* = mode;
            return;
        }
        const key_dup = try gpa.dupe(u8, sleeve_id);
        errdefer gpa.free(key_dup);
        try self.modes.put(gpa, key_dup, mode);
    }

    pub fn get_mode(self: *const PolicyTable, sleeve_id: []const u8) Mode {
        return self.modes.get(sleeve_id) orelse .open;
    }

    pub fn remove_sleeve(self: *PolicyTable, gpa: std.mem.Allocator, sleeve_id: []const u8) void {
        if (self.modes.fetchRemove(sleeve_id)) |kv| {
            gpa.free(kv.key);
        }
        var write_idx: usize = 0;
        for (self.grants.items) |g| {
            if (std.mem.eql(u8, g.from, sleeve_id) or std.mem.eql(u8, g.to, sleeve_id)) {
                gpa.free(g.from);
                gpa.free(g.to);
            } else {
                self.grants.items[write_idx] = g;
                write_idx += 1;
            }
        }
        self.grants.items.len = write_idx;
    }

    pub fn check_and_record_send(self: *PolicyTable, gpa: std.mem.Allocator, from_id: []const u8, to_id: []const u8) error{OutOfMemory}!bool {
        switch (self.get_mode(to_id)) {
            .open => {
                try self.record_grant(gpa, to_id, from_id);
                return true;
            },
            .replies => {
                const idx = self.find_grant(from_id, to_id) orelse return false;
                const consumed = self.grants.orderedRemove(idx);
                if (self.find_grant(to_id, from_id)) |existing_idx| {
                    gpa.free(consumed.from);
                    gpa.free(consumed.to);
                    move_to_back(self.grants.items, existing_idx);
                } else {
                    self.grants.appendAssumeCapacity(.{ .from = consumed.to, .to = consumed.from });
                }
                tiger.assert(self.grants.items.len <= max_grants);
                return true;
            },
        }
    }

    fn find_grant(self: *const PolicyTable, from_id: []const u8, to_id: []const u8) ?usize {
        for (self.grants.items, 0..) |g, i| {
            if (std.mem.eql(u8, g.from, from_id) and std.mem.eql(u8, g.to, to_id)) {
                return i;
            }
        }
        return null;
    }

    fn record_grant(self: *PolicyTable, gpa: std.mem.Allocator, from_id: []const u8, to_id: []const u8) error{OutOfMemory}!void {
        if (self.find_grant(from_id, to_id)) |idx| {
            move_to_back(self.grants.items, idx);
            return;
        }
        const from_dup = try gpa.dupe(u8, from_id);
        errdefer gpa.free(from_dup);
        const to_dup = try gpa.dupe(u8, to_id);
        errdefer gpa.free(to_dup);
        if (self.grants.items.len < max_grants) {
            try self.grants.append(gpa, .{ .from = from_dup, .to = to_dup });
        } else {
            const oldest = self.grants.orderedRemove(0);
            gpa.free(oldest.from);
            gpa.free(oldest.to);
            self.grants.appendAssumeCapacity(.{ .from = from_dup, .to = to_dup });
        }
        tiger.assert(self.grants.items.len <= max_grants);
    }

    /// Encodes explicit sleeve modes as a sorted JSON object.
    pub fn encode_modes_json(self: *const PolicyTable, arena: std.mem.Allocator) ![]u8 {
        var keys: std.ArrayList([]const u8) = .empty;
        try keys.ensureTotalCapacity(arena, self.modes.count());
        var it = self.modes.keyIterator();
        while (it.next()) |k| {
            keys.appendAssumeCapacity(k.*);
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);

        var buf: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &buf.writer };
        try jw.beginObject();
        for (keys.items) |k| {
            const mode = self.modes.get(k).?;
            try jw.objectField(k);
            try jw.write(@tagName(mode));
        }
        try jw.endObject();
        return buf.written();
    }

    /// Loads valid `"open"`/`"replies"` entries from a JSON object; ignores other values.
    pub fn load_modes_json(self: *PolicyTable, gpa: std.mem.Allocator, bytes: []const u8) !void {
        var parse_arena = std.heap.ArenaAllocator.init(gpa);
        defer parse_arena.deinit();
        const val = try std.json.parseFromSliceLeaky(std.json.Value, parse_arena.allocator(), bytes, .{});
        if (val != .object) return error.InvalidInboxPolicy;
        var it = val.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) continue;
            const s = entry.value_ptr.*.string;
            if (std.mem.eql(u8, s, "open")) {
                try self.set_mode(gpa, entry.key_ptr.*, .open);
            } else if (std.mem.eql(u8, s, "replies")) {
                try self.set_mode(gpa, entry.key_ptr.*, .replies);
            }
        }
    }
};

fn move_to_back(items: []Grant, idx: usize) void {
    tiger.assert(idx < items.len);
    const g = items[idx];
    var i = idx;
    while (i + 1 < items.len) : (i += 1) {
        items[i] = items[i + 1];
    }
    items[items.len - 1] = g;
}
