# OpenCode Lifecycle — Script Control Center

## Scope

`OpenCode-Status`, `OpenCode-Start`, `OpenCode-Stop`, `OpenCode-Recover` manage **only** the OpenCode Server inside `fortis-repo-test` (loopback `127.0.0.1:4096`) and the Windows HTTPS proxy (`fortis-opencode-proxy.exe`, loopback `127.0.0.1:14096`).

- Does not manage Repo1/Repo2/Qwen/OpenCode connections as a group, does not start/stop/recreate Docker/containers, does not change OpenCode config/DB/state, Gateway, Grant Rotation, A6, or produce plaintext relay.
- Does not create a separate orchestrator, profile manager, Start All/Stop All, or sequential component runner. Existing Script Catalog **Профили** are the only grouping mechanism: the owner may include `OpenCode-Start` (and `OpenCode-Status` if desired) in an existing start profile together with Repo1/Repo2/Qwen entries. Stopping OpenCode is always the separate `OpenCode-Stop` operation, not generic Script Center/Profile Stop of `OpenCode-Start`.
- `OpenCode-Start`/`Recover` keep their visible window open only while supervising the HTTPS proxy process; Stop must be performed by `OpenCode-Stop`.

## Files

| File | Role |
| --- | --- |
| `OpenCode-Status.ps1` | hidden read-only entry (`Status`), never prompts/prints secrets |
| `OpenCode-Start.ps1` | window entry (`Start`), manual only, no autostart |
| `OpenCode-Stop.ps1` | window entry (`Stop`), separate graceful shutdown operation |
| `OpenCode-Recover.ps1` | window entry (`Recover`), diagnoses/repairs known states only |
| `OpenCode-Lifecycle.ps1` | PS5.1 core; Guard/Docker probes, instance metadata, actions, state matrix |
| `opencode-proxy/` | Go proxy source + per-instance stop protocol + fixed container Node helpers |
| `opencode-proxy/helpers/*.js` | fixed shell-free helpers: inspect `/proc`, authenticated HTTP probe, start Server, exact PID SIGTERM |
| `TEXT-IMPORT-OPENCODE-LIFECYCLE.txt` | manual catalog import: Status hidden; Start/Stop/Recover window |
| `opencode-lifecycle-tests.ps1` | isolated synthetic PS5.1/pwsh suite (no live Docker/Server/Proxy) |
| `test_opencode_lifecycle.py` | static contract/pin/no-secret/no-orchestrator tests |

## Lifecycle mutex and concurrent operations

A local mutex `Local\FortisOpenCode.Lifecycle` serializes only state transitions (`Start` transition, `Stop`, `Recover`, stale cleanup) and the final instance-metadata cleanup performed after `WaitForExit`. `Start`/`Recover` release it **before** `WaitForExit` of the foreground proxy supervisor. `Status` does not acquire the mutex and works while another transition holds it. Concurrent transitions fail closed with `OPENCODE_LIFECYCLE_BUSY`; no second component is launched.
Supervisor cleanup takes the mutex, re-reads `proxy-instance.json`, and removes files only if `instanceId` still matches its own exited instance; an old supervisor cannot delete newer instance metadata. State publication (`Write-OCPrivateTextFileAtomic`) uses an atomic same-directory replacement after checking the existing object's protection, never delete-then-move; failed ACL checks leave the old file untouched.

## Per-instance proxy stop protocol

- Launcher generates random 64-hex `instanceId`, derives private path `%LOCALAPPDATA%\Fortis\OpenCodeProxyPilot\lifecycle\proxy-<instanceId>.stop`, and writes protected metadata `lifecycle\proxy-instance.json` with `instanceId`, `protocolVersion`, proxy PID/start time, executable path/SHA-256, stop path, supervisor PID/start, container ID.
- `OpenCode-Stop`/`Recover` verify exact executable path, owner SID, session, PID, process start time and executable hash before writing a stop request JSON containing `schemaVersion`, exact `instanceId`, exact `pid`, `action=stop`. No network admin API is added.
- Go proxy validates startup stop path is absent, rejects symlink/non-regular/oversized/malformed files, and stops gracefully only when request JSON matches its own instance ID, its own PID, schema 1 and action `stop`. Stale/wrong/replayed files are ignored. Valid request is removed before existing graceful `Proxy.Shutdown`.
- PID reuse or metadata mismatch is a conflict; no stop signal is written. Valid stale metadata with no matching process/listener may be cleaned only inside the private `lifecycle` directory by Start/Recover; unrelated state/config/DPAPI/TLS are untouched.

