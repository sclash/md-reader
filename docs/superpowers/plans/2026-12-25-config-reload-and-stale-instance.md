# Live Config Reload and Stale Instance Replacement Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make config edits apply live to a running `mdr` and make a new `mdr` launch automatically replace an instance running an older binary or config, including the Neovim auto-started daemon.

**Architecture:** The instance writes its identity (app version, executable stat, config path hash, config fingerprint) into the already-private `mdr.lock` file while holding the lock. A new process compares its identity; on mismatch it asks the old instance to quit through existing IPC v2 `QUIT`, waits for the lock, and becomes the instance. Separately, the existing inotify watcher watches the effective config file (and a symlinked target outside `/nix/store`), and the UI thread reparses and applies changed keys; font changes use a worker text-epoch barrier so the text system can be rebuilt without stopping workers.

**Tech Stack:** Zig 0.17.1, SDL3/SDL_GPU, inotify, Unix-socket IPC v2, bounded TOML config, Lua Neovim plugin.

**Spec:** User-approved scope in this session (2026-12-25), `AGENTS.md`, `docs/DESIGN.md` §8/§9 and ADR-095/096/097/098.

## Global Constraints

- Zig 0.17.1; never write std/build calls from memory; verify in local std source and record in `docs/zig-0.17.md`.
- Headless `--render-png` and `--first-frame-and-exit` skip config loading, generation, watching, and IPC (goldens stay hermetic).
- No new system dependency; no protocol version bump (use existing v2 `HELLO`/`QUIT`).
- Frame loop/input handling must allocate zero bytes; any config-reload allocation is an explicit, commented exception.
- Limits are explicit comptime constants in `src/limits.zig`; no unbounded growth.
- Update `docs/wiki/` with every user-facing behavior change; add an ADR; run Debug + ReleaseSmall, `zig build test`, `zig build golden` (expect 156/156, 0 updated), `zig build bench`, `zig build nvim-test`, `zig build size`.
- Commit/push/release/dotfiles only after explicit user go-ahead; mirror `sclash/md-reader.nvim` only after the plugin change is verified.

## Review Focus

- A config file reached through a symlink (`mkOutOfStoreSymlink` in dotfiles): editing the target must reload; replacing the symlink must reload and re-watch the new target.
- A config file deleted/recreated or replaced atomically while running: keep the last good config on missing/invalid/oversized reads, then apply the next valid file.
- A pre-state instance (v0.2.0, empty lock file) or an instance that ignores `QUIT`: replacement must not hang; escalate to SIGTERM after the grace timeout and fall back to handoff if still alive.
- A config edit arriving while parse/raster/image jobs are in flight: font reload must not unmap font bytes under a worker; defer until raster batches are idle and every worker acknowledged the text epoch.
- Two `mdr` launches racing stale replacement: exactly one becomes the instance; the loser hands off or exits without leaving a second socket owner.

---

### Task 0: Isolated worktree and clean baseline

**Files:** none (workspace setup).

- [ ] **Step 1: Confirm worktree consent and create it** (per `using-git-worktrees`; `.worktrees/` is already ignored).

```bash
git worktree add .worktrees/cr -b feat/config-reload-stale-instance
cd .worktrees/cr
```

- [ ] **Step 2: Verify baseline**

Run: `nix develop --command zig build test`
Expected: all test steps pass (99/99 steps at the time of planning).

- [ ] **Step 3: Commit** — no commit for setup.

---

### Task 1: Instance identity, lock-file state, and stale replacement

**Files:**
- Modify: `src/limits.zig` (add `ipc_state_bytes_max = 256`, `ipc_replace_timeout_ms = 2000`, `ipc_replace_term_ms = 500`)
- Modify: `src/platform/ipc_socket.zig` (lock contents read/write, peer pid, SIGTERM helper)
- Modify: `src/app/ipc.zig` (identity/fingerprint types, state encode/decode, `claim` stale logic, `Instance.writeState`)
- Modify: `src/main.zig` (load config before claim, build identity, pass config/fingerprint to `app.run`)
- Modify: `src/app/app.zig` (`Config` alias, public `loadConfig` returning fingerprint, `run` signature, Session fields, prompt `QUIT` exit)
- Test: tests in `src/app/ipc.zig`, `src/platform/ipc_socket.zig`, `src/main.zig`, `src/app/app.zig`

