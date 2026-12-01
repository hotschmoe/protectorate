# Rust 1.100 Reference & Style Guide

**Installed version**: `rustc 1.100.0`, `cargo 1.100.0`. Use Rust when you need zero GC, tiny native binaries, or outside-contributor accessibility (`ENGINEERING.md`).

## 1. Zero Dependencies & Cargo Setup

- Create a standard Cargo binary crate with `edition = "2024"` (or `"2021"`).
- Keep `[dependencies]` empty (stdlib only) unless a dependency is explicitly approved, pinned exactly (`=x.y.z`), and recorded in `DEPENDENCIES.md`.
- Recommended release profile in `Cargo.toml`:
  ```toml
  [profile.release]
  opt-level = 3
  lto = "thin"
  codegen-units = 1
  strip = "symbols"
  ```
- Inside Protectorate's bwrap sandbox, point Cargo caches at `$TMPDIR`:
  ```bash
  export CARGO_HOME="$TMPDIR/cargo" CARGO_TARGET_DIR="$TMPDIR/target"
  ```
- Build release binary with `cargo build --release`.

## 2. Rust TigerStyle Notes

- **Assertions**:
  - Use `assert!()` (not `debug_assert!()`) for TigerStyle invariants and DST checks so they remain active in `--release` builds.
- **No `unsafe`**:
  - Keep the codebase 100% safe Rust (`#![forbid(unsafe_code)]`) unless FFI or low-level OS syscalls strictly require a small isolated boundary.
- **Explicit error handling**:
  - Define a clear domain error enum (`Io`, `Corruption`, `InvalidInput`, `CapacityExceeded`, etc.) and propagate with `?`.
  - Never `.unwrap()` or `.expect()` on fallible I/O or external input.
- **Determinism**:
  - Never iterate over `std::collections::HashMap` when order matters -- use `BTreeMap` or a sorted `Vec` instead. `HashMap` uses randomized SipHash seeds per process, which breaks DST determinism.
- **Performance**:
  - Lock `io::stdin().lock()` and wrap `io::stdout().lock()` in `BufWriter` for streaming CLI/protocol paths; reuse line and scratch buffers across iterations.
  - Use `u32::to_le_bytes` / `u32::from_le_bytes` and `u64::to_le_bytes` / `u64::from_le_bytes` for explicit little-endian binary serialization.
  - Use `std::fs::File::sync_all()` for `fsync` and `std::fs::rename` for atomic swaps.
- **No warnings**:
  - Ensure `cargo build --release` (and any DST / e2e binaries) compile with zero warnings.
