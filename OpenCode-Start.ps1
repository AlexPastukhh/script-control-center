#requires -Version 5.1
<#
Script Catalog entry: OpenCode - Start (window).
Manual start only; no autostart. Prompts interactively for the OpenCode Server
password only when Server/Proxy must start; never persists it. Keeps the visible
supervisor window open while the HTTPS Proxy runs. Stop OpenCode only via the
separate OpenCode-Stop operation, not generic Script Center Stop/Profile Stop.
#>
[CmdletBinding()]
param(
    [string]$GoExecutable = '',
    [string]$GoExecutableSha256 = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'OpenCode-Lifecycle.ps1') -Action 'Start' `
    -GoExecutable $GoExecutable -GoExecutableSha256 $GoExecutableSha256
exit $LASTEXITCODE