## Legacy proxy one-time transition

Existing legacy `Start-FortisOpenCodeProxy.ps1` proxy has no metadata/new stop protocol. Lifecycle detects exact proxy process/listener without valid instance metadata as `LEGACY_PROXY_DETECTED`, never sends stop request, never authenticates to it, and never kills or modifies it.

Owner procedure (once):
1. `OpenCode-Status` shows `OPENCODE_LEGACY_PROXY_DETECTED=1` / next action.
2. In the already-running legacy proxy console window press **Ctrl+C** (its existing supported graceful shutdown); wait for `PROXY_STOPPED` and listener `127.0.0.1:14096` to disappear.
3. Run `OpenCode-Recover` while the OpenCode Server remains healthy: it verifies Server via authenticated direct probe and starts the new managed proxy without stopping Server, preserving existing TLS files and DPAPI Windows password. If Server is also absent, run `OpenCode-Start`.
No automatic kill/runtime change occurs in step 1–2.

## Password and state preservation

- **OpenCode Server password:** interactive owner input only (`Read-Host -AsSecureString`), never persisted to disk, never placed in command line/logs, passed only over stdin to fixed container helpers or Go config stdin. No DPAPI/plaintext OpenCode password store is added.
- **Windows Basic password:** existing CurrentUser DPAPI file `%LOCALAPPDATA%\Fortis\OpenCodeProxyPilot\windows-auth.dpapi` (entropy `FortisOpenCodeProxyPilot.v1`) is validated and reused across normal Start/Recover; a new secret is generated/sealed only when file is absent. Invalid/ACL/reparse failure is fail-closed; file is never overwritten/deleted automatically.
- TLS CA/server/key, OpenCode config/DB/XDG state, and other user files are preserved. Existing private directories/files are verified against expected owner/SYSTEM protected ACL and fail closed if drifted; ACLs are applied only when creating new objects (missing state subdirectories, newly created TLS/DPAPI/metadata/temp files). Existing DPAPI/TLS files are never re-ACLed or rewritten by normal Start/Recover. No automatic CA trust store import/removal.
- `Status` never starts an OpenCode Server or CLI (`opencode api`/`service`); only fixed verified HTTP endpoints are used.

## Server launch environment and P0 stability fix

`opencode-proxy/helpers/start.js` starts the OpenCode Server with a fixed environment so native helper/cache files stay on the persistent workspace volume instead of noexec tmpfs (`/home/node`, `/tmp`):

- `HOME=/home/node`
- `XDG_CONFIG_HOME=/workspace/repo/.fortis-opencode/config`
- `XDG_DATA_HOME=/workspace/repo/.fortis-opencode/data`
- `XDG_STATE_HOME=/workspace/repo/.fortis-opencode/state`
- `XDG_CACHE_HOME=/workspace/repo/.fortis-opencode/cache`
- `TMPDIR=/workspace/repo/.fortis-opencode/tmp`
- `npm_config_cache=/workspace/repo/.fortis-opencode/npm-cache`
- `OPENCODE_PASSWORD` is passed only over stdin to the helper and then into the spawned server environment; it is never written to output, logs, state files or command lines.

Before spawning, the helper `lstat`-checks each fixed XDG/cache/tmp/npm target directory: missing directories are created with mode `0700`; existing owned directories with group/other permissions are tightened to `0700`; a symlink, non-directory, wrong owner or chmod/create failure fails closed with `ENV_DIR_INVALID` and no Server is spawned. Config/data/state are not moved. The fix does not add `exec` to `/home/node` or `/tmp`; noexec tmpfs is preserved, and the cache/helper paths live under the workspace volume so they persist across container restart and cutover. `Start reports checked health` from the readiness probe (`SERVER_VERSION`, `AUTH_WINDOWS`, `AUTH_UPSTREAM`, active counts) instead of printing `UNKNOWN` for a fresh start; use read-only `OpenCode-Status` for later checks.

