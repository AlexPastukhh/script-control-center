#requires -Version 5.1
<#
Script Center adapter for the new Effective Work Dashboard app (browser-tab primary).

Delegates to the owning launcher in the sibling fortis-workspace Git clone:

    effective-work\app\scripts\Start-DashboardApp.ps1 -Docker

Normal browser-tab primary launch needs only Node.js 22+ on Windows
(node.exe on PATH or EW2_NODE_BIN) and Mirror Pull of merged fortis-workspace
main (committed text dist/ + Node loopback host). No Electron artifact
download, SHA256 digest, dependency install/build or re-import is required for normal
updates: Start-DashboardApp.ps1 -Docker starts the local loopback host and
opens the default browser tab. If Node 22+ is missing/old the owning launcher
prints a friendly prerequisite/install hint (no hidden legacy fallback).

Optional legacy Electron packaged launch is explicit -Electron fallback only
(artifact/EW2_DASHBOARD_APP_EXE deferred). -ForceLegacy starts legacy
effective-work\windows\Dashboard.ps1 -Docker; the existing Effective Work -
Dashboard entry remains legacy rollback.

This adapter never pulls or builds Git source, never downloads GitHub
artifacts, never installs dependencies and never runs Docker lifecycle
commands. Mode "window" keeps launcher messages visible.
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
    [switch]$Electron,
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
    if ($ForceLegacy) {
        Write-Output 'EFFWORK_APP_LAUNCHER_REQUESTED: legacy fallback (-ForceLegacy)'
    } elseif ($Electron) {
        Write-Output 'EFFWORK_APP_LAUNCHER_OPTIONAL_ELECTRON: explicit optional packaged Electron fallback requested (-Electron)'
    } else {
        Write-Output 'EFFWORK_APP_LAUNCHER_BROWSER: browser-tab primary via Start-DashboardApp.ps1 -Docker (Node.js 22+ required; no artifact download/npm build needed after Mirror Pull)'
    }
    # Use hashtable splatting: array splatting a string like '-Docker' binds it
    # as a positional value to an early string parameter (Snapshot) instead of a switch.
    $launchParams = @{}
    if ($Fixture) { $launchParams['Fixture'] = $true }
    elseif ($Snapshot) { $launchParams['Snapshot'] = $Snapshot }
    elseif ($Workspace) { $launchParams['Workspace'] = $Workspace }
    else { $launchParams['Docker'] = $true }
    if ($Port -gt 0) { $launchParams['Port'] = $Port }
    if ($Electron) { $launchParams['Electron'] = $true }
    if ($ForceLegacy) { $launchParams['ForceLegacy'] = $true }
    if ($WhatIfLaunch) { $launchParams['WhatIfLaunch'] = $true }
    & $launcher @launchParams
    if ($LASTEXITCODE -ne 0) { throw ('EFFWORK_APP_LAUNCH_FAILED: exit code ' + $LASTEXITCODE) }
} catch {
    [Console]::Error.WriteLine('EFFWORK_APP_LAUNCH_ERROR: ' + $_.Exception.Message)
    exit 1
}
