# TigerStyle Engineering Guide

Adapted from TigerBeetle's `TIGER_STYLE.md` for Protectorate projects. Goals in priority order: **Safety**, **Performance**, **Developer Experience**.

## 1. Safety

- **Simple, explicit control flow**:
  - **No recursion.** Use iterative loops with explicit stacks or state machines so stack usage is statically bounded.
  - **Put a hard upper bound on every loop.** Every `while` / `for` loop must have a clear maximum iteration bound (except top-level event/EOF loops).
- **Explicit resource limits**:
  - Define compile-time constants for all limits (maximum message/record lengths, table/slot capacities, page sizes, timeouts).
  - Avoid unbounded allocations; preallocate fixed pools or enforce explicit caps.
- **Assertions are a force multiplier**:
  - Assert preconditions, postconditions, and data-structure invariants.
  - Aim for at least 2 meaningful assertions per non-trivial function.
  - **Pair assertions**: assert properties on write and re-assert them on read (key ordering, length bounds, sequence monotonicity, checksums).
  - Assert both positive space (what must hold) and negative space (what must never happen).
  - Never use assertions for expected external/runtime errors (corrupt disk bytes, missing files, hostile network input) -- return typed errors for those.
- **Explicit integer widths**:
  - Use explicit fixed-width integer types (`u8`, `u16`, `u32`, `u64`, `i64`) for serialized formats, sizes, counts, and hashes. Never rely on platform-dependent `int` sizes on disk or on the wire.
  - Guard against integer overflow and underflow (use checked or saturating arithmetic, or assert bounds before arithmetic).
- **Handle every error explicitly**:
  - Never silently ignore errors (no `_ = write(...)`, no bare `.unwrap()` on fallible I/O in production paths).
- **Small, focused functions**:
  - Keep functions concise (aim for <= 70 lines). Push I/O to the edges and keep core state machines pure and deterministically testable.

## 2. Performance

- **Design for the hardware**:
  - Batch I/O operations (buffered readers/writers, avoid one-syscall-per-byte).
  - Use binary search, fixed-size indices, or compact filters before scanning disk or large tables.
  - Minimize allocations in hot paths.
- **Zero-dependency self-contained algorithms**:
  - Prefer small, clean in-house implementations (CRC32C, FNV-1a, SplitMix64/Xoshiro256**, framing, parsers) over external packages.

## 3. Developer Experience & Testing

- **Naming**:
  - Use clear, unambiguous names with units where applicable (`elapsed_ms`, `key_len`, `offset_bytes`, `max_entries`).
  - Avoid cryptic abbreviations.
- **Comments**:
  - Comments explain **why** (invariants, crash-safety ordering, subtle edge cases), not what the code already says.
- **Deterministic Simulation Testing (DST)**:
  - No ambient randomness (`time.now()`, `/dev/urandom`, hash-map iteration order nondeterminism) inside core state machines or simulators.
  - All randomness in DST comes strictly from an explicit seeded PRNG.
  - Never depend on hash-map iteration order for deterministic outputs or serialization -- sort keys explicitly.
  - Follow `ENGINEERING.md`: rely on a deterministic simulator (VOPR-style) and at most 10 real-binary end-to-end scenarios rather than brittle unit tests.
