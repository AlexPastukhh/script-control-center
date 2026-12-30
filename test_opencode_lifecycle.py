"""Static Linux-only contracts for OpenCode Lifecycle Script Catalog entries.

Never executes Windows PowerShell, Docker, OpenCode, Proxy, or a live endpoint.
"""
from pathlib import Path
import copy
import hashlib
import json
import os
import re
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parent
CORE = ROOT / "OpenCode-Lifecycle.ps1"
PROXY = ROOT / "opencode-proxy"
HELPERS = PROXY / "helpers"
NODE = shutil.which("node")

INSPECT_VM_HARNESS = r'''
const realFs = require('fs');
const vm = require('vm');
const scenario = JSON.parse(realFs.readFileSync(0, 'utf8'));
const source = realFs.readFileSync(process.env.INSPECT_HELPER, 'utf8');
function makeError(code) {
  const error = new Error(code);
  error.code = code;
  return error;
}
const gonePrefixes = (scenario.gonePrefixes || []).slice();
const goneCode = scenario.goneErrorCode || 'ENOENT';
const errorSequences = scenario.errorSequences || {};
let output = '';
function makeReader(map, errors) {
  return function(path) {
    for (const prefix of gonePrefixes) {
      if (path.startsWith(prefix)) throw makeError(goneCode);
    }
    const sequence = errorSequences[path];
    if (Array.isArray(sequence) && sequence.length) {
      const code = sequence.shift();
      if (code) throw makeError(code);
    }
    if (Object.prototype.hasOwnProperty.call(errors, path)) throw makeError(errors[path]);
    if (Object.prototype.hasOwnProperty.call(map, path)) {
      const value = map[path];
      if (typeof value === 'string' && scenario.disappearAfter === path) {
        gonePrefixes.push(scenario.disappearPrefix || ('/proc/' + scenario.disappearPid + '/'));
      }
      return value;
    }
    throw makeError('ENOENT');
  };
}
const mockFs = {
  readFileSync: makeReader(scenario.files || {}, scenario.fileErrors || {}),
  readlinkSync: makeReader(scenario.links || {}, scenario.linkErrors || {}),
  readdirSync: makeReader(scenario.dirs || {}, scenario.dirErrors || {}),
  writeSync: function(fd, data) {
    if (fd !== 1) throw new Error('unexpected fd');
    output += String(data);
    return String(data).length;
  }
};
const sandbox = {
  require: function(name) {
    if (name === 'fs') return mockFs;
    if (name === 'crypto') return require('crypto');
    throw new Error('unexpected require ' + name);
  },
  Buffer: Buffer,
  process: { exit: function() {} },
  console: console
};
vm.runInNewContext(source, sandbox, { filename: 'inspect.js' });
process.stdout.write(output);
'''

START_VM_HARNESS = r'''
const realFs = require('fs');
const vm = require('vm');
const scenario = JSON.parse(realFs.readFileSync(0, 'utf8'));
const source = realFs.readFileSync(process.env.START_HELPER, 'utf8');
let output = '';
const dirs = scenario.dirs || {};
const calls = { lstat: [], mkdir: [], chmod: [], spawn: [] };
function makeError(code) { const e = new Error(code); e.code = code; return e; }
function entryFor(path) {
  if (Object.prototype.hasOwnProperty.call(dirs, path)) return dirs[path];
  throw makeError('ENOENT');
}
const mockFs = {
  readFileSync: function(fd) {
    if (fd === 0) return scenario.input;
    throw new Error('unexpected read path');
  },
  writeSync: function(fd, data) {
    if (fd !== 1) throw new Error('unexpected fd');
    output += String(data);
    return String(data).length;
  },
  lstatSync: function(path) {
    calls.lstat.push(path);
    const entry = entryFor(path);
    if (entry.error) throw makeError(entry.error);
    return {
      uid: entry.uid,
      mode: entry.mode,
      isSymbolicLink: function() { return entry.isSymlink === true; },
      isDirectory: function() { return entry.isFile !== true && entry.isSymlink !== true; }
    };
  },
  mkdirSync: function(path, opts) {
    calls.mkdir.push({ path: path, mode: opts && opts.mode });
    if (scenario.mkdirError) throw makeError(scenario.mkdirError);
    if (Object.prototype.hasOwnProperty.call(dirs, path)) throw makeError('EEXIST');
    dirs[path] = { uid: scenario.uid, mode: 0o40000 | ((opts && opts.mode) || 0o777) };
  },
  chmodSync: function(path, mode) {
    calls.chmod.push({ path: path, mode: mode });
    if (scenario.chmodError) throw makeError(scenario.chmodError);
    if (!Object.prototype.hasOwnProperty.call(dirs, path)) throw makeError('ENOENT');
    dirs[path].mode = 0o40000 | mode;
  }
};
const mockChildProcess = {
  spawn: function(cmd, args, opts) {
    calls.spawn.push({
      cmd: cmd, args: args,
      cwd: opts.cwd, detached: opts.detached, stdio: opts.stdio,
      env: opts.env
    });
    if (scenario.spawnThrows) throw new Error('spawn failure');
    if (scenario.spawnEvent === 'error') {
      return {
        pid: undefined,
        once: function(event, cb) { if (event === 'error') cb(); return this; },
        unref: function() {}
      };
    }
    const child = {
      pid: 4321,
      once: function(event, cb) { if (event === 'spawn') cb(); return child; },
      unref: function() {}
    };
    return child;
  }
};
const sandbox = {
  require: function(name) {
    if (name === 'fs') return mockFs;
    if (name === 'child_process') return mockChildProcess;
    throw new Error('unexpected require ' + name);
  },
  Buffer: Buffer,
  process: {
    env: Object.assign({}, scenario.env || {}),
    getuid: function() { return scenario.uid; },
    exit: function(code) { const e = new Error('EXIT'); e.exitCode = code; throw e; }
  },
  setTimeout: function() { return { unref: function() {} }; },
  console: console
};
let exitCode = null;
try {
  vm.runInNewContext(source, sandbox, { filename: 'start.js' });
} catch (e) {
  if (e && e.message === 'EXIT') exitCode = e.exitCode;
  else throw e;
}
process.stdout.write(JSON.stringify({ output: output, exitCode: exitCode, calls: calls, dirs: dirs }));
'''

TCP_HEADER = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"

def inspect_proc_stat(pid, state="S", ppid="1", start_ticks="12345"):
    return f"{pid} (node) {state} {ppid} " + " ".join(["0"] * 17) + f" {start_ticks}\n"

def inspect_base_scenario():
    return {
        "dirs": {"/proc": ["123", "net", "self"], "/proc/123/fd": ["0"]},
        "files": {
            "/proc/123/stat": inspect_proc_stat("123"),
            "/proc/123/status": "Name:\tnode\nUid:\t1000\t1000\t1000\t1000\n",
            "/proc/123/cmdline": "node\0worker.js\0",
            "/proc/123/environ": "HOME=/home/node\0",
            "/proc/123/comm": "node\n",
            "/proc/net/tcp": TCP_HEADER,
            "/proc/net/tcp6": TCP_HEADER,
        },
        "links": {
            "/proc/123/exe": "/usr/bin/node",
            "/proc/123/cwd": "/workspace/repo",
            "/proc/123/fd/0": "pipe:[1]",
        },
        "fileErrors": {},
        "linkErrors": {},
        "dirErrors": {},
    }

def inspect_server_scenario():
    return {
        "dirs": {"/proc": ["777", "net"], "/proc/777/fd": ["5"]},
        "files": {
            "/proc/777/stat": inspect_proc_stat("777"),
            "/proc/777/status": "Name:\topencode\nUid:\t1000\t1000\t1000\t1000\n",
            "/proc/777/cmdline": "\x00".join([
                "/workspace/repo/.fortis-opencode/bin/opencode", "serve",
                "--hostname", "127.0.0.1", "--port", "4096", ""]),
            "/proc/777/environ": (
                "HOME=/home/node\0"
                "XDG_CONFIG_HOME=/workspace/repo/.fortis-opencode/config\0"
                "XDG_DATA_HOME=/workspace/repo/.fortis-opencode/data\0"
                "XDG_STATE_HOME=/workspace/repo/.fortis-opencode/state\0"
                "OPENCODE_PASSWORD=test-canary\0"
            ),
            "/proc/777/comm": "opencode\n",
            "/proc/net/tcp": TCP_HEADER + "   0: 0100007F:1000 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 4242 1 0000000000000000 100 0 0 10 0\n",
            "/proc/net/tcp6": TCP_HEADER,
        },
        "links": {
            "/proc/777/exe": "/workspace/repo/.fortis-opencode/lib/node_modules/@opencode/cli/bin/opencode.exe",
            "/proc/777/cwd": "/workspace/repo",
            "/proc/777/fd/5": "socket:[4242]",
        },
        "fileErrors": {}, "linkErrors": {}, "dirErrors": {},
    }