Owner-run post-restart verification (read-only, never print the password):
1. Run `OpenCode-Status` while idle/healthy; require `RUNNING_HEALTHY`, real `SERVER_VERSION`, `PROXY_CONTAINER_PIN=MATCH`, sane `RELAY_PROCESSES`/`SERVER_CHILDREN`.
2. Verify only the three new keys in the server's `/proc/<pid>/environ` (`XDG_CACHE_HOME`, `TMPDIR`, `npm_config_cache`); do not dump the whole environ or `OPENCODE_PASSWORD`.
3. Check server logs for absence of new `opencode-pty EACCES` and that pty commands use the pty daemon; verify watcher backend (`inotify` if available; if not, record as a separate OpenCode limitation and verify file-change/UI updates).
4. If the watcher/pty check fails, preserve logs/evidence and roll back to the previous reviewed lifecycle/helper files; do not relax noexec or restart Docker.

## Expected `opencode-pty` daemon and Stop race hardening

`inspect.js` recognizes the expected OpenCode PTY daemon only when all strict checks pass: uid/euid `1000`, cwd `/workspace/repo`, direct child of an exact OpenCode Server, exe matching `/workspace/repo/.fortis-opencode/cache/opencode/bin/opencode-pty/<safe-version>/opencode-pty`, exact argv `[exe, daemon, --runtime-dir, /workspace/repo/.fortis-opencode/state/opencode/pty, --name, <uuid>]`, and the fixed launch environment (`HOME`, XDG config/data/state/cache, `TMPDIR`, `npm_config_cache`, plus `OPENCODE_PASSWORD` presence; no secret is read/output). Only that exact daemon is excluded from `extraOpenCode` and from blocking `descendants`; its child process tree is still traversed so active shell/background children remain detected and block `Stop`/replacement with `SERVER_CHILDREN`. Mismatched, orphaned, extra `opencode-pty`-like or other `.fortis-opencode` processes (including `serve --service` servers) remain fail-closed `extraOpenCode` conflicts.

Proxy-process inspection and proxy wait polls treat a process that disappeared between the CIM query and `InvokeMethod('GetOwnerSid')`/`Process.GetProcessById`/start-time access as normal disappearance (skip the vanished row), while genuine CIM, access, ownership or observation failures fail closed as `OPENCODE_PROCESS_INSPECTION_FAILED`. Raw `.NET`/CIM exceptions in the inspection/poll path are mapped to that coded failure, so `Stop` never emits `OPENCODE_UNEXPECTED_ERROR` for the proxy-exit race and never weakens the idle/active-work gate or force-kills.

## Operational prevention for restart/update flows

- Before any `OpenCode-Stop`, `OpenCode-Start`, `OpenCode-Recover` or container cutover, explicitly pause `inbox-wait`/background shells in **all** OpenCode chats and verify `/api/shell` empty/no active sessions. OpenCode may auto-resume/re-arm watchers when a background shell exits, so pause per chat and verify; re-arm only needed watchers after successful `Start`. Do not auto-kill active work or suppress active-shell gating.
- `OpenCode-Recover` on a healthy Server+Proxy returns `RUNNING_HEALTHY` and does not restart them; to apply source/env updates use idle `Stop` -> `Start`.
- Direct `OpenCode-Start.ps1` from PowerShell requires pinned `-GoExecutable`/`-GoExecutableSha256`; use the Script Center catalog entry (which carries the pins) or pass explicit pinned args; `OPENCODE_GO_EXECUTABLE_REQUIRED` is expected otherwise.
- Unmanaged `opencode serve --service`/extra servers cause fail-closed conflict; never start OpenCode CLI servers from agent shells. If a conflict occurs, identify the exact PID/cmdline read-only and clean only that process owner-run.
- Stale `config/opencode/service.json` plaintext credential: owner-run review/rotate/clean via reviewed safe path; never output the secret or blind auto-delete.

## Incident, proxy and multi-tab diagnostics (read-only first)

- On action failure, `Write-OCErrorResult` keeps `OPENCODE_ERROR=<code>` and exit behavior unchanged and adds `OPENCODE_ERROR_DETAIL=<message>` only when the outer exception message exactly matches `^OPENCODE_[A-Z0-9_]+(?:=[A-Za-z0-9._/-]+)?$` and contains `=` (for example `OPENCODE_REPARSE_POINT_FORBIDDEN=proxy-stop-request`); raw .NET messages, spaces, backslashes, newlines and unmatched/secret-like text are never printed.

