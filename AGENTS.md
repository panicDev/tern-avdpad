# Repository Guidelines

tern-avdpad is a Tern plugin (id `tern-avdpad`, v0.2.0) that manages Android virtual devices and streams the device screen into Tern for touch and keyboard input. Two halves in Luau plus one Rust sidecar: the **host** half owns all state, files and processes; the **window** half only shows UI and asks the host over `cx.hosts:send`; `native/` builds `tern-avdpad-bridge`, a gRPC → JPEG → WebSocket bridge.

## Project Overview

- Discover the Android SDK, list/create/wipe/delete AVDs, download system images — `lib/android.luau`.
- Stream the emulator screen through the emulator's gRPC controller (`native/proto/emulator_controller.proto`) into a local page inside a Tern browser block.
- One shared model per host VM feeds every open console block; a device started here keeps running across plugin reloads (launched detached).
- **Optional second engine, apksim** (`lib/apksim.luau`): an APK runs in a plain JVM and is served over HTTP, opening through the same browser block. It is a *peer* of the AVD path, not a replacement — both are usable at any time and nothing in the emulator path is gated on it.

## The apksim engine (optional)

`lib/apksim.luau` owns a detached `apksim serve` (the release's launcher, else the pinned image under Docker or Podman). Its own tab in the console is **Apps**; the AVD tabs are unchanged. It is strictly additive: no setting, no mode switch.

- Runtime order: `apksim` on PATH → `docker` → `podman`; none of the three means the Apps tab explains what is missing and offers no start.
- Container launch: `docker run -d --name tern-avdpad-apksim -v <token>:/token:ro -v <catalog>:/catalog.txt:ro -p 127.0.0.1::8080 ghcr.io/aglose/apksim:0.104.0 serve --port 8080 --bind 0.0.0.0 --token /token --apps /catalog.txt`; the host port comes from `docker port`. Binary launch: a `nohup … & echo $! > serve.pid` shell line with `--port 0 --bind 127.0.0.1`, and the port is read back from the `[serve] http://…:PORT/` line in the log.
- Ports are loopback-only and ephemeral; readiness is `/api/health` (no token), then `/api/status` with `Bearer <token>` for version, app ids and sessions.
- **The pinned image tag is the protocol contract** (`lib/apksim.luau:43`): the page's endpoints and the `/api/status` shape are that release's. Bumping it means re-reading that upstream `docs/serve.md` and re-running the gate.
- **Updating to a newer upstream release**: `scripts/apksim-update.py` lists the tags newer than the pin; `scripts/apksim-update.py bump <tag|latest> [--gate --apk PATH]` rewrites every literal that names it (`lib/apksim.luau:43`, the argv assertion and the `/api/status` fixtures in `tests/`, the launch line above) and optionally runs the gate. A bump is a deliberate change, never a routine dependency update — the evidence belongs in the commit that carries it:
  - Read the upstream delta between the two tags (`git diff vX vY -- docs/serve.md website/docs/serve.md`); a new registry tag alone says nothing about the contract.
  - Diff what the plugin consumes: the `apksim serve --help` flag sets of both images, and `/api/status` from both. For `0.100.0` → `0.101.0`: 43 flags on both sides, status identical but for the version string, page identical at 157736 bytes — the delta was runtime shadows only (CookieManager, IME, telephony, TrafficStats), so the gate was the whole check.
  - A delta that renames an endpoint, a `/api/status` field or a `serve` flag is a code change here first, then the gate.
  - Finish with `tests/run.py`, `sh scripts/check.sh` and `scripts/apksim-check.py --apk <app.apk>`, then restart the engine from the Apps tab so a running container is replaced.
- The token (32 chars, ≥16 or it is regenerated), the catalog (`<data>/apksim/catalog.txt`, one absolute path per line) and the log (`<data>/apksim/logs/serve.log`) live in Tern's plugin data dir — nothing is written inside the plugin directory.
- The catalog is read once at startup, so adding or removing an APK restarts a running server; with the server off, the change waits for the next start.
- The server is detached like an emulator and survives a reload: `apksim.adopt()` re-finds it from the `port` kept in kv after one health probe, so a reload never starts a second one.
- Apps are matched to the server's ids **by file name** (`attach_ids`): a row whose app the server has not listed is muted and cannot be opened.
- Maestro flows (`<data>/apksim/flows/*.yaml`) run against a catalog app by `apksim maestro APP FLOW` (upstream 0.104), binary runtime only — the stock container image has neither adb, a Maestro CLI nor grpcio. One flow at a time; each row's menu lists them as Run actions (`lib/apksim.luau` `M.flow`, `lib/ui.luau` `app_rows`).

**This tree is proprietary and all rights reserved (see `LICENSE`).** No inbound grant makes it redistributable, so never treat it as freely reusable code, and never copy it into another project.

## Architecture & Data Flow

```mermaid
flowchart LR
  subgraph host["host VM (host.luau)"]
    UI["lib/ui.luau\nblock tern-avdpad.console"]
    ST["lib/store.luau\nmodel S + poll"]
    BR["lib/bridge.luau\nsidecar client"]
    AN["lib/android.luau\nsdk/adb/avdmanager\n(+ lib/util.luau)"]
    AP["lib/apksim.luau\nruntime detect, token,\ncatalog, detached serve"]
  end
  WIN["window.luau + lib/window.luau\npalette, link route"] -->|"cx.hosts:send {op=list|open}"| ST
  ST --> UI
  ST --> AN
  ST --> BR
  ST --> AP
  AP -->|"docker run -d / nohup apksim serve\n(plugin data: token, catalog, log)"| APS[("apksim :port")]
  APS -->|"GET /?token=…&app=<id>"| PAGE
  AN -->|fs + tern.process| SDK[("SDK / AVD files\nemulator discovery ini")]
  BR -->|"stdin: attach/detach/shot_dir\nstdout: ready/screen/screenshot/log"| RS["tern-avdpad-bridge (Rust)"]
  RS -->|gRPC streamScreenshot| EMU[("emulator :port")]
  RS -->|"GET /{token}/screen/{id}\nWS /{token}/ws/{id}"| PAGE["browser block page"]
  PAGE -->|"touch/key/scroll/button"| RS
```

Runtime chain for a screen: `store` polls `android.running()` (pure file reads of `pid_*.ini` discovery files) → on `on` it starts the sidecar → `attach` line on stdin → bridge connects with `Bearer <grpc_token>` → RGB888 frames → JPEG → WS binary → canvas. Input returns as `PageMsg` → supervisor → gRPC `sendTouch`/`sendKey`.

Key invariants:

- **`-grpc 0 -grpc-use-token` is mandatory** on every emulator launch (`lib/android.luau:1484`, `:1491`). Without both flags the emulator writes no discovery file, `store` cannot learn the port/token, and the screen stays blank.
- **The window half never touches the filesystem or processes.** All host access goes through `cx.hosts:send`; unknown ops are answered with "Emulator plugin versions differ" (`lib/store.luau:745`).
- **Nothing may be written inside the plugin directory.** Tern watches a linked plugin directory recursively and reloads *all* plugins on any change; that is why the cargo target lives in `/tmp/tern-avdpad-cargo-target` (`.cargo/config.toml`) and `scripts/build.sh` builds a copy under the plugin-data dir.
- Emulators are launched detached and outlive a reload; `unload` stops only timers, jobs and the bridge (`lib/store.luau:603`).
- **apksim is detached too** (`docker run -d --name tern-avdpad-apksim`, or `nohup apksim serve`); a reload re-adopts it from the port kept in kv after a health probe (`lib/apksim.luau:331`). Its token, catalog and log live in Tern's plugin data dir, never in this tree.
- **The pinned image is the protocol contract** (`local IMAGE` in `lib/apksim.luau:43`): the page's endpoints and `/api/status` shape are that release's, so a new tag is a deliberate change, and `scripts/apksim-check.py` prints the constant it ran. `scripts/apksim-update.py` names the tags newer than the pin and moves every literal that carries it; it is the only place that rewrites them.
- The apksim catalog is read once by the server at startup: adding or removing an APK restarts it, which is why the console says so (`lib/store.luau:988`).

## Key Directories

| Path | Purpose |
|---|---|
| `host.luau` | Host half entry: `tern.block.define("console", ui.def)`, `store.serve()`, message + unload hooks |
| `window.luau` | Window half entry: `require("./lib/window").register()` |
| `lib/store.luau` | The model: `S`, polling, jobs, pending state, settings, bridge sync, apksim actions, window channel (1276 lines, the spine) |
| `lib/apksim.luau` | The optional engine: runtime detect, token/catalog/log paths, detached start/stop/restart, `/api/health` + `/api/status` reads, page URL (629 lines) |
| `lib/ui.luau` | The console block: node tree builders, keys, sheets/prompts, the Apps view, `BlockDef` (2137 lines) |
| `lib/android.luau` | SDK/Studio/Java detection, AVD CRUD, sdkmanager/avdmanager/adb/emulator drivers |
| `lib/bridge.luau` | Sidecar discovery, build, JSON-line protocol, token/port persistence, attach/detach |
| `lib/window.luau` | Palette commands (`screen`, `open`, `apksim`), device picker, screen-page link route |
| `lib/field.luau` | Single-line text editor (text + UTF-16 cursor) used by `input`/editor nodes |
| `lib/util.luau` | Paths, `tern.process.run` wrapper, INI/JSON, formatting |
| `lib/types.luau` | Shared `Device`/`Image`/`Profile`/`AvdSpec`/`Sdk` types; `return {}` |
| `native/src/` | Bridge crate: `main` → `cli`, `hub`, `server`; `hub` → `backend`/`android`/`geometry`/`shot`; `android` → `frame` |
| `native/assets/` | `page.html`/`page.css`/`page.js`, inlined with `include_str!` (`native/src/page.rs:5-7`) |
| `native/proto/` | Vendored Android `emulator_controller.proto`, compiled by `protox` (no `protoc` needed) |
| `tests/` | Luau suites plus `fake_tern.luau`, a 1087-line stand-in for the Tern runtime |
| `scripts/` | `build.sh` (build+install bridge), `check.sh` (all checks), `live-check.py` (real-emulator gate), `apksim-check.py` (real-apksim gate), `apksim-update.py` (the pin: newer tags and the bump) |
| `console.css` | The only plugin CSS: clips sideways overflow of `.sf-table` on the surface `plugin.tern-avdpad.console` |

## Development Commands

```sh
python3 tests/run.py                       # all Luau tests
python3 tests/run.py tests/test_ui.luau    # one suite
sh scripts/check.sh                        # tern types + luau-lsp + Luau tests + cargo fmt/clippy/test
sh scripts/build.sh [DATA_DIR]             # build & install the bridge (1-3 min)
luau-lsp analyze --platform=standard --flag:LuauSolverV2=false --definitions=@tern=tern.d.luau host.luau window.luau lib/*.luau tests/*.luau
tern plugin types .                        # regenerate ./tern.d.luau (gitignored)
tern plugin link /path/to/tern-avdpad         # use this tree in place; `install` copies it
python3 scripts/live-check.py --avd Pixel_8_API_35   # needs a running emulator + built bridge
python3 scripts/apksim-check.py --apk /tmp/app.apk   # needs Docker/Podman/apksim; exit 0 is a skip
python3 scripts/apksim-update.py                     # the apksim pin, and the tags newer than it
python3 scripts/apksim-update.py bump latest --gate --apk /tmp/app.apk   # move the pin, then the gate
```

`check.sh` exits **2** for a missing tool (`tern`, `luau-lsp`, `luau`, `cargo`, `rsync`) and **1** for a failed check. It copies the crate into `/tmp/tern-avdpad-cargo-target` before running cargo, because the local cargo fork ignores `target-dir` and would write `./target` inside the watched plugin directory.

## Code Conventions & Common Patterns

### Luau (`lib/`, `*.luau`)

- Every file starts with `--!strict`; `.luaurc` turns `lintErrors` and `typeErrors` into errors (`FunctionUnused` is off). Indentation is **tabs**.
- Module shape: `local M = {}` … `function M.name()` … `return M`; exported types via `export type X = {…}` at top level; type-only modules `return {}`.
- Requires are relative (`require("./util")`), listed at the top in dependency order.
- `tern` is a free global (not required); wrap its calls in `pcall` when they can raise.
- **Nothing in `lib/` calls `error()` or `assert` for user-facing failures.** Failures are strings: callbacks take `(err: string?)` (`lib/android.luau:1450`), `util.Result` carries `{status, stdout, stderr, timed_out}` (`lib/util.luau:248`), and Rust-side errors arrive as `Event::log` lines. `util.run` never raises — a program that cannot start reports `status = 127`.
- Async is **callbacks plus `tern.timer` ticks, not coroutines**: `util.run(argv, opts, cb)`, promise-like `:next(value, err, cx)` for host asks, `S.poll`/`schedule()` at `POLL_BUSY_MS = 1500` / `POLL_IDLE_MS = 4000` (`lib/store.luau:58-64`).
- Rendering: build nodes with `N = tern.ui.node` (`lib/ui.luau:24`); helpers `span`/`text`/`muted`/`btn`; every node gets a stable `key`. Blocks re-render through `store.subscribe(cx)` → `M.changed()` → one `tern.timer(0, flush_now)`.
- Block contract (`lib/ui.luau:2073-2128`): `font`, `features = {"edit"}`, `init(cx, args, saved)`, `view → {main, dock, layer}`, `title`, `key`, `event`, `save`. Persist only view state (`view`, `selected`, `image_filter`).
- Pending actions (`S.pending[id] = {state, since, act}`) hide the poll's lag so the list never flickers back.
- Naming: `camelCase` locals/fields, `PascalCase` types, `SCREAMING_SNAKE_CASE` constants, module state `S`, `snake_case` for persisted keys (`sdk_root`, `shot_dir`) and for the bridge/window wire fields (`grpc_port`, `bridge_error`).

### Rust (`native/`)

- Indentation is `cargo fmt` (4 spaces). `edition = "2021"`, release profile `lto = "thin"`, `codegen-units = 1`, `strip = true`.
- **No `anyhow`, no `thiserror`**: every fallible function returns `Result<T, String>` with a sentence a user can read; host-visible failures become `Event::log`, page-visible ones `Meta.error` / WS `notice`.
- `.cargo/config.toml` denies `unwrap_used`, `expect_used`, `panic`, `todo`, `unimplemented`, `indexing_slicing`, `string_slice`, `get_unwrap`, `mem_forget`, `large_stack_arrays`, `large_futures`, `exit`, `dbg_macro`. Write `let Some(x) = … else { return }`, `get(i).copied().unwrap_or(…)`, `checked_mul`, and recover poisoned locks; `large_futures` is why `serve` is `Box::pin`ned (`native/src/main.rs:35`). Test code is exempted via `clippy.toml` (`allow-*-in-tests`), and the generated proto module carries `#[allow(clippy::all, …)]`.
- Concurrency: `mpsc::unbounded` for commands/events/input, `watch` for meta and the latest frame, `broadcast(16)` for notices; loops are `tokio::select!`; `Run`/`AbortOnDrop` cancel work on drop; monotonic `gen` stamps discard stale backend events.
- One supervisor per attached device in `hub.rs`, stopped 10 s after its last viewer (`IDLE_STOP`), with backoff and resize restarts.
- Wire types live only in `protocol.rs` (`Op` from stdin, `Event` to stdout, `Meta`/`PageMsg` on the socket, all `serde(tag=…)`); `page.js` must keep matching them — see the `page_covers_the_protocol` test.

### Cross-cutting

- Commands: single imperative subject line, no conventional-commit prefix, no scope (`b27fd4c Use a single-character ellipsis in the connecting overlay`).
- Comments explain *why* (a Tern reload, an upstream cargo fork, a bytes-per-pixel check); they are present where a constraint is invisible from the code, and absent elsewhere.

## Important Files

| File | Why it matters |
|---|---|
| `plugin.toml` | Plugin id/version, `host`/`window` entry points, `styles`, the `console` block (`kind tern-avdpad.console`) |
| `host.luau`, `window.luau` | The two halves' registration; keep them thin |
| `lib/store.luau:82` | The model `S` — add state here, never in a block |
| `lib/store.luau:745` | `M.message` — the only host↔window entry |
| `lib/bridge.luau:371` | `M.start` — binary resolution, build fallback, protocol reader |
| `lib/ui.luau:2073` | The `BlockDef`; `lib/ui.luau:956` `LEGEND` is the per-view key legend |
| `lib/android.luau:1450` | `M.start` — the emulator command line and the gRPC flags |
| `lib/apksim.luau:368`, `:391` | `binary_argv` / `container_argv` — the two launch lines and their mounts |
| `lib/apksim.luau:474` | `M.start` — detached launch, port discovery, health wait, timeout |
| `lib/apksim.luau:331` | `M.adopt` — re-finds the server a previous VM started |
| `native/src/protocol.rs` | Every wire shape; change here and in `native/assets/page.js` together |
| `native/src/main.rs` | argv contract, port binding, protocol pumps, shutdown |
| `native/src/hub.rs`, `native/src/android.rs` | Per-device supervision and the gRPC backend |
| `.cargo/config.toml`, `clippy.toml`, `.luaurc` | The lint gates; do not weaken them |
| `tests/fake_tern.luau` | The fake runtime every test builds on (`F.new`, `env.process`, `env.advance`) |

## Runtime/Tooling Preferences

| Needs | Why |
|---|---|
| **Tern** on PATH | Plugin host; also `tern plugin types` for `tern.d.luau` |
| **`luau`** CLI | Runs the bundled tests (`brew install luau`) |
| **`luau-lsp`** | Strict type check + lint; definitions from `tern.d.luau` |
| **Python 3** | `tests/run.py`, `scripts/live-check.py` |
| **Rust toolchain + `rsync`** | Bridge build; `rsync` only inside `check.sh` |
| **Java 17+, Android SDK** | Only for creating AVDs at runtime; not for the build |

- No `protoc`: `native/build.rs` compiles the proto with `protox` and `tonic-prost-build`.
- `tern.d.luau` is generated by the installed Tern and gitignored; `check.sh` writes it only when the content actually changed, because any write in a linked plugin directory reloads every plugin.
- Do not set `RUSTFLAGS` or `CARGO_TARGET_DIR` in scripts expecting the repo config to win — env overrides `.cargo/config.toml`.
- Env vars the code honors: `TERN_PLUGIN_DATA`, `TERN_CONFIG_DIR`, `XDG_STATE_HOME`, `XDG_RUNTIME_DIR`, `CARGO_TARGET_DIR`, `ANDROID_HOME`, `ANDROID_SDK_ROOT`, `ANDROID_AVD_HOME`, `ANDROID_USER_HOME`, `ANDROID_PREFS_ROOT`, `ANDROID_SDK_HOME`.
- Bridge artifacts live in Tern's plugin data dir (`<data>/bin/tern-avdpad-bridge` + `.version`, `<data>/src/native`, `<data>/target`, `<data>/logs/<avd>.log`), never in this repo.

## Testing & QA

**Luau suites** (`tests/test_android.luau` 2037 lines, `tests/test_ui.luau` 500, `tests/test_window.luau` 248, `tests/test_apksim.luau` 377) run under the standalone `luau` CLI through `tests/run.py`. That runner is load-bearing: it bundles every module into **one chunk** so `require` shares a single `tern` upvalue, and injects `__fresh(env)` so each scenario starts with a clean module cache. A test therefore always begins with `harness.fresh(env)`.

Pattern:

```lua
local F = require("./fake_tern")
local harness = require("./harness")
local env = F.new({ env = { HOME = "/home/test", PATH = "/usr/bin:/bin", ANDROID_HOME = SDK } })
env.files[SDK .. "/emulator/emulator"] = "#!"          -- fake disk
env.process = function(argv, opts)                      -- fake shell
  return { status = 0, stdout = "1\n", stderr = "", timed_out = false }
end
harness.fresh(env)
local android = require("../lib/android")
-- assertions: local eq(a, b, msg?) + error(…), or assert(cond, msg)
print("test_android ok")
```

- Scenarios are plain `do -- <name> … end` blocks (38 in `test_android`, 7 in `test_ui`, 4 in `test_window`, 11 in `test_apksim`); there is no runner DSL and no clock library — `env.advance(ms)` fires due timers in order, `env.drain()` flushes queued callbacks, `env.cx(pane)` gives a block `cx`, and `env.calls`/`env.fetches`/`env.spawns` record process, HTTP and child-process activity.
- **Requires must be double-quoted relative paths** (`require("./fake_tern")`, `require("../lib/android")`): the bundler's regex matches only that form, and a single-quoted require silently breaks the bundle. Paths must stay inside the repo — `run.py` calls `relative_to(ROOT)` and crashes otherwise.
- UI tests assert on the rendered tree: `F.text(node)` joins `text/label/head/spans/meta` only, `F.walk(node, fn)` finds nodes, `F.check_keys(node)` catches duplicate or missing `p.key`s. Table cells and `ui.kv` item pairs are **not** in `F.text` — `test_ui` defines a local `cells_text()` over `row.cells` and `kv_text()` over `kv.items`; a table cell's button is `cells.act.button.act`, a plain span is the cell's array part (`cells.act[1].t`).
- Prefer structural assertions (node `kind`, `F.check_keys`, argv templates, recorded hooks) over rendered-string snapshots; there are no golden files. Text checks use plain `string.find(s, "…", 1, true)`.
- `tern.sha256` in the fake is an 8-round FNV producing 64 hex digits, deliberately *not* SHA-256 (`tests/fake_tern.luau:639`): never assert on a real digest in a Luau test.
- Each file ends with one `print(...)` (`"test_android ok"`, `"test_ui: ok"`, `"window ok"`) and exits non-zero on the first `error()`.
- Not directly covered: `lib/util.luau`, `lib/field.luau`, `lib/types.luau`, and the two 4-20 line entry files — they are exercised only through callers, so a change there needs a scenario in whichever suite reaches it.
- **Rust tests** are inline `#[cfg(test)] mod tests` in every module except `main.rs`/`build.rs`; `cargo test` runs them inside the `/tmp` mirror from `check.sh`. They cover serde round-trips, token comparison, origin policy, geometry/rotation math, JPEG headers, hub lifecycle and the page/protocol self-containment checks.
- `tests/run.py` takes no `-k`/name filter: pass the file path to narrow a run.
- **`scripts/live-check.py` is the AVD end-to-end gate**: it needs a running AVD started with `-grpc 0 -grpc-use-token`, spawns the bridge, attaches, and requires a real WS JPEG frame. Nothing in CI replaces it, so run it after changing capture, encoding or input path.
- **`scripts/apksim-check.py` is the apksim end-to-end gate**: it starts the pinned image the way the module does, then requires `/api/health` 200 without a token, `/api/status` with the token listing the APK and its id, `/api/status` 401 without it, and `/?token=…&app=<id>` as a 302 + cookie whose cookie renders the page. It prints the `IMAGE` constant it read from `lib/apksim.luau`, so a drift shows up here. Exit 0 is a pass **or** a skip (no runtime, no `.apk`); run it after changing the launch line, the port discovery or the status parsing.
- In `test_apksim`, a runtime probed once is cached: a scenario that installs `docker` mid-test must call `detect(true)` before starting, and `env.kv.apksim` is the raw store (set it directly to script an adopted port).
- Coverage expectation: new behavior lands with a scenario in the matching suite (device/command logic → `test_android`, the apksim module and its argv/port/token/catalog → `test_apksim`, block rendering/keys/state → `test_ui`, palette and link routing → `test_window`) plus Rust unit tests for pure logic. Add a live check only for capture/input path changes.
