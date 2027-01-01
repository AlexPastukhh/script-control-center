#requires -Version 5.1
<#
Script Center adapter for the new Effective Work Dashboard app (Electron/Node).

Launches the packaged Windows app from the sibling fortis-workspace Git clone
through the owning launcher

    effective-work\app\scripts\Start-DashboardApp.ps1 -Docker

The owning launcher selects EW2_DASHBOARD_APP_EXE or the packaged executable
under effective-work\app\release\FortisEffectiveWorkDashboard-win32-* and
explicitly falls back to legacy effective-work\windows\Dashboard.ps1 -Docker
when no packaged app is installed.

This adapter never pulls or builds Git source, never downloads GitHub artifacts,
never installs dependencies and never runs Docker lifecycle commands. Keep the
Windows fortis-workspace clone updated (Mirror Pull) and refresh the
dashboard-app-win32-x64 artifact in app\release (or set EW2_DASHBOARD_APP_EXE)
to use a newer app build. The existing Effective Work - Dashboard registration
remains the legacy fallback/rollback entry.
Register in Script Catalog with mode "window".
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = (Join-Path $env:USERPROFILE 'Repos\fortis-workspace'),
    [switch]$Docker,
    [switch]$Fixture,
    [string]$Snapshot = '',
    [string]$Workspace = '',
    [int]$Port = 0,
    [switch]$ForceLegacy,
    [switch]$WhatIfLaunch
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
try {
    if ($env:OS -ne 'Windows_NT') { throw 'EFFWORK_APP_WINDOWS_ONLY: run on Windows.' }
    if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
        throw ('EFFWORK_APP_CLONE_MISSING: ' + $RepoRoot +
            '. Mirror Pull the approved fortis-workspace main to Windows first.')
    }
    $launcher = Join-Path $RepoRoot 'effective-work\app\scripts\Start-DashboardApp.ps1'
    if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
        throw ('EFFWORK_APP_LAUNCHER_MISSING: ' + $launcher +
            '. Update the Windows fortis-workspace clone to merged main first.')
    }
    $appRoot = Join-Path $RepoRoot 'effective-work\app'
    $exe = $null
    if ($env:EW2_DASHBOARD_APP_EXE -and (Test-Path -LiteralPath $env:EW2_DASHBOARD_APP_EXE -PathType Leaf)) {
        $exe = $env:EW2_DASHBOARD_APP_EXE
    }
    if (-not $exe) {
        foreach ($arch in @('win32-x64', 'win32-ia32')) {
            $candidate = Join-Path $appRoot ('release\FortisEffectiveWorkDashboard-' + $arch + '\FortisEffectiveWorkDashboard.exe')
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $exe = $candidate
                break
            }
        }
    }
    if ($ForceLegacy) {
        Write-Output 'EFFWORK_APP_LAUNCHER_REQUESTED: legacy fallback (-ForceLegacy)'
    } elseif ($exe) {
        Write-Output ('EFFWORK_APP_LAUNCHER_PACKAGE: ' + $exe)
    } else {
        Write-Output ('EFFWORK_APP_PACKAGE_NOT_FOUND: no packaged app under ' + (Join-Path $appRoot 'release') +
            ' and EW2_DASHBOARD_APP_EXE is not set; Start-DashboardApp will use explicit legacy fallback. ' +
            'Install the latest dashboard-app-win32-x64 artifact from GitHub Actions (job windows-package on main) ' +
            'or build the package locally per effective-work/app/README.md, then retry.')
    }
    # Use hashtable splatting: array splatting a string like '-Docker' binds it
    # as a positional value to an early string parameter (Snapshot) instead of a switch.
    $launchParams = @{}
    if ($Fixture) { $launchParams['Fixture'] = $true }
    elseif ($Snapshot) { $launchParams['Snapshot'] = $Snapshot }
    elseif ($Workspace) { $launchParams['Workspace'] = $Workspace }
    else { $launchParams['Docker'] = $true }
    if ($Port -gt 0) { $launchParams['Port'] = $Port }
    if ($ForceLegacy) { $launchParams['ForceLegacy'] = $true }
    if ($WhatIfLaunch) { $launchParams['WhatIfLaunch'] = $true }
    & $launcher @launchParams
    if ($LASTEXITCODE -ne 0) { throw ('EFFWORK_APP_LAUNCH_FAILED: exit code ' + $LASTEXITCODE) }
} catch {
    [Console]::Error.WriteLine('EFFWORK_APP_LAUNCH_ERROR: ' + $_.Exception.Message)
    exit 1
}
