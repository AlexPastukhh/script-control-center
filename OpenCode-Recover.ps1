#requires -Version 5.1
<#
Script Catalog entry: OpenCode - Recover (window).
Diagnoses partial/stale/legacy states and restores only confirmed known states.
Never kills unconfirmed or legacy processes, never starts Docker, never deletes
configuration/DPAPI/TLS/data. May prompt interactively for the OpenCode Server
password when Proxy/Server readiness verification requires it.
#>
[CmdletBinding()]
param(
    [string]$GoExecutable = '',
    [string]$GoExecutableSha256 = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'OpenCode-Lifecycle.ps1') -Action 'Recover' `
    -GoExecutable $GoExecutable -GoExecutableSha256 $GoExecutableSha256
exit $LASTEXITCODE
