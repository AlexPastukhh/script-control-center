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
            "EW2_DASHBOARD_APP_EXE",
            r"release\FortisEffectiveWorkDashboard-",
            "EFFWORK_APP_LAUNCHER_MISSING",
            "EFFWORK_APP_PACKAGE_NOT_FOUND",
            "-Docker",
            "$launchParams = @{}",
            "$launchParams['Docker'] = $true",
            "$launchParams['ForceLegacy'] = $true",
            "$launchParams['WhatIfLaunch'] = $true",
            "& $launcher @launchParams",
        ):
            with self.subTest(marker=marker):
                self.assertIn(marker, source)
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
        self.assertIn("Effective-Work-Dashboard-App.ps1", readme)
        self.assertIn("TEXT-IMPORT-EFFECTIVE-WORK-APP.txt", readme)
        self.assertIn("dashboard-app-win32-x64", readme)
        self.assertIn("legacy", readme.lower())
        usecase = (ROOT / "docs" / "use-cases" / "script-catalog.md").read_text("utf-8-sig")
        self.assertIn("Effective Work Dashboard (App)", usecase)
        self.assertIn("TEXT-IMPORT-EFFECTIVE-WORK-APP.txt", usecase)


if __name__ == "__main__":
    unittest.main()