PTY_EXE = (
    "/workspace/repo/.fortis-opencode/cache/opencode/bin/opencode-pty/"
    "0.6.0-3a781ac5ff8bc189/opencode-pty"
)
PTY_RUNTIME = "/workspace/repo/.fortis-opencode/state/opencode/pty"
PTY_NAME = "05f45973-207c-4a1c-b40f-d1e423ddd924"
PTY_ENV = (
    "HOME=/home/node\0"
    "XDG_CONFIG_HOME=/workspace/repo/.fortis-opencode/config\0"
    "XDG_DATA_HOME=/workspace/repo/.fortis-opencode/data\0"
    "XDG_STATE_HOME=/workspace/repo/.fortis-opencode/state\0"
    "XDG_CACHE_HOME=/workspace/repo/.fortis-opencode/cache\0"
    "TMPDIR=/workspace/repo/.fortis-opencode/tmp\0"
    "npm_config_cache=/workspace/repo/.fortis-opencode/npm-cache\0"
    "OPENCODE_PASSWORD=test-canary\0"
)


def add_inspect_process(scenario, pid, ppid, argv, exe, comm, env="HOME=/home/node\0",
                        cwd="/workspace/repo", uid=1000, fd_names=("0",)):
    pid_text = str(pid)
    scenario["dirs"].setdefault("/proc", [])
    if pid_text not in scenario["dirs"]["/proc"]:
        scenario["dirs"]["/proc"].append(pid_text)
    scenario["dirs"][f"/proc/{pid_text}/fd"] = list(fd_names)
    scenario["files"][f"/proc/{pid_text}/stat"] = inspect_proc_stat(pid_text, ppid=str(ppid))
    scenario["files"][f"/proc/{pid_text}/status"] = (
        f"Name:\t{comm}\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n"
    )
    scenario["files"][f"/proc/{pid_text}/cmdline"] = "\x00".join(argv) + "\x00"
    scenario["files"][f"/proc/{pid_text}/environ"] = env
    scenario["files"][f"/proc/{pid_text}/comm"] = f"{comm}\n"
    scenario["links"][f"/proc/{pid_text}/exe"] = exe
    scenario["links"][f"/proc/{pid_text}/cwd"] = cwd
    for index, fd in enumerate(fd_names):
        scenario["links"][f"/proc/{pid_text}/fd/{fd}"] = f"pipe:[{1000 + pid + index}]"


def pty_argv(exe=PTY_EXE, runtime=PTY_RUNTIME, name=PTY_NAME):
    return [exe, "daemon", "--runtime-dir", runtime, "--name", name]


