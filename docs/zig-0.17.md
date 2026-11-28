# Zig 0.17 — verified API notes

Your training data almost certainly describes Zig ≤ 0.14. Zig 0.15–0.17 rewrote I/O (`std.Io`),
the build system, and C interop. **Do not write std/build code from memory.** Check the local
source first, then record what you confirmed here so the next agent doesn't have to look it up again.

```sh
zig env | grep std_dir        # → .std_dir = "/nix/store/…-zig-0.17.1/lib/zig/std"
grep -n "pub fn openFile" "$STD/Io/Dir.zig"
```

Status legend: **[src]** checked in local 0.17.1 std source · **[notes]** quoted from official release
notes · **[unverified]** inferred, so check it before relying on it.

## Program entry ("juicy main")
- **[src]** `pub fn main(init: std.process.Init) !void`. `Init` fields: `minimal: Minimal`,
  `arena: *std.heap.ArenaAllocator`, `gpa: Allocator`, `io: Io`, `environ_map: *Environ.Map`,
  `preopens`. `Minimal` has `environ`, `args`.
- **[notes]** args: `const args = try init.minimal.args.toSlice(init.arena.allocator());`
- **[notes]** Without an `Io` (avoid): `var threaded: std.Io.Threaded = .init_single_threaded; const io = threaded.io();`
  In tests use `std.testing.io`.

## I/O and the file system (everything takes `io`)
- **[src]** `std.Io.Dir.openFile(dir, io, sub_path, options) File.OpenError!File`;
  `std.Io.Dir.openFileAbsolute(io, path, options)`; `std.Io.Dir.cwd()`.
- **[src]** `std.Io.File`: `close(file, io) void`, `stat(file, io)`, `length(file, io) !u64`,
  `readStreaming(file, io, buffer: []const []u8) !usize` (vectored!),
  `readPositional(file, io, buffer: []const []u8, offset: u64) !usize` (vectored!).
- **[notes]** Renames: `fs.File.write`→`writeStreaming`, `writeAll`→`writeStreamingAll`,
  `setEndPos`→`setLength`, `fs.Dir.makePath`→`createDirPath`, `makeDir`→`createDir`,
  `fs.selfExePath`→`std.process.executablePath`, `fs.File.Mode`→`std.Io.File.Permissions`.
- **[notes]** Removed: `GenericWriter`, `AnyWriter`, `GenericReader`, `AnyReader`,
  `FixedBufferStream`, `CountingReader`, `null_writer`. Use `std.Io.Reader` / `std.Io.Writer`
  (buffer lives in the interface). `Io.Writer.Allocating` exists.
- **[notes]** Processes: `std.process.spawn(io, .{ .argv = argv, … })`, `std.process.run`,
  `std.process.replace(io, …)` (was `execv`).
- **[notes]** Time: `std.time.Instant`/`Timer` → `std.Io.Timestamp`; `Timestamp.now`.
  Randomness: `io.random(&buf)`, `io.randomSecure(&buf)`.

## Threads and synchronisation
- **[src]** `std.Thread.spawn(config, function, args)` still exists. **`std.Thread.Pool` is gone**,
  so we write our own fixed worker set (which our static-allocation rules want anyway).
- **[src]** Sync primitives moved into `std.Io`: `std.Io.Mutex`, `std.Io.Condition`, `std.Io.Event`,
  `std.Io.Group`, `std.Io.RwLock`, `std.Io.Semaphore` (+ `Semaphore.waitTimeout` in 0.17).
  Futex is **methods on `io`**: `io.futexWait(T, ptr, expected)`, `io.futexWaitTimeout(…)`,
  `io.futexWaitUncancelable(…)`. Lock-free code uses `std.atomic` directly.
- **[notes]** Removed: `std.once`, `Thread.Mutex.Recursive`.
- **[notes]** `io.async` returns `Future(T)` (`await(io)`, `cancel(io)`); `io.concurrent` may fail
  with `error.ConcurrencyUnavailable`. We don't use these on hot paths.