**Interfaces:**
- Consumes: existing `ipc.claim`, `ipc.Instance`, `ipc_frame` v2 `HELLO`/`QUIT`, `app.loadConfig`.
- Produces:
  - `ipc.ConfigFingerprint { kind: enum(u8){missing,unreadable,read}=.missing, len: u32=0, hash: u64=0 }` with `ofText(text) ConfigFingerprint` and `eql(a,b) bool`.
  - `ipc.Identity { version: []const u8, exe_inode: u64, exe_mtime_ns: i64, exe_size: u64, config_path: []const u8, config: ConfigFingerprint }` with `init(io, version, config_path, config) Identity`, `eql(a,b) bool`.
  - `ipc.StaleReason = enum { no_state, version, executable, config_path, config }`; `ipc.staleReason(stored: ?[]const u8, identity: *const Identity) ?StaleReason`.
  - `ipc.claim(io, paths, open, identity: *const Identity) ClaimError!Claim`; `ipc.claimWithTimeouts(io, paths, open, identity, timeouts: ClaimTimeouts) ClaimError!Claim` where `ClaimTimeouts { hand_off_ms: u32, replace_ms: u32, term_ms: u32, signal: bool }`.
  - `ipc.Instance.writeState(instance: *const Instance, identity: *const Identity) void`.
  - `app.Config = vim.config.Config`; `app.loadConfig(io, path, allow_generate, config) ipc.ConfigFingerprint`.
  - `app.run(io, gpa, start, options, config: *Config, config_fp: ipc.ConfigFingerprint) Error!void`; `Options.identity: ?*ipc.Identity = null`.
  - `platform.ipc_socket`: `Lock.replaceContents(lock, bytes) Error!void`, `readContents(path, buffer) ?[]const u8`, `peerPid(fd) Error!i32`, `signalTerm(pid) void`.

- [ ] **Step 1: Write failing identity/state tests in `src/app/ipc.zig`**

