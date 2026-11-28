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
- **[src]** `std.Io.Timestamp.now(io, clock: std.Io.Clock) Timestamp`; `Timestamp` is
  `struct { nanoseconds: i96 }`; `durationTo(from, to) Duration`, `toNanoseconds() i96`.
  `Clock` tags: `real, awake, boot, cpu_process, cpu_thread` (no `.monotonic`). On Linux
  `.awake` = `CLOCK_MONOTONIC`, `.boot` = `CLOCK_BOOTTIME` (Io/Threaded.zig `clockToPosix`).
  Raw: `std.os.linux.clock_gettime(clk_id: clockid_t, tp: *timespec) usize`.
- **[src]** `std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) !Dir`; `dir.close(io)`;
  `var it = dir.iterate(); while (try it.next(io)) |entry|` → `Entry{ name, kind, inode }`
  (`kind == .file`). `dir.statFile(io, path, .{}) !Stat` → `Stat.size: u64`, `Stat.kind`.
- **[src]** stdout: `var w = std.Io.File.Writer.init(.stdout(), io, &buffer); const out = &w.interface;`
  then `out.print(…)`, `out.flush()`. `std.debug.print(fmt, args)` (stderr, no `io`).
  `std.process.exit(status: u8) noreturn`.

## Threads and synchronisation
- **[src]** `std.Thread.spawn(config, function, args)` still exists. **`std.Thread.Pool` is gone**,
  so we write our own fixed worker set (which our static-allocation rules want anyway).
- **[src]** Sync primitives moved into `std.Io`: `std.Io.Mutex`, `std.Io.Condition`, `std.Io.Event`,
  `std.Io.Group`, `std.Io.RwLock`, `std.Io.Semaphore` (+ `Semaphore.waitTimeout` in 0.17).
  Futex is **methods on `io`**: `io.futexWait(T, ptr, expected)`, `io.futexWaitTimeout(…)`,
  `io.futexWaitUncancelable(…)`. Lock-free code uses `std.atomic` directly.
- **[notes]** Removed: `std.once`, `Thread.Mutex.Recursive`.
- **[src]** `std.Thread.spawn(config: SpawnConfig, comptime function, args) SpawnError!Thread`
  (`.{}` for defaults), `thread.join()`. `std.atomic.spinLoopHint()`.
- **[src]** `std.atomic.Value(T)`: `.init(v)`, `load(order)`, `store(v, order)`, `swap`,
  `fetchAdd`/`fetchSub`/`fetchMin`, `cmpxchgWeak(expected, new, success_order, fail_order) ?T`
  (null = success), `cmpxchgStrong`. Order type `std.builtin.AtomicOrder`:
  `.unordered, .monotonic, .acquire, .release, .acq_rel, .seq_cst`.
  `std.atomic.cache_line: comptime_int` (use as `field: T align(std.atomic.cache_line)`).
- **[notes]** `io.async` returns `Future(T)` (`await(io)`, `cancel(io)`); `io.concurrent` may fail
  with `error.ConcurrencyUnavailable`. We don't use these on hot paths.

## Memory
- **[src]** `std.heap.ArenaAllocator`, `FixedBufferAllocator`, `SafeAllocator` (new thread-safe
  checking allocator), `BufferFirstAllocator` (was `StackFallbackAllocator`), `page_allocator`,
  `smp_allocator`. `DebugAllocator` still present but **[notes]** deprecated → use `SafeAllocator`.
- **[src]** `std.ArrayList` is the *unmanaged* one (`ArrayListUnmanaged = ArrayList`); pass the
  allocator to each call. `std.MultiArrayList` exists (use it for SoA IR).
- **[src]** `std.posix.mmap(ptr: ?[*]align(page_size_min) u8, length, prot: PROT, flags: MAP, fd, offset: u64)
  MMapError![]align(page_size_min) u8`. `PROT` and `MAP` are packed structs of bools:
  `.{ .READ = true, .WRITE = true }`, `.{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }`.
  `std.posix.munmap(memory) void`. `std.posix.madvise(ptr: [*]align(page_size_min) u8, length,
  advice: u32) MadviseError!void` with `std.posix.MADV.DONTNEED` (plain ints).
  Used by `src/core/bounded_arena.zig`.
