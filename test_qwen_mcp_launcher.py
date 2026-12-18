"""Linux-only static checks for retired Qwen SSE Script Catalog sources.

Never executes Windows PowerShell, Docker, uv, Qwen or a live proxy.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parent


class QwenSseRetirementContract(unittest.TestCase):
    def test_launcher_is_exact_fail_closed_tombstone(self):
        raw = (ROOT / 'Start-Qwen-Fortis-MCP.ps1').read_bytes()
        self.assertTrue(raw.startswith(b'\xef\xbb\xbf'))
        code = raw.decode('utf-8-sig')
        lines = [line for line in code.splitlines() if line.strip()]
        self.assertEqual(len(lines), 2)
        self.assertEqual(lines[0], '#requires -Version 5.1')
        self.assertRegex(
            lines[1],
            r"^throw 'FORTIS_QWEN_LEGACY_SSE_RETIRED: Start-Qwen-Fortis-MCP\.ps1 "
            r"was retired from production\. No Qwen CDP/SSE launcher was started\. "
            r"Backup: [^']*'$",
        )
        for forbidden in (
            'mcp-proxy', 'uv tool run', 'docker', '18765', '19222',
            '127.0.0.1', 'fortis-repo-test', 'desktop-commander',
            'Get-NetTCPConnection', 'py.exe', 'remote-debugging',
            'Start-Process', 'Invoke-Expression', 'Remove-Item', 'taskkill',
            'Stop-Process', 'git pull', 'git fetch', 'git clone',
        ):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, code)

    def test_import_manifest_has_no_active_record(self):
        raw = (ROOT / 'TEXT-IMPORT-QWEN-MCP.txt').read_bytes()
        self.assertTrue(raw.startswith(b'\xef\xbb\xbf'))
        text = raw.decode('utf-8-sig')
        self.assertIn('RETIRED', text)
        self.assertIn('FORTIS_QWEN_LEGACY_SSE_RETIRED', text)
        self.assertIn('qwen-fortis/stdio', text)
        active = [
            line.strip() for line in text.splitlines()
            if line.strip() and not line.lstrip().startswith('#')
        ]
        self.assertEqual(active, [])
        self.assertNotIn('@app\\', text)
        self.assertNotIn(' | ', text)

    def test_scc_sources_do_not_launch_qwen_sse_cdp_or_touch_stdio_state(self):
        ui = (ROOT / 'ScriptCatalog.cs').read_text(encoding='utf-8-sig')
        self.assertNotIn('Start-Qwen-Fortis-MCP.ps1', ui)
        self.assertIn('ImportFromText()', ui)
        for path in sorted(list(ROOT.glob('*.ps1')) + [ROOT / 'ScriptCatalog.cs', ROOT / 'ControlCenter.cs']):
            text = path.read_text(encoding='utf-8-sig')
            for forbidden in (
                '18765', '19222', 'mcp-proxy', 'remote-debugging',
                'QwenStdioPilot', 'runtime-lease.lock',
                'FortisQwenStdio.Lifecycle', 'autoApprove', 'localStorage',
            ):
                with self.subTest(path=path.name, forbidden=forbidden):
                    self.assertNotIn(forbidden, text)

    def test_paired_updater_rejects_sse_reactivation(self):
        updater = (ROOT / 'tools' / 'Update-Windows-ControlCenter.ps1').read_text(encoding='utf-8-sig')
        for marker in (
            'Start-Qwen-Fortis-MCP.ps1', 'TEXT-IMPORT-QWEN-MCP.txt',
            'FORTIS_QWEN_LEGACY_SSE_RETIRED', 'qwenLauncherText',
            'qwenImportActive', 'refusing Script Center update',
        ):
            self.assertIn(marker, updater)
        self.assertIn('No worker or service starts', updater)
        for forbidden in ('18765', '19222', 'mcp-proxy', 'remote-debugging', 'QwenStdioPilot'):
            self.assertNotIn(forbidden, updater)
        docs = (ROOT / 'docs' / 'GIT-WINDOWS-SOURCE-OF-TRUTH.md').read_text(encoding='utf-8')
        for phrase in ('FORTIS_QWEN_LEGACY_SSE_RETIRED', 'TEXT-IMPORT-QWEN-MCP.txt', 'Qwen STDIO state/lifecycle'):
            self.assertIn(phrase, docs)

    def test_documentation_covers_retirement_and_stdio_boundary(self):
        doc = (ROOT / 'docs' / 'QWEN-MCP-LAUNCHER.md').read_text(encoding='utf-8')
        for phrase in (
            'FORTIS_QWEN_LEGACY_SSE_RETIRED', 'TEXT-IMPORT-QWEN-MCP.txt',
            'catalog.xml', 'profiles.xml', 'Update-Windows-ControlCenter.ps1',
            '--remote-debugging-*', 'qwen-fortis/stdio', 'QwenStdioPilot',
            'managed-state.json', 'runtime-lease.lock', 'Allow in this chat',
            'автоодобрение', 'UI-модификации', '18765', '19222',
            'не изменяет Windows', 'не выполняет', 'публикацию',
        ):
            with self.subTest(phrase=phrase):
                self.assertIn(phrase, doc)
        catalog = (ROOT / 'docs' / 'use-cases' / 'script-catalog.md').read_text(encoding='utf-8-sig')
        for phrase in ('FORTIS_QWEN_LEGACY_SSE_RETIRED', 'qwen-fortis/stdio', 'без CDP', 'STDIO'):
            self.assertIn(phrase, catalog)
        windows = (ROOT / 'docs' / 'use-cases' / 'windows-update.md').read_text(encoding='utf-8-sig')
        for phrase in ('FORTIS_QWEN_LEGACY_SSE_RETIRED', 'qwen-fortis/stdio', 'не импортирует и не запускает'):
            self.assertIn(phrase, windows)
        readme = (ROOT / 'README.md').read_text(encoding='utf-8-sig')
        for phrase in ('Start-Qwen-Fortis-MCP.ps1', 'qwen-fortis/stdio', 'without CDP'):
            self.assertIn(phrase, readme)


if __name__ == '__main__':
    unittest.main()