Test names and assertions:
- `test "Identity: encode/decode round-trips and staleReason names each difference"`: build an identity with version `"1.0"`, exe inode/mtime/size, config path `/tmp/c.toml`, fingerprint `.read` len 10 hash 42; encode into `[limits.ipc_state_bytes_max]u8`; decode via `staleReason` returns `null`; change each field in turn and assert `.version`, `.executable`, `.config_path`, `.config`; pass empty/truncated bytes and assert `.no_state`.
- `test "ConfigFingerprint: missing, unreadable and read compare by kind, length and hash"`: `ofText("a")` != `ofText("b")`; same bytes equal; `.missing` != `.read`.
- `test "claim: same identity hands off, stale identity replaces the instance"`: start first instance + `ipc.Server`; write state via claim; second `claim` with same identity returns `.handed_off` and server receives `OPEN`; with a changed config fingerprint, run `claim` in a thread while the test waits for the server's `.quit` request, then `server.stop()` and `first.instance.release()`; assert the thread returns `.instance` and the new lock file holds the new identity.
- `test "claim: legacy empty lock state is replaced"`: first instance with empty lock file (simulate old version by truncating lock file); stale claim sends `QUIT`; thread releases; new claim becomes `.instance`.
- `test "claim: stale instance ignoring QUIT falls back to handoff after the timeout"`: `claimWithTimeouts` with `replace_ms = 50`, `term_ms = 0`, `signal = false`; server receives `QUIT` and stays alive; new claim returns `.handed_off` and server receives the fallback `OPEN`.
- `test "signalTerm ends a child process"` in `src/platform/ipc_socket.zig`: spawn `sleep 30` (or `sh -c 'sleep 30'`), call `signalTerm(pid)`, wait for exit, assert it terminated.

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test -Dtest-filter=Identity -Dtest-filter=claim -Dtest-filter=signalTerm`
Expected: compile errors for missing types/functions.

- [ ] **Step 3: Implement platform lock helpers**

In `src/platform/ipc_socket.zig`:
- `Lock.replaceContents(lock, bytes)`: `ftruncate(fd, 0)`, `lseek(fd, 0, SEEK_SET)`, write all bytes with EINTR retry; return `error.Lock` on failure.
- `readContents(path, buffer)`: open `O_RDONLY|O_CLOEXEC|O_NOFOLLOW`, `statx` verify `uid == userId()` and `S_ISREG`, read up to `buffer.len` with EINTR retry; return `null` on any error or if more bytes remain (state is fixed-size and must fit).
- `peerPid(fd)`: same `SO_PEERCRED` struct as `peerUid`, return `credentials.pid`.
- `signalTerm(pid)`: `linux.kill(pid, SIG.TERM)` (verify exact constant in local std/linux source; record in `docs/zig-0.17.md`).

- [ ] **Step 4: Implement identity encoding and stale claim logic in `src/app/ipc.zig`**

- Encode fixed little-endian state: magic `"MDRS"` (4), format `1` (1), version length (1) + 64-byte version, exe inode/mtime/size (8 each), config path hash (8, `Wyhash` of path), config kind (1), config len (4), config hash (8); total ≤ `limits.ipc_state_bytes_max`.
- `Identity.init`: stat `/proc/self/exe` with `std.Io.Dir.cwd().statFile(io, "/proc/self/exe", .{})`; on error use zero exe fields; clamp mtime to i64.
- `claimWithTimeouts` loop:
  1. `Lock.acquire`; on success write encoded identity with `lock.replaceContents` (log warning on failure), bind listener, return `.instance`.
  2. Connect socket; verify `peerUid`; read lock contents with `readContents`; call `staleReason`.
  3. If no reason: existing `handOff(fd, open)` and `.handed_off`.
  4. If stale: log `replacing stale instance ({t})`; send `HELLO` + `QUIT` (generalize `handOff` to `sendFrames(fd, open, quit)`; buffer sized for both); close fd; poll `Lock.acquire` until `replace_ms`; if acquired, write state, bind, return `.instance`.
  5. On timeout: if `signal` and `term_ms > 0`, call `signalTerm(peer_pid)` and poll `Lock.acquire` for `term_ms`; if acquired return `.instance`.
  6. Still held: log warning and fall back to `handOff` on a fresh connection; if that fails return `error.InstanceUnreachable`.
- `Instance.writeState` encodes and calls `lock.replaceContents`; log warning on failure.
- `claim` wraps `claimWithTimeouts` with the limits defaults and `signal = true`.

- [ ] **Step 5: Move config loading before claim in `src/main.zig` and update `app.run`**

- In `main`: after `--write-config` and env setup, for `app.loadsConfig(options)` load config into `var config: app.Config = .{}` and `var config_fp: app.ipc.ConfigFingerprint = .{}`; set `options.theme_mode = app.startupThemeMode(options, &config)` when `!options.theme_given`.
- Build `var identity = app.ipc.Identity.init(init.io, build_options.version, options.config_path orelse "", config_fp); options.identity = &identity;`
- Pass `&identity` to `claimInstance`/`ipc.claim`; pass `&config, config_fp` to `app.run`.
- In `app.zig`: `pub const Config = vim.config.Config;`; `loadConfig` returns `ipc.ConfigFingerprint` (compute `Wyhash` of the bytes read; `.missing`/`.unreadable` kinds; generated file re-read and hashed); remove the config load and `startupThemeMode` block from `run`; `run` takes `config: *Config, config_fp: ipc.ConfigFingerprint`.
- Add Session fields `config: *vim.config.Config`, `config_path: ?[]const u8 = null`, `config_fp: ipc.ConfigFingerprint = .{}`, `theme_given: bool = false`, `identity: ?*ipc.Identity = null`, `instance: ?*const ipc.Instance = null`, `svg_font: ?[]const u8 = null`; change `Startup.config` and `Session.init`'s `config` parameter to `*vim.config.Config`; set `config`/`svg_font` in `Session.init`; set the rest in `run` after startup joins and before `startLive`.
- Fix prompt `QUIT`: in `runWindow`, check `if (session.quit_requested) return;` at the top of the loop and immediately after `if (woken) session.onWake();` (the current check before `onWake` leaves a QUIT waiting for another SDL event).
- Update existing `loadConfig` tests to `_ = loadConfig(...)` and assert returned fingerprints where useful.

- [ ] **Step 6: Run tests**

Run: `zig build test -Dtest-filter=Identity -Dtest-filter=claim -Dtest-filter=signalTerm -Dtest-filter=loadConfig`
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add src/limits.zig src/platform/ipc_socket.zig src/app/ipc.zig src/main.zig src/app/app.zig
git commit -m "feat: replace stale mdr instances using lock-file identity"
```

---

