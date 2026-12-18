"""Static Linux-only contracts for OpenCode Lifecycle Script Catalog entries.

Never executes Windows PowerShell, Docker, OpenCode, Proxy, or a live endpoint.
"""
from pathlib import Path
import hashlib
import re
import unittest

ROOT = Path(__file__).resolve().parent
CORE = ROOT / "OpenCode-Lifecycle.ps1"
PROXY = ROOT / "opencode-proxy"
HELPERS = PROXY / "helpers"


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
        self.assertNotIn("Read-Host -Prompt $Prompt", core.replace("Read-Host -Prompt $Prompt -AsSecureString", ""))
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


if __name__ == "__main__":
    unittest.main()
