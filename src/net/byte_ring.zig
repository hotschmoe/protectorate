const std = @import("std");
const tiger = @import("../tiger.zig");

pub const max_capacity: usize = 4 << 20;

pub const ReadResult = struct {
    data: []const u8,
    next_offset: u64,
    dropped: u64,
};

/// Bounded fixed-capacity byte ring with monotonic logical byte offsets.
/// Every logical byte offset `o` maps directly to `buf[o % cap]`.
pub const ByteRing = struct {
    buf: []u8,
    cap: usize,
    total_written: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, cap: usize) error{OutOfMemory}!ByteRing {
        tiger.assert(cap > 0 and cap <= max_capacity);
        const buf = try gpa.alloc(u8, cap);
        return .{
            .buf = buf,
            .cap = cap,
            .total_written = 0,
        };
    }

    pub fn deinit(self: *ByteRing, gpa: std.mem.Allocator) void {
        gpa.free(self.buf);
        self.* = undefined;
    }

    pub fn head_offset(self: *const ByteRing) u64 {
        return self.total_written -| @as(u64, self.cap);
    }

    pub fn tail_offset(self: *const ByteRing) u64 {
        return self.total_written;
    }

    pub fn len(self: *const ByteRing) usize {
        return @intCast(@min(self.total_written, @as(u64, self.cap)));
    }

    pub fn write(self: *ByteRing, bytes: []const u8) void {
        if (bytes.len == 0) return;
        tiger.assert(std.math.maxInt(u64) - self.total_written >= @as(u64, bytes.len));
        const src = if (bytes.len >= self.cap) bytes[bytes.len - self.cap ..] else bytes;
        const start_offset = self.total_written + @as(u64, bytes.len - src.len);
        const idx: usize = @intCast(start_offset % @as(u64, self.cap));
        const first = @min(src.len, self.cap - idx);
        @memcpy(self.buf[idx .. idx + first], src[0..first]);
        if (first < src.len) {
            @memcpy(self.buf[0 .. src.len - first], src[first..]);
        }
        self.total_written += @as(u64, bytes.len);
    }

    pub fn read_from(self: *const ByteRing, offset: u64, dst: []u8) ReadResult {
        const head = self.head_offset();
        const tail = self.tail_offset();
        var dropped: u64 = 0;
        var start = offset;
        if (start < head) {
            dropped = head - start;
            start = head;
        }
        if (start >= tail) {
            return .{ .data = dst[0..0], .next_offset = tail, .dropped = dropped };
        }
        const avail: u64 = tail - start;
        const to_read: usize = @intCast(@min(avail, @as(u64, dst.len)));
        if (to_read == 0) {
            return .{ .data = dst[0..0], .next_offset = start, .dropped = dropped };
        }
        const idx: usize = @intCast(start % @as(u64, self.cap));
        const first = @min(to_read, self.cap - idx);
        @memcpy(dst[0..first], self.buf[idx .. idx + first]);
        if (first < to_read) {
            @memcpy(dst[first..to_read], self.buf[0 .. to_read - first]);
        }
        return .{
            .data = dst[0..to_read],
            .next_offset = start + @as(u64, to_read),
            .dropped = dropped,
        };
    }
};