1. Run clean `OpenCode-Status` (not `OpenCode-Start`) and record its output/screenshot, including `HEALTH`, `HEALTH_ERROR`, `PROXY_CONTAINER_PIN`, `SUPERVISOR`, `RELAY_PROCESSES`, `SERVER_CHILDREN`, active counts and whether `PROXY_UPSTREAM_ERROR` appears in the proxy console around the reported timestamp; the proxy error line deliberately contains no headers, credentials, paths or query strings.
2. Correlate proxy error timestamps with the container OpenCode server log tail (`/api/event`, `/api/info` times) and lightweight cgroup/proc metrics. Do not run heavy `find`/`du` scans across the ~42 GB workspace and do not restart Docker.
3. For multi-tab issues, compare 1/2/3+ tabs: refresh only the affected tab or open a new tab to determine whether the server is healthy and only SSE/proxy state is stale; capture active connection/relay counts and logs before any mutation.
4. If proxy/server is unhealthy or stale and no active work exists, use the official idle-gated `OpenCode-Recover` (or supported Stop/Start flow); if active work/session exists, wait or let the owner explicitly stop own work. No force bypass, no auto-restart loop, no automatic kill of active OpenCode work.
5. Preserve evidence before any mutation. Owner-approved 2026-12-30: proxy generation uses 16/16 connection/child limits (`maxClientConnections=16`, `maxChildProcesses=16`; hard max 32 unchanged) instead of 8/8; no saturation proof is claimed for this owner-directed increase. Owner-run UC-SCC-002 source update + idle Stop/Start is required to apply it and confirm `PROXY_READY ... maxClientConnections=16 maxChildProcesses=16`. HTTP/1.1-only TLS, 15 s response-header timeout and HTTP/2 disabled remain unchanged; monitor relay memory/threads and confirm no child growth after closing tabs, and do not raise further without measurements/evidence.

## Container cutover, incident runbook and gentle pre-stop handoff

- After a new container starts, the old Windows OpenCode proxy pin is stale. The owner runs the official `OpenCode-Start`/`OpenCode-Recover` flow (new pin/proxy; Server starts via the fixed `start.js` environment), then verifies clean `OpenCode-Status` with real version/active counts and the new container ID, proxy supervisor/pin, pty/watcher logs; browser tabs reload/reconnect as expected. No manual config/pin edits and no Docker restart.
- Before any container stop that interrupts OpenCode, the last chat message must contain the complete self-contained owner-run sequence (commands, exact IDs/hashes/markers, Guard/Qwen/OpenCode/rollback paths, expected markers and stop conditions) so the owner is not left without instructions when the in-container chat is unavailable. The owner must copy/save that block outside the container and confirm `HANDOFF_SAVED=YES` before the stop effect.
- Gentle process checks: do not gate cutover/OpenCode/Guard steps on Script Center stopping every Fortis Repo/Qwen/OpenCode/DC process or on zero active-client/idle proofs. The owner is responsible for closing Fortis Repo/Qwen/agent work as practical; container stop terminates in-container leftovers and a fresh container starts clean. Keep security/identity/Guard/pin checks strict; do not add process-absence gates or auto-kill Windows-side leftovers. OpenCode proxy/server restart remains owner-run via the official lifecycle when idle or per owner decision; no Docker restart loop.

## Endpoint and active-work verification

`Status`/`Stop`/`Start` use fixed HTTPS loopback proxy endpoints (`https://127.0.0.1:14096`) after verifying exact proxy process/listener/TLS CA and CurrentUser trust:

- unauthenticated `/api/info` must return proxy `401` Basic challenge with expected realm; secret is never sent to an unverified listener;
- authenticated `/api/info` must return HTTP 200 JSON object with supported exact OpenCode contract version `2.5.1` and exact `pid` matching the verified container Server process; arbitrary semver strings (for example `99.99.99`) are rejected with `OPENCODE_SERVER_VERSION_UNSUPPORTED`;
- direct container probe independently sends an **unauthenticated** `/api/info` request first and requires `401` with OpenCode `UnauthorizedError` JSON before using the OpenCode password; an auth-bypass `200`/non-401/HTML response fails closed (`OPENCODE_SERVER_UNAUTHENTICATED_CHECK_FAILED`); this check is independent of the Windows proxy Basic auth;
- HTML `200`/SPA fallback, invalid JSON, wrong PID/version, upstream 401 vs proxy 401 and 502 are distinct failures, never PASS;
- active summaries use `/api/session/active` (`data` map), `/api/shell` (`data` array of running commands), `/api/permission/request` and `/api/form` (`data` arrays); each shape is strictly validated. Missing or damaged inspect diagnostics, including `descendants`, `listeners`, `relayProcesses`, `exactServers` fields, are reported as `OPENCODE_CONTAINER_INSPECT_INVALID`/UNKNOWN, never silently converted to empty arrays.
- `inspect.js` distinguishes confirmed absence, normal process disappearance (`ENOENT`/`ESRCH` during `/proc` enumeration or reads) and unreliable observation. A missing `/proc` file is not treated as proof of PID exit by itself: disappearance is confirmed by a bounded repeated check; if the PID remains observable but an applicable observation is unavailable, the helper fails closed. Any `EACCES`/other read failure on applicable `/proc` process data or `/proc/net/tcp*`, an empty/damaged TCP header, or a truncated/malformed listener row fails closed with `ok:false`/`OPENCODE_CONTAINER_INSPECT_INVALID` instead of returning empty inventories. It uses only the existing fixed `/proc` reads under the verified container user; no elevated privileges, extra secret reads or broader process audit are added.