- **[src]** `std.heap.page_size_min` / `page_size_max` (comptime), `std.heap.pageSize()` (runtime).
- **[src]** `std.mem.Alignment` is `enum(Log2Int(usize))` with tags `.@"1"` … `.@"64"`:
  `fromByteUnits(n)`, `toByteUnits()`, `forward(address) usize`, `backward(address)`,
  `check(address) bool`, `order`, `compare`, `max`, `min`. **No `.of(T)`**: use
  `.fromByteUnits(@alignOf(T))`. `std.mem.alignForward(comptime T, addr, alignment) T`.
  `forward` is `(address + (A-1)) & ~(A-1)` with a plain `+` (mem.zig:69): it can overflow for
  addresses near `maxInt(usize)`. `compare(lhs, op: std.math.CompareOperator, rhs) bool` (mem.zig:56),
  e.g. `alignment.compare(.lte, page_alignment)`.
- **[src]** `std.math.add(comptime T, a, b) error{Overflow}!T` (math.zig:568), same shape as `math.mul`.
- **[src]** `std.mem.alignPointerOffset(ptr: [*]T, align_to: usize) ?usize` (mem.zig:4348): padding
  in elements, or `null` if the aligned address overflows (`@addWithOverflow`). Fast path: returns 0
  without looking at the address when `align_to` ≤ the pointer *type's* alignment.
- **[compiled]** Pointer arithmetic tracks alignment in the type: `[*]align(4096) u8` + a runtime
  `usize` is `[*]align(1) u8`. Adding the comptime constant 64 gives `[*]align(64) u8`.
- **[src]** `std.debug.assert(ok)` is `if (!ok) unreachable;` (debug.zig:440). In ReleaseFast and
  ReleaseSmall a false assert is unchecked illegal behaviour, so the optimizer may assume it holds.
- **[src]** `std.heap.FixedBufferAllocator.alloc` aligns the *address* (`alignPointerOffset`) but checks
  capacity with a plain `adjusted_index + n` (FixedBufferAllocator.zig:67-69), so a huge `n` overflows
  there. Don't copy that check.
- **[src]** `std.mem.Allocator.VTable` = `alloc(ctx, len, alignment, ret_addr) ?[*]u8`,
  `resize(ctx, memory, alignment, new_len, ret_addr) bool`, `remap(…same…) ?[*]u8`,
  `free(ctx, memory, alignment, ret_addr) void`. Helpers `Allocator.noResize/noRemap/noFree`.
- **[src]** `std.Random.DefaultPrng.init(seed)`, `.random().uintLessThan(T, n)`.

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
- **[src]** Pinned: branch `zig-0.17.x` → commit `cfac21f3`, package `translate_c-2.0.2`.
  `Translator.init(dep: *Build.Dependency, options) Translator` (build/Translator.zig:82). Options:
  `c_source_file`, `target`, `optimize` (required); `name`, `link_libc = true`,
  `link_system_libs: []const LinkSystemLib`, `warnings = .ignore`, `extra_args`, `libc_file`, …
  `LinkSystemLib = .{ .name, .options: Module.LinkSystemLibraryOptions }`. Result fields:
  `.mod: *Module`, `.output_file: LazyPath`, `.run: *Step.Run`. Methods: `addIncludePath`,
  `addSystemIncludePath`, `defineCMacro(name, ?value)`, `linkLibrary(compile)`, `addConfigHeader`.
