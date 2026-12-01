# Zig 0.17.1 Reference & Style Guide

**Installed version**: `zig 0.17.1`. Use Zig for existing Zig repositories (such as Protectorate, Teak, etc.). Zig 0.17.1 has major syntax and `std.Io` changes compared to 0.11-0.15 -- read every section carefully before writing code.

Inside Protectorate's bwrap sandbox, point Zig's global cache at `$TMPDIR`:
```bash
export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global"
```
Pass `-j4` on direct `zig build` calls so parallel agents do not starve the host.

## 1. Casts take one argument; type comes from destination

- `@intCast(x)`, `@ptrFromInt(a)`, `@alignCast(p)`, `@truncate(x)` take **1 argument** (never 2).
- Provide the destination type: `const y: u8 = @intCast(x);` or `@as(u8, @intCast(x))`.
- Inside expressions, wrap with `@as(T, ...)`: `@as(u32, @intCast(b)) - 48`.
- Renamed builtins: `@ptrFromInt`, `@intFromPtr`, `@enumFromInt`, `@intFromEnum`, `@intFromFloat`, `@floatFromInt`, `@intFromBool`.

## 2. Unused, immutable, and comptime_int are errors

- A `var` never reassigned must be `const`.
- Unused locals/params are compile errors: delete them or `_ = x;`. Pointless discard of a used variable is also an error.
- Parameters are immutable (`const`); pass `*Self` to mutate.
- `var i = 0;` fails; write `var i: usize = 0;`.

## 3. Array initialization & syntax changes

- `[_]u8{0} ** 8` is gone. Use `@splat(0)`: `var buf: [64]u8 = @splat(0);`.
- `for (xs, 0..) |x, i|` (not `for (xs) |x, i|`).
- Shift RHS must be log2 width (`u5` for `u32`, `u6` for `u64`): `@as(u64, 1) << @intCast(bit)`.
- Wrapping ops: `+%`, `-%`, `*%`. Saturating ops: `+|`, `-|`, `*|`.
- `@memcpy(dst, src)` requires equal slice lengths; `@memset(dst, val)`.
- `std.mem.copy` is gone; use `@memcpy`.
- `usingnamespace` and `async`/`await` are gone.
- `@setCold(true)` is gone; use `@branchHint(.cold);`.

## 4. `std.ArrayList` is unmanaged in 0.17.1

```zig
var list: std.ArrayList(u8) = .empty;
defer list.deinit(gpa);
try list.append(gpa, 42);
try list.appendSlice(gpa, "hello");
```

There is no `.init(gpa)` on `std.ArrayList(T)`. Every mutating method takes `gpa`.

## 5. `main`, CLI args, `std.Io`, stdin/stdout, Files, and Clock in 0.17.1

`std.io.getStdOut()`, `std.fs.cwd()`, and `std.time.Timer` are replaced by `std.Io`.
Always thread `io: std.Io` from `main(init: std.process.Init)`:

```zig
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    _ = args;

    // Stdout (buffered):
    var stdout_buf: [8192]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_fw.interface;
    try stdout.print("OK\n", .{});
    try stdout.flush();

    // Stdin (line-by-line):
    var stdin_buf: [8192]u8 = undefined;
    var stdin_fr: Io.File.Reader = .init(.stdin(), io, &stdin_buf);
    const stdin = &stdin_fr.interface;
    while (try stdin.takeDelimiter('\n')) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        _ = line;
    }

    // Monotonic clock:
    const t0 = Io.Clock.now(.awake, io);
    const t1 = Io.Clock.now(.awake, io);
    const dur = t0.durationTo(t1);
    const elapsed_ns: i96 = dur.nanoseconds;
    _ = elapsed_ns;
    _ = gpa;
}
```

### `std.Io.Dir` and `std.Io.File` API (0.17.1)

- `const cwd = Io.Dir.cwd();`
- Create directory path: `try cwd.createDirPath(io, path);`
- Open directory: `var dir = try cwd.openDir(io, path, .{ .iterate = true }); defer dir.close(io);`
- Create/open file:
  - `var f = try dir.createFile(io, "wal.log", .{ .read = true, .truncate = true }); defer f.close(io);`
  - `var f = try dir.openFile(io, "wal.log", .{ .mode = .read_write });`
- Positional read/write:
  - `try f.writePositionalAll(io, bytes, offset);`
  - `const n = try f.readPositionalAll(io, buf, offset);`
  - `const len = try f.length(io);`
  - `try f.setLength(io, new_len);`
  - `try f.sync(io);`
- Delete / Rename:
  - `try dir.deleteFile(io, name);`
  - `try std.Io.Dir.rename(dir, old_name, dir, new_name, io);`
- Directory iteration:
  - `var it = dir.iterate(); while (try it.next(io)) |entry| { ... entry.name ... }`

## 6. `build.zig` for 0.17.1

Use `b.createModule` for `.root_module` (not `.root_source_file` directly on `addExecutable`):

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);
}
```

Build in safe mode (`-Doptimize=ReleaseSafe`) so runtime bounds and overflow checks stay enabled, or `-Doptimize=ReleaseFast` when benchmarking.

## 7. Zig TigerStyle Notes

- Use fail-fast assertions (e.g., `src/tiger.zig` `tiger.assert(...)` or explicit runtime checks) that remain active in safe/release builds -- note that `std.debug.assert` becomes an unreachable hint in `ReleaseFast`.
- In Protectorate repos, do not add `test` blocks (`make check-levels` rejects them); put invariant checks in the VOPR simulator (`src/dst/`) and real-binary e2e scripts.
- Use `std.mem.writeInt(u32, buf[0..4], val, .little)` and `std.mem.readInt(u32, buf[0..4], .little)` for binary encoding.