`Stop`:
1. Prompts for OpenCode password once when Server is present and checks authenticated direct container probe (`/api/info`, `/api/session/active`, `/api/shell`, `/api/permission/request`, `/api/form`) plus exact Server descendants. Active/unknown/API-unavailable refuses before any mutation.
2. Gracefully signals exact verified proxy instance via per-instance stop request and waits (no force kill on timeout).
3. **After proxy listener is closed**, refreshes exact Server PID/start ticks and repeats authenticated direct probe. If API is unavailable, auth fails, shape is invalid, active work appears, or identity changed, Server is left running and operation reports fail-closed partial state. Only after proven idle sends SIGTERM to exact Server PID/start ticks via fixed helper.
4. Final confirmation before returning `STOPPED_CLEAN`: no Server (a different PID is `OPENCODE_STOP_SERVER_REPLACED`, not success), no Proxy process/listener/metadata, no matching listeners and no remaining fixed relay processes (`OPENCODE_STOP_RELAY_PROCESSES_REMAIN` after bounded wait). No SIGKILL.

Known limits: `/api/session/active` reports only agent runs inside the current Server process; detached/reparented processes, PTY/persistent-terminal, experimental automation/video jobs and queued UI state may not be fully covered. Exact Server children are checked, unexpected OpenCode processes/listeners are conflicts, but fully detached processes cannot be proven absent; owner must not start new OpenCode tasks while Stop runs (small post-recheck→SIGTERM race remains, minimized by direct recheck after proxy closure).

Orphan fixed relay processes (relay detected while Server is absent) are never treated as `STOPPED_CLEAN` and are never force-terminated. `Status` reports `PARTIAL_ORPHAN_RELAY` (exit 2) with the verified `RELAY_PROCESSES` count (`UNKNOWN` when process diagnostics were not observed). `Start` refuses with `OPENCODE_START_RELAY_PROCESSES_REMAIN` before prompting/starting anything and re-checks the actual Server/Proxy/orphan-relay/diagnostics state after the interactive password prompt before invoking Server start; `Recover` refuses with `PARTIAL_ORPHAN_RELAY` (exit 2) without stopping an existing managed Proxy or starting Server, and after gracefully stopping an absent-Server managed Proxy it re-applies the same orphan-relay/diagnostics criterion before starting Server; `Stop` fails with `OPENCODE_STOP_RELAY_PROCESSES_REMAIN` after bounded wait without killing relays. Unreliable inspect diagnostics fail all transitions closed with `OPENCODE_CONTAINER_INSPECT_INVALID`.

## Recover behavior

- Healthy Server + healthy Proxy: returns `RUNNING_HEALTHY` as a no-op and does not restart Server/Proxy; to apply source/env updates use idle `OpenCode-Stop` then `OpenCode-Start`.
- Healthy Server + absent Proxy: verifies Server via authenticated direct probe, starts missing Proxy only, keeps Server/PIDs/active work untouched; no Proxy stop and no replacement confirmation are required.
- Absent Server + exact managed Proxy: requires owner confirmation (`OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED` if declined), gracefully stops exact Proxy, starts Server, waits authenticated ready, starts new Proxy; preserves config/DPAPI/TLS.
- Stale container pin or unhealthy exact managed Proxy (including no-listener) with healthy Server: prompts for OpenCode password, verifies Server identity/health, requires idle active check (`/api/session/active`, `/api/shell`, `/api/permission/request`, `/api/form`, zero Server descendants) and explicit owner confirmation (`YES`) **before** stopping the old Proxy; re-checks idle/identity immediately before replacement. Active work or unknown API blocks replacement (`OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK` / `OPENCODE_RECOVER_PROXY_REPLACE_UNKNOWN`) without touching the old Proxy or Server.
- Supervisor absent with healthy Proxy: reports `PARTIAL_RUNNING_SUPERVISOR_ABSENT` diagnostics without forced stop; Stop still works.
- Duplicate/unknown listeners/processes, legacy/unmanaged proxy, PID-reuse metadata mismatch, invalid metadata, active/unknown server state: fail closed diagnostics only; no forced termination.
- Container stopped (Guard `-AllowStopped` policy verified): Recover requires owner confirmation before stopping an exact managed Proxy to known stopped state; lifecycle never starts container.
- Valid stale lifecycle metadata without process/listener may be removed only inside private lifecycle dir after ACL/reparse/schema verification; config/DPAPI/TLS/secrets/DB remain.

