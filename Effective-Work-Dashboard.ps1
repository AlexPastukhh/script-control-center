#requires -Version 5.1
<#
Script Center adapter for the Effective Work v2 Dashboard.
Launches the WinForms dashboard with Docker mode, without any interactive pause.
Never builds Docker images, creates volumes, clones, pulls or installs anything.

The dashboard reads dashboard.json from fortis-repo-test container in read-only
Docker mode every 5 seconds and displays task tree, statuses, and recent sessions.

Auto-chat feature: for a linked ChatGPT conversation and an active watched task,
the dashboard listener on 127.0.0.1:18760 accepts response-finished events and
serves one-shot send commands to the Tampermonkey userscript under the v2
protocol. The launcher prefers the workspace-repository effective-work source
(`Repos\fortis-workspace\effective-work\windows\Dashboard.ps1`), then standalone
effective-work-v2 locations, and keeps a read-only v1 fallback.
#>
$ErrorActionPreference = 'Stop'
try {
    if ($env:OS -ne 'Windows_NT') { throw 'EFFWORK_WINDOWS_ONLY: run on Windows.' }
    
    # Prefer Effective Work v2; keep the existing v1 locations as a fallback.
    $candidates = @(
        (Join-Path $env:USERPROFILE 'Repos\fortis-workspace\effective-work\windows\Dashboard.ps1'),
        (Join-Path $env:USERPROFILE 'Repos\effective-work-v2\windows\Dashboard.ps1'),
        (Join-Path $env:USERPROFILE 'Repos\fortis-workspace\Workfiles\effective-work-v2\windows\Dashboard.ps1'),
        (Join-Path $PSScriptRoot 'effective-work-v2\windows\Dashboard.ps1'),
        (Join-Path $env:USERPROFILE 'Repos\effective-work\windows\Dashboard.ps1'),
        (Join-Path $env:USERPROFILE 'Repos\fortis-workspace\Workfiles\effective-work\windows\Dashboard.ps1'),
        (Join-Path $PSScriptRoot 'effective-work\windows\Dashboard.ps1')
    )
    
    $dashboard = $null
    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $dashboard = $path
            break
        }
    }
    
    if (-not $dashboard) {
        throw "EFFWORK_DASHBOARD_MISSING: expected Dashboard.ps1 in one of:`r`n" + 
              ($candidates -join "`r`n") + "`r`n" +
              "Install the effective-work-v2 dashboard or adjust the path in this launcher."
    }
    
    $windowsPowerShell = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $windowsPowerShell -PathType Leaf)) {
        throw 'EFFWORK_POWERSHELL_MISSING: Windows PowerShell 5.1 not found.'
    }
    
    # Verify Docker Desktop is running with the expected context
    $dockerPath = $null
    try {
        $dockerPath = (Get-Command docker.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    } catch {
        throw 'EFFWORK_DOCKER_MISSING: Docker Desktop CLI not found in PATH.'
    }
    
    $context = & $dockerPath context show 2>&1
    if ($LASTEXITCODE -ne 0 -or $context -ne 'desktop-linux') {
        throw "EFFWORK_DOCKER_CONTEXT: expected 'desktop-linux', got '$context'. Run: docker context use desktop-linux"
    }
    
    # Verify the fortis-repo-test container is running
    $repoCheck = & $dockerPath --context desktop-linux inspect --type container --format '{{.Id}}|{{.Name}}|{{.State.Running}}' fortis-repo-test 2>&1
    if ($LASTEXITCODE -ne 0 -or $repoCheck -notmatch '^[a-f0-9]{64}\|/fortis-repo-test\|true$') {
        throw "EFFWORK_REPO_MISSING: fortis-repo-test container not running or identity mismatch.`r`nGot: $repoCheck"
    }
    
    Write-Output "Effective Work: starting dashboard from $dashboard"
    Write-Output "Effective Work: Docker context desktop-linux verified, fortis-repo-test running"
    Write-Output "Effective Work: auto-chat HTTP listener will bind to 127.0.0.1:18760"
    Write-Output "Effective Work: Tampermonkey userscript uses http://127.0.0.1:18760/api/autochat/response-finished, http://127.0.0.1:18760/api/autochat/poll and http://127.0.0.1:18760/api/autochat/ack"
    
    & $windowsPowerShell -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File $dashboard -Docker
    if ($LASTEXITCODE -ne 0) { throw "EFFWORK_DASHBOARD_FAILED: exit code $LASTEXITCODE" }
} catch {
    [Console]::Error.WriteLine('EFFECTIVE_WORK_LAUNCH_ERROR: ' + $_.Exception.Message)
    exit 1
}
