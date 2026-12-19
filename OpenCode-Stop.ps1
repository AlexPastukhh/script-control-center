#requires -Version 5.1
<#
Script Catalog entry: OpenCode - Stop (window).
Separate owner operation for graceful Proxy + Server shutdown. Prompts
interactively for the OpenCode Server password when active-work verification
requires it; never persists it and never uses generic Script Center Stop.
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'OpenCode-Lifecycle.ps1') -Action 'Stop'
exit $LASTEXITCODE