### Task 2: Live config reload (watcher, diff, non-font keys, page geometry)

**Files:**
- Modify: `src/limits.zig` (`config_watches_max = 2`, `watches_max` includes it)
- Modify: `src/app/watcher.zig` (`Kind.config`, config watch methods, dispatch, prune guard, tests)
- Modify: `src/app/document_view.zig` (page params in layout staleness and lane state)
- Modify: `src/app/frame_state.zig` (`pub fn setZoom`)
- Modify: `src/app/app.zig` (Session config fields, watcher setup, `reloadConfig`, `diffConfig`, `applyConfig`, `onConfigAction`, tests)

**Interfaces:**
- Consumes: Task 1 `ipc.ConfigFingerprint`, `ipc.Identity`, `ipc.Instance.writeState`; existing `Watcher`, `Session`, `DocumentView`, `FrameState`.
- Produces:
  - `watcher.Kind = enum(u8){document,image,config}`; `Watcher.watchConfig(path)`, `Watcher.unwatchConfig()`; contexts implement `onConfigAction(action: Action)`.
  - `app.ConfigDiff { theme_choice: bool, remote_images: ?bool, zoom: ?f32, wrap: ?bool, layout: bool, fonts: bool, keymap: bool }`; `diffConfig(old,new) ConfigDiff`; `sameFonts(a,b) bool`.
  - `app.readExistingConfig(io, path, config) ?ipc.ConfigFingerprint`; `Session.reloadConfig()`; `Session.applyConfig(old,new)`; `Session.refreshConfigWatch()`; `Session.onConfigAction(action)`.
  - `DocumentView.laid_page_params: layout.Page.Params = .{}` and `failed_page_params`; `LaneState` carries both; `ensureLayoutAt` treats a params change as stale.

- [ ] **Step 1: Write failing tests**

