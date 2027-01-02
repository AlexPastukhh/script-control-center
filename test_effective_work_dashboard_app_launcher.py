"""Source-only contract for the new Effective Work Dashboard app Script Center launcher."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent


class EffectiveWorkDashboardAppLauncherTest(unittest.TestCase):
    def test_delegates_to_owning_app_launcher_without_duplicating_or_mutating(self):
        source = (ROOT / "Effective-Work-Dashboard-App.ps1").read_text("utf-8-sig")
        for marker in (
            "#requires -Version 5.1",
            "EFFWORK_APP_WINDOWS_ONLY",
            "Repos\\fortis-workspace",
            r"effective-work\app\scripts\Start-DashboardApp.ps1",
            "EFFWORK_APP_LAUNCHER_MISSING",
            "EFFWORK_APP_LAUNCHER_BROWSER",
            "browser-tab primary",
            "Node.js 22+",
            "no artifact download",
            "EW2_NODE_BIN",
            "-Electron",
            "-Docker",
            "$launchParams = @{}",
            "$launchParams['Docker'] = $true",
            "$launchParams['Electron'] = $true",
            "$launchParams['ForceLegacy'] = $true",
            "$launchParams['WhatIfLaunch'] = $true",
            "& $launcher @launchParams",
        ):
            with self.subTest(marker=marker):
                self.assertIn(marker, source)
        self.assertNotIn("EFFWORK_APP_PACKAGE_NOT_FOUND", source, "browser primary must not require or warn about missing Electron package")
        self.assertNotIn("@launchArgs", source, "array splatting turns '-Docker' into Snapshot positional value")
        self.assertNotIn("$launchArgs", source)
        for banned in (
            "git pull",
            "git fetch",
            "git clone",
            "Invoke-Expression",
            "Invoke-WebRequest",
            "Start-BitsTransfer",
            "Expand-Archive",
            "Install-Module",
            "docker run",
            "docker start",
            "docker stop",
            "docker cp",
            "docker exec",
            "npm install",
            "npm ci",
            "npm run",
            "Start-Process",
        ):
            with self.subTest(banned=banned):
                self.assertNotIn(banned, source)

    def test_manual_import_entry_is_separate_from_legacy_entry(self):
        text = (ROOT / "TEXT-IMPORT-EFFECTIVE-WORK-APP.txt").read_text("utf-8-sig")
        self.assertIn(
            "Effective Work — Dashboard (App) | @app\\Effective-Work-Dashboard-App.ps1 | window",
            text,
        )
        self.assertIn("legacy rollback", text)
        legacy_text = (ROOT / "TEXT-IMPORT-EFFECTIVE-WORK.txt").read_text("utf-8-sig")
        self.assertIn("Effective Work — Dashboard | @app\\Effective-Work-Dashboard.ps1 | window", legacy_text)
        legacy_source = (ROOT / "Effective-Work-Dashboard.ps1").read_text("utf-8-sig")
        self.assertIn(r"effective-work\windows\Dashboard.ps1", legacy_source)
        self.assertNotIn("Start-DashboardApp.ps1", legacy_source)

    def test_docs_describe_new_entry_and_update_flow(self):
        readme = (ROOT / "README.md").read_text("utf-8-sig")
        for marker in (
            "Effective-Work-Dashboard-App.ps1",
            "TEXT-IMPORT-EFFECTIVE-WORK-APP.txt",
            "browser-tab primary",
            "Node.js 22+",
            "EW2_NODE_BIN",
            "no Electron artifact",
            "no re-import",
            "-Electron",
            "legacy",
        ):
            self.assertIn(marker, readme)
        usecase = (ROOT / "docs" / "use-cases" / "script-catalog.md").read_text("utf-8-sig")
        self.assertIn("Effective Work Dashboard (App)", usecase)
        self.assertIn("TEXT-IMPORT-EFFECTIVE-WORK-APP.txt", usecase)
        self.assertIn("browser-tab primary", usecase)
        self.assertIn("Node.js 22+", usecase)
        self.assertIn("no Electron", usecase)


if __name__ == "__main__":
    unittest.main()
