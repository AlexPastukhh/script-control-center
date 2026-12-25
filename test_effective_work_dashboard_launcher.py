"""Source-only contract for the Effective Work v2 Script Center launcher."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent


class EffectiveWorkDashboardLauncherTest(unittest.TestCase):
    def test_prefers_effective_work_v2_without_changing_v1(self):
        source = (ROOT / "Effective-Work-Dashboard.ps1").read_text("utf-8-sig")
        workspace = source.index(r"Repos\fortis-workspace\effective-work\windows\Dashboard.ps1")
        v2 = source.index(r"Repos\effective-work-v2\windows\Dashboard.ps1")
        v1 = source.index(r"Repos\effective-work\windows\Dashboard.ps1")
        self.assertLess(workspace, v2, "workspace-repository v2 source must be preferred")
        self.assertLess(v2, v1, "v2 must be selected before the legacy v1 fallback")
        for marker in (
            "#requires -Version 5.1",
            "EFFWORK_WINDOWS_ONLY",
            "desktop-linux",
            "fortis-repo-test",
            "-Docker",
            "/api/autochat/response-finished",
            "/api/autochat/poll",
            "/api/autochat/ack",
        ):
            with self.subTest(marker=marker):
                self.assertIn(marker, source)
        for banned in (
            "docker cp",
            "docker exec",
            "docker run",
            "docker start",
            "docker stop",
            "git pull",
            "git fetch",
            "Invoke-Expression",
            "Install-Module",
            "Expand-Archive",
        ):
            with self.subTest(banned=banned):
                self.assertNotIn(banned, source)


if __name__ == "__main__":
    unittest.main()
