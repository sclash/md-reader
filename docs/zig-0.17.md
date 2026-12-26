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
- **[compiled]** `std.Io.Dir.access(dir, io, sub_path, .{}) AccessError!void` (Io/Dir.zig:441): `error.FileNotFound`
  when the path is absent. The Neovim plugin test's spawn marker (`spawned.log`) is checked with the Lua
  helper's `filereadable` and, on the Zig side, `Dir.readFileAlloc(..., .limited(1 << 20))` whose `error.FileNotFound`
  means the plugin never spawned; `Dir.access` is no longer used there.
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
  `Timestamp.addDuration(d: Duration) Timestamp` makes a deadline (`ipc.claim`'s
  `now(...).addDuration(.fromMilliseconds(ms))`, compared by `.nanoseconds`).
  `Clock` tags: `real, awake, boot, cpu_process, cpu_thread` (no `.monotonic`). On Linux
  `.awake` = `CLOCK_MONOTONIC`, `.boot` = `CLOCK_BOOTTIME` (Io/Threaded.zig `clockToPosix`).
  Raw: `std.os.linux.clock_gettime(clk_id: clockid_t, tp: *timespec) usize`.
- **[src]** `std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) !Dir`; `dir.close(io)`;
  `var it = dir.iterate(); while (try it.next(io)) |entry|` → `Entry{ name, kind, inode }`
  (`kind == .file`). `dir.statFile(io, path, .{}) !Stat` → `Stat.size: u64`, `Stat.kind`.
- **[src]** stdout: `var w = std.Io.File.Writer.init(.stdout(), io, &buffer); const out = &w.interface;`
  then `out.print(…)`, `out.flush()`. `std.debug.print(fmt, args)` (stderr, no `io`).
  `std.process.exit(status: u8) noreturn`.