class OpenCodeLifecycleContract(unittest.TestCase):
    def test_files_and_ps51_headers(self):
        for name in (
            "OpenCode-Status.ps1", "OpenCode-Start.ps1",
            "OpenCode-Stop.ps1", "OpenCode-Recover.ps1",
            "OpenCode-Lifecycle.ps1", "opencode-lifecycle-tests.ps1",
        ):
            raw = (ROOT / name).read_bytes()
            self.assertTrue(raw.startswith(b"#requires -Version 5.1"), name)
            code = raw.decode("utf-8-sig")
            for forbidden in ("??", "??=", "ForEach-Object -Parallel",
                              "ConvertFrom-Json -AsHashtable", "::new(", "Join-String"):
                with self.subTest(name=name, forbidden=forbidden):
                    self.assertNotIn(forbidden, code)

    def test_wrappers_call_exact_actions_and_modes(self):
        expected = {
            "OpenCode-Status.ps1": "'Status'",
            "OpenCode-Start.ps1": "'Start'",
            "OpenCode-Stop.ps1": "'Stop'",
            "OpenCode-Recover.ps1": "'Recover'",
        }
        for name, action in expected.items():
            code = (ROOT / name).read_text(encoding="utf-8")
            self.assertIn("OpenCode-Lifecycle.ps1", code)
            self.assertIn(action, code)
            self.assertIn("exit $LASTEXITCODE", code)
        self.assertIn("-GoExecutable", (ROOT / "OpenCode-Start.ps1").read_text())
        self.assertIn("-GoExecutable", (ROOT / "OpenCode-Recover.ps1").read_text())
        self.assertNotIn("-GoExecutable", (ROOT / "OpenCode-Stop.ps1").read_text())
        self.assertNotIn("-GoExecutable", (ROOT / "OpenCode-Status.ps1").read_text())

    def test_import_manifest_exact_modes(self):
        lines = [
            line.strip()
            for line in (ROOT / "TEXT-IMPORT-OPENCODE-LIFECYCLE.txt")
            .read_text(encoding="utf-8-sig").splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        ]
        self.assertEqual(lines, [
            r"OpenCode-Status | @app\OpenCode-Status.ps1 | hidden",
            r"OpenCode-Start | @app\OpenCode-Start.ps1 | window",
            r"OpenCode-Stop | @app\OpenCode-Stop.ps1 | window",
            r"OpenCode-Recover | @app\OpenCode-Recover.ps1 | window",
        ])

    def test_source_hash_manifest_matches(self):
        core = CORE.read_text(encoding="utf-8")
        block = core[core.index("$script:OCSourceHashes = @{"):core.index("}", core.index("$script:OCSourceHashes = @{"))]
        pins = dict(re.findall(r"'([^']+)'\s*=\s*'([0-9a-f]{64})'", block))
        expected_files = {
            "go.mod", "main.go", "config.go", "auth.go", "tls.go",
            "transport.go", "listener.go", "proxy.go", "lifecycle.go",
            "helpers/inspect.js", "helpers/probe.js", "helpers/start.js",
            "helpers/terminate.js",
        }
        self.assertEqual(set(pins), expected_files)
        for rel, pin in pins.items():
            actual = hashlib.sha256((PROXY / rel).read_bytes()).hexdigest()
            self.assertEqual(actual, pin, rel)
        self.assertEqual(
            len(list((PROXY / "helpers").glob("*.js"))),
            len([x for x in expected_files if x.startswith("helpers/")]),
        )
        attrs = (ROOT / ".gitattributes").read_text(encoding="utf-8")
        self.assertIn("opencode-proxy/** -text", attrs)
        self.assertIn("OpenCode-*.ps1 -text", attrs)
        self.assertIn("opencode-lifecycle-tests.ps1 -text", attrs)

    def test_no_generic_kill_or_plaintext_relay(self):
        core = CORE.read_text(encoding="utf-8")
        code = re.sub(r"<#.*?#>", "", core, flags=re.S)
        for line in code.splitlines():
            if line.lstrip().startswith("#"):
                continue
            for forbidden in ("Stop-Process", "taskkill", "Start-FortisOpenCodeRelay",
                              "Get-Process -Name", "Stop-Service", "docker stop",
                              "docker start", "docker restart", "docker rm",
                              "Remove-Item -Recurse"):
                with self.subTest(forbidden=forbidden, line=line[:80]):
                    self.assertFalse(forbidden in line, forbidden)
        kill_lines = [line for line in core.splitlines() if ".Kill()" in line]
        self.assertLessEqual(len(kill_lines), 3)
        for line in kill_lines:
            self.assertIn("$proc", line)
        for line in core.splitlines():
            if "Remove-Item" in line:
                self.assertTrue(
                    "LiteralPath" in line and (
                        "$Path" in line or "InstanceFile" in line or "stopPath" in line
                        or "temp" in line or "$full" in line or "$Path" in line
                    ),
                    line,
                )

    def test_status_never_starts_server_or_uses_cli(self):
        core = CORE.read_text(encoding="utf-8")
        for forbidden in ("opencode api", "opencode service", "opencode debug",
                          "opencode session", "Start-Process", "Invoke-Expression"):
            self.assertNotIn(forbidden, core)
        status_body = core[core.index("function Invoke-OCLifecycleStatus"):core.index("function Start-OCProxyForServer")]
        for forbidden in ("Start-OCServerProcess", "Start-OCProxyForServer",
                          "Invoke-OCProxyGracefulStop", "Stop-OCServerProcess",
                          "Read-OCPlainSecret", "Write-OCPrivateTextFileAtomic"):
            self.assertNotIn(forbidden, status_body)
        self.assertIn("Get-OCProxyHealthViaHttps", status_body)
        self.assertIn("ConvertFrom-OCJsonStrict", core)
        self.assertIn("PROXY_UNAUTHENTICATED_CHALLENGE_INVALID", core)
        self.assertIn("INVALID_JSON_OR_SERVER_INFO", core)

    def test_mutex_only_protects_transition_not_wait_exit(self):
        core = CORE.read_text(encoding="utf-8")
        start_transition = core[core.index("function Invoke-OCStartTransition"):core.index("function Wait-OCSupervisedProxy")]
        self.assertIn("Enter-OCLifecycleMutex", start_transition)
        self.assertIn("Exit-OCLifecycleMutex", start_transition)
        self.assertNotIn("WaitForExit", start_transition)
        wait_block = core[core.index("function Wait-OCSupervisedProxy"):core.index("function Invoke-OCRecoverTransition")]
        self.assertIn("WaitForExit", wait_block)
        self.assertNotIn("Enter-OCLifecycleMutex", wait_block)
        top = core[core.index("'Start' {"):]
        self.assertIn("Invoke-OCStartTransition", top)
        self.assertIn("Write-OCActionResult -Result $result", top)
        self.assertIn("Wait-OCSupervisedProxy", top)
        status_block = core[core.index("function Invoke-OCLifecycleStatus"):core.index("function Start-OCProxyForServer")]
        self.assertNotIn("Enter-OCLifecycleMutex", status_block)

    def test_instance_bound_stop_protocol(self):
        config = (PROXY / "config.go").read_text()
        lifecycle = (PROXY / "lifecycle.go").read_text()
        main = (PROXY / "main.go").read_text()
        core = CORE.read_text(encoding="utf-8")
        for token in ("InstanceID", "StopRequestFile", "instanceId", "stopRequestFile",
                      "bound to instanceId", "64 lowercase hex"):
            self.assertIn(token, config)
        for token in ("SchemaVersion", "InstanceID", "PID", 'Action != "stop"',
                      "req.InstanceID != instanceID", "req.PID != pid",
                      "ValidateStopRequestPathAbsent", "os.Remove(path)"):
            self.assertIn(token, lifecycle)
        self.assertIn("ValidateStopRequestPathAbsent(cfg.StopRequestFile)", main)
        self.assertIn("WaitForStopRequest(controlCtx, cfg.StopRequestFile, cfg.InstanceID, os.Getpid()", main)
        self.assertIn("func FormatStopRequest", lifecycle)
        for token in ("instanceId", "protocolVersion", "processStartUtc",
                      "executableSha256", "stopRequestPath", "supervisorPid",
                      "supervisorStartUtc", "containerId", "startedAtUtc"):
            self.assertIn(token, core)
        self.assertIn("PROXY_INSTANCE_METADATA_MISMATCH", core)
        self.assertIn("TestStopRequestWatcherOnlySignalsExactInstanceAndRemovesFile", (PROXY / "lifecycle_test.go").read_text())

    def test_interactive_only_opencode_password_and_preserved_dpapi(self):
        core = CORE.read_text(encoding="utf-8")
        self.assertIn("Read-Host -Prompt $Prompt -AsSecureString", core)
        plain_secret = core[core.index("function Read-OCPlainSecret"):core.index("function Read-OCConfirmation")]
        self.assertIn("-AsSecureString", plain_secret)
        self.assertNotIn("Read-Host -Prompt $Prompt\n", plain_secret.replace("Read-Host -Prompt $Prompt -AsSecureString", ""))
        self.assertIn("function Read-OCConfirmation", core)
        self.assertIn("CreateIfMissing $false", core)
        self.assertIn("CreateIfMissing $true", core)
        self.assertNotIn("ConvertTo-SecureString", core)
        # Only the independent Windows auth DPAPI path is stored.
        self.assertIn("AuthSecretFile   = (Join-Path $stateRoot 'windows-auth.dpapi')", core)
        self.assertNotIn("opencode-password.dpapi", core)
        self.assertNotIn("OPENCODE_PASSWORD=", core)
        for helper in ("inspect.js", "probe.js", "start.js", "terminate.js"):
            text = (HELPERS / helper).read_text()
            if helper != "start.js":
                self.assertNotIn("child_process", text)
                self.assertNotIn("spawn(", text)
            self.assertIn("fs.writeSync(1", text)
        probe = (HELPERS / "probe.js").read_text()
        self.assertIn("NON_JSON_RESPONSE", probe)
        self.assertIn("INVALID_JSON", probe)
        self.assertIn("INVALID_SHAPE", probe)
        self.assertTrue((HELPERS / "start.js").exists())

    def test_active_recheck_after_proxy_close(self):
        core = CORE.read_text(encoding="utf-8")
        stop_fn = core[core.index("function Invoke-OCStopAction"):core.index("function Assert-OCNativeRuntime")]
        first_probe = stop_fn.index("Invoke-OCServerDirectProbe")
        proxy_stop = stop_fn.index("Invoke-OCProxyGracefulStop")
        second_probe = stop_fn.index("Invoke-OCServerDirectProbe", proxy_stop)
        server_stop = stop_fn.index("Stop-OCServerProcess", second_probe)
        self.assertLess(first_probe, proxy_stop)
        self.assertLess(proxy_stop, second_probe)
        self.assertLess(second_probe, server_stop)
        for token in ("OPENCODE_STOP_RECHECK_ACTIVE_WORK",
                      "OPENCODE_STOP_RECHECK_UNKNOWN",
                      "OPENCODE_STOP_RECHECK_SERVER_CHILDREN",
                      "OPENCODE_STOP_RECHECK_IDENTITY_CHANGED",
                      "OPENCODE_STOP_SERVER_CHILDREN"):
            self.assertIn(token, stop_fn)
        for token in ("OPENCODE_STOP_ACTIVE_SESSIONS", "OPENCODE_STOP_ACTIVE_SHELLS",
                      "OPENCODE_STOP_PENDING_PERMISSIONS", "OPENCODE_STOP_PENDING_FORMS"):
            self.assertIn(token, core)

    def test_legacy_transition_is_manual_and_documented(self):
        core = CORE.read_text(encoding="utf-8")
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        self.assertIn("LEGACY_PROXY_DETECTED", core)
        self.assertIn("LegacyOrUnmanaged", core)
        self.assertIn("OPENCODE_LEGACY_PROXY_DETECTED", core)
        self.assertIn("No automatic kill/runtime change", doc)
        self.assertIn("Ctrl+C", doc)
        self.assertIn("OpenCode-Recover", doc)
        self.assertIn("preserves", doc)
        for token in ("LEGACY_PROXY_DETECTED", "owner", "metadata", "stop protocol"):
            self.assertTrue(token in doc)

    def test_no_orchestrator_or_profile_manager(self):
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        uc = (ROOT / "docs/use-cases/script-catalog.md").read_text(encoding="utf-8")
        for text in (doc, uc):
            self.assertIn("Профили", text)
            self.assertIn("OpenCode-Stop", text)
        self.assertIn("no orchestrator", doc.lower())
        self.assertIn("Start All/Stop All", doc)
        self.assertIn("always the separate `OpenCode-Stop` operation", doc)
        code_text = "\n".join(
            p.read_text(encoding="utf-8", errors="ignore")
            for p in [CORE, ROOT / "OpenCode-Status.ps1", ROOT / "OpenCode-Start.ps1",
                      ROOT / "OpenCode-Stop.ps1", ROOT / "OpenCode-Recover.ps1"]
        )
        for forbidden in ("profiles.xml", "Start-All", "Stop-All", "StartAll", "StopAll"):
            self.assertNotIn(forbidden, code_text)
        self.assertNotIn("Start-Process", code_text)

    def test_recover_missing_proxy_preserves_server_and_unconfirmed_never_killed(self):
        core = CORE.read_text(encoding="utf-8")
        recover = core[core.index("function Invoke-OCRecoverTransition"):core.index("function Invoke-OCStopAction")]
        self.assertIn("server.Kind -eq 'Present' -and $proxy.Kind -eq 'Stopped'", recover)
        missing_proxy = recover[
            recover.index("if ($server.Kind -eq 'Present' -and $proxy.Kind -eq 'Stopped')"):
            recover.index("if ($server.Kind -eq 'Absent' -and $proxy.Kind -in @('Managed','ManagedNoListener'))")
        ]
        self.assertIn("Start-OCProxyForServer", missing_proxy)
        self.assertNotIn("Stop-OCServerProcess", missing_proxy)
        self.assertNotIn("Invoke-OCProxyGracefulStop", missing_proxy)
        self.assertIn("LEGACY_PROXY_DETECTED", recover)
        self.assertIn("OPENCODE_CONFLICT_UNKNOWN", recover)
        self.assertIn("PARTIAL_RUNNING_SUPERVISOR_ABSENT", recover)
        self.assertIn("OPENCODE_STALE_STATE_INVALID", recover)

    def test_script_center_existing_core_untouched_by_this_task(self):
        # This task adds entries/docs/tests only; it does not edit the catalog engine or Guard resolver.
        self.assertIn("OpenCode-Status", (ROOT / "TEXT-IMPORT-OPENCODE-LIFECYCLE.txt").read_text())
        self.assertNotIn("OpenCode-Status", (ROOT / "ScriptCatalog.cs").read_text(encoding="utf-8-sig"))
        self.assertNotIn("OpenCode-Lifecycle", (ROOT / "Script-Runner.ps1").read_text(encoding="utf-8-sig"))
        self.assertNotIn("OpenCode", (ROOT / "Get-TunnelWindowsMirror.ps1").read_text(encoding="utf-8-sig"))

    def test_docs_state_preservation_and_profiles(self):
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        for token in (
            "never persisted", "CurrentUser DPAPI", "reused", "HTML `200`",
            "legacy", "Ctrl+C", "Профили", "OpenCode-Stop", "orchestrator",
            "no forced", "SIGTERM", "SIGKILL", "hidden", "window",
        ):
            self.assertIn(token, doc)
        self.assertIn("post-recheck", doc)
        self.assertIn("No automatic kill/runtime change", doc)

    def test_stopped_clean_final_confirmation_and_diagnostics(self):
        core = CORE.read_text(encoding="utf-8")
        wait_server = core[core.index("function Wait-OCServerStopped"):core.index("function Wait-OCProxyFullyStopped")]
        self.assertIn("OPENCODE_STOP_SERVER_REPLACED", wait_server)
        self.assertIn("OPENCODE_STOP_RELAY_PROCESSES_REMAIN", wait_server)
        present_branch = wait_server.split("if ($snap.Kind -eq 'Present' -or ($snap.Kind -eq 'Conflict' -and $null -ne $snap.Server))")[1].split("if ($snap.Kind -eq 'Absent')")[0]
        self.assertNotIn("return $snap", present_branch)
        self.assertNotIn("STOPPED_CLEAN", present_branch)
        self.assertIn("function Wait-OCProxyFullyStopped", core)
        self.assertIn("OPENCODE_STOP_PROXY_STATE_UNKNOWN", core)
        stop_fn = core[core.index("function Invoke-OCStopAction"):core.index("function Assert-OCNativeRuntime")]
        self.assertIn("Wait-OCProxyFullyStopped", stop_fn)
        self.assertIn("Wait-OCServerStopped -Guard $Guard -Paths $Paths -ExpectedPid 0", stop_fn)
        self.assertIn("PARTIAL_ORPHAN_RELAY", core)
        inspect_val = core[core.index("function Get-OCServerSnapshot"):core.index("function Start-OCServerProcess")]
        self.assertIn("Get-OCRequiredField $s 'descendants'", inspect_val)
        self.assertIn("Get-OCRequiredField $raw $name", inspect_val)
        self.assertIn("Get-OCRequiredField $rp 'startTicks'", inspect_val)
        self.assertIn("Get-OCRequiredField $l 'family'", inspect_val)
        self.assertNotIn("$desc = @()", inspect_val)

    def test_metadata_cleanup_is_serialized_and_atomic_publish(self):
        core = CORE.read_text(encoding="utf-8")
        wrapper = core[core.index("function Remove-OCLifecycleFilesForInstance {"):core.index("function Send-OCProxyStopRequest")]
        self.assertIn("Enter-OCLifecycleMutex", wrapper)
        self.assertIn("Exit-OCLifecycleMutex", wrapper)
        self.assertIn("Remove-OCLifecycleFilesForInstanceUnlocked", wrapper)
        wait = core[core.index("function Wait-OCSupervisedProxy"):core.index("function Invoke-OCRecoverTransition")]
        self.assertIn("Remove-OCLifecycleFilesForInstance -Paths $Paths -InstanceId", wait)
        self.assertNotIn("Remove-OCLifecycleFilesForInstanceUnlocked", wait)
        atomic = core[core.index("function Write-OCPrivateTextFileAtomic"):core.index("function Remove-OCPrivateFileVerified")]
        self.assertIn("FortisOpenCodeAtomicFile", atomic)
        self.assertIn("File.Replace(source, destination, null)", core)
        self.assertNotIn("Remove-Item -LiteralPath $Path", atomic)
        self.assertIn("Remove-Item -LiteralPath $temp", atomic)

    def test_probe_negative_auth_and_supported_server_version(self):
        core = CORE.read_text(encoding="utf-8")
        probe = (HELPERS / "probe.js").read_text()
        self.assertIn("$script:OCSupportedServerVersion = '2.5.1'", core)
        self.assertIn("OPENCODE_SERVER_UNAUTHENTICATED_CHECK_FAILED", core)
        self.assertIn("OPENCODE_SERVER_VERSION_UNSUPPORTED", core)
        self.assertIn("SUPPORTED_SERVER_VERSIONS = ['2.5.1']", probe)
        self.assertIn("checkUnauthenticated", probe)
        self.assertIn("headers.Authorization = authHeader", probe)
        self.assertIn("if (authHeader)", probe)
        self.assertIn("UNAUTH_ACCEPTED", probe)
        self.assertIn("UNAUTH_BODY_INVALID", probe)
        self.assertIn("_tag !== 'UnauthorizedError'", probe)
        self.assertIn("VERSION_UNSUPPORTED", probe)
        self.assertIn("UNAUTH_CHECK_FAILED", probe)

    def test_existing_acl_and_tls_are_fail_closed(self):
        core = CORE.read_text(encoding="utf-8")
        init_dir = core[core.index("function Initialize-OCPrivateDirectory"):core.index("function Set-OCNewPrivateFileAcl")]
        self.assertIn("$existed = Test-Path -LiteralPath $Path", init_dir)
        self.assertIn("Set-OCPrivateAcl -Path $Path -Label $Label -Directory $true", init_dir)
        self.assertIn("Assert-OCPrivateAcl -Path $Path -Label $Label", init_dir)
        before_set = init_dir.index("if (-not $existed)")
        assert_text = init_dir.index("Assert-OCPrivateAcl -Path $Path -Label $Label", before_set)
        self.assertLess(before_set, assert_text)
        existing_branch = init_dir[init_dir.index("$item = Get-Item", assert_text):]
        self.assertNotIn("Set-OCPrivateAcl", existing_branch)
        tls = core[core.index("function Ensure-OCPilotTLS"):core.index("# Guard context and fixed container Node helpers")]
        pre_existing = tls[:tls.index("$output = @(& $ProxyExe --init-tls")]
        self.assertIn("Assert-OCPrivateFile -Path $pair[0] -Label $pair[1]", pre_existing)
        self.assertNotIn("Protect-OCPrivateFile", pre_existing)
        self.assertIn("Set-OCNewPrivateFileAcl -Path $pair[0] -Label $pair[1]", tls)
        self.assertIn("Set-OCNewPrivateFileAcl -Path $temp -Label", core)
        self.assertNotIn("Protect-OCPrivateFile -Path $pair[0]", core)

    def test_listener_inspection_uses_empty_cim_projection(self):
        core = CORE.read_text(encoding="utf-8")
        listener = core[core.index("function Get-OCNetTcpConnectionRows"):core.index("function ConvertTo-OCPositiveInt")]
        self.assertIn("Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName 'MSFT_NetTCPConnection'", listener)
        self.assertIn("-ErrorAction Stop", listener)
        self.assertIn("OPENCODE_LISTENER_INSPECTION_FAILED", listener)
        self.assertNotIn("Get-NetTCPConnection", core)
        self.assertIn("$isListen = ([string]$c.State -ieq 'Listen')", listener)
        self.assertIn("([int]$c.State -eq 2)", listener)

    def test_recover_proxy_replacement_requires_idle_check_and_confirmation(self):
        core = CORE.read_text(encoding="utf-8")
        recover = core[core.index("function Invoke-OCRecoverTransition"):core.index("function Invoke-OCStopAction")]
        self.assertIn("function Read-OCConfirmation", core)
        self.assertIn("OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK", recover)
        self.assertIn("OPENCODE_RECOVER_PROXY_REPLACE_UNKNOWN", recover)
        self.assertIn("OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED", recover)
        self.assertIn("Assert-OCServerIdleProbe -ProbeResult $probe -ServerPid", recover)
        self.assertIn("Assert-OCServerIdleProbe -ProbeResult $probeAfter -ServerPid", recover)
        self.assertIn("Read-OCConfirmation", recover)
        missing = recover[recover.index("if ($server.Kind -eq 'Present' -and $proxy.Kind -eq 'Stopped')"):
                          recover.index("if ($server.Kind -eq 'Absent' -and $proxy.Kind -in @('Managed','ManagedNoListener'))")]
        self.assertIn("Start-OCProxyForServer", missing)
        self.assertNotIn("Stop-OCServerProcess", missing)
        self.assertNotIn("Invoke-OCProxyGracefulStop", missing)
        self.assertNotIn("Read-OCConfirmation", missing)
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        for token in ("2.5.1", "OPENCODE_SERVER_VERSION_UNSUPPORTED",
                      "OPENCODE_SERVER_UNAUTHENTICATED_CHECK_FAILED",
                      "OPENCODE_STOP_SERVER_REPLACED",
                      "OPENCODE_STOP_RELAY_PROCESSES_REMAIN",
                      "OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK",
                      "OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED",
                      "never re-ACLed", "atomic same-directory replacement"):
            self.assertIn(token, doc)

    def _run_inspect_vm(self, scenario):
        self.assertIsNotNone(NODE, "Node.js is required for inspect.js VM regression tests")
        env = dict(os.environ)
        env["INSPECT_HELPER"] = str(HELPERS / "inspect.js")
        proc = subprocess.run(
            [NODE, "-e", INSPECT_VM_HARNESS], input=json.dumps(scenario),
            text=True, capture_output=True, env=env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = [line for line in proc.stdout.splitlines() if line.strip()]
        self.assertEqual(len(lines), 1, proc.stdout + proc.stderr)
        return json.loads(lines[-1])

    START_PASSWORD = "START_TEST_CANARY_PASSWORD_8c2f"
    START_ENV_DIRS = {
        "config": "/workspace/repo/.fortis-opencode/config",
        "data": "/workspace/repo/.fortis-opencode/data",
        "state": "/workspace/repo/.fortis-opencode/state",
        "cache": "/workspace/repo/.fortis-opencode/cache",
        "tmp": "/workspace/repo/.fortis-opencode/tmp",
        "npm-cache": "/workspace/repo/.fortis-opencode/npm-cache",
    }

    def _start_scenario(self, dirs=None, **extra):
        scenario = {
            "uid": 1000,
            "input": json.dumps({"password": self.START_PASSWORD}),
            "env": {
                "PATH": "/usr/bin",
                "XDG_CACHE_HOME": "/tmp/old-cache",
                "TMPDIR": "/tmp/old-tmp",
            },
            "dirs": dirs if dirs is not None else {
                path: {"uid": 1000, "mode": 0o40700}
                for path in self.START_ENV_DIRS.values()
            },
        }
        scenario.update(extra)
        return scenario

    def _run_start_vm(self, scenario):
        self.assertIsNotNone(NODE, "Node.js is required for start.js VM regression tests")
        env = dict(os.environ)
        env["START_HELPER"] = str(HELPERS / "start.js")
        proc = subprocess.run(
            [NODE, "-e", START_VM_HARNESS], input=json.dumps(scenario),
            text=True, capture_output=True, env=env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        result = json.loads(proc.stdout)
        lines = [line for line in result["output"].splitlines() if line.strip()]
        self.assertEqual(len(lines), 1, result["output"] + proc.stderr)
        result["parsed"] = json.loads(lines[-1])
        self.assertNotIn(self.START_PASSWORD, result["output"])
        return result

    def test_start_helper_env_and_directory_contract(self):
        start_js = (HELPERS / "start.js").read_text(encoding="utf-8")
        for token in (
            "XDG_CACHE_HOME: '/workspace/repo/.fortis-opencode/cache'",
            "TMPDIR: '/workspace/repo/.fortis-opencode/tmp'",
            "npm_config_cache: '/workspace/repo/.fortis-opencode/npm-cache'",
            "HOME: '/home/node'",
            "XDG_CONFIG_HOME: '/workspace/repo/.fortis-opencode/config'",
            "XDG_DATA_HOME: '/workspace/repo/.fortis-opencode/data'",
            "XDG_STATE_HOME: '/workspace/repo/.fortis-opencode/state'",
            "OPENCODE_PASSWORD: input.password",
            "ensurePrivateDir",
            "error: 'ENV_DIR_INVALID'",
        ):
            self.assertIn(token, start_js)
        self.assertNotIn("JSON.stringify(env", start_js)
        self.assertNotIn("writeSync(1, JSON.stringify(input", start_js)

        # Existing private owned directories are accepted without mkdir/chmod and spawn gets fixed env.
        result = self._run_start_vm(self._start_scenario())
        self.assertEqual(result["parsed"], {"ok": True, "pid": 4321})
        self.assertEqual(result["exitCode"], 0)
        self.assertEqual(result["calls"]["mkdir"], [])
        self.assertEqual(result["calls"]["chmod"], [])
        spawn = result["calls"]["spawn"][0]
        self.assertEqual(spawn["cmd"], "/workspace/repo/.fortis-opencode/bin/opencode")
        self.assertEqual(spawn["args"], ["serve", "--hostname", "127.0.0.1", "--port", "4096"])
        self.assertEqual(spawn["cwd"], "/workspace/repo")
        self.assertIs(spawn["detached"], True)
        self.assertEqual(spawn["stdio"], "ignore")
        expected_env = {
            "HOME": "/home/node",
            "XDG_CONFIG_HOME": "/workspace/repo/.fortis-opencode/config",
            "XDG_DATA_HOME": "/workspace/repo/.fortis-opencode/data",
            "XDG_STATE_HOME": "/workspace/repo/.fortis-opencode/state",
            "XDG_CACHE_HOME": "/workspace/repo/.fortis-opencode/cache",
            "TMPDIR": "/workspace/repo/.fortis-opencode/tmp",
            "npm_config_cache": "/workspace/repo/.fortis-opencode/npm-cache",
            "OPENCODE_PASSWORD": self.START_PASSWORD,
        }
        for key, value in expected_env.items():
            self.assertEqual(spawn["env"].get(key), value, key)
        self.assertEqual(spawn["env"].get("PATH"), "/usr/bin")
        self.assertNotIn(self.START_PASSWORD, json.dumps(result["parsed"]))

        # Missing directories are created 0700 and verified before spawn.
        result = self._run_start_vm(self._start_scenario(dirs={}))
        self.assertEqual(result["parsed"], {"ok": True, "pid": 4321})
        self.assertEqual(len(result["calls"]["mkdir"]), len(self.START_ENV_DIRS))
        self.assertEqual(
            [item["path"] for item in result["calls"]["mkdir"]],
            list(self.START_ENV_DIRS.values()),
        )
        for item in result["calls"]["mkdir"]:
            self.assertEqual(item["mode"], 0o700)
        for path in self.START_ENV_DIRS.values():
            self.assertEqual(result["dirs"][path]["mode"] & 0o077, 0)

        # Existing owned directories with group/other permissions are tightened to 0700.
        dirs = {
            path: {"uid": 1000, "mode": 0o40700}
            for path in self.START_ENV_DIRS.values()
        }
        for key in ("cache", "tmp", "npm-cache"):
            dirs[self.START_ENV_DIRS[key]]["mode"] = 0o40755
        result = self._run_start_vm(self._start_scenario(dirs=dirs))
        self.assertEqual(result["parsed"], {"ok": True, "pid": 4321})
        self.assertEqual(
            [item["path"] for item in result["calls"]["chmod"]],
            [self.START_ENV_DIRS[key] for key in ("cache", "tmp", "npm-cache")],
        )
        self.assertTrue(all(item["mode"] == 0o700 for item in result["calls"]["chmod"]))
        for key in ("cache", "tmp", "npm-cache"):
            self.assertEqual(result["dirs"][self.START_ENV_DIRS[key]]["mode"] & 0o077, 0)

        # Symlink, non-directory, wrong owner, mkdir/chmod failures and spawn failures fail closed.
        invalid_cases = [
            ("symlink", self._start_scenario(dirs={
                **{path: {"uid": 1000, "mode": 0o40700} for path in self.START_ENV_DIRS.values()},
                self.START_ENV_DIRS["cache"]: {"uid": 1000, "mode": 0o40700, "isSymlink": True},
            }), "ENV_DIR_INVALID"),
            ("not-dir", self._start_scenario(dirs={
                **{path: {"uid": 1000, "mode": 0o40700} for path in self.START_ENV_DIRS.values()},
                self.START_ENV_DIRS["tmp"]: {"uid": 1000, "mode": 0o100700, "isFile": True},
            }), "ENV_DIR_INVALID"),
            ("wrong-owner", self._start_scenario(dirs={
                **{path: {"uid": 1000, "mode": 0o40700} for path in self.START_ENV_DIRS.values()},
                self.START_ENV_DIRS["npm-cache"]: {"uid": 0, "mode": 0o40700},
            }), "ENV_DIR_INVALID"),
            ("mkdir-fail", self._start_scenario(dirs={}, mkdirError="EACCES"), "ENV_DIR_INVALID"),
            ("chmod-fail", self._start_scenario(dirs={
                **{path: {"uid": 1000, "mode": 0o40700} for path in self.START_ENV_DIRS.values()},
                self.START_ENV_DIRS["cache"]: {"uid": 1000, "mode": 0o40755},
            }, chmodError="EACCES"), "ENV_DIR_INVALID"),
            ("spawn-throw", self._start_scenario(spawnThrows=True), "SPAWN_FAILED"),
            ("spawn-error", self._start_scenario(spawnEvent="error"), "SPAWN_FAILED"),
        ]
        for label, scenario, expected_error in invalid_cases:
            with self.subTest(case=label):
                result = self._run_start_vm(scenario)
                self.assertEqual(result["parsed"], {"ok": False, "error": expected_error})
                if expected_error == "ENV_DIR_INVALID":
                    self.assertEqual(result["calls"]["spawn"], [])
                self.assertNotIn(self.START_PASSWORD, result["output"])

        for label, input_text, expected_error in (
            ("empty", "", "INPUT_INVALID"),
            ("malformed", "{", "INPUT_INVALID"),
            ("empty-password", json.dumps({"password": ""}), "PASSWORD_INVALID"),
            ("control-password", json.dumps({"password": "bad\npassword"}), "PASSWORD_INVALID"),
        ):
            with self.subTest(case=label):
                scenario = self._start_scenario()
                scenario["input"] = input_text
                result = self._run_start_vm(scenario)
                self.assertEqual(result["parsed"], {"ok": False, "error": expected_error})
                self.assertEqual(result["calls"]["spawn"], [])
                self.assertEqual(result["calls"]["mkdir"], [])

    def test_docs_launch_env_incident_cutover_and_gentle_checks(self):
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        for token in (
            "XDG_CACHE_HOME", "/workspace/repo/.fortis-opencode/cache",
            "TMPDIR", "/workspace/repo/.fortis-opencode/tmp",
            "npm_config_cache", "/workspace/repo/.fortis-opencode/npm-cache",
            "ENV_DIR_INVALID", "symlink", "0700",
            "noexec", "does not add `exec`", "Start reports checked health",
            "HANDOFF_SAVED=YES", "gentle", "OpenCode-Recover",
            "incident", "multi-tab", "PROXY_UPSTREAM_ERROR",
            "opencode-pty", "OPENCODE_PROCESS_INSPECTION_FAILED",
            "OPENCODE_UNEXPECTED_ERROR", "RUNNING_HEALTHY",
            "OPENCODE_GO_EXECUTABLE_REQUIRED", "serve --service",
            "inbox-wait", "service.json", "Stop race hardening",
        ):
            self.assertIn(token, doc)

    def test_proxy_limit_owner_16_16_contract(self):
        core = CORE.read_text(encoding="utf-8")
        self.assertIn("maxClientConnections = 16", core)
        self.assertIn("maxChildProcesses = 16", core)
        self.assertNotIn("maxClientConnections = 8", core)
        self.assertNotIn("maxChildProcesses = 8", core)
        go_config = (PROXY / "config.go").read_text(encoding="utf-8")
        self.assertIn("maxAllowedClientConnections = 32", go_config)
        ps1 = (ROOT / "opencode-lifecycle-tests.ps1").read_text(encoding="utf-8-sig")
        for token in (
            "proxy config maxClientConnections 16",
            "proxy config maxChildProcesses 16",
        ):
            self.assertIn(token, ps1)
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        for token in (
            "Owner-approved 2026-12-30",
            "maxClientConnections=16", "maxChildProcesses=16",
            "hard max 32 unchanged", "PROXY_READY ... maxClientConnections=16 maxChildProcesses=16",
            "UC-SCC-002", "idle Stop/Start", "no saturation proof is claimed",
            "HTTP/1.1-only TLS", "15 s response-header timeout", "HTTP/2 disabled",
            "monitor relay memory/threads", "no child growth",
        ):
            self.assertIn(token, doc)

    def test_error_detail_safe_label_contract(self):
        core = CORE.read_text(encoding="utf-8")
        for token in (
            "function Get-OCErrorDetail",
            "if ($Message -cnotmatch '^OPENCODE_[A-Z0-9_]+(?:=[A-Za-z0-9._/-]+)?$') { return '' }",
            "if (-not $Message.Contains('=')) { return '' }",
            "Write-Output ('OPENCODE_ERROR_DETAIL=' + $safeDetail)",
            "$outerMessage = [string]$_.Exception.Message",
            "Write-OCErrorResult -Action $Action -Code $code -Detail $outerMessage",
            "Write-Output ('OPENCODE_ERROR=' + $Code)",
        ):
            self.assertIn(token, core)
        ps1 = (ROOT / "opencode-lifecycle-tests.ps1").read_text(encoding="utf-8-sig")
        for token in (
            "OPENCODE_ERROR_DETAIL=OPENCODE_REPARSE_POINT_FORBIDDEN=proxy-stop-request",
            "unsafe detail rejected",
            "raw/unsafe detail rejected",
            "code without label not emitted as detail",
        ):
            self.assertIn(token, ps1)
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        for token in (
            "OPENCODE_ERROR_DETAIL=",
            "OPENCODE_REPARSE_POINT_FORBIDDEN=proxy-stop-request",
            "raw .NET messages, spaces, backslashes, newlines",
        ):
            self.assertIn(token, doc)

    def test_stop_race_and_expected_pty_contract(self):
        core = CORE.read_text(encoding="utf-8")
        for token in (
            "Test-OCProcessVanished", "Get-OCCurrentOwnerSid",
            "Get-OCCurrentSessionId", "Get-OCProcessByIdState",
            "Get-OCProxyCimItems", "OPENCODE_PROCESS_INSPECTION_FAILED",
            "OPENCODE_UNEXPECTED_ERROR",
        ):
            self.assertIn(token, core)
        ps1 = (ROOT / "opencode-lifecycle-tests.ps1").read_text(encoding="utf-8-sig")
        for token in (
            "RealGetOCProxyProcesses", "RealWaitOCProxyInstanceStopped",
            "vanished InvokeMethod CIM row skipped",
            "proxy exit during poll returns stale metadata",
            "OPENCODE_PROCESS_INSPECTION_FAILED",
            "isExpectedPtyDaemon",
        ):
            self.assertIn(token, ps1)
        inspect_js = (HELPERS / "inspect.js").read_text(encoding="utf-8")
        for token in (
            "isExpectedPtyDaemon(p, exactServerPids)",
            "PTY_EXE_PATTERN", "PTY_NAME_PATTERN", "EXPECTED_PTY_RUNTIME",
            "expectedPtyPids.has(childPid)",
            "!expectedPtyPids.has(p.pid)",
        ):
            self.assertIn(token, inspect_js)

    def _pty_scenario(self, *, ppid=777, exe=PTY_EXE, argv=None, env=PTY_ENV,
                      cwd="/workspace/repo", uid=1000):
        scenario = inspect_server_scenario()
        add_inspect_process(
            scenario, 888, ppid,
            argv if argv is not None else pty_argv(exe=exe),
            exe, "opencode-pty", env=env, cwd=cwd, uid=uid)
        return scenario

    def test_inspect_helper_expected_pty_daemon_and_conflicts(self):
        inspect_js = (HELPERS / "inspect.js").read_text(encoding="utf-8")
        for token in (
            "EXPECTED_PTY_RUNTIME", "PTY_EXE_PATTERN", "PTY_NAME_PATTERN",
            "isExpectedPtyDaemon", "exactServerPids", "expectedPtyPids",
            "XDG_CACHE_HOME", "npm_config_cache",
        ):
            self.assertIn(token, inspect_js)

        # Expected direct-child pty daemon is allowed, excluded from extraOpenCode
        # and from blocking descendants.
        result = self._run_inspect_vm(self._pty_scenario())
        self.assertTrue(result.get("ok"), result)
        self.assertEqual(len(result["exactServers"]), 1)
        self.assertEqual(result["exactServers"][0]["descendants"], [])
        self.assertEqual(result["extraOpenCode"], [])
        self.assertEqual(result["relayProcesses"], [])

        # Its shell child is still traversed and remains a blocking descendant.
        scenario = self._pty_scenario()
        add_inspect_process(
            scenario, 889, 888, ["/bin/sh", "-c", "sleep 30"], "/bin/sh", "sh",
            env="HOME=/home/node\0")
        result = self._run_inspect_vm(scenario)
        self.assertTrue(result.get("ok"), result)
        self.assertEqual(result["exactServers"][0]["descendants"], [
            {"pid": 889, "ppid": 888, "comm": "sh"}
        ])
        self.assertEqual(result["extraOpenCode"], [])

        # A shell grandchild under the expected daemon is also traversed.
        scenario = self._pty_scenario()
        add_inspect_process(
            scenario, 889, 888, ["/bin/sh", "-c", "sleep 30"], "/bin/sh", "sh",
            env="HOME=/home/node\0")
        add_inspect_process(
            scenario, 890, 889, ["/bin/sleep", "30"], "/bin/sleep", "sleep",
            env="HOME=/home/node\0")
        result = self._run_inspect_vm(scenario)
        self.assertTrue(result.get("ok"), result)
        self.assertEqual(
            sorted((d["pid"], d["ppid"], d["comm"]) for d in result["exactServers"][0]["descendants"]),
            [(889, 888, "sh"), (890, 889, "sleep")],
        )
        self.assertEqual(result["extraOpenCode"], [])

        mismatch_cases = [
            ("wrong-path", dict(exe=(
                "/workspace/repo/.fortis-opencode/cache/opencode/bin/opencode-pty/"
                "0.6.0-3a781ac5ff8bc189/sub/opencode-pty"))),
            ("path-traversal", dict(exe=(
                "/workspace/repo/.fortis-opencode/cache/opencode/bin/opencode-pty/"
                "../evil/opencode-pty"))),
            ("wrong-argv-runtime", dict(argv=pty_argv(runtime="/tmp/evil-runtime"))),
            ("wrong-argv-name", dict(argv=pty_argv(name="not-a-uuid"))),
            ("missing-argv-daemon", dict(argv=[PTY_EXE, "--runtime-dir", PTY_RUNTIME, "--name", PTY_NAME])),
            ("wrong-env-cache", dict(env=PTY_ENV.replace(
                "XDG_CACHE_HOME=/workspace/repo/.fortis-opencode/cache\0", "XDG_CACHE_HOME=/tmp\0"))),
            ("wrong-env-tmp", dict(env=PTY_ENV.replace(
                "TMPDIR=/workspace/repo/.fortis-opencode/tmp\0", "TMPDIR=/tmp\0"))),
            ("missing-password-env", dict(env=PTY_ENV.replace(
                "OPENCODE_PASSWORD=test-canary\0", ""))),
            ("wrong-uid", dict(uid=0)),
            ("wrong-cwd", dict(cwd="/tmp")),
            ("orphan-parent", dict(ppid=1)),
        ]
        for label, kwargs in mismatch_cases:
            with self.subTest(case=label):
                result = self._run_inspect_vm(self._pty_scenario(**kwargs))
                self.assertTrue(result.get("ok"), result)
                self.assertEqual(len(result["exactServers"]), 1)
                if kwargs.get("ppid") == 1:
                    self.assertEqual(result["exactServers"][0]["descendants"], [])
                else:
                    self.assertIn(
                        {"pid": 888, "ppid": 777, "comm": "opencode-pty"},
                        result["exactServers"][0]["descendants"],
                    )
                self.assertIn(
                    {"pid": 888, "ppid": kwargs.get("ppid", 777), "kind": "other",
                     "startTicks": "12345"},
                    result["extraOpenCode"],
                )

        # Unrelated/extra OpenCode service server remains a fail-closed conflict.
        scenario = self._pty_scenario()
        add_inspect_process(
            scenario, 891, 1,
            ["/workspace/repo/.fortis-opencode/bin/opencode", "serve", "--service"],
            "/workspace/repo/.fortis-opencode/lib/node_modules/@opencode/cli/bin/opencode.exe",
            "opencode", env=(
                "HOME=/home/node\0"
                "XDG_CONFIG_HOME=/workspace/repo/.fortis-opencode/config\0"
                "XDG_DATA_HOME=/workspace/repo/.fortis-opencode/data\0"
                "XDG_STATE_HOME=/workspace/repo/.fortis-opencode/state\0"
                "OPENCODE_PASSWORD=test-canary\0"
            ))
        result = self._run_inspect_vm(scenario)
        self.assertTrue(result.get("ok"), result)
        self.assertEqual(result["exactServers"][0]["descendants"], [])
        self.assertEqual(result["extraOpenCode"], [
            {"pid": 891, "ppid": 1, "kind": "service", "startTicks": "12345"}
        ])

    @unittest.skipUnless(NODE, "Node.js runtime required for real inspect.js VM regression tests")
    def test_inspect_helper_vm_observation_reliability(self):
        # Truly empty inventory with valid TCP headers is confirmed absence.
        empty = {
            "dirs": {"/proc": ["net", "self", "sys"]},
            "files": {"/proc/net/tcp": TCP_HEADER, "/proc/net/tcp6": TCP_HEADER},
            "links": {}, "fileErrors": {}, "linkErrors": {}, "dirErrors": {},
        }
        result = self._run_inspect_vm(empty)
        self.assertEqual(result, {
            "ok": True, "exactServers": [], "extraOpenCode": [],
            "listeners": [], "relayProcesses": [],
        })

        # Whole-PID disappearance (ENOENT/ESRCH across bounded rechecks) is normal.
        for code in ("ENOENT", "ESRCH"):
            with self.subTest(gone=code):
                scenario = inspect_base_scenario()
                scenario["gonePrefixes"] = ["/proc/123/"]
                scenario["goneErrorCode"] = code
                result = self._run_inspect_vm(scenario)
                self.assertTrue(result.get("ok"), result)
                self.assertEqual(result["exactServers"], [])
                self.assertEqual(result["extraOpenCode"], [])
                self.assertEqual(result["listeners"], [])
                self.assertEqual(result["relayProcesses"], [])

        # Mid-read process disappearance after a successful read is also normal.
        for trigger in ("/proc/123/stat", "/proc/123/status", "/proc/123/cmdline",
                        "/proc/123/exe", "/proc/123/environ", "/proc/123/comm"):
            with self.subTest(disappear_after=trigger):
                scenario = inspect_base_scenario()
                scenario["disappearAfter"] = trigger
                scenario["disappearPid"] = "123"
                result = self._run_inspect_vm(scenario)
                self.assertTrue(result.get("ok"), result)
                self.assertEqual(result["exactServers"], [])
                self.assertEqual(result["extraOpenCode"], [])
                self.assertEqual(result["listeners"], [])
                self.assertEqual(result["relayProcesses"], [])

        # ENOENT/ESRCH on one file while the PID remains observable is fail-closed.
        persistent_gone = [
            ("fileErrors", "/proc/123/cmdline", "ENOENT"),
            ("fileErrors", "/proc/123/cmdline", "ESRCH"),
            ("fileErrors", "/proc/123/stat", "ENOENT"),
            ("linkErrors", "/proc/123/exe", "ENOENT"),
            ("dirErrors", "/proc/123/fd", "ENOENT"),
        ]
        for bucket, path, code in persistent_gone:
            with self.subTest(persistent=path, code=code):
                scenario = inspect_base_scenario()
                scenario[bucket][path] = code
                result = self._run_inspect_vm(scenario)
                self.assertFalse(result.get("ok"), result)
                self.assertEqual(result.get("error"), "INSPECT_HELPER_FAILED")

        # A transient single-file ENOENT recovers through bounded recheck.
        for path in ("/proc/777/stat", "/proc/777/status", "/proc/777/cmdline", "/proc/777/exe"):
            with self.subTest(transient=path):
                scenario = inspect_server_scenario()
                scenario["errorSequences"] = {path: ["ENOENT"]}
                result = self._run_inspect_vm(scenario)
                self.assertTrue(result.get("ok"), result)
                self.assertEqual(len(result["exactServers"]), 1)
                self.assertEqual(result["exactServers"][0]["pid"], 777)
                self.assertEqual(result["listeners"], [
                    {"family": "tcp", "address": "127.0.0.1", "port": 4096, "pid": 777}
                ])

        # Read errors that do not prove disappearance must not look like empty inventory.
        inaccessible_cases = [
            ("dirErrors", "/proc", "EACCES"),
            ("fileErrors", "/proc/123/stat", "EACCES"),
            ("fileErrors", "/proc/123/status", "EACCES"),
            ("fileErrors", "/proc/123/cmdline", "EACCES"),
            ("linkErrors", "/proc/123/exe", "EACCES"),
            ("linkErrors", "/proc/123/cwd", "EACCES"),
            ("fileErrors", "/proc/123/environ", "EACCES"),
            ("fileErrors", "/proc/123/comm", "EACCES"),
            ("dirErrors", "/proc/123/fd", "EACCES"),
            ("linkErrors", "/proc/123/fd/0", "EACCES"),
            ("fileErrors", "/proc/net/tcp", "EACCES"),
            ("fileErrors", "/proc/net/tcp6", "EACCES"),
            ("fileErrors", "/proc/net/tcp", "ENOENT"),
        ]
        for bucket, path, code in inaccessible_cases:
            with self.subTest(inaccessible=path, code=code):
                scenario = inspect_base_scenario()
                scenario[bucket][path] = code
                result = self._run_inspect_vm(scenario)
                self.assertFalse(result.get("ok"), result)
                self.assertEqual(result.get("error"), "INSPECT_HELPER_FAILED")

        # Empty, damaged-header or truncated TCP tables are corrupted, not empty inventory.
        corrupt_tables = [
            ("empty-content", ""),
            ("blank-content", " \\n"),
            ("missing-header", "   0: 0100007F:1000 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 4242 1 0 0 0 0 0 0 0\\n"),
            ("damaged-header", TCP_HEADER.replace("local_address", "bad_address")),
            ("truncated-header", TCP_HEADER.replace(" inode", "")),
            ("truncated-row", TCP_HEADER + "   0: 0100007F:1000 00000000:0000 0A\\n"),
            ("truncated-inode", TCP_HEADER + "   0: 0100007F:1000 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0\\n"),
            ("malformed-local", TCP_HEADER + "   0: 0100007F 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 4242 1 0 0 0 0 0 0 0\\n"),
        ]
        for label, tcp in corrupt_tables:
            with self.subTest(corrupt=label):
                scenario = inspect_base_scenario()
                scenario["files"]["/proc/net/tcp"] = tcp
                result = self._run_inspect_vm(scenario)
                self.assertFalse(result.get("ok"), result)
                self.assertEqual(result.get("error"), "INSPECT_HELPER_FAILED")
        for family_file in ("/proc/net/tcp", "/proc/net/tcp6"):
            with self.subTest(empty_table=family_file):
                scenario = inspect_base_scenario()
                scenario["files"][family_file] = ""
                result = self._run_inspect_vm(scenario)
                self.assertFalse(result.get("ok"), result)
                self.assertEqual(result.get("error"), "INSPECT_HELPER_FAILED")

        # Real exact-server and listener inventory still works through the same VM seam.
        result = self._run_inspect_vm(inspect_server_scenario())
        self.assertTrue(result.get("ok"), result)
        self.assertEqual(len(result["exactServers"]), 1)
        self.assertEqual(result["exactServers"][0]["pid"], 777)
        self.assertEqual(result["exactServers"][0]["descendants"], [])
        self.assertEqual(result["listeners"], [
            {"family": "tcp", "address": "127.0.0.1", "port": 4096, "pid": 777}
        ])
        self.assertEqual(result["extraOpenCode"], [])
        self.assertEqual(result["relayProcesses"], [])

    def test_orphan_relay_and_diagnostics_consistency_contract(self):
        core = CORE.read_text(encoding="utf-8")
        inspect_js = (HELPERS / "inspect.js").read_text(encoding="utf-8")
        for token in ("Test-OCServerOrphanRelay", "OPENCODE_START_RELAY_PROCESSES_REMAIN",
                      "PARTIAL_ORPHAN_RELAY", "RELAY_PROCESSES = 'UNKNOWN'"):
            self.assertIn(token, core)
        status_fn = core[core.index("function Invoke-OCLifecycleStatus"):core.index("function Start-OCProxyForServer")]
        start_fn = core[core.index("function Invoke-OCStartTransition"):core.index("function Wait-OCSupervisedProxy")]
        recover_fn = core[core.index("function Invoke-OCRecoverTransition"):core.index("function Invoke-OCStopAction")]
        self.assertIn("Test-OCServerOrphanRelay -Server $server", status_fn)
        self.assertIn("Test-OCServerOrphanRelay -Server $server", start_fn)
        self.assertIn("Test-OCServerOrphanRelay -Server $server", recover_fn)
        for token in ("isProcessGone", "ENOENT", "ESRCH", "observationError", "readNetTable",
                      "PROC_RECHECK_LIMIT", "probePidPersists", "net-header", "net-row"):
            self.assertIn(token, inspect_js)
        self.assertIn("$serverFresh = Get-OCServerSnapshot", start_fn)
        self.assertIn("$serverCheck = Get-OCServerSnapshot", recover_fn)
        self.assertIn("Test-OCServerOrphanRelay -Server $serverCheck", recover_fn)
        self.assertIn("$proxyFresh = Get-OCProxySnapshot", start_fn)
        self.assertNotIn("catch (_) { exe = ''; }", inspect_js)
        self.assertNotIn("catch (_) { comm = ''; }", inspect_js)
        doc = (ROOT / "docs/OPENCODE-LIFECYCLE.md").read_text(encoding="utf-8")
        for token in ("PARTIAL_ORPHAN_RELAY", "OPENCODE_START_RELAY_PROCESSES_REMAIN",
                      "EACCES", "ENOENT", "ESRCH"):
            self.assertIn(token, doc)


if __name__ == "__main__":
    unittest.main()