## Memory
- **[src]** `std.heap.ArenaAllocator`, `FixedBufferAllocator`, `SafeAllocator` (new thread-safe
  checking allocator), `BufferFirstAllocator` (was `StackFallbackAllocator`), `page_allocator`,
  `smp_allocator`. `DebugAllocator` still present but **[notes]** deprecated → use `SafeAllocator`.
- **[src]** `std.ArrayList` is the *unmanaged* one (`ArrayListUnmanaged = ArrayList`); pass the
  allocator to each call. `std.MultiArrayList` exists (use it for SoA IR).
- **[src]** `std.posix.mmap` and `std.os.linux.mmap(addr, len, prot: PROT, flags: MAP, fd, off)` exist
  (for reserved-virtual-memory arenas).

## Linux specifics
- **[src]** `std.os.linux.inotify_init1(flags)`, `inotify_add_watch(fd, path: [*:0]const u8, mask)`,
  `inotify_rm_watch(fd, wd)` return raw `usize` (decode errors with `std.os.linux.E.init`
  **[unverified]**).
- **[notes]** Many mid-level `std.posix` wrappers were removed in 0.16: use `std.Io` for
  high-level work and `std.posix.system` / `std.os.linux` for low-level work.
- **[src]** `std.DynLib.open(path)` / `openZ` (for tree-sitter grammar `.so`).
- **[src]** `std.http.Client` exists; `std.crypto.Certificate.Bundle.rescan(cb, gpa, io, now)`.
- **[src]** Hashes: `std.hash.XxHash3`, `std.hash.Wyhash`.

## Language changes that bite
- **[notes]** `@cImport` is **removed** (see C interop below).
- **[notes]** `@bitCast` now operates on *logical* bits, not memory layout. Casting `extern struct` /
  `extern union` with it is no longer allowed. Use `@ptrCast` or an `extern union` for C type-punning.
  Array/vector casts can change behaviour **without a compile error**, so audit them.
- **[notes]** Removed: `void{}` (use `{}`), `errdefer |err|` capture, `i0`, and `[N]T{x} ** n`
  (use `@splat`).
- **[notes]** `@enumFromInt` / `@intFromEnum` deprecated → `@fromBackingInt` / `@backingInt`.
- **[notes]** `@hasDecl` only sees `pub` declarations.

## C interop (translate-c package)
```sh
zig fetch --save git+https://codeberg.org/ziglang/translate-c#zig-0.17.x
```
```zig
// build.zig  [notes]
const Translator = @import("translate_c").Translator;
const translate_c = b.dependency("translate_c", .{});
const sdl: Translator = .init(translate_c, .{
    .c_source_file = b.path("src/c/sdl.h"),   // one small header per C library
    .target = target,
    .optimize = optimize,
    .link_system_libs = &.{ .{ .name = "SDL3" } },
});
// then: .imports = &.{ .{ .name = "c_sdl", .module = sdl.mod } }
```
- **[notes]** `std.Build.Step.TranslateC` / `b.addTranslateC` are deprecated.
- **[unverified]** Whether `.link_system_libs` resolves flags via pkg-config. Check against the
  translate-c README options list during M0 and record the answer here.

## Build system (0.17)
- **[notes]** `zig build` runs `build.zig` in a separate *configurer*; a separate *maker* runs the graph.
- **[notes]** Renames: `b.build_root`→`b.root`, `addFileArg`→`addFileArg2` (and other `…2` arg
  helpers). `b.args` is gone → `run_cmd.addPassthruArgs()`.
- **[notes]** `findProgram` poisons the configuration cache → use `findProgramLazy` / `dependOn*`.
- **[notes]** Known regression #36444: response files with `std.Build.Step.Run` break.
- **[notes]** Incremental: `zig build -fincremental --watch` works for most x86_64-linux projects.
- **[notes]** ZLS does **not** support 0.17.0 yet, so expect no LSP. Rely on `zig build` errors.

## Open questions (resolve, then move above with a tag)
- How to embed build-generated files (SPIR-V shaders) with `@embedFile` under 0.17
  (`b.addWriteFiles` + `addAnonymousImport`?).
- Exact `std.atomic.Value` API and memory-order enum spelling.
- Built-in fuzzer invocation in 0.17 (`zig build test --fuzz`?).
