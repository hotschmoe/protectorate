# Go 1.27 Reference & Style Guide

**Installed version**: `go 1.27.2`. Go is the recommended default for new projects worked on by local models (`hotschmoe-dd` via `pi_local`): fast compilation, stable stdlib, clear error handling, and strong DST ergonomics.

## 1. Zero Dependencies & Module Setup

- Initialize with `go mod init <module>`.
- `go.mod` must have zero external `require` directives (stdlib only), unless an external package is explicitly approved and pinned.
- Build a stripped binary with:
  ```bash
  go build -ldflags="-s -w" -o <bin> .
  ```
- Protectorate pre-configures writable shared `GOPATH` (including `pkg/sumdb` and `$GOPATH/bin` on `PATH`), `GOCACHE`, `GOMODCACHE`, `GOTMPDIR`, and `GOENV` inside the sandbox. Module checksum verification (`sum.golang.org`) and `go install` work out of the box without `GOSUMDB=off`.
- Pure-Go cross-compilation works directly inside the sandbox with `CGO_ENABLED=0`:
  ```bash
  CGO_ENABLED=0 GOOS=windows GOARCH=arm64 go build -ldflags="-s -w" -o <bin>.exe .
  GOOS=js GOARCH=wasm go build -ldflags="-s -w" -o <bin>.wasm .
  ```
- Verify with `gofmt -l .`, `go vet ./...`, `go test -race ./...` (when applicable), plus `staticcheck ./...` / `errcheck ./...` if installed, and your deterministic simulator / real-binary e2e gate.

## 2. Go TigerStyle Notes

- **Assertions**:
  - Go has no built-in `assert` keyword. Add a small helper:
    ```go
    func assert(cond bool, msg string) {
        if !cond {
            panic("assertion failed: " + msg)
        }
    }
    ```
  - Use `assert(...)` for preconditions, postconditions, and invariants (not for expected runtime/disk/network errors -- return typed `error` values for those).
- **Explicit error handling**:
  - Check every returned `error` (never discard errors with `_ = f.Sync()` or `_ = f.Close()` on write paths).
  - Use sentinel errors (`var ErrCorruption = errors.New("corruption")`) with `errors.Is`.
- **Determinism**:
  - Never depend on Go `map` iteration order: Go deliberately randomizes it. Whenever deterministic ordering is needed (serialization, hashing, scanning, DST), sort keys explicitly with `slices.Sort`.
- **Bounded loops & no recursion**:
  - Enforce explicit upper bounds on every loop; avoid recursion (use iterative merges, explicit stacks, and binary search).
- **Performance**:
  - Use `bufio.Scanner` (with an enlarged buffer via `scanner.Buffer`) or `bufio.Reader` for streaming input, and `bufio.Writer` for output (always `w.Flush()` and check its error before exit).
  - Use `encoding/binary.LittleEndian` for explicit fixed-width binary serialization.
  - Use `f.Sync()` for `fsync` and `os.Rename` for atomic file swaps.
  - Reuse byte slices and preallocate slices with `make([]T, 0, cap)` in hot paths.
- **Cleanliness**:
  - Ensure `go vet ./...` passes with zero issues.