- **[src]** More `std.Io.Dir` (note the argument order, `io` isn't always second):
  `readFile(dir, io, path, buffer) ![]u8` (whole small file into a buffer, e.g. sysfs attributes; `error.FileNotFound` is a normal missing file and an oversized file is cut, not an error — verified by `app.zig`'s `loadConfig`),
  `readFileAlloc(dir, io, path, gpa, .limited(n)) ![]u8`, `writeFile(dir, io, .{ .sub_path, .data })`,
  `createFile(dir, io, path, .{}) !File`, `createDirPath(dir, io, path)`, `openDirAbsolute(io, path, opts)`,
  `copyFile(src_dir, src_path, dst_dir, dst_path, io, .{})`. File writer: `std.Io.File.Writer.init(file, io, &buf)`,
  then `&w.interface`, and `flush()` at the end.
- **[compiled]** `Dir.readFile(dir, io, path, buffer) ![]u8` reads with `readSliceShort`: a file larger than `buffer`
  is **cut silently**, not an error (Dir.zig:756). Used on `/proc/self/fdinfo/<fd>` after
  `std.Io.Dir.openDirAbsolute(io, "/proc/self/fdinfo", .{ .iterate = true })` (platform/gpu.zig, ADR-045).
- **[src]** `std.time.Instant` is **gone** (not in std/time.zig): time with `core.trace.nowNs(io)` or the raw
  `clock_gettime`. Per-thread counters: `std.os.linux.getrusage(who: i32, usage: *rusage) usize` with
  `linux.rusage.THREAD` (= 1; `SELF` 0); `rusage.minflt: isize` counts minor page faults (how ADR-045 found the
  layout arena's faults).
- **[compiled]** `std.Io.Dir.cwd().deleteTree(io, path)` (absolute paths work through `cwd()`), `std.mem.indexOfScalarPos(u8, s, start, c) ?usize`,
  `std.hash.Wyhash.hash(seed, bytes) u64` (tools/nvim_plugin_test.zig, app/incoming.zig, app/cursor_sync.zig; M3 task 5).
- **[src]** In-memory I/O: `var w: std.Io.Writer = .fixed(buf)` (full buffer → `error.WriteFailed`),
  `w.buffered()` = bytes written; `std.Io.Writer.Allocating.init(gpa)` → `.writer`, `.written()`, `deinit()`.
  `var r: std.Io.Reader = .fixed(bytes)`; `r.readSliceAll(dest)`. Writer helpers: `writeAll`, `writeByte`,
  `writeInt(T, value, .big)`, `splatByteAll(w, byte, n)` (n copies of a byte: indentation; Io/Writer.zig:859). `std.mem.writeInt(u32, buf[0..4], v, .big)` / `readInt` for arrays.
- **[compiled]** Format specifiers: `{t}` prints an enum tag or error name; `{f}` calls
  `pub fn format(value: T, writer: *std.Io.Writer) std.Io.Writer.Error!void`. `{s:>12}`, `{d:7.2}` work.
- **[compiled]** `std.log.scoped(.name).err/warn/info/debug(fmt, args)`. Debug builds print `debug`;
  ReleaseFast/Small drop it.
- **[src]** Processes: `std.process.run(gpa, io, .{ .argv, .environ_map = &map }) !RunResult{ term, stdout,
  stderr }`, `term.success()`. Child env: `var map = try init.environ_map.clone(gpa); try map.put(k, v);`
  (`init.environ_map.get(k) ?[]const u8`).
- **[compiled]** A child with a pipe: `std.process.spawn(io, .{ .argv, .environ_map = &map, .stdin = .ignore,
  .stdout = .ignore, .stderr = .pipe }) SpawnError!Child` (process.zig:462; `StdIo` = `inherit | file: File |
  ignore | pipe | close`, :432). `child.stderr: ?File`, its fd `file.handle` (Io/File.zig:12, `posix.fd_t`);
  `child.kill(io)` (Child.zig:134), `child.wait(io) WaitError!Term` (:150), `child.id: ?Id` (the pid). Read the
  pipe with `std.os.linux.read(fd, ptr, len)` after a `poll` (tools/bench_live.zig).
- **[src]** Compression (process/Child.zig, compress/flate/): `std.compress.flate.Compress.init(output: *Writer
  (buffer > 8 B), window: []u8 (≥ flate.max_window_len = 64 KiB), .zlib, .fastest) Writer.Error!Compress`.
  Write into `&compress.writer`, then `compress.finish()`. Don't move the struct after `init`. It falls back to
  stored blocks only for blocks without matches, so the output has no tight bound.
  `flate.Decompress.init(input: *Reader, .zlib, window)` → read from `&decompress.reader`.
  **It reads the zlib Adler-32 trailer but never verifies it** (Decompress.zig ~507: `zlib.adler = try
  in.takeInt(...)`), and it stops wherever the caller stops reading. To validate a stream: read the payload, then
  one more `takeByte()` must give `error.EndOfStream` (that's when the trailer is read), then check
  `input.bufferedLen() == 0` and compare `std.hash.Adler32.hash(payload)` with the last 4 bytes, big-endian.
  `std.hash.Crc32` (= CRC-32/ISO-HDLC, PNG's): `.init()`, `update(bytes)`, `final()`, `hash(bytes)`.
  `std.hash.Adler32`: `hash(bytes) u32`, or `var a: Adler32 = .{}; a.update(bytes);` then read `a.adler`.
- **[src]** Atomic file write (Io/Dir.zig 1932, Io/File/Atomic.zig): `var af = try dir.createFileAtomic(io, path,
  .{ .replace = true })`; `defer af.deinit(io)` (always, it deletes the temp file if not committed); write
  through `af.file`; commit with `af.replace(io)` (needs `.replace = true`, asserted) or `af.link(io)` (fails
  with `PathAlreadyExists`). There is no `finish`.
- **[src]** Exact signatures for config generation (ADR-095, verified against the 0.17.1 std source):
  - `Dir.createDirPathStatus(dir: Dir, io: Io, sub_path: []const u8, permissions: Permissions) CreateDirPathError!CreatePathStatus` (Io/Dir.zig:854; `CreatePathStatus = enum { existed, created }` :850). `createDirPath(dir, io, path)` (:846) is the no-status form using `.default_dir`.
  - `Dir.createFileAtomic(dir: Dir, io: Io, sub_path: []const u8, options: CreateFileAtomicOptions) CreateFileAtomicError!File.Atomic` (Io/Dir.zig:1932; `CreateFileAtomicOptions{ permissions: File.Permissions = .default_file, make_path: bool = false, replace: bool = false }` :1877).
  - `File.Atomic.deinit(af: *Atomic, io: Io) void` (Io/File/Atomic.zig:23), `link(af: *Atomic, io: Io) LinkError!void` (:48; hard-links/renames in place, `error.PathAlreadyExists` if the destination exists), `replace(af: *Atomic, io: Io) ReplaceError!void` (:77; asserts `replace = true` and renames over the destination). Call `deinit` always, after a successful `link`/`replace` too.
  - `File.Writer.init(file: File, io: Io, buffer: []u8) Writer` (Io/File/Writer.zig:36); write through `writer.interface` (`std.Io.Writer`): `interface.writeAll(bytes: []const u8) Error!void` (Io/Writer.zig:625), `interface.flush() Error!void` (:387), `interface.print(fmt, args)` (:698). After a failed file write, the cause is in `writer.err: ?File.Writer.Error` (File/Writer.zig field `err`).
  - `std.Io.Writer.fixed(buffer: []u8) Writer` (Io/Writer.zig:125; writes into the caller buffer and returns `error.WriteFailed` when full); `buffered(w: *const Writer) []u8` (:155) returns the bytes not yet drained.
  - `File.Permissions.fromMode(mode: std.posix.mode_t) @This()` (Io/File.zig:381; `.toMode()` is the inverse). On POSIX `File.Permissions` is an enum over `mode_t` (`default_file = 0o666`, `default_dir = 0o777`).
  - `Dir.statFile(dir: Dir, io: Io, sub_path: []const u8, flags) !Stat` (used to detect the legacy file; `Stat.kind == .file`).
- **[src]** After `error.WriteFailed` from a `File.Writer`, the cause is in `file_writer.err: ?File.Writer.Error`.
- **[src]** Child environment: `std.process.run`/`spawn` without `.environ_map` pass the environment block
  **captured at startup** (Io/Threaded.zig ~15449 in spawn, `t.environ.process_environ`), not libc's live `environ`.
  `init.environ_map` is also a startup copy. So libc `setenv` after startup reaches neither.
- **[compiled]** Below `std.process`, with raw syscalls (`platform/xdg_open.zig`): `linux.fork() usize` (the pid, or
  −errno: `switch (linux.errno(rc)) { .SUCCESS => …, else => |err| … }`), `linux.execve(path: [*:0]const u8,
  argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) usize` (a `[2:null]?[*:0]const u8`
  array passed as `&argv` coerces), `linux.waitpid(pid: linux.pid_t, status: *i32, 0) usize` and
  `linux.W.IFEXITED(u32)` / `EXITSTATUS(u32)` (`@bitCast` the `i32`), `linux.setsid() usize`,
  `linux.close_range(first: fd_t, last: fd_t, .{ .UNSHARE = false, .CLOEXEC = false })` (CLOSE_RANGE's fields
  have no defaults), `linux.exit(status: i32) noreturn` (the **`exit` syscall, not `exit_group`**: in a forked child
  it is `_exit` — no atexit handlers), `linux.write(fd, ptr, len)`, `linux.close(fd)`. A child of a fork in a
  threaded process may call only async-signal-safe things: no allocator, no logger, no std lock.
- **[compiled]** libc's **live** environment is `std.c.environ: [*:null]?[*:0]u8` (needs `link_libc`; `@ptrCast` it
  for `execve`'s `[*:null]const ?[*:0]const u8`), and `std.c.getenv(name: [*:0]const u8) ?[*:0]u8` (`std.mem.span`
  it). Unlike the startup copies above, it sees a later `setenv` (ADR-016's Vulkan driver choice).
- **[compiled]** `std.Io.Dir.realPathFile(io, sub_path, out) !usize` resolves directories too (probed: `/tmp`), so
  call `statFile` after it to learn the kind. `Stat.permissions: std.Io.File.Permissions`, and
  `permissions.toMode() & 0o111` is the executable bits; `Permissions.fromMode(0o755)`,
  `file.setPermissions(io, permissions)` after `createFile`. `Dir.readFile(io, sub_path, buffer) ![]u8`
  (`readFileAlloc` takes an `Io.Limit`, not a byte count).
- **[compiled]** `std.fmt.bufPrintSentinel(buffer, fmt, args, 0) ![:0]const u8`; `bufPrintZ` is gone in 0.17.
- **[src]** Sleep: `try io.sleep(.fromMilliseconds(2), .awake)` (`Io.Duration.fromMilliseconds(i64)`).
  Sorting: `std.mem.sortUnstable(T, items, {}, std.sort.asc(T))`.

- **[src]** JSON: `std.json.parseFromSliceLeaky(comptime T, allocator, s, options) !T` (json/static.zig:89; use an
  arena), `parseFromSlice` → `Parsed(T){ arena, value }` + `deinit()` (:74, :57). `ParseOptions.ignore_unknown_fields`
  (default false → `error.UnknownField`). Struct fields with defaults may be absent. [compiled in tools/gen_gemoji.zig]
- **[src]** `std.StringHashMapUnmanaged(V)` (hash_map.zig:70): `ensureTotalCapacity(gpa, n)`,
  `getOrPutAssumeCapacity(key)` → `{ key_ptr, value_ptr, found_existing }`, `deinit(gpa)`. Keys are borrowed
  slices: overwrite `key_ptr.*` with a stable copy when the lookup key was a scratch buffer.

## Threads and synchronisation
- **[src]** `std.Thread.spawn(config, function, args)` still exists. **`std.Thread.Pool` is gone**,
  so we write our own fixed worker set (which our static-allocation rules want anyway).
- **[src]** Sync primitives moved into `std.Io`: `std.Io.Mutex`, `std.Io.Condition`, `std.Io.Event`,
  `std.Io.Group`, `std.Io.RwLock`, `std.Io.Semaphore` (+ `Semaphore.waitTimeout` in 0.17).
  Futex is **methods on `io`**: `io.futexWait(T, ptr, expected)`, `io.futexWaitTimeout(…)`,
  `io.futexWaitUncancelable(…)`. Lock-free code uses `std.atomic` directly.
- **[notes]** Removed: `std.once`, `Thread.Mutex.Recursive`.
- **[compiled]** `std.Io.Mutex` (std/Io.zig:1716): `var m: std.Io.Mutex = .init;` (a valid global initialiser),
  `m.lockUncancelable(io)` (no error), `m.lock(io) Cancelable!void`, `m.tryLock() bool`, `m.unlock(io)`. Every
  lock call needs an `io`; tests pass `std.testing.io` (md/cmark.zig `parse_mutex`, M2 review).
- **[compiled]** `std.process.Init.environ_map: *Environ.Map` (`.get(name) ?[]const u8`); a child's environment is
  `std.process.run(…, .{ .argv, .environ_map = &map })`, with `map.put(k, v)` on a `clone(arena)` (tools/bench.zig).
  `std.Io.Timestamp.now(io, .awake)` returns `std.Io.Timestamp{ .nanoseconds: i96 }`; `.awake` is the shared
  monotonic clock, comparable across processes.
- **[compiled]** Futex (std/Io.zig:1681–1705): `io.futexWait(T, ptr: *align(@alignOf(u32)) const T, expected) Cancelable!void`,
  `io.futexWaitUncancelable(T, ptr, expected) void`, `io.futexWake(T, ptr, max_waiters: u32) void` (T must be 4 bytes).
  On a `std.atomic.Value(u32)` pass `&value.raw` (the field is `raw: T`). `std.Thread.getCpuCount() !usize`
  (std/Thread.zig:293). Tests: `std.testing.log_level` is a `pub var` (default `.warn`): lower it around an expected
  warning so the runner's output stays clean (app/workers.zig, M3 task 1).
- **[compiled]** Raw Linux syscalls (std/os/linux.zig) return `usize`; check with `linux.errno(r) != .SUCCESS`
  (`.INTR`, `.AGAIN` are tags). `inotify_init1(flags: u32)`, `inotify_add_watch(fd, pathname: [*:0]const u8, mask: u32)`,
  `eventfd(count: u32, flags: u32)`, `poll(fds: [*]pollfd, n, timeout: i32)`, `read(fd, buf: [*]u8, count)`,
  `write(fd, buf: [*]const u8, count)`, `close(fd)`. Constants: `linux.IN.{CLOSE_WRITE, MOVED_TO, …, CLOEXEC}`,
  `linux.EFD.CLOEXEC`, `linux.POLL.IN`; `linux.pollfd{ .fd, .events: i16, .revents }`; `linux.inotify_event{ wd, mask,
  cookie, len }` + `getName()` (NUL-padded name follows). `std.fs.path.dirname(p) ?[]const u8`, `basename(p)`;
  `std.fmt.bufPrintSentinel(buf, fmt, args, 0)`; `dir.rename(old, new_dir, new, io)`, `dir.deleteFile(io, path)`
  (platform/inotify.zig, M3 task 2).
- **[compiled]** Unix sockets and the lock (platform/ipc_socket.zig, M3 task 4): `linux.socket(domain: u32, type: u32,
  protocol: u32)`, `bind(fd, addr: *const sockaddr, len: socklen_t)`, `listen(fd, backlog: u32)`, `accept4(fd, ?*sockaddr,
  ?*socklen_t, flags: u32)`, `connect(fd, addr: *const anyopaque, len)`, `sendto(fd, buf, len, flags: u32, ?*const sockaddr,
  alen)`, `recvfrom(fd, buf, len, flags, ?*sockaddr, ?*socklen_t)`, `shutdown(fd, how: i32)` (`linux.SHUT.WR`),
  `getsockopt(fd, level: i32, optname: u32, optval: [*]u8, optlen: *socklen_t)` with `linux.SOL.SOCKET`,
  `linux.SO.PEERCRED` (std has **no `ucred`**: declare `extern struct { pid: i32, uid: u32, gid: u32 }`),
  `linux.sockaddr.un{ .family = AF.UNIX, .path: [108]u8 }`, `linux.SOCK.{STREAM, CLOEXEC, NONBLOCK}`,
  `linux.MSG.NOSIGNAL`. `flock(fd, op: i32)` with `std.posix.LOCK.{EX, NB}` (busy → `.AGAIN`). `open(path, flags: O,
  perm)` takes the `O` packed struct: `.{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }`.
  **There is no `linux.Stat`/`fstat` wrapper on x86_64**: use `linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true,
  .UID = true }, &stx)` (`linux.Statx{ .uid, .mode: u16, … }`, `linux.S.ISREG(mode)`). No `umask` wrapper:
  `linux.syscall1(.umask, mode)` returns the old mask. `linux.getuid() uid_t`, `unlink(path: [*:0]const u8)`,
  `inotify_rm_watch(fd, wd)`.
- **[compiled]** Lock-file state and stale replacement (platform/ipc_socket.zig + app/ipc.zig): `linux.ftruncate(fd: fd_t,
  length: off_t) usize` (os/linux.zig:1909), `linux.lseek(fd: fd_t, offset: off_t, whence: u32) u64` (:2114, returns the raw
  u64 — check `linux.errno(r)`), `linux.SEEK.SET` = 0 (:4982). `linux.read(fd, buf: [*]u8, count: usize) usize` (:1716),
  `linux.write(fd, buf: [*]const u8, count: usize) usize` (:1787), and `linux.pwrite(fd: fd_t, buf: [*]const u8,
  count: usize, offset: off_t) usize` (:1791) — `pwrite` writes at an explicit `offset` without touching the shared file
  offset, so `replaceContents` writes the fixed-size record at 0 and then `ftruncate`s to the new length (a concurrent
  reader sees the old or the new record complete, never a truncated-to-zero one). `linux.kill(pid: pid_t, sig: SIG) usize` (:2198),
  `linux.SIG.TERM` = 15; `SO_PEERCRED`'s `ucred.pid` (`platform/ipc_socket.zig`'s `peerPid`) is the same socket-peer
  credential used for the same-uid check before a stale instance is SIGTERMed. `statx`'s mask is a packed struct of bools — `.SIZE = true` fills `Statx.size: u64`
  (`.TYPE` fills `mode`, `.UID` fills `uid`). `std.Io.Dir.cwd().statFile(io, "/proc/self/exe", .{}) !Stat` →
  `Stat.inode: std.posix.ino_t` (u64 on x86_64), `Stat.size: u64`, `Stat.mtime: Io.Timestamp` (`.nanoseconds: i96`).
  `std.math.clamp(val, lower, upper)` is `@TypeOf(val, lower, upper)`, so widen the bounds to the value's type first.
  A child process in a test: `std.process.spawn(io, .{ .argv = argv }) SpawnError!Child` (`argv: []const []const u8`;
  `execvpe` does PATH lookup), `child.id: ?Id` (the pid on POSIX), `child.wait(io) WaitError!Term`; `Term == .signal`
  when the child died of a signal.
- **[compiled]** `std.Io.Dir.cwd().realPathFile(io, sub_path, out: []u8) !usize` (Io/Dir.zig:930): resolves symlinks,
  returns the length written. `std.process.currentPath(io, buffer) !usize` is the cwd.
- **[compiled]** `std.Io.File.writeStreamingAll(file, io, bytes: []const u8) Writer.Error!void` (Io/File.zig:620)
  and `File.close(io) void` (:212); `Dir.createFile(dir, io, sub_path, .{}) File.OpenError!File` (:641) creates
  the file open for writing. Used by the config-create watcher tests (ADR-099 fix): `createFile` emits `IN_CREATE`
  while the descriptor is open, and `writeStreamingAll` only sets the file's modified state (`IN_MODIFY` is not
  watched); the first watched event is `close_write`.
- **[compiled]** `std.DynLib` (std/dynamic_library.zig): `open(path: []const u8) Error!DynLib` (on Linux with
  libc it is `dlopen`; a missing or unloadable file is `error.FileNotFound`), `lookup(comptime T, name:
  [:0]const u8) ?T`, `close()`. A grammar exports `const TSLanguage *tree_sitter_x(void)`, so `T` is
  `*const fn () callconv(.c) *const c.TSLanguage` (M6 task 1, highlight/grammar.zig).
- **[compiled]** `std.Io.Dir.copyFile(source_dir, source_path, dest_dir, dest_path, io, .{})` (method form:
  `source_dir.copyFile(source_path, dest_dir, dest_path, io, options)`, Io/Dir.zig:1816) and
  `dir.createDirPath(io, sub_path)`. `std.testing.tmpDir(.{})` gives `.dir` and `.sub_path`; the latter is
  relative to the cwd (`.zig-cache/tmp/<name>`), so build a relative path with `bufPrint`.
- **[compiled]** `std.Thread.spawn(config: SpawnConfig, comptime function, args) SpawnError!Thread`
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
  allocator to each call. `std.MultiArrayList` exists (use it for SoA IR). There is no
  `list.writer(allocator)` in 0.17 (a test build failed on it): format into a stack buffer with
  `std.fmt.bufPrint` and `appendSlice`, or use `std.Io.Writer` explicitly.
- **[src]** `std.posix.mmap(ptr: ?[*]align(page_size_min) u8, length, prot: PROT, flags: MAP, fd, offset: u64)
  MMapError![]align(page_size_min) u8`. `PROT` and `MAP` are packed structs of bools:
  `.{ .READ = true, .WRITE = true }`, `.{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }`.
  `std.posix.munmap(memory) void`. `std.posix.madvise(ptr: [*]align(page_size_min) u8, length,
  advice: u32) MadviseError!void` with `std.posix.MADV.DONTNEED` (plain ints).
  Used by `src/core/bounded_arena.zig`.
- **[src]** `std.mem.copyForwards(comptime T: type, dest: []T, source: []const T) void` (mem.zig:251):
  an element loop from the front, so it is safe for an overlapping move to a lower index (removing
  from a fixed array, `app/hscroll.zig`).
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
- **[src]** `std.Random.DefaultPrng.init(seed)`, `.random().uintLessThan(T, n)`. `DefaultPrng = Xoshiro256`
  (Random.zig:13); also `uintAtMost(T, n)`, `boolean()`, `intRangeAtMost(T, lo, hi)` (Random.zig:82–269).
- **[compiled]** `std.MultiArrayList(T).resize(gpa, new_len)` (multi_array_list.zig:450) keeps the old
  elements; `MultiArrayList(T).Field` = `std.meta.FieldEnum(T)` (:71): `inline for
  (@typeInfo(T).@"struct".field_names) |name| list.items(@field(MultiArrayList(T).Field, name))` walks every
  column (incremental reparse's `spliceTable`). Unmanaged `ArrayList.replaceRange(gpa, start, len, items)`
  (array_list.zig:979), `insertSlice(gpa, index, items)` (:931).
- **[src]** `std.fmt.bufPrint` / `bufPrintSentinel` are deprecated wrappers (fmt.zig:599-611) for
  `std.mem.print(buf, fmt, args) PrintError![]u8` and `std.mem.printSentinel(buf, fmt, args, comptime
  sentinel: u8) PrintError![:sentinel]u8` (mem.zig:5272). `{t}` formats an error or enum tag name.

## Unicode, enums, vectors, benchmarks
- **[src]** `std.unicode.utf8Encode(c: u21, out: []u8) error{ Utf8CannotEncodeSurrogateHalf,
  CodepointTooLarge }!u3` (unicode.zig:44): writes the sequence, returns its length.
  There is **no `utf8Validate`**: `utf8CountCodepoints(s) !usize` (unicode.zig:198) validates as it
  counts (errors on any malformed sequence) — use it to assert a string is valid UTF-8.
- **[src]** `std.enums.fromInt(comptime E: type, integer: anytype) ?E` (enums.zig:10): a checked
  integer → enum, `null` when no tag has that value (use it on bytes a C library wrote into an enum array).
- **[compiled]** SIMD over bytes: `const block: @Vector(16, u8) = text[i..][0..16].*;` then
  `@reduce(.Or, block >= @as(V, @splat(0x80)))` (a vector compare gives `@Vector(16, bool)`), and
  `out[i..][0..16].* = @splat(byte)` stores 16 bytes (`text/unibreak.zig`, 0.21 ns/byte).
- **[src]** `std.unicode.utf8ByteSequenceLength(first_byte: u8) !u3` (unicode.zig:28) and
  `std.unicode.utf8Decode(bytes: []const u8) Utf8DecodeError!u21` (unicode.zig:101): decode one code point from
  a slice of exactly its length; both error on malformed input (`md/vs16.zig` maps errors to U+FFFD).
- **[src]** `std.enums.values(comptime E: type) []const E` (enums.zig:56, `inline`): every tag, usable in
  `inline for (comptime std.enums.values(Kind)) |kind|` (`layout/fragments.zig`).
- **[src]** `std.mem.sortUnstable(comptime T, items: []T, context: anytype, comptime lessThanFn: fn
  (@TypeOf(context), T, T) bool) void` (mem.zig:680): pdq sort in place, no allocation (`std.mem.sort` is the
  stable block sort).
- **[src]** `std.mem.doNotOptimizeAway(val: anytype) void` (mem.zig:4873): keeps a benchmark's result alive.
- **[src]** The test runner fails a test that logs at `.err`, whatever `std.testing.log_level` says
  (compiler/test_runner.zig:353 counts every `.err` call; `log_level` only filters printing). So test the
  decision as a pure function and keep the `log.err` in a thin caller (`app.renderSizeProblem`).

- **[compiled]** `std.mem.countScalar(T, slice, value) usize` (std/mem.zig:1721); `std.ascii.endsWithIgnoreCase(
  haystack, needle) bool` (std/ascii.zig:372). Repeating a string at comptime without `**`: `comptime blk: { var t:
  []const u8 = ""; for (0..n) |_| t = t ++ s; break :blk t; }`.

## Linux specifics
- **[src]** `std.os.linux.inotify_init1(flags)`, `inotify_add_watch(fd, path: [*:0]const u8, mask)`,
  `inotify_rm_watch(fd, wd)` return raw `usize` (decode errors with `std.os.linux.E.init`
  **[unverified]**).
- **[notes]** Many mid-level `std.posix` wrappers were removed in 0.16: use `std.Io` for
  high-level work and `std.posix.system` / `std.os.linux` for low-level work.
- **[src]** `std.DynLib.open(path)` / `openZ` (for tree-sitter grammar `.so`).
- **[src]** `std.process.spawn` (process.zig:462) **allocates**: `spawnPosix` (Io/Threaded.zig:15387) builds argv/env
  in an `ArenaAllocator` over the Io's allocator (:15429), then `posix.system.fork()` (:15463, fork, not vfork or
  posix_spawn). `SpawnOptions` (process.zig:383–461) has `pgid`, `start_suspended`, `uid`/`gid`, but no
  `setsid`/detach. Raw syscalls (return `usize`): `std.os.linux.fork()` (os/linux.zig:1105), `setsid()` (:2649),
  `execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8)` (:1087),
  `waitpid(pid, status: *i32, flags: u32)` (:2252, wait4; `std.os.linux.W.NOHANG` = 1, :4666; no `std.posix`
  wrapper). `std.posix.sigaction(sig: SIG, act, oact) void` (posix.zig:948, panics on error); `std.os.linux.SIG.CHLD`,
  `SIG.IGN` (os/linux.zig:4753).
- **[src]** Percent-decoding: `std.Uri.percentDecodeInPlace(buffer: []u8) []u8` (Uri.zig:171),
  `percentDecodeBackwards(output: []u8, input: []const u8) []u8` (:147). mdr uses its own bounded
  `layout.hints.percentDecode`, which rejects malformed escapes.
- **[src]** `std.http.Client` (0.17.1): initialize with a struct literal, not `init`:
  `.{ .allocator = gpa, .io = io }`; fields `allocator`, `io`, `ca_bundle`/`ca_bundle_lock`, `now`,
  `tls_buffer_size`. `pub fn fetch(client: *Client, options: FetchOptions) FetchError!FetchResult`
  (Client.zig:1815); `FetchOptions` (1768) has `location: .{ .url = … }`, `response_writer: ?*std.Io.Writer`,
  `redirect_behavior`, `keep_alive`, `headers: Request.Headers`, `extra_headers`.
  `Request.Headers.user_agent` takes `.default`/`.omit`/`.override: []const u8`;
  `RedirectBehavior.init(n: u16)` allows n redirects. Requests are thread-safe; `deinit` asserts none is
  active. The CA bundle is scanned lazily by `request` (`Certificate.Bundle.rescan(cb, gpa, io, now)`) on the
  first TLS request; there is no per-operation timeout.
- **[compiled]** A custom `std.Io.Writer` for a response body: `.buffer` must be non-empty (the HTTP body
  reader calls `writableSliceGreedy(1)`; `defaultRebase` asserts capacity when a zero-length buffer cannot
  grow); `drain(w, data, splat)` must consume `w.buffer[0..w.end]` and set `w.end = 0` first, then the data
  (`data[0..len-1]`, the last slice repeated `splat` times; `defaultFlush` calls `drain(w, &.{""}, 1)`);
  `std.http.Client.fetch` does not flush `response_writer`, so call `writer.flush()` after it.
- **[measured]** `std.Io.Select(U).init(io, buffer: []U)`, `async(field, function, args: std.meta.ArgsTuple)`
  where the function's return type is the field's type, `await() Cancelable!U`, `cancel() ?U` (thread-safe;
  cancels every remaining task and returns one result; loop until null). A request task plus an
  `io.sleep` timer and `cancel` give a total timeout: cancelling the request interrupts a blocked
  DNS/connect/TLS/read at a cancellation point (measured: a 500 ms timer returned `error.Timeout` at
  500.8 ms against a server that held the socket).
- **[compiled]** `io.sleep(duration: Io.Duration, clock: Clock) Cancelable!void` (Io.zig:2603) — the duration
  is `.{ .nanoseconds = n }`, not `Clock.Duration`; `Io.Timestamp.now(io, .awake)` is `{ .nanoseconds: i96 }`.
- **[src]** Tests' local server: `std.Io.net.IpAddress{ .ip4 = .loopback(0) }.listen(io, .{ .mode = .stream })`
  → `Server`; `Server.accept(io) !Stream`; the bound port is `server.socket.address.getPort()`;
  `Stream.read(io, [][]u8)`, `Stream.writer(io, buf)` / `writer.interface.writeAll` + `flush`,
  `Stream.close(io)`. (`IpAddress` has no `loopback`; `Ip4Address` does.)
- **[src]** `std.Uri.parse(text) ParseError!Uri`; fields `scheme`, `host: ?Component`, `port`, `path`,
  `query`, `fragment`; `Component.isEmpty()`. It is lenient (accepts a space in the host), so check the bytes
  you care about (`image/source.zig` rejects `<= ' '` and `0x7F`).
- **[src]** Files/dirs (`std.Io.Dir`, absolute or cwd-relative): `Dir.cwd().createDirPath(io, path)`,
  `createDir(io, path, permissions)`, `writeFile(io, .{ .sub_path, .data, .flags })`,
  `rename(old_dir, old_path, new_dir, new_path, io)`, `deleteFile(io, path)`, `openFile(io, path, .{})`,
  `openDir(io, path, .{ .iterate = true })`, `statFile(io, path, .{})`; `Dir.iterate()` →
  `Iterator.next(io) ?Entry`; `File.stat(io)`, `File.length(io)`, `readPositionalAll(io, []u8, offset)`,
  `File.setTimestamps(io, .{ .modify_timestamp = .{ .new = Io.Timestamp } })`, `File.setTimestampsNow(io)`.
  `Stat.mtime` is an `Io.Timestamp`.
- **[src]** `std.Thread.getCurrentId()` (for a per-thread temp name); `std.ArrayList(T)` is unmanaged
  (`.empty`, `append(allocator, item)`, `toOwnedSlice(allocator)`, `deinit(allocator)`); `@splat` replaces
  the removed `**` repetition.
- **[src]** Hashes: `std.hash.XxHash3`, `std.hash.Wyhash`.

## Language changes that bite
- **[measured]** `@min`/`@max` with a comptime-known operand **narrow the result type** to fit it:
  `@min(x_u32, 16_384)` is a `u15`, so `@min(...) * 64` overflows (a Debug panic). Widen first:
  `@as(i32, @min(x, bound)) * 64` (M4 task 1, `frame_state.zig`).
- **[compiled]** A struct method shadows a file-level import of the same name inside the struct: in `app.zig`,
  `layout.search` inside `Session` resolved to the method `Session.layout` ("does not support field access").
  Give the module a second file-level name (`const layout_search = @import("layout").search;`).
- **[compiled]** In a tuple of test cases, `Note.none` (a void member of a tagged union) is typed as the enum
  tag, not the union: write `@as(Note, .none)`.
- **[compiled]** **`**` (array repetition) is gone**: `"d" ** 100` is a parse error ("binary operator '*' has whitespace
  on one side"). Use `@as([100]u8, @splat('d'))`, `var a: [2]i32 = @splat(-1);` (M3 task 4).
- **[compiled]** `std.bit_set.IntegerBitSet(n)` has `.empty` (not `initEmpty()`), `.set(i)`, `.isSet(i)`,
  `.iterator(.{})` → `next() ?usize`.
- **[compiled]** Fuzz tests (testing.zig:1278, testing/Smith.zig): `try std.testing.fuzz(context, testOne, .{ .corpus =
  &.{ "seed", … } })` with `fn testOne(context: @TypeOf(context), smith: *std.testing.Smith) anyerror!void`;
  `smith.slice(buf: []u8) u32` fills a prefix of `buf` and returns its length (`bytes`, `value(T)`, `eos()` exist too).
  A plain `zig build test` runs the corpus only, so pair it with a seeded `std.Random.DefaultPrng` loop (ipc_frame.zig).
  `std.enums.fromInt(E, int) ?E` checks an enum value.
- **[notes]** `@cImport` is **removed** (see C interop below).
- **[notes]** `@bitCast` now operates on *logical* bits, not memory layout. Casting `extern struct` /
  `extern union` with it is no longer allowed. Use `@ptrCast` or an `extern union` for C type-punning.
  Array/vector casts can change behaviour **without a compile error**, so audit them.
- **[notes]** Removed: `void{}` (use `{}`), `errdefer |err|` capture, `i0`, and `[N]T{x} ** n`
  (use `@splat`).
- **[notes]** `@enumFromInt` / `@intFromEnum` deprecated → `@fromBackingInt` / `@backingInt`.
- **[notes]** `@hasDecl` only sees `pub` declarations.
- **[compiled]** In a function returning `!?E` (an optional error set as the payload), `catch |err| return err`
  returns `err` as the *error*, not as the optional payload. Return `@as(?E, err)`, or restructure.
- **[compiled]** `std.c.getenv` returns `?[*:0]u8` (mutable). To swap it for a fake in tests, take
  `comptime getenv: anytype` rather than spelling out a function type.
- **[compiled]** `std.builtin` is now `std.lang`. `builtin.mode` is `std.lang.Optimize` with tags
  `.debug, .safe, .fast, .small`. The old names survive as *declarations* (`pub const Debug: @This() = .debug`),
  so a decl literal like `.ReleaseSafe` works wherever there's a result type (function argument, typed const),
  which is why `build.zig` code still compiles. In `builtin.mode == .Debug` there is no result type, so it's an
  enum literal and fails ("no field named 'Debug'"). Write `builtin.mode == .debug`.
- **[compiled]** `std.math.log2_int(usize, n)` returns `Log2Int(usize)` (`u6`), so `64 - log2_int(…)` is computed
  in `u6` and fails at compile time ("type 'u6' cannot represent integer value '64'"). Widen first:
  `64 - @as(u32, std.math.log2_int(usize, n))`.
- **[compiled]** A local constant or a capture can't share a name with a declaration of the enclosing struct
  (`pub fn page(…)` and `for (…) |*page|` → "capture shadows declaration of 'page'"). Rename the local.
- **[compiled]** `@typeInfo(T).@"struct"` is struct-of-arrays now: `field_names: []const [:0]const u8`,
  `field_types: []const type`, `field_attrs` (default values, alignment), `decl_names`. There is no `.fields`.
  `inline for (@typeInfo(T).@"struct".field_names) |name| @field(value, name)` (std/lang.zig:750).
  `&.{}` coerces to an empty mutable slice of any type.
- **[compiled]** `std.meta.fields` is a `@compileError("deprecated in favor of @typeInfo")` (std/meta.zig:248);
  use `@typeInfo(T).@"struct".field_names` or `std.meta.fieldNames(T)` (meta.zig:309).
- **[src]** `std.mem.indexOf*` are aliases of the new `find*` names: `find(T, haystack, needle)`,
  `findPos(T, haystack, start, needle)`, `findScalar(T, slice, value)`, `findScalarPos(T, slice, start, value)`,
  `findAny`, `findNone` (std/mem.zig:1284–1604). Prefer the `find*` names in new code. Also
  `findDiff(T, a, b) ?usize` (= `indexOfDiff`, mem.zig:904: a plain scalar loop; a 32-byte `@Vector`
  compare is faster for 200 KB), `findLastAny` (= `lastIndexOfAny`), `std.mem.trimStart`,
  `std.ascii.findIgnoreCase(haystack, needle)` (ascii.zig:382), `startsWithIgnoreCase` (:363).
- **[compiled]** A function whose body is a `comptime { … return … }` block fails when called at runtime
  ("function called at runtime cannot return value at comptime"): call it as `comptime f(…)`. Comptime string
  loops hit the 1000-backwards-branch quota fast (50 field names × ~30 chars): `@setEvalBranchQuota(10_000)`.
- **[compiled]** `std.math.IntFittingRange(0, 3)` is `u2`, and `zig build test -Dtest-filter=… -Doptimize=ReleaseFast`
  runs one test optimised (handy for a scratch timing test).

- **[compiled]** The array-repeat operator `**` is gone (`"a" ** 64` → "binary operator '*' has whitespace on
  one side"). Use `@as([64]u8, @splat('a'))` (concatenates with `++`).
- **[compiled]** `@typeInfo(E).@"enum"` is struct-of-arrays too: `field_names: []const [:0]const u8`,
  `field_values: []const comptime_int` (std/lang.zig:807); `inline for (info.field_names, info.field_values)`.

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
- **[compiled]** A `#define NAME 13` integer macro becomes a comptime constant (`c.TREE_SITTER_LANGUAGE_VERSION`),
  usable with `@intCast`. C function-pointer parameters accept plain Zig `callconv(.c)` functions (tree-sitter's
  `ts_set_allocator(malloc, calloc, realloc, free)`). A vendored static library is linked with
  `.linkLibrary(compile)` after `addIncludePath` on the tarball/in-tree tree (M6 task 1).
- **[compiled]** translate-c turns C enum *constants* into `c_int`, but enum-typed *parameters* into `c_uint`
  (the enum type). A runtime-selected value fails ("expected type 'c_uint', found 'c_int'"), so type it:
  `const mode: c.SDL_GPUPresentMode = if (x) c.SDL_GPU_PRESENTMODE_MAILBOX else c.SDL_GPU_PRESENTMODE_VSYNC;`.
  `switch (raw.type) { c.SDL_EVENT_QUIT => … }` on a `u32` works, because comptime constants coerce.
  C structs: `var info = std.mem.zeroes(c.SDL_GPUTextureCreateInfo);` then set fields. C `bool` returns are
  Zig `bool`, and pointer returns are optional (`orelse`). A `T *const *` parameter takes `&[_]?*T{p}`.
- **[compiled]** `std.c.getenv("NAME")` returns `?[*:0]u8`; `std.mem.span` turns it into a slice (M6 task 1's
  dev-shell grammar tests). It is the libc environment, so a test can read the flake's `MDR_GRAMMAR_DIR`.
- **[src]** `std.c` declares `getenv` but **not** `setenv`/`unsetenv`. Declare them:
  `extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;`
  (in the module that links libc).
- **[compiled]** A C array of pointers to an opaque type (`FcPattern **fonts` in `FcFontSet`) translates to a
  many-pointer whose *elements* are optional (`?*FcPattern`): slice it with `set.fonts[0..@intCast(set.nfont)]`
  and unwrap each element with `orelse`. Opaque C typedefs become `opaque {}`, and returned pointers are `?*T`.
- **[compiled]** String macros (`#define FC_FILE "file"`) translate to string constants that pass straight to
  `const char *` parameters, and a Zig `[:0]const u8` passes as `family.ptr`.
- **[compiled]** FreeType (`src/c/freetype.h`): function-like macros become `pub inline fn`
  (`FT_LOAD_TARGET_`, `FT_HAS_COLOR`), so `c.FT_LOAD_TARGET_LIGHT` (= `0x10000`) works as a constant, and
  `FT_IMAGE_TAG` values such as `FT_GLYPH_FORMAT_OUTLINE` become `c_int` constants. A handle typedef to an
  opaque struct is an optional pointer (`FT_Library = ?*struct_FT_LibraryRec_`); one to a struct defined in the
  header is a C pointer (`FT_Face = [*c]struct_FT_FaceRec_`): initialise it with `null` and use `face.*.glyph`.
- **[observed]** Zig also reads Nix's `NIX_LDFLAGS`/`NIX_CFLAGS_COMPILE`, so a dev-shell build's
  RUNPATH lists every dev-shell lib dir (plus `./outputs/out/lib`). Harmless for dev builds. Measured
  in the M9 Nix package (ADR-091): after `fixupPhase` shrinks the RPATH, the binary's RUNPATH lists
  exactly its five pkg-config libs (SDL3, freetype, fontconfig, harfbuzz, libunibreak), and its
  PT_INTERP is the Nix glibc loader from the derivation's environment.
- **[src]** `ZIG_LOCAL_PKG_DIR` overrides the project-local `zig-pkg/` directory (one subdirectory
  named by each `build.zig.zon` hash; `zig build` otherwise fills it from
  `~/.cache/zig/p/<hash>.tar.gz`). Pre-populating it lets a sandboxed build run offline. A dependency
  with its own `build.zig.zon` is unpacked through its `.paths` only (`translate_c` also needs its own
  dependency `arocc` present); source-only packages are unpacked whole.
- **[observed]** Nixpkgs `zig.hook`: `zigBuildPhase` runs `zig build` with `zigBuildFlags` plus the
  defaults (`-Dcpu=baseline --release=safe`, unless `dontSetZigDefaultFlags`); `zigInstallPhase` runs
  `zig build install` with `zigBuildFlags`, `zigInstallFlags` and the defaults. Putting shared flags
  in both lists repeats them and makes for example `-Dcpu` a list: `expected -Dcpu to be a string;
  received: list`. Pass shared flags only in `zigBuildFlags`.
- **[compiled]** A string macro (`#define CMARK_GFM_VERSION_STRING "0.29.0.gfm.14"`) translates to
  `*const [13:0]u8`: it coerces straight to `[]const u8`, but `std.mem.span` rejects it (not a many-pointer).
  `extern cmark_node_type CMARK_NODE_TABLE, …` becomes extern vars of the enum type: compare them at
  runtime (extension node types are assigned at registration, not comptime).
- **[compiled]** `setjmp`/`longjmp` are not in std: declare `extern "c" fn setjmp(env: *JmpBuf) c_int;`
  and `extern "c" fn longjmp(env: *JmpBuf, val: c_int) noreturn;` with
  `JmpBuf = extern struct { bytes: [512]u8 align(16) }` (glibc's jmp_buf is 200 B on x86_64, 320 on
  aarch64). **setjmp must be called directly in the frame that handles the jump**: a wrapper function
  that calls setjmp and returns before the longjmp is undefined behaviour (observed: the call after the
  jump returned garbage — a `bool` reinterpreted as a pointer). Register the cleanup defer *before* the
  setjmp call so it runs on the jump path too (`src/md/cmark.zig` `JmpScope`).
- **[observed]** cmark-gfm iterator semantics (0.29.0.gfm.14, iterator.c): a **leaf** node (code_block,
  thematic_break, html_block, and all inline leaves) emits `ENTER` with **no matching `EXIT`**. Its getters
  `cmark_node_get_url`, `cmark_node_get_title` and some footnote getters **allocate** (`cmark_chunk_to_cstr`
  → `mem->calloc`) on every call, through the tree's `cmark_mem`: any walk calling them must be inside the
  arena `enter`/`leave` and a jump scope.
- **[observed]** `std.hash.XxHash3` (`std.hash.XxHash3.init(seed)`, `.update(bytes)`, `.final()`) is the
  §4.5 memo key hash. `std.MultiArrayList(T).get(i) T` returns a value: to change one field, read, mutate,
  `set(i, whole)` (there is no per-field `set`; a struct-literal `set` zeroes unlisted fields).
- **[compiled]** A vendored header-only C library (stb_image, M5 1a): `zig fetch --save=<name> <tarball>`
  adds a source-only dep (no build.zig in it). Put one header in `src/c/` that sets the feature macros and
  `#include`s the library, and one `.c` in `src/c/` with the implementation define and the *same* macros;
  compile it with `mod.addCSourceFiles(.{ .root = b.path("src/c"), .files = &.{"stb_image_impl.c"} })`,
  `mod.addIncludePath(dep.path(""))`, `b.addLibrary(.{ .name, .root_module = mod, .linkage = .static })`,
  then translate the header with `Translator.addIncludePath(dep.path(""))` + `.linkLibrary(lib)`. The macros
  must match, or the translated declarations disagree with the implementation.
- **[compiled]** translate-c is **C only**: a C++ library needs a pure-C shim header (what the Translator
  reads) plus a `.cpp` implementation. Build the implementation as a static library whose module has
  `link_libcpp = true`; the Zig module and executable that use it also set `link_libcpp = true`, which
  links Zig's bundled libc++/libc++abi — never a system libstdc++. Verified end to end with a
  `std::string` shim (M5 task 2, `zig build` + `zig-out/bin/proof`) and with lunasvg 3.5.0
  (`src/c/lunasvg_shim.{h,cpp}`, `build.zig`'s `vendoredLunasvg`): the header needs
  `#ifdef __cplusplus extern "C" { … }` guards, or a `.cpp` definition with `extern "C"` is rejected
  as "different language linkage". C++ sources need `-std=c++17`; lunasvg builds with
  `-fno-exceptions -fno-rtti` (≈ 15 KB smaller stripped). Third-party C that uses POSIX limits needs
  `-D_GNU_SOURCE`: strict `-std=c11` hides `PATH_MAX` from `<limits.h>` (lunasvg's bundled plutovg copy
  fails that way). `zig fetch --save=<name> <tarball>` needs the `=<name>` when the package has no
  `build.zig.zon` (plain `--save` fails with "unable to determine name"); the tarball is source-only, so
  `b.dependency("<name>", .{})` exposes its tree and the build compiles the sources itself.
- **[compiled]** `std.math.cast(c_int, len) orelse return error.DecodeFailed` (an error literal cannot be the
  `orelse` payload); `std.math.mul(u64, a, b) catch return error.TooManyPixels`.
- **[compiled]** A `[*c]u8` from a C call slices with `raw[0..n]`; a `?[*c]u8` return
  (`stbi_load_from_memory`) needs `orelse return error.DecodeFailed`.
- **[compiled]** `&array[0..n]` is a `*const [n]u8`, not a slice: pass `array[0..n]` to a `[]const u8`
  parameter (M5 1a). To mutate an optional payload's field, `if (entries[at]) |*entry| { entry.stamp = …; }`;
  `@splat(null)` initialises `[N]?T`.
- **[compiled]** `std.Random.DefaultPrng.init(seed).random()` has `.bytes(buf)` and `.uintLessThan(T, n)`;
  a seeded loop plus `std.testing.fuzz` is the repo's fuzz pattern (`image/decode.zig`).
- **[compiled]** SDL_GPU image textures (M5 1c, `platform/image_textures.zig`, `quad.zig`;
  SDL 3.4.20 `SDL_gpu.h`): `SDL_CreateGPUTexture(device, &SDL_GPUTextureCreateInfo{ .type =
  SDL_GPU_TEXTURETYPE_2D, .format = SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM, .usage =
  SDL_GPU_TEXTUREUSAGE_SAMPLER, .width, .height, .layer_count_or_depth = 1, .num_levels = 1,
  .sample_count = c.SDL_GPU_SAMPLECOUNT_1 })` returns `?*SDL_GPUTexture`. Upload in a copy pass with
  `SDL_UploadToGPUTexture(copy_pass, &SDL_GPUTextureTransferInfo{ .transfer_buffer, .offset,
  .pixels_per_row, .rows_per_layer }, &SDL_GPUTextureRegion{ .texture, .x, .y, .w, .h, .d = 1 },
  false)`; `pixels_per_row` is the row stride *in the transfer buffer*, so a wide image is tiled by
  columns with a packed slice. `SDL_CreateGPUSampler` takes `.min_filter`/`.mag_filter`
  (`SDL_GPU_FILTER_LINEAR` for images, `_NEAREST` for atlases), `.mipmap_mode`, and
  `.address_mode_u/v/w = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE`. Bind with
  `SDL_BindGPUFragmentSamplers(pass, first_slot, &[N]SDL_GPUTextureSamplerBinding{.{ .texture,
  .sampler }}, N)`; a sampler the shader declares must be bound even on a branch that doesn't sample
  it. `SDL_ReleaseGPUTexture` frees "as soon as it is safe", but we retire textures for
  `limits.image_texture_grace_frames` frames ourselves (SDL's default is 2 in flight) and
  `SDL_WaitForGPUIdle` before the device goes.
- **[compiled]** `std.base64.standard.decoderWithIgnore(" \t\r\n")` returns a
  `Base64DecoderWithIgnore`; `.calcSizeUpperBound(source_len)` accounts for ignored whitespace and
  `.decode(dest, source) !usize` returns `error.InvalidCharacter`/`InvalidPadding`/`NoSpaceLeft`.
  `std.heap.smp_allocator` is a shared, thread-safe allocator (used for decoded bitmaps, which
  workers allocate and the UI frees); `std.fs.path.dirname` returns `?[]const u8`.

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
- **[compiled]** (M9 task 3) `build.zig` itself can `@embedFile("build.zig.zon")` (the manifest is
  embedded when the build script compiles) and scan a field at comptime; `b.addOptions()` +
  `options.addOption([]const u8, "version", v)` + `options.createModule()`, imported as
  `build_options`, gives `@import("build_options").version`. Unbuffered stdout:
  `std.Io.File.stdout().writeStreamingAll(io, bytes)`.
- **[src]** `b.addSystemCommand(argv: []const []const u8) *Step.Run` (Build.zig:743): argv[0] is found on PATH
  when the step runs (no build-time lookup; `b.findProgramLazy(.{ .names = … }) LazyPath` exists for that).
  `run.addOutputFileArg2(sub_path, .{}) LazyPath` and `run.addFileArg2(lazy_path, .{})` (Run.zig:323, :375;
  `PathArgOptions{ prefix, suffix, make_absolute }`); the non-`2` forms are deprecated.
- **[compiled]** Embedding a generated file: `module.addAnonymousImport("quad.vert.spv", .{ .root_source_file =
  generated })`, then `@embedFile("quad.vert.spv")` in that module works (the import name, not a path). Copy it
  into an aligned constant when the consumer needs alignment: `const spirv align(4) = @embedFile("…").*;`.
- **[compiled]** Embedding a file of a dependency: `module.addAnonymousImport("github-markdown.css", .{
  .root_source_file = b.dependency("github_markdown_css", .{}).path("github-markdown.css") })`, then
  `@embedFile("github-markdown.css")`. Only binaries that reference it pay for it: imported from `test` blocks
  only, `mdr` stayed byte-identical (measured with `zig build size`). `zig fetch` of an npm `.tgz` strips the
  tarball's `package/` root like it strips a GitHub archive's root.
- **[observed]** `zig fetch` stores packages as `~/.cache/zig/p/<hash>.tar.gz` (not unpacked).
  `zig build` unpacks dependencies into a **project-local `zig-pkg/`**: keep it in `.gitignore`.
- **[observed]** A test that writes to stderr (`std.debug.print`) makes `zig build test` report the test step as
  failed ("run test fonts stderr", then "failed command"), even when every test passed. Keep measurements out
  of tests: put them in `tools/bench.zig` or a scratch program.
- **[src]** `std.fs.path.basename(path) []const u8` still exists (fs/path.zig:1525).
- **[compiled]** `std.StaticBitSet(n)` (M4 task 5d-2a, `app/windows.zig`): `toggleAll()` (bit_set.zig:523),
  `findFirstSet() ?usize`, `count() usize`, `unset(i)`, `iterator(.{})` → `next() ?usize` (takes `*const Self`).
  `@FieldType(T, "field")` names a struct field's type (`@FieldType(platform.gpu.Swapchain, "format")`).
- **[src]** `std.StaticBitSet(n)`: no `initEmpty()`; use the decls `.empty` / `.full` (bit_set.zig:405),
  then `isSet(i)`, `set(i)`. `std.unicode.utf8ByteSequenceLength(byte) !u3`, `utf8Decode(bytes) !u21`,
  `replacement_character` (unicode.zig). `std.hash.XxHash3.hash(seed: u64, input) u64`.
- **[compiled]** A capture may not shadow a declaration of the enclosing struct (`|*font|` inside a struct
  with `fn font`): "capture shadows declaration".
- **[observed]** A Run step's stdout is shown by `zig build`. A panicking test is reported as a crash and
  the runner goes on with the rest ("2 pass, 9 crash (11 total)"), so one TODO panic doesn't hide other results.
- **[src]** **Source-only dependencies** (a tarball with no `build.zig`, e.g. a C library) work:
  `zig fetch --save=<name> <url>` pins it, `b.dependency(name, .{})` returns a `*Dependency` whose
  `run_build` is null (Build.zig:2007, :2136), and `dep.path("src")` is a LazyPath into the unpacked
  package (`zig-pkg/<hash>/`). No build.zig needed in the dependency.
- **[src]** Compiling vendored C: `Module.addCSourceFiles(.{ .root = dep.path(""), .files = &.{…relative…},
  .flags = &.{…} })` (Module.zig:391; `AddCSourceFilesOptions.root` makes files relative to it),
  `Module.addIncludePath(LazyPath)` (:476), then `b.addLibrary(.{ .name, .root_module = mod,
  .linkage = .static })` (Build.zig:637, `LibraryOptions`). Each C file becomes one object in the archive:
  the linker pulls only what's referenced (cmark's renderers compile but never link into mdr).
- **[src]** `b.addWriteFiles()` → `*Step.WriteFile`: `.add(sub_path, contents) LazyPath` writes a generated
  file, `.getDirectory() LazyPath` (WriteFile.zig:163) is the whole directory — usable as an include path.
  Used for CMake-style generated headers (`build.zig` `vendoredCmark`).
- **[src]** `Translator` methods verified in use: `addIncludePath(LazyPath)` (Translator.zig:201),
  `defineCMacro(name, ?value)` (:238), `linkLibrary(*Step.Compile)` (:191) — link our own static lib
  instead of `link_system_libs` for vendored code.
- **[src]** Tests: `var tmp = std.testing.tmpDir(.{ .iterate = true }); defer tmp.cleanup();` → `tmp.dir`
  (an `Io.Dir`), with `std.testing.io` as the `io`. Other helpers used: `std.meta.eql`, `std.meta.stringToEnum`,
  `std.EnumArray(E, T).initFill(v)`, `std.mem.sortUnstable(T, items, {}, lessThan)`,
  `var list: std.ArrayList(T) = .empty; try list.append(gpa, x);`.

- **[compiled]** Build-time generated Zig module (M2 task 3): host tool via `b.addExecutable(.{ .root_module =
  b.createModule(.{ .target = b.graph.host, … }) })`, `run.addFileArg2(b.dependency("gemoji", .{}).path("db/emoji.json"), .{})`,
  `const out = run.addOutputFileArg2("gemoji_table.zig", .{})`, then `md.addAnonymousImport("gemoji_table",
  .{ .root_source_file = out })` → `@import("gemoji_table")` works as a module.

- **[compiled]** Types of translate-c struct fields without a value (M2 task 5c, `text/ft.zig`):
  `@FieldType(c.FT_Outline, "contours")` is the field's type (`[*c]c_short` here), and
  `std.meta.Child(...)` its pointee, so `[1]std.meta.Child(@FieldType(c.FT_Outline, "contours")){n}` builds
  the array C expects whatever the header's integer type. `@TypeOf(@as(T, undefined).field[0])` is rejected
  at comptime ("use of undefined value here causes illegal behavior").

- **[compiled]** Compile-time parsing (M2 task 5d, `text/octicons.zig`): a `comptime { … }` block in a function
  may build arrays in a local `var` and return slices of `const` copies (`const points = builder.points[0..n].*;
  return .{ .points = &points };`): pointers to comptime `var` memory must not escape. `@sin`, `@cos`, `@tan`,
  `@sqrt` and `std.math.atan2` work on `f64` at comptime; `std.fmt.parseFloat(f64, s)` too. Mixing literals errors:
  `std.math.pi / 2` → "ambiguous coercion of division operands 'comptime_float' and 'comptime_int'" when the result
  feeds a runtime-typed expression: name it (`const quarter: f64 = std.math.pi / 2.0;`). Needed
  `@setEvalBranchQuota(1_000_000)` for ≈ 2 KB of SVG path data.
- **[compiled]** Signed integers reject `/` and `%` with a non-literal operand (`i64 / 2` where the left side is
  runtime: "signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact"); `@mod` for a modulo.
- **[compiled]** `std.hash.XxHash3.hash(seed: u64, bytes) u64` (one shot), used to fold data into an existing key;
  `std.mem.sliceAsBytes` for a typed slice. `std.meta.eql` compares optionals of structs (`?ClipRect`).
- **[compiled]** SDL_GPU scissor (M2 task 5d, `platform/quad.zig`): `c.SDL_SetGPUScissor(pass, &c.SDL_Rect{ .x, .y,
  .w, .h })` inside a render pass, then `c.SDL_DrawGPUPrimitives(pass, 4, count, 0, first_instance)`; the rect is
  clamped to the target by the caller.

- **[compiled]** `std.sort.lowerBound(comptime T, items: []const T, context: anytype, comptime compareFn: fn
  (@TypeOf(context), T) std.math.Order) usize` (std/sort.zig:534): `compareFn(context, item)` orders the *key*
  against the item (`std.math.order(key, item)`); returns the first index whose item is not below the key.
- **[compiled]** `std.mem.replaceOwned(comptime T, allocator, input, needle, replacement) Allocator.Error![]T`
  (std/mem.zig:4276). `std.Io.Writer.Allocating` has `clearRetainingCapacity()`; `.written()` is the bytes so far.

- **[compiled]** `std.Io.Duration.fromNanoseconds(x: i96) Duration` (std/Io.zig:1093; also `fromMicroseconds(i64)`),
  for `io.sleep(.fromNanoseconds(ns), .awake)` until a deadline (`tools/bench_frame.zig`, the 60 Hz rows).
- **[compiled]** MATH (M7 7a): `hb_ot_math_get_glyph_variants(font, glyph, direction, 0, &count, out)` and
  `..._get_glyph_assembly(...)` take the *vertical* direction (`HB_DIRECTION_TTB`) for stretchy delimiters and
  radicals; with `HB_DIRECTION_LTR` HarfBuzz returns no variants (the engine silently fell back to the base glyph).
  With the font scaled to its upem, a variant's `advance` and a part's `full_advance` are design units, and an
  assembly's glyph origins sit at the **bottom** of each `full_advance` band (place part i at the running sum, not
  at the band's top). `hb_ot_math_get_constant(font, HB_OT_MATH_CONSTANT_AXIS_HEIGHT)` etc. and
  `hb_ot_math_get_glyph_italics_correction`/`..._top_accent_attachment` are design units too (`hb-ot-math.h`).
- **[compiled]** cmark-gfm custom nodes (M7): `cmark_node_get_literal`/`set_literal` ignore
  `CMARK_NODE_CUSTOM_INLINE` (node.c's switch has no case for it, so the TeX would silently vanish);
  `cmark_node_set_string_content`/`get_string_content` do work for it and copy through the arena.
  A plugin's `match_inline` may allocate its NUL-terminated copy with `parser->mem.realloc(null, len + 1)`
  (`cmark_mem` has no context; `parser.h` exposes `struct cmark_parser.mem`).
- **[compiled]** `std.Random.DefaultPrng.init(seed)` then `prng.random()` gives a `std.Random`; `random.bytes(buf)`
  and `random.uintLessThan(usize, n)` drive the parser/layout fuzz tests. `std.Io.Writer.fixed(&buffer)` writes into a
  caller buffer and `writer.buffered()` returns what was written (snapshot dumps).

- **[compiled]** Mermaid/bench (M8 8a): `std.mem.sort(f64, items, {}, std.sort.asc(f64))` sorts a caller array in
  place; `std.fmt.bufPrint(buffer[len..], "N{d}[Step {d}] --> N{d}\n", .{ i, i, i + 1 })` returns the written slice;
  `std.Random.DefaultPrng` and `random.intRangeAtMost(u8, 0, @typeInfo(E).@"enum".field_names.len - 1)` build the
  random shape/edge graphs in `scene.zig`'s fuzz test (`fields` is not the 0.17 field; `field_names` is).
- **[compiled]** `std.mem.lastIndexOfScalar(comptime T, slice, value) ?usize` and `std.mem.indexOfScalarPos(T, slice,
  start, value) ?usize`: a span widened to whole lines (`layout/yank.zig` `wholeLines`, M4 task 4b).

- **[compiled]** The array repetition operator `**` is gone: `"é" ** 150` fails with "binary operator '*' has
  whitespace on one side, but not the other" (M4 task 5c). Fill an array in a loop (`wide[2 * i ..][0..2].* = "é".*`)
  or use `@splat` for one repeated element. `++` (concatenation of comptime arrays) still compiles.

- **[compiled]** `@splat(null)` fills a fixed array of optionals (`[26]?Mark = @splat(null)`, M4 task 7); `std.mem.trim(u8, slice, " \t\r")` and `std.ascii.toLower(byte)` are as before.
- **[compiled]** A range over a small integer field needs widening: `for (0..@as(usize, entry.level) - 1)` (a `u8` upper bound doesn't coerce when the range would be empty; same narrowing trap as `@min`, above).

- **[compiled]** tree-sitter's C API through `c_ts` (M6 task 2, `src/highlight/pass.zig`): a query is
  `c.ts_query_new(language, source.ptr, @intCast(source.len), &error_offset, &error_type)` (`error_type`
  is a `c_uint`, print it directly). `ts_query_capture_count`, `ts_query_pattern_count`,
  `ts_query_capture_name_for_id(query, id, &name_len)` (returns `[*c]const u8`, slice it) and
  `ts_query_string_value_for_id` (same) are as documented. A match is
  `c.TSQueryMatch { id, pattern_index, capture_count, captures }`; `captures[0..match.capture_count]`
  are `{ node, index }` where `index` is the capture id. `ts_query_cursor_next_match(cursor, &match)`
  returns `bool`. Predicates: `ts_query_predicates_for_pattern(query, pattern, &step_count)` returns
  the steps; `.type` compares to `c.TSQueryPredicateStepTypeString` / `…Capture` / `…Done`, and a
  predicate ends at `Done`. `ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len))`
  returns `?*c.TSTree`; `ts_parser_set_language` returns `bool` (assign to `_` if unused);
  `ts_query_cursor_set_match_limit(cursor, 4096)` bounds the pending matches.
- **[compiled]** A tree-sitter parser keeps its parse stacks in the allocator arena that was current
  at `ts_parser_parse_string`, not in its own object: resetting that arena while the parser lives
  corrupts the next parse (`stack_node_retain`'s `ref_count > 0` assertion). Create the parser (and
  the query cursor, which holds stack nodes) per unit of work and delete them before `reset`.

- **[compiled]** `std.ascii.startsWithIgnoreCase(slice, prefix) bool` and `std.ascii.eqlIgnoreCase(a, b) bool`
  (M8 task 8b's keyword lexer), `std.fmt.parseFloat(f64, text) !f64` for pie values and autonumber steps,
  and `std.fmt.bufPrint` for the legend and sequence-number strings. `std.mem.indexOfScalarPos` and
  `std.mem.indexOfScalar` locate the line ends and the `:`/operator split.
- **[compiled]** A `u16` instance field can carry shader data: the pie sector encodes its start and sweep
  angles in `Instance.texel_x`/`texel_y` (1/65535 of a turn) and the vertex shader exports them as a new
  flat varying, exactly as `Kind.image` reuses `texel_x` for its texture slot (ADR-083).

- **[compiled]** `std.lang.Optimize` tags are lowercase (`debug`, `safe`, `fast`, `small`); release names are not enum fields in 0.17.1 (only the deprecated `Debug` alias exists). A `std.Build.Module`'s public `unwind_tables: ?std.lang.UnwindTables` field (`.none`, `.sync`, `.async`) can be set after `b.createModule(...)`; `createModules` loops `inline for (@typeInfo(Modules).@"struct".field_names) |name| @field(mods, name).unwind_tables = .none` for `.small`, dropping `.eh_frame`/`.gcc_except_table` (~123 KiB in ADR-086); Debug/ReleaseSafe keep the tables for traces.

## Open questions (resolve, then move above with a tag)
- Built-in fuzzer *invocation* in 0.17 (`zig build test --fuzz`?). The test API is known (below).