## Registration and profiles

Import `TEXT-IMPORT-OPENCODE-LIFECYCLE.txt` manually in Script Catalog (`Импорт из текста` → `Проверить` → `Импортировать`). It registers exactly four entries and does not run anything:

- `OpenCode-Status` — hidden
- `OpenCode-Start` — window
- `OpenCode-Stop` — window
- `OpenCode-Recover` — window

For Start/Recover, owner must add the explicitly pinned trusted Go path and SHA-256 via the catalog entry `Изменить` arguments, e.g. `-GoExecutable "C:\path\to\go.exe" -GoExecutableSha256 "<64-hex>"` (the existing proxy pilot already requires this pin; no path is hardcoded or committed). Status/Stop need no Go arguments.

Existing Script Catalog **Профили** can group `OpenCode-Start` with other start entries selected by owner (Repo1/Repo2/Qwen etc.). Do not rely on profile/generic Stop for OpenCode: use `OpenCode-Stop` separately, then profile Stop for other entries if desired. This repository adds no orchestrator/profile manager/Start All/Stop All.

## Verification (source/synthetic; Windows live acceptance is separate)

- Go proxy unit tests (includes instance-bound stop protocol, wrong/stale signals, graceful shutdown, TLS/auth/no-secret checks):
  `cd opencode-proxy && go test -count=1 ./...`
- PS5.1 synthetic lifecycle suite (no Docker/container/Server/Proxy touched):
  `powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\opencode-lifecycle-tests.ps1`
  or `pwsh -NoLogo -NoProfile -File ./opencode-lifecycle-tests.ps1`
- Static contract tests:
  `python3 -B test_opencode_lifecycle.py`
- PS5.1 parser check (Windows PowerShell 5.1):
  `[System.Management.Automation.Language.Parser]::ParseFile(...)` for core and four wrappers; no PS7-only syntax.

Synthetic coverage includes clean Start/Status/Stop, repeated Start/Stop, concurrent busy and mutex release before WaitForExit, supervisor interruption, legacy detection/manual transition, per-instance stop-bound request and stale metadata/PID reuse, serialized cleanup with instanceId re-check, atomic state publication and ACL-failure preservation, existing directory/DPAPI/TLS ACL drift fail-closed without in-place repair, missing Proxy recovery with healthy Server (no confirmation, no Server stop), active recheck before/after Proxy close, malformed diagnostics/descendants/listener fields treated as UNKNOWN, Server replacement and remaining relay failure confirmation, negative unauthenticated direct probe and unsupported-version rejection, listener CIM empty-vs-error behavior, Recover active-work/confirmation gate before unhealthy Proxy replacement, API auth/HTML/JSON/PID/shape failures, orphan relay/duplicate/conflict refusal, proxy/server timeouts without SIGKILL, container-stopped policy-verified handling, secret canaries and data/DPAPI/TLS preservation, no container/Docker/Gateway/Repo1/Repo2/Qwen mutations, vanished CIM row/proxy exit during poll skip and raw .NET/CIM failure coded `OPENCODE_PROCESS_INSPECTION_FAILED`. Python tests also run the real `inspect.js` via Node VM with mocked `fs` for confirmed empty inventory, `ENOENT`/`ESRCH` PID disappearance and `EACCES`/read-failure fail-closed behavior, expected `opencode-pty` daemon allowlist with active shell descendant detection and mismatch/orphan conflict coverage, plus PowerShell orphan-relay consistency across Status/Start/Recover/Stop. Windows live acceptance, PS5.1 CIM/Get-CimInstance behavior, TLS trust store, DPAPI/ACL and Script Center registration remain owner-controlled separate steps.