- **[src] Answer to the pkg-config question:** yes. Each `link_system_libs` entry calls
  `mod.linkSystemLibrary(name, options)` on the result module and passes `use_pkg_config` to the
  translator for include lookup. `LinkSystemLibraryOptions.use_pkg_config` is `.no | .yes | .force`
  (default `.yes`). **Use `.yes`, not `.force`, with nixpkgs**: nixpkgs' `sdl3.pc` puts
  `-Wl,--enable-new-dtags` in `Libs`, and Zig's parser (lib/zig/compiler/Maker/PkgConfig.zig) fails
  on unknown flags only under `.force`/debug. It parses `-I -L -l -D` and `-Wl,-rpath,DIR`
  (→ RUNPATH), so the binary runs from the dev shell with no LD_LIBRARY_PATH for linked libs.
  Use the **pkg-config name** (`sdl3`, `freetype2`), not the library name.
- **[observed]** Zig also reads Nix's `NIX_LDFLAGS`/`NIX_CFLAGS_COMPILE`, so a dev-shell build's
  RUNPATH lists every dev-shell lib dir (plus `./outputs/out/lib`). Harmless for dev builds. The
  M9 Nix package builds in a derivation, so check its RUNPATH there.

## Build system (0.17)
- **[notes]** `zig build` runs `build.zig` in a separate *configurer*; a separate *maker* runs the graph.
- **[notes]** Renames: `b.build_root`→`b.root`, `addFileArg`→`addFileArg2` (and other `…2` arg
  helpers). `b.args` is gone → `run_cmd.addPassthruArgs()`.
- **[notes]** `findProgram` poisons the configuration cache → use `findProgramLazy` / `dependOn*`.
- **[notes]** Known regression #36444: response files with `std.Build.Step.Run` break.
- **[notes]** Incremental: `zig build -fincremental --watch` works for most x86_64-linux projects.
- **[notes]** ZLS does **not** support 0.17.0 yet, so expect no LSP. Rely on `zig build` errors.
- **[src]** The `zig init` template is a verified 0.17 reference (run it in a scratch dir):
  `b.addExecutable(.{ .name, .root_module = b.createModule(.{ .root_source_file, .target,
  .optimize, .imports = &.{ .{ .name, .module } } }) })`, `b.addTest(.{ .root_module })`,
  `b.addRunArtifact(exe)`, `run.addPassthruArgs()`, `b.step(name, desc).dependOn(&run.step)`.
  `build.zig.zon` needs `.fingerprint` (generated by `zig init` for the package name).
- **[src]** `Module.CreateOptions` includes `strip: ?bool`, `link_libc`, `link_libcpp`,
  `single_threaded`, `sanitize_c`, `fuzz`, `valgrind`, `pic`. `TestOptions` has `.name` and
  `.filters: []const []const u8`. `b.option([]const []const u8, "test-filter", desc)` works
  (repeat `-Dtest-filter=…`; a test runs if it matches any).
- **[src]** `Run`: `addArtifactArg(compile)`, `addArg`, `addArgs`, `addFileArg(lp)`,
  `addOutputFileArg(sub_path) LazyPath`, `setCwd(lp)`, `setEnvironmentVariable(k, v)`,
  `expectExitCode(u8)`. Field `has_side_effects: bool` (set it for steps that must always run).
  `b.graph.host` is the host `ResolvedTarget` (for dev tools). `b.addOptions()` +
  `options.addOption(T, name, value)`, imported via `options.createModule()`.
  `b.addWriteFiles()` → `wf.add(sub_path, bytes) LazyPath`; `Module.addAnonymousImport(name, CreateOptions)`.
- **[observed]** `zig fetch` stores packages as `~/.cache/zig/p/<hash>.tar.gz` (not unpacked).
  `zig build` unpacks dependencies into a **project-local `zig-pkg/`**: keep it in `.gitignore`.
- **[observed]** A Run step's stdout is shown by `zig build`. A test binary that panics aborts its
  remaining tests, so use `-Dtest-filter` to run the rest.

## Open questions (resolve, then move above with a tag)
- How to embed build-generated files (SPIR-V shaders) with `@embedFile` under 0.17
  (`b.addWriteFiles` + `addAnonymousImport`?).
- Built-in fuzzer invocation in 0.17 (`zig build test --fuzz`?).
