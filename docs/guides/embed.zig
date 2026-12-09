pub const Guide = struct {
    name: []const u8,
    body: []const u8,
};

pub const all = [_]Guide{
    .{ .name = "protectorate.md", .body = @embedFile("protectorate.md") },
    .{ .name = "pt-browse.mjs", .body = @embedFile("pt-browse.mjs") },
    .{ .name = "tigerstyle.md", .body = @embedFile("tigerstyle.md") },
    .{ .name = "go.md", .body = @embedFile("go.md") },
    .{ .name = "rust.md", .body = @embedFile("rust.md") },
    .{ .name = "zig-0.17.1.md", .body = @embedFile("zig-0.17.1.md") },
};
