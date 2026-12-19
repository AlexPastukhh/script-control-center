#requires -Version 5.1
<#
Script Catalog entry: OpenCode - Status (hidden, read-only).
Never starts an OpenCode Server, proxy, Docker container, or background service.
Never prompts for or prints secrets.
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'OpenCode-Lifecycle.ps1') -Action 'Status'
exit $LASTEXITCODE