- `test "diffConfig reports only changed key groups"` in `src/app/app.zig`: start from two default configs; change each of `theme_choice`, `remote_images`, `zoom`, `wrap`, one layout field, one font family, one keymap entry; assert only the matching diff field is set; unchanged config returns all false/null.
- `test "sameFonts compares family lists by content"` in `src/app/app.zig`: two `FontsConfig` values with identical slices but different unused bytes compare true; changing one family compares false.
- `test "DocumentView: a page-params change lays out again at the same width and scale"` in `src/app/document_view.zig`: init a view from source; `ensureLayoutAt(..., .{})`; record serial/height; `ensureLayoutAt(..., custom_params)`; assert serial changed and height differs; call again with custom params and assert serial unchanged.
- `test "Watcher: a config file save reaches the UI as onConfigAction(.reload)"` in `src/app/watcher.zig`: start watcher, `watchConfig(config_path)`, write the file, drain with a context recording config actions; assert one `.reload`.
- `test "Watcher: a symlinked config target save reaches the UI"` in `src/app/watcher.zig`: create `config.toml` symlink to `target/config.toml` in another directory; watch both entries (as `refreshConfigWatch` does); write target; assert `.reload`.
- `test "reloadConfig applies changed keys and keeps runtime toggles"` in `src/app/app.zig`: initialize a `Session` with a temp config path and default config; write a config changing `zoom`, `wrap`, `remote_images`, `[keymap]`, `[layout]`, and a custom palette; call `reloadConfig`; assert `startup_zoom`, `startup_wrap`, `keymap.len`, `images.remote.isEnabled()`, `page_params`, and `palettes` changed; then write a config changing only `zoom` and assert unchanged runtime values for other keys are preserved.
- `test "reloadConfig keeps the last good config on a malformed or oversized file"` in `src/app/app.zig`: after a valid reload, write malformed TOML, call `reloadConfig`, assert config fields and `config_fp` unchanged; write >64 KiB, assert unchanged; write valid again, assert applied.
- `test "reloadConfig updates the instance state fingerprint"` in `src/app/app.zig`: with a fake `ipc.Identity` and no instance, assert `identity.config` equals the new fingerprint; with an instance, assert the lock file decodes to the new fingerprint (use `ipc.staleReason`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test -Dtest-filter=diffConfig -Dtest-filter=sameFonts -Dtest-filter=page-params -Dtest-filter=Watcher -Dtest-filter=reloadConfig`
Expected: compile errors for missing types/functions.

- [ ] **Step 3: Implement watcher config entries**

- `limits.zig`: `pub const config_watches_max: u32 = 2;` and `watches_max = docs_max * (1 + image_watches_per_doc_max) + config_watches_max;` update any comptime asserts.
- `watcher.zig`: add `Kind.config`; `WatchTable.Entry` gets `doc: DocId = 0` default; `prune` must skip `entry.kind == .config` for `.all`/`.images`; add `watchConfig(path)` (watch parent dir, add entry with `kind = .config`, `name_hash = nameHash(basename)`), `unwatchConfig()` (remove all `.config` entries and unwatch unused dirs); `drain` dispatches `.config => context.onConfigAction(action)`; update all test context structs with an `onConfigAction` stub/recorder.
- `app.zig`: `refreshConfigWatch` calls `watcher.unwatchConfig()`, then if `config_path` exists and is not under `/nix/store/`, watches the config path's parent/name; resolves `realPathFile`; if the resolved path differs and is not under `/nix/store/`, watches its parent/name too. Call it from `startLive` after `watcher.start` and after every reload.

- [ ] **Step 4: Implement config diff and reload**

- `readExistingConfig`: read up to `limits.config_bytes_max + 1`; missing/unreadable/oversized logs a warning and returns `null`; otherwise parse into a fresh `vim.config.Config` logging diagnostics exactly like `loadConfig`, and return `ConfigFingerprint.ofText(text)`.
- `reloadConfig`: if no `config_path`, return; call `readExistingConfig`; on `null` keep current config and refresh watch; if fingerprint equals `session.config_fp`, refresh watch and return; otherwise `applyConfig(session.config, &next)`, assign `session.config.* = next`, set `session.config_fp = fp`, update `session.identity.config = fp` and call `session.instance.writeState(session.identity)` when both exist; refresh watch.
- `applyConfig`:
  - Always copy `session.palettes = Palettes.init(&new.themePalettes())` and mark every open window `state.dirty = true`.
  - Always assign `session.keymap = new.keymap` (windows already point at `&session.keymap`).
  - If `diff.theme_choice` and `!session.theme_given`: compute `startupThemeMode(.{ .path = null, .theme_given = false }, new)`, set `session.mode`, and call `state.setMode(session.mode)` on every open window.
  - If `diff.remote_images` is non-null: `session.setRemoteImages(value)`.
  - If `diff.zoom` is non-null: `session.startup_zoom = value`; call `state.setZoom(value)` on every open window (make `FrameState.setZoom` public).
  - If `diff.wrap` is non-null: `session.startup_wrap = value`; for every open window set `state.wrap_code = value` and `state.dirty = true` when changed.
  - If `diff.layout`: set `session.page_params` from `new.layout`; page-params tracking in `DocumentView` makes every view re-layout on its next frame.
  - If `diff.fonts`: set `session.font_reload_pending = true` and `session.font_reload_phase = .wait_idle` (Task 3 completes the swap; Task 2 leaves the flag and tests diff only).
- `onConfigAction`: `.reload`, `.reload_all`, `.gone` call `reloadConfig`; `.ignore` does nothing.

- [ ] **Step 5: Implement page-params staleness in `DocumentView`**

- Add `laid_page_params: layout.Page.Params = .{}` and `failed_page_params: layout.Page.Params = .{}` to `DocumentView` and `LaneState`; copy in `laneState`/`loadLane`; set `laid_page_params = page_params` in `layoutAt`; set `failed_page_params = page_params` on failure; include `std.meta.eql(page_params, view.laid_page_params)` in `same` and `failed_page_params` in `failed`.
- Existing tests using default `.{}` params remain valid.

- [ ] **Step 6: Run tests**

Run: `zig build test -Dtest-filter=diffConfig -Dtest-filter=sameFonts -Dtest-filter=page-params -Dtest-filter=Watcher -Dtest-filter=reloadConfig`
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add src/limits.zig src/app/watcher.zig src/app/document_view.zig src/app/frame_state.zig src/app/app.zig
git commit -m "feat: live-reload config.toml in the running instance"
```

---

### Task 3: Live font reload with worker text-epoch barrier

**Files:**
- Modify: `src/text/glyph_jobs.zig` (`Rasterizer.resetFaces`)
- Modify: `src/app/workers.zig` (text epoch, reset ack, `rastersIdle`, `beginTextReset`, `textResetDone`)
- Modify: `src/app/document_view.zig` (`Generation.clearLayout`, `DocumentView.clearLayouts`)
- Modify: `src/app/app.zig` (`advanceFontReload`, `swapTextSystem`, suppress raster sends while pending, tests)

**Interfaces:**
- Consumes: Task 2 `ConfigDiff.fonts`, `Session.config`, `Session.svg_font`, `Session.font_reload_pending`.
- Produces:
  - `glyph_jobs.Rasterizer.resetFaces(rasterizer: *Rasterizer) void`.
  - `Workers.rastersIdle(workers: *const Workers) bool`; `Workers.beginTextReset(workers: *Workers) void`; `Workers.textResetDone(workers: *const Workers) bool`.
  - `Generation.clearLayout(generation: *Generation) void`; `DocumentView.clearLayouts(view: *DocumentView) void`.
  - `Session.advanceFontReload()`; `Session.swapTextSystem()`.

- [ ] **Step 1: Write failing tests**

- `test "Workers: beginTextReset is acknowledged by every worker"` in `src/app/workers.zig`: start workers with test options; call `beginTextReset`; poll `textResetDone` with short sleeps until true (bounded loop); assert true; stop workers.
- `test "clearLayouts drops every lane layout and keeps the IR"` in `src/app/document_view.zig`: init view from source; layout two lanes; call `clearLayouts`; assert `laid_width_px == 0`, every lane state `laid_width_px == 0`, `shown().filled`, and `shown().doc.blocks.len` unchanged; call `ensureLayout` again and assert it succeeds.
- `test "reloadConfig with changed fonts swaps the text system and re-lays out documents"` in `src/app/app.zig`: initialize a `Session` with a temp config; record `session.text.set.face(FontSet.primaryId(.body, .regular)).path`; write a config with `[fonts] body = ["Liberation Sans"]`; call `reloadConfig`; call `advanceFontReload`; assert `font_reload_pending == false`, the body face path changed, and doc 0's view `laid_width_px == 0` (layout invalidated).

- [ ] **Step 2: Run tests to verify they fail**

Run: `zig build test -Dtest-filter=beginTextReset -Dtest-filter=clearLayouts -Dtest-filter=changed-fonts`
Expected: compile errors for missing functions.

- [ ] **Step 3: Implement worker text epoch**

- `glyph_jobs.Rasterizer.resetFaces`: close every open `ft.Face`, set `faces = @splat(null)`, `failed = .empty`.
- `Workers`: add `text_epoch: std.atomic.Value(u32) align(std.atomic.cache_line)` and `text_epoch_seen: [limits.workers_max]std.atomic.Value(u32)`; initialize both to 0 in `start`.
- Worker `loop`: keep a local `raster_epoch`; before each pop in the inner loop, if `text_epoch.load(.acquire) != raster_epoch`, call `rasterizers[index].resetFaces()`, update `raster_epoch`, store `text_epoch_seen[index]`, and `waker.wake()`.
- `rastersIdle`: `workers.free_len == limits.raster_batches` (UI thread only).
- `beginTextReset`: increment `text_epoch` (skip 0), bump `posted`, `futexWake` all workers.
- `textResetDone`: all `text_epoch_seen[0..count]` equal `text_epoch`.

- [ ] **Step 4: Implement layout invalidation and font swap**

- `Generation.clearLayout`: iterate `made` lanes, `laneMut(lane).deinit()`, clear `made` and `sized`; keep `doc`, `source`, and source/IR/string arenas.
- `DocumentView.clearLayouts`: for both generations call `clearLayout` (it is a no-op when `made` is empty); reset `laid_width_px = 0`, `laid_scale = 0`, `laid_wrap_code = false`, `layout_error = null`, failed fields to 0, `lanes = @splat(.{})`, `layout_serial = 0`; keep `lane`.
- `Session.advanceFontReload` (called at the end of `onWake` after `acceptRasters`):
  - If `!font_reload_pending` return.
  - If `workers_running`: in `.wait_idle`, if `!workers.rastersIdle()` or any `scheduler.inFlight(doc)` for `0..limits.docs_max` return (a parse job may call `Generation.sizeLane` while `clearLayouts` runs); call `workers.beginTextReset()`, set phase `.wait_reset`; in `.wait_reset`, if `!workers.textResetDone()` return.
  - Call `swapTextSystem()`, set `font_reload_pending = false`, phase `.wait_idle`.
- `swapTextSystem`:
  - `session.text.deinit()`; build family slices from `session.config.fonts` with `familySlices`; `session.text.initWith(families) catch { log.err(...); session.text.initWith(.{}) catch { log.err(...); session.quit_requested = true; return; }; }`.
  - Re-register SVG font: `const face_path = session.svg_font orelse session.text.set.face(fonts.FontSet.primaryId(.body, .regular)).path; if (!image.svg.registerFont(face_path)) log.warn(...)`.
  - For every doc slot call `doc.content.clearLayouts()`; for every open window set `state.dirty = true`, `shortfall = .{}`, `catching_up = false`, `prefetch = .{}`.
- While `font_reload_pending`: in `sendMisses`, call `glyphs.endQueue(0)` and move queued count from `glyphs_waiting` to `glyphs_deferred`; in `prefetchAround`, return immediately.

- [ ] **Step 5: Run tests**

Run: `zig build test -Dtest-filter=beginTextReset -Dtest-filter=clearLayouts -Dtest-filter=changed-fonts`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add src/text/glyph_jobs.zig src/app/workers.zig src/app/document_view.zig src/app/app.zig
git commit -m "feat: reload font stacks live with a worker text-epoch barrier"
```

---

### Task 4: Neovim plugin stale-daemon check

**Files:**
- Modify: `editors/nvim/lua/mdr/init.lua`
- Modify: `tools/nvim_plugin_test.lua`, `tools/nvim_plugin_test.zig`
- Test: `zig build nvim-test`

**Interfaces:**
- Consumes: Task 1 stale replacement in `mdr --daemon`; existing plugin `connect`, `spawn_daemon`, `show`, `on_read`.
- Produces: plugin config `check_daemon_ms = 5000`; `maybe_check_daemon()`; expected `--daemon` check spawns in `nvim-test`.

- [ ] **Step 1: Update the plugin test to expect a check spawn**

- In `tools/nvim_plugin_test.lua`, make the marker script append its arguments to `spawned.log` instead of only touching `spawned`; keep `:MdrQuit` before any connection and assert no log exists after it; after `enter_markdown(path)` and `BufWritePost`, expect at least one `--daemon` invocation in the log.
- In `tools/nvim_plugin_test.zig`, replace the `spawned` existence failure with: no log before the first `MdrQuit`; log contains `--daemon` after the markdown flow; request sequence remains the 13 expected requests.

- [ ] **Step 2: Run test to verify it fails**

Run: `zig build nvim-test`
Expected: FAIL because the plugin never spawns the check.

- [ ] **Step 3: Implement the plugin check**

- Add `check_daemon_ms = 5000` to `config`; add `last_check_ns = 0`, `expect_reconnect_ns = 0` to `state`.
- `maybe_check_daemon()`: if `config.check_daemon_ms <= 0` or `not state.pipe` return; if `uv.hrtime() - state.last_check_ns < config.check_daemon_ms * 1e6` return; set `last_check_ns`; spawn `config.cmd` with `args = { "--daemon" }`, `detached = true`, `stdio = { nil, nil, nil }`; on success `handle:unref()` and set `state.expect_reconnect_ns = uv.hrtime()`; on failure ignore (do not notify; the existing connect path reports real failures).
- Call `maybe_check_daemon()` in `show()` after `send(open_frame(...))` succeeds and in the `BufWritePost` callback after `send_buffer`.
- In `on_read` error path: schedule `disconnect()`; if `uv.hrtime() - state.expect_reconnect_ns < 5e9`, schedule `connect()` so the replacement daemon is reconnected and the current buffer resent; otherwise keep existing behavior.
- In `quit_mdr()` set `state.expect_reconnect_ns = 0` so an explicit `:MdrQuit` never triggers the reconnect path; do not call `maybe_check_daemon()` from `quit_mdr()`.

- [ ] **Step 4: Run test**

Run: `zig build nvim-test`
Expected: PASS with 13 requests as expected and the check spawn recorded.

- [ ] **Step 5: Commit**

```bash
git add editors/nvim/lua/mdr/init.lua tools/nvim_plugin_test.lua tools/nvim_plugin_test.zig
git commit -m "feat(nvim): replace a stale mdr daemon after updates"
```

---

### Task 5: Documentation, ADR, and full verification

**Files:**
- Modify: `docs/DESIGN.md` (add ADR-099; update §8 single-instance and §9 config flow)
- Modify: `docs/wiki/Configuration.md`, `docs/wiki/Troubleshooting.md`, `docs/wiki/Architecture.md`, `docs/wiki/Live-Reload-and-Neovim.md`, `docs/wiki/Installation.md`
- Modify: `docs/ROADMAP.md` (Next up line), `AGENTS.md` (current status), `README.md` (if user-facing behavior/version references)
- Modify: `docs/zig-0.17.md` (new verified APIs: lock read/write syscalls, `statFile` fields, `createFileAtomic` permissions, `kill`/SIGTERM constant)
- Test: full verification commands

- [ ] **Step 1: Write ADR-099 and update docs**

- ADR-099: stale-instance replacement via lock-file identity + existing IPC v2 `QUIT` (with SIGTERM escalation), live config reload via watcher + diff/apply, font reload worker text-epoch barrier, Neovim daemon check; consequences: old tabs/windows close on replacement, `MDR_CONFIG` path changes need a new launch, invalid reload keeps last good config, headless still skips config.
- Update `Configuration.md`: remove “loaded once / no live reload”; document watched path (including symlink target outside `/nix/store`), live-applied keys, invalid reload policy, runtime `:set` preservation for unchanged keys, `MDR_CONFIG` path changes require next launch.
- Update `Troubleshooting.md`: replace “edit and restart” with live reload; add stale-instance replacement note (old windows close; pre-state instances may be terminated after timeout).
- Update `Architecture.md` config flow and single-instance sections; `Live-Reload-and-Neovim.md` daemon check; `Installation.md` if plugin/version notes change.
- Update `ROADMAP.md` Next up line and `AGENTS.md` status after verification.

- [ ] **Step 2: Run the full verification suite**

```bash
nix develop --command zig build
nix develop --command zig build -Doptimize=ReleaseSmall
nix develop --command zig build test
nix develop --command zig build golden
nix develop --command zig build bench
nix develop --command zig build nvim-test
nix develop --command zig build size
```

Expected: Debug and ReleaseSmall build; tests all pass; goldens 156/156 with 0 updated; bench within every budget; nvim-test passes with expected requests; size reported (soft 3 MB target; note any increase).

- [ ] **Step 3: Manual smoke test**

In a temp `XDG_RUNTIME_DIR` and `XDG_CONFIG_HOME`:
1. Start `mdr --daemon`; edit `config.toml` (zoom/theme/keymap/fonts); verify the running daemon applies changes without restart (logs/behavior).
2. Replace `config.toml` via symlink target edit; verify reload.
3. Start a second copy of the binary from a different path (or rebuild in place) and run `mdr file.md`; verify the old instance exits, the new one serves, and old windows close.
4. Run the Neovim plugin flow against a running daemon, replace the binary, enter a markdown buffer; verify the daemon is replaced and the buffer reconnects.

- [ ] **Step 4: Commit docs**

```bash
git add docs/ AGENTS.md README.md
git commit -m "docs: document live config reload and stale instance replacement"
```

---

### Task 6: Release and dotfiles (only after explicit user confirmation)

**Files:** `build.zig.zon`, `AGENTS.md`, `README.md`, `docs/ROADMAP.md`, `docs/wiki/Installation.md`, `~/dotfiles/nixos/programs/mdr.nix`, `~/dotfiles/neovimrc/lazy-lock.json` (if plugin mirror changed).

- [ ] **Step 1: Ask the user for explicit go-ahead** before merge/push/release/dotfiles edits.
- [ ] **Step 2: Bump version** to `0.3.0` in `build.zig.zon` and update version references; commit `chore: release v0.3.0`; tag `v0.3.0`; push `main` and tag; create GitHub release.
- [ ] **Step 3: Sync plugin mirror** `sclash/md-reader.nvim` with `editors/nvim/lua/mdr/init.lua`, commit and push; update `~/dotfiles/neovimrc/lazy-lock.json` if changed.
- [ ] **Step 4: Update `~/dotfiles/nixos/programs/mdr.nix`** with the new release rev and SRI hash; update `~/dotfiles/mdr/config.toml` only if schema changed (it did not); commit per `~/dotfiles/AGENTS.md`.
- [ ] **Step 5: Prompt the user to rebuild** with the `update` command; never run the rebuild.
