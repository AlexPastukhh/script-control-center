#requires -Version 5.1
# Isolated synthetic tests for OpenCode Lifecycle. Runs on pwsh or Windows PowerShell 5.1.
# No Docker, container, Server, Proxy, network, or production state is touched.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$TempRoot = Join-Path ([IO.Path]::GetTempPath()) ('opencode-lifecycle-test-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $TempRoot -Force
$OldLocal = $env:LOCALAPPDATA
$OldProfile = $env:USERPROFILE
$OldTmp = $env:TMPDIR
$env:LOCALAPPDATA = Join-Path $TempRoot 'localappdata'
$env:USERPROFILE = Join-Path $TempRoot 'userprofile'
$env:TMPDIR = Join-Path $TempRoot 'tmp'
$null = New-Item -ItemType Directory -Path $env:LOCALAPPDATA -Force
$null = New-Item -ItemType Directory -Path $env:USERPROFILE -Force
$null = New-Item -ItemType Directory -Path $env:TMPDIR -Force

. (Join-Path $Here 'OpenCode-Lifecycle.ps1') -Action Functions
$script:OCPollIntervalMs = 10
$script:OCServerReadyTimeoutMs = 300
$script:OCProxyReadyTimeoutMs = 200
$script:OCStopProxyTimeoutMs = 300
$script:OCStopServerTimeoutMs = 300
$script:RealEnsureOCPilotTLS = (Get-Command Ensure-OCPilotTLS -CommandType Function).ScriptBlock
$script:RealGetOCListenerPort = (Get-Command Get-OCListenerPort -CommandType Function).ScriptBlock
$script:RealReadOCPlainSecret = (Get-Command Read-OCPlainSecret -CommandType Function).ScriptBlock
$script:RealGetOCProxyProcesses = (Get-Command Get-OCProxyProcesses -CommandType Function).ScriptBlock
$script:RealWaitOCProxyInstanceStopped = (Get-Command Wait-OCProxyInstanceStopped -CommandType Function).ScriptBlock

$script:TestCount = 0
function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw ('OC_TEST_FAILED: ' + $Message) }; $script:TestCount++ }
function Assert-Equal { param($Actual, $Expected, [string]$Message) if ([string]$Actual -cne [string]$Expected) { throw ('OC_TEST_FAILED: ' + $Message + ' actual=' + [string]$Actual + ' expected=' + [string]$Expected) }; $script:TestCount++ }
function Assert-Match { param([string]$Text, [string]$Pattern, [string]$Message) if ($Text -cnotmatch $Pattern) { throw ('OC_TEST_FAILED: ' + $Message + ' text=' + $Text) }; $script:TestCount++ }
function Assert-ThrowsCode {
    param([scriptblock]$Action, [string]$Expected)
    $Hit = $false; $Code = ''
    try { & $Action | Out-Null } catch { $Hit = $true; $Code = Get-OCExceptionCode $_ }
    if (-not $Hit) { throw ('OC_TEST_EXPECTED_THROW: ' + $Expected) }
    if ($Code -cne $Expected) { throw ('OC_TEST_WRONG_THROW: expected=' + $Expected + ' actual=' + $Code) }
    $script:TestCount++
}
function Assert-NoSecret {
    param($Value, [string]$Secret, [string]$Message)
    $text = if ($Value -is [array]) { ($Value -join "`n") } else { [string]$Value }
    if (-not [string]::IsNullOrEmpty($Secret) -and $text.Contains($Secret)) { throw ('OC_TEST_SECRET_LEAK: ' + $Message) }
    $script:TestCount++
}

# Override Windows-only ACL checks; reparse checks remain active for stale-state symlink tests.
function Set-OCPrivateAcl {
    param([string]$Path, [string]$Label, [bool]$Directory)
    if ($null -ne $script:Sim) {
        $script:Sim.AclSetCount = [int]($script:Sim.AclSetCount) + 1
        $script:Sim.AclSetLabels = @($script:Sim.AclSetLabels) + @([string]$Label)
    }
}
function Assert-OCPrivateAcl {
    param([string]$Path, [string]$Label)
    if (-not (Test-Path -LiteralPath $Path)) { throw ('OPENCODE_ACL_MISSING=' + $Label) }
    if ($null -ne $script:Sim -and -not [string]::IsNullOrEmpty([string]$script:Sim.AclFailLabel) -and
        [string]$script:Sim.AclFailLabel -ceq [string]$Label) {
        throw ('OPENCODE_ACL_TEST_FAILURE=' + $Label)
    }
}

function Write-OCDpapiFile {
    param([string]$Path, [string]$PlainText)
    if ($PlainText -cnotmatch '^[A-Za-z0-9_-]{43}$') { throw 'OPENCODE_WINDOWS_AUTH_SECRET_INVALID' }
    $encoded = 'TESTDPAPI:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($PlainText))
    Write-OCPrivateTextFileAtomic -Path $Path -Label 'windows-auth-dpapi' -Text $encoded
}
function Read-OCDpapiFile {
    param([string]$Path)
    Assert-OCPrivateFile -Path $Path -Label 'windows-auth-dpapi'
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if (-not $text.StartsWith('TESTDPAPI:')) { throw 'OPENCODE_WINDOWS_AUTH_DPAPI_INVALID' }
    try { $plain = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($text.Substring(10))) } catch { throw 'OPENCODE_WINDOWS_AUTH_DPAPI_INVALID' }
    if ($plain -cnotmatch '^[A-Za-z0-9_-]{43}$') { throw 'OPENCODE_WINDOWS_AUTH_DPAPI_INVALID' }
    return $plain
}

function Test-OCPilotCATrusted { param([string]$Thumbprint) return [bool]($script:Sim.TlsTrusted) }
function Get-OCPilotTLSMetadata {
    param($Paths)
    $ca = Join-Path $Paths.TLSRoot 'ca.crt'
    $cert = Join-Path $Paths.TLSRoot 'server.crt'
    $key = Join-Path $Paths.TLSRoot 'server.key'
    Assert-OCPrivateFile -Path $ca -Label 'tls-ca'
    Assert-OCPrivateFile -Path $cert -Label 'tls-server-cert'
    Assert-OCPrivateFile -Path $key -Label 'tls-server-key'
    return [pscustomobject]@{
        CA = $ca; Cert = $cert; Key = $key;
        CADERSHA256 = (Get-OCFileSha256 -Path $ca); CAPEMFileSHA256 = (Get-OCFileSha256 -Path $ca);
        CAThumbprint = 'A' * 40; Trusted = [bool]($script:Sim.TlsTrusted)
    }
}
function Ensure-OCPilotTLS {
    param($Paths, [string]$ProxyExe)
    if (-not $script:Sim.TlsTrusted) { throw 'OPENCODE_PROXY_TLS_CA_NOT_TRUSTED' }
    Initialize-OCPrivateDirectory -Path $Paths.TLSRoot -Label 'tls-root'
    foreach ($name in @('ca.crt','server.crt','server.key')) {
        $path = Join-Path $Paths.TLSRoot $name
        if (-not (Test-Path -LiteralPath $path)) {
            [IO.File]::WriteAllText($path, ('TEST-TLS-' + $name), (New-Object Text.UTF8Encoding($false)))
        }
        Protect-OCPrivateFile -Path $path -Label ('tls-' + $name)
    }
    return Get-OCPilotTLSMetadata -Paths $Paths
}
function Assert-OCGoPreflight {
    param($Paths, [string]$GoExecutable, [string]$GoExecutableSha256)
    if ($script:Sim.GoPreflightFail) { throw 'OPENCODE_GO_EXECUTABLE_REQUIRED' }
    return 'TEST-GO'
}
function Build-OCProxyBinary {
    param($Paths, [string]$GoExecutable, [string]$GoExecutableSha256)
    if ($script:Sim.BuildFail) { throw 'OPENCODE_PROXY_GO_BUILD_FAILED' }
    Initialize-OCPilotState -Paths $Paths
    if (-not (Test-Path -LiteralPath $Paths.ProxyExe)) {
        [IO.File]::WriteAllText($Paths.ProxyExe, 'TEST-PROXY-BINARY', (New-Object Text.UTF8Encoding($false)))
    }
    Protect-OCPrivateFile -Path $Paths.ProxyExe -Label 'proxy-exe'
    return $Paths.ProxyExe
}
function Get-OCGuardSnapshot { param([bool]$RequireRunning) if ($script:Sim.GuardFail) { throw 'OPENCODE_GUARD_OR_CONTAINER_FAILED' }; return $script:Sim.Guard }

function Reset-Sim {
    $script:Paths = Get-OCPaths
    if (Test-Path -LiteralPath $script:Paths.StateRoot) { Remove-Item -LiteralPath $script:Paths.StateRoot -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $env:LOCALAPPDATA -Force
    $script:Sim = [pscustomobject]@{
        GuardFail = $false
        Guard = [pscustomobject]@{
            DockerPath = 'C:\Docker\docker.exe'; DockerContext = 'desktop-linux';
            DockerEndpoint = 'npipe:////./pipe/dockerDesktopLinuxEngine';
            ContainerId = ('a' * 64); LinuxUser = '1000:1000'; LinuxNodePath = '/usr/local/bin/node';
            Running = $true; LinuxSecurityVerified = $true; DirectEntryAvailable = $true
        }
        Server = $null; NextPid = 5000; DuplicateServer = $false; Descendants = @();
        ExtraOpenCode = @(); ExtraListeners = @(); RelayProcesses = @();
        NextProxyPid = 7000; ProxyProcesses = @(); Listeners = @(); SupervisorPresent = $true;
        TlsTrusted = $true; BuildFail = $false; GoPreflightFail = $false;
        StartFail = $false; TerminateIgnore = $false; StopProxyTimeout = $false;
        OnProxyStopped = $null; LockBusy = $false; LockAcquireCount = 0; LockReleaseCount = 0;
        AclSetCount = 0; AclSetLabels = @(); AclFailLabel = '';
        RawListenerRows = @(); RawListenerError = $false;
        ConfirmationCount = 0; ConfirmationYes = $true; ConfirmationFail = $false; OnConfirm = $null;
        InspectOverride = $null;
        Password = 'OPENCODE_TEST_CANARY_PASSWORD_9f3a'; PromptCount = 0; PromptFail = $false; OnPrompt = $null;
        NodeCalls = @{ inspect = 0; probe = 0; start = 0; terminate = 0 };
        ProxyProcessStartFail = $false; LastProxyConfig = $null; LastProxyProcess = $null;
        StopRequests = @(); TerminateCalls = 0; StartCalls = 0; HttpCalls = 0;
        HttpMode = 'ok'; ProxyInfoPid = $null; ProxyInfoVersion = '2.5.1';
        ActiveSessions = 0; RunningShells = 0; PendingPermissions = 0; PendingForms = 0;
        OnProxyProcessQuery = $null; ProxyQueryCount = 0; CimItems = @();
        ProxyOwnerSid = 'S-1-5-21-TEST'; ProxySessionId = 1;
        ProcessStateMap = @{}; VanishedPidMap = @{};
        Events = New-Object System.Collections.ArrayList
        Probe = [pscustomobject]@{
            AuthFail = $false; FailAll = $false; InfoFail = $false; UnauthFail = $false;
            Active = 0; Shell = 0; Permission = 0; Form = 0; ShapeInvalid = $false;
            PidOverride = $null; Version = '2.5.1'
        }
    }
}

function New-SimServer {
    param([int]$ProcessId = 5000, [string]$StartTicks = '111111')
    return [pscustomobject]@{ Pid = $ProcessId; StartTicks = $StartTicks; Uid = 1000 }
}

function New-SimCimProcess {
    param([int]$ProcessId, [string]$ExecutablePath = '', [string]$InvokeError = '', $OwnerResult = $null)
    $item = @{
        ProcessId = $ProcessId
        ExecutablePath = $ExecutablePath
        _InvokeError = $InvokeError
        _OwnerResult = $OwnerResult
    }
    $item | Add-Member -MemberType ScriptMethod -Name InvokeMethod -Value {
        param($name, $a, $b)
        if (-not [string]::IsNullOrEmpty([string]$this['_InvokeError'])) { throw [string]$this['_InvokeError'] }
        return $this['_OwnerResult']
    }
    $item | Add-Member -MemberType ScriptMethod -Name Dispose -Value { param() }
    return $item
}

function Add-SimManagedProxy {
    param([int]$ProxyId = 7000, [int]$ServerPid = 5000, [string]$InstanceId = ('b' * 64), [string]$ContainerId = ('a' * 64), [bool]$Supervisor = $true)
    Initialize-OCPilotState -Paths $script:Paths
    $null = Ensure-OCPilotTLS -Paths $script:Paths -ProxyExe $script:Paths.ProxyExe
    if (-not (Test-Path -LiteralPath $script:Paths.AuthSecretFile)) {
        Write-OCDpapiFile -Path $script:Paths.AuthSecretFile -PlainText ('W' * 43)
    }
    if (-not (Test-Path -LiteralPath $script:Paths.ProxyExe)) {
        [IO.File]::WriteAllText($script:Paths.ProxyExe, 'TEST-PROXY-BINARY', (New-Object Text.UTF8Encoding($false)))
        Protect-OCPrivateFile -Path $script:Paths.ProxyExe -Label 'proxy-exe'
    }
    $started = [DateTime]::UtcNow
    $stopPath = Get-OCStopRequestPath -Paths $script:Paths -InstanceId $InstanceId
    $supProcess = [Diagnostics.Process]::GetCurrentProcess()
    try { $supStart = $supProcess.StartTime.ToUniversalTime() } finally { $supProcess.Dispose() }
    $meta = [ordered]@{
        schemaVersion = 1; instanceId = $InstanceId; protocolVersion = 1; pid = $ProxyId;
        processStartUtc = $started.ToString('o', [Globalization.CultureInfo]::InvariantCulture);
        executablePath = $script:Paths.ProxyExe; executableSha256 = (Get-OCFileSha256 -Path $script:Paths.ProxyExe);
        stopRequestPath = $stopPath; supervisorPid = $PID;
        supervisorStartUtc = $supStart.ToString('o', [Globalization.CultureInfo]::InvariantCulture);
        containerId = $ContainerId; startedAtUtc = (Get-OCUtcNowText)
    }
    Write-OCProxyInstanceMetadata -Paths $script:Paths -Metadata $meta
    $script:Sim.ProxyProcesses = @([pscustomobject]@{
        Pid = $ProxyId; ExecutablePath = $script:Paths.ProxyExe; PathMatches = $true;
        OwnerMatches = $true; SessionMatches = $true; StartTimeUtc = $started
    })
    $script:Sim.Listeners = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 14096; OwningProcess = $ProxyId })
    $script:Sim.SupervisorPresent = $Supervisor
    $mock = [pscustomobject]@{ Id = $ProxyId; StartTime = $started; ExitCode = 0; HasExited = $false }
    $mock | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param() }
    $script:Sim.LastProxyProcess = $mock
}

# Synthetic production seams

function Read-OCPlainSecret {
    param([string]$Prompt)
    $script:Sim.PromptCount++
    if ($script:Sim.PromptFail) { throw 'OPENCODE_PASSWORD_REQUIRED' }
    if ($null -ne $script:Sim.OnPrompt) { & $script:Sim.OnPrompt }
    return [string]($script:Sim.Password)
}

function Read-OCConfirmation {
    param([string]$Prompt)
    $script:Sim.ConfirmationCount = [int]($script:Sim.ConfirmationCount) + 1
    if ($script:Sim.ConfirmationFail) { throw 'OPENCODE_CONFIRMATION_UNAVAILABLE' }
    if ($null -ne $script:Sim.OnConfirm) { & $script:Sim.OnConfirm }
    return [bool]$script:Sim.ConfirmationYes
}

function Get-OCNetTcpConnectionRows {
    if ($script:Sim.RawListenerError) { throw 'OPENCODE_LISTENER_INSPECTION_FAILED' }
    return @($script:Sim.RawListenerRows)
}

function Enter-OCLifecycleMutex {
    if ($script:Sim.LockBusy) { throw 'OPENCODE_LIFECYCLE_BUSY' }
    $script:Sim.LockBusy = $true
    $script:Sim.LockAcquireCount++
    return [pscustomobject]@{ Owned = $true }
}
function Exit-OCLifecycleMutex {
    param($Lock)
    if ($null -ne $Lock -and $Lock.Owned) {
        $Lock.Owned = $false
        $script:Sim.LockBusy = $false
        $script:Sim.LockReleaseCount++
    }
}

function Get-OCProxyProcesses {
    param($Paths)
    if ($null -ne $script:Sim.OnProxyProcessQuery) { & $script:Sim.OnProxyProcessQuery }
    return @($script:Sim.ProxyProcesses)
}
function Get-OCProxyCimItems { return [pscustomobject]@{ Items = @($script:Sim.CimItems); Searcher = $null } }
function Get-OCCurrentOwnerSid { return [string]$script:Sim.ProxyOwnerSid }
function Get-OCCurrentSessionId { return [int]$script:Sim.ProxySessionId }
function Test-OCProcessVanished {
    param([int]$ProcessId)
    if ($script:Sim.VanishedPidMap.ContainsKey([int]$ProcessId)) {
        return [bool]$script:Sim.VanishedPidMap[[int]$ProcessId]
    }
    return $false
}
function Get-OCProcessByIdState {
    param([int]$ProcessId)
    if ($script:Sim.ProcessStateMap.ContainsKey([int]$ProcessId)) {
        $value = $script:Sim.ProcessStateMap[[int]$ProcessId]
        if ($value -is [System.Exception]) { throw $value }
        return $value
    }
    return [pscustomobject]@{ Exists = $false; StartTimeUtc = $null; SessionId = 0 }
}
function Get-OCListenerPort {
    param([int]$Port)
    return @($script:Sim.Listeners | Where-Object { [int]$_.LocalPort -eq $Port })
}
function Test-OCSupervisorPresent { param($Metadata) return [bool]($script:Sim.SupervisorPresent) }

function Invoke-OCContainerNode {
    param($Guard, $Paths, [string]$Mode, $InputObject = $null, [int]$TimeoutMs = 15000)
    if ($script:Sim.NodeCalls.ContainsKey($Mode)) { $script:Sim.NodeCalls[$Mode]++ }
    [void]$script:Sim.Events.Add($Mode)
    if ($Mode -eq 'inspect') {
        if ($null -ne $script:Sim.InspectOverride) { return $script:Sim.InspectOverride }
        $exact = @()
        if ($null -ne $script:Sim.Server) {
            $desc = @($script:Sim.Descendants)
            $exact += [pscustomobject]@{
                pid = [int]($script:Sim.Server.Pid); ppid = 0; uid = 1000;
                startTicks = [string]($script:Sim.Server.StartTicks); descendants = @($desc)
            }
        }
        if ($script:Sim.DuplicateServer -and $null -ne $script:Sim.Server) {
            $exact += [pscustomobject]@{
                pid = ([int]($script:Sim.Server.Pid) + 1); ppid = 0; uid = 1000;
                startTicks = '999999'; descendants = @()
            }
        }
        $listeners = @()
        if ($null -ne $script:Sim.Server) {
            $listeners += [pscustomobject]@{
                family = 'tcp'; address = '127.0.0.1'; port = 4096; pid = [int]($script:Sim.Server.Pid)
            }
        }
        $listeners += @($script:Sim.ExtraListeners)
        return [pscustomobject]@{
            ok = $true; exactServers = @($exact); extraOpenCode = @($script:Sim.ExtraOpenCode);
            listeners = @($listeners); relayProcesses = @($script:Sim.RelayProcesses)
        }
    }
    if ($Mode -eq 'probe') {
        if ($script:Sim.Probe.FailAll) { return [pscustomobject]@{ ok = $false; error = 'PROBE_HELPER_FAILED' } }
        $unauth = if ($script:Sim.Probe.UnauthFail) { [pscustomobject]@{ ok = $false; code = 'UNAUTH_ACCEPTED' } } else { [pscustomobject]@{ ok = $true } }
        if (-not $unauth.ok) {
            return [pscustomobject]@{
                ok = $true; unauth = $unauth; info = [pscustomobject]@{ ok = $false; code = 'UNAUTH_CHECK_FAILED' }
                active = [pscustomobject]@{ ok = $false; code = 'SKIPPED' }; shell = [pscustomobject]@{ ok = $false; code = 'SKIPPED' }
                permission = [pscustomobject]@{ ok = $false; code = 'SKIPPED' }; form = [pscustomobject]@{ ok = $false; code = 'SKIPPED' }
            }
        }
        $infoOk = (-not $script:Sim.Probe.AuthFail) -and (-not $script:Sim.Probe.InfoFail)
        $code = if ($script:Sim.Probe.AuthFail) { 'AUTH_FAILED' } elseif ($script:Sim.Probe.InfoFail) { 'NETWORK_ERROR' } else { '' }
        $info = if ($infoOk) {
            $pidVal = if ($null -ne $script:Sim.Probe.PidOverride) { [int]($script:Sim.Probe.PidOverride) }
                      elseif ($null -ne $script:Sim.Server) { [int]($script:Sim.Server.Pid) } else { 0 }
            [pscustomobject]@{ ok = $true; version = [string]($script:Sim.Probe.Version); pid = $pidVal }
        } else { [pscustomobject]@{ ok = $false; code = $code } }
        $subOk = $infoOk -and (-not $script:Sim.Probe.ShapeInvalid)
        $active = if ($subOk) { [pscustomobject]@{ ok = $true; count = [int]($script:Sim.Probe.Active) } } else { [pscustomobject]@{ ok = $false; code = 'SKIPPED' } }
        $shell = if ($subOk) { [pscustomobject]@{ ok = $true; count = [int]($script:Sim.Probe.Shell) } } else { [pscustomobject]@{ ok = $false; code = 'SKIPPED' } }
        $perm = if ($subOk) { [pscustomobject]@{ ok = $true; count = [int]($script:Sim.Probe.Permission) } } else { [pscustomobject]@{ ok = $false; code = 'SKIPPED' } }
        $form = if ($subOk) { [pscustomobject]@{ ok = $true; count = [int]($script:Sim.Probe.Form) } } else { [pscustomobject]@{ ok = $false; code = 'SKIPPED' } }
        return [pscustomobject]@{ ok = $true; unauth = $unauth; info = $info; active = $active; shell = $shell; permission = $perm; form = $form }
    }
    if ($Mode -eq 'start') {
        $script:Sim.StartCalls++
        if ($script:Sim.StartFail) { return [pscustomobject]@{ ok = $false; error = 'SPAWN_FAILED' } }
        $pidVal = [int]($script:Sim.NextPid)
        $script:Sim.NextPid++
        $script:Sim.Server = New-SimServer -ProcessId $pidVal -StartTicks ([string](100000 + $pidVal))
        $script:Sim.Probe.AuthFail = $false; $script:Sim.Probe.FailAll = $false; $script:Sim.Probe.InfoFail = $false
        return [pscustomobject]@{ ok = $true; pid = $pidVal }
    }
    if ($Mode -eq 'terminate') {
        $script:Sim.TerminateCalls++
        $pidVal = [int]$InputObject.expectedPid
        $ticks = [string]$InputObject.expectedStartTicks
        if ($null -eq $script:Sim.Server -or [int]($script:Sim.Server.Pid) -ne $pidVal -or [string]($script:Sim.Server.StartTicks) -cne $ticks) {
            return [pscustomobject]@{ ok = $false; error = 'SERVER_IDENTITY_MISMATCH' }
        }
        if (-not $script:Sim.TerminateIgnore) { $script:Sim.Server = $null }
        return [pscustomobject]@{ ok = $true; pid = $pidVal }
    }
    throw 'OPENCODE_TEST_UNKNOWN_MODE'
}

function Start-OCProxyHostProcess {
    param($Paths, [string]$ProxyExe, [string]$ConfigJson)
    if ($script:Sim.ProxyProcessStartFail) { throw 'OPENCODE_PROXY_START_FAILED' }
    $cfg = ConvertFrom-Json -InputObject $ConfigJson
    $script:Sim.LastProxyConfig = $cfg
    $pidVal = [int]($script:Sim.NextProxyPid)
    $script:Sim.NextProxyPid++
    $started = [DateTime]::UtcNow
    $mock = [pscustomobject]@{ Id = $pidVal; StartTime = $started; ExitCode = 0; HasExited = $false }
    $mock | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param() }
    $script:Sim.LastProxyProcess = $mock
    $script:Sim.ProxyProcesses = @($script:Sim.ProxyProcesses) + @([pscustomobject]@{
        Pid = $pidVal; ExecutablePath = $ProxyExe; PathMatches = $true;
        OwnerMatches = $true; SessionMatches = $true; StartTimeUtc = $started
    })
    $script:Sim.Listeners = @($script:Sim.Listeners) + @([pscustomobject]@{
        LocalAddress = '127.0.0.1'; LocalPort = 14096; OwningProcess = $pidVal
    })
    return $mock
}

function Wait-OCProxyInstanceStopped {
    param($Paths, $Guard, $Snapshot, [int]$TimeoutMs = 15000)
    if ($script:Sim.StopProxyTimeout) { throw 'OPENCODE_STOP_PROXY_TIMEOUT' }
    $stopPath = Get-OCStopRequestPath -Paths $Paths -InstanceId ([string]$Snapshot.Metadata.InstanceId)
    if (-not (Test-Path -LiteralPath $stopPath)) { throw 'OPENCODE_TEST_STOP_REQUEST_MISSING' }
    $req = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($stopPath, [Text.Encoding]::UTF8))
    if ([int]$req.schemaVersion -ne 1 -or [string]$req.instanceId -cne [string]$Snapshot.Metadata.InstanceId -or
        [int]$req.pid -ne [int]$Snapshot.Metadata.Pid -or [string]$req.action -cne 'stop') {
        throw 'OPENCODE_TEST_STOP_REQUEST_INVALID'
    }
    $script:Sim.StopRequests = @($script:Sim.StopRequests) + @($req)
    Remove-Item -LiteralPath $stopPath -Force
    $pidVal = [int]$Snapshot.Metadata.Pid
    $script:Sim.ProxyProcesses = @($script:Sim.ProxyProcesses | Where-Object { [int]$_.Pid -ne $pidVal })
    $script:Sim.Listeners = @($script:Sim.Listeners | Where-Object { [int]$_.OwningProcess -ne $pidVal })
    if ($null -ne $script:Sim.OnProxyStopped) { & $script:Sim.OnProxyStopped }
    return Get-OCProxySnapshot -Paths $Paths -Guard $Guard
}

function Invoke-OCProxyHttp {
    param([string]$Path, [string]$Username = 'opencode', [string]$Password = '', [int]$TimeoutMs = 5000)
    $script:Sim.HttpCalls++
    $mode = [string]($script:Sim.HttpMode)
    $challenge = [pscustomobject]@{
        StatusCode = 401; Body = 'Unauthorized'; ContentType = 'text/plain';
        WwwAuthenticate = 'Basic realm="Fortis OpenCode Proxy", charset="UTF-8"'; ErrorCode = ''
    }
    if ([string]::IsNullOrEmpty($Password)) {
        if ($mode -ceq 'challenge_invalid') {
            return [pscustomobject]@{ StatusCode = 200; Body = '<html>SPA</html>'; ContentType = 'text/html'; WwwAuthenticate = ''; ErrorCode = '' }
        }
        return $challenge
    }
    if ($mode -ceq 'windows_auth_fail') {
        return [pscustomobject]@{ StatusCode = 401; Body = 'Unauthorized'; ContentType = 'text/plain'; WwwAuthenticate = 'Basic realm="Fortis OpenCode Proxy"'; ErrorCode = '' }
    }
    if ($mode -ceq 'upstream_auth_fail') {
        return [pscustomobject]@{ StatusCode = 401; Body = '{"_tag":"UnauthorizedError","message":"Authentication required"}'; ContentType = 'application/json'; WwwAuthenticate = 'Basic realm="Secure Area"'; ErrorCode = '' }
    }
    if ($mode -ceq 'upstream_down' -or $null -eq $script:Sim.Server) {
        return [pscustomobject]@{ StatusCode = 502; Body = 'Bad Gateway'; ContentType = 'text/plain'; WwwAuthenticate = ''; ErrorCode = '' }
    }
    if ($mode -ceq 'html200') {
        return [pscustomobject]@{ StatusCode = 200; Body = '<!doctype html><html>SPA</html>'; ContentType = 'text/html'; WwwAuthenticate = ''; ErrorCode = '' }
    }
    if ($mode -ceq 'invalid_json') {
        return [pscustomobject]@{ StatusCode = 200; Body = '{broken'; ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
    }
    if ($mode -ceq 'bad_active_shape' -and $Path -ceq '/api/session/active') {
        return [pscustomobject]@{ StatusCode = 200; Body = '{"data":[]}'; ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
    }
    if ($mode -ceq 'endpoint_fail' -and $Path -ceq '/api/shell') {
        return [pscustomobject]@{ StatusCode = 500; Body = '{}'; ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
    }
    switch ($Path) {
        '/api/info' {
            $pidVal = if ($null -ne $script:Sim.ProxyInfoPid) { [int]($script:Sim.ProxyInfoPid) } else { [int]($script:Sim.Server.Pid) }
            $obj = [ordered]@{ version = [string]($script:Sim.ProxyInfoVersion); pid = $pidVal; urls = @('http://127.0.0.1:4096') }
            return [pscustomobject]@{ StatusCode = 200; Body = (ConvertTo-Json -InputObject $obj -Compress); ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
        }
        '/api/session/active' {
            $data = [ordered]@{}
            for ($i = 0; $i -lt [int]($script:Sim.ActiveSessions); $i++) { $data['s' + $i] = @{ type = 'running' } }
            return [pscustomobject]@{ StatusCode = 200; Body = (ConvertTo-Json -InputObject ([ordered]@{ data = $data }) -Compress -Depth 5); ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
        }
        '/api/shell' {
            $arr = @()
            for ($i = 0; $i -lt [int]($script:Sim.RunningShells); $i++) { $arr += @{ id = 'sh' + $i } }
            return [pscustomobject]@{ StatusCode = 200; Body = (ConvertTo-Json -InputObject ([ordered]@{ data = @($arr) }) -Compress -Depth 5); ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
        }
        '/api/permission/request' {
            $arr = @()
            for ($i = 0; $i -lt [int]($script:Sim.PendingPermissions); $i++) { $arr += @{ id = 'p' + $i } }
            return [pscustomobject]@{ StatusCode = 200; Body = (ConvertTo-Json -InputObject ([ordered]@{ data = @($arr) }) -Compress -Depth 5); ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
        }
        '/api/form' {
            $arr = @()
            for ($i = 0; $i -lt [int]($script:Sim.PendingForms); $i++) { $arr += @{ id = 'f' + $i } }
            return [pscustomobject]@{ StatusCode = 200; Body = (ConvertTo-Json -InputObject ([ordered]@{ data = @($arr) }) -Compress -Depth 5); ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
        }
    }
    return [pscustomobject]@{ StatusCode = 404; Body = '{}'; ContentType = 'application/json'; WwwAuthenticate = ''; ErrorCode = '' }
}

function Invoke-SimStart {
    return Invoke-OCStartTransition -Paths $script:Paths -Guard $script:Sim.Guard `
        -GoExecutable 'C:\trusted\go.exe' -GoExecutableSha256 ('1' * 64)
}
function Invoke-SimStop { return Invoke-OCStopAction -Paths $script:Paths -Guard $script:Sim.Guard }
function Invoke-SimRecover {
    return Invoke-OCRecoverTransition -Paths $script:Paths -Guard $script:Sim.Guard `
        -GoExecutable 'C:\trusted\go.exe' -GoExecutableSha256 ('1' * 64)
}
function Invoke-SimStatus { return Invoke-OCLifecycleStatus -Paths $script:Paths -Guard $script:Sim.Guard }
function Get-SimFileTexts {
    param([string]$Root)
    $parts = @()
    if (-not (Test-Path -LiteralPath $Root)) { return @() }
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction Stop)) {
        if ($f.Length -le 1048576) {
            try { $parts += [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8) } catch { }
        }
    }
    return $parts
}


function New-FakeTLSProxyScript {
    param($Paths)
    $scriptPath = Join-Path $Paths.StateRoot 'fake-tls-proxy.ps1'
    $marker = Join-Path $Paths.StateRoot 'fake-tls-invoked.marker'
    $escapedMarker = $marker.Replace("'", "''")
    $content = @"
`$ErrorActionPreference = 'Stop'
`$tls = `$args[`$args.Count - 1]
[IO.File]::WriteAllText('$escapedMarker', 'invoked')
foreach (`$name in @('ca.crt','server.crt','server.key')) {
    `$path = Join-Path `$tls `$name
    if (-not (Test-Path -LiteralPath `$path)) {
        [IO.File]::WriteAllText(`$path, ('TEST-TLS-' + `$name), (New-Object System.Text.UTF8Encoding(`$false)))
    }
}
Write-Output 'TLS_CA_DER_SHA256=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
Write-Output 'TLS_CA_PEM_SHA256=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
Write-Output 'TLS_CA_THUMBPRINT=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
"@
    [IO.File]::WriteAllText($scriptPath, $content, (New-Object System.Text.UTF8Encoding($false)))
    return $scriptPath
}

try {
    # 1. Clean stopped status; no temp/server/HTTP/CLI.
    Reset-Sim
    $r = Invoke-SimStatus
    Assert-Equal $r.Status 'STOPPED_CLEAN' 'clean stopped status'
    Assert-Equal $r.ExitCode 0 'clean stopped exit 0'
    Assert-Equal $script:Sim.HttpCalls 0 'status performs no HTTP when stopped'
    $inspectBefore = [int]($script:Sim.NodeCalls.inspect)
    $script:Sim.Guard.Running = $false
    $r = Invoke-SimStatus
    Assert-Equal $r.Status 'STOPPED_CONTAINER_STOPPED' 'container stopped status'
    Assert-Equal $r.Fields['RELAY_PROCESSES'] 'UNKNOWN' 'uninspected container reports unknown relay count'
    Assert-Equal $script:Sim.NodeCalls.inspect $inspectBefore 'container stopped status does not inspect Linux processes'

    # 2. Clean Start, secret handling, DPAPI/TLS preservation, idempotent repeated Start/Status.
    Reset-Sim
    $r = Invoke-SimStart
    Assert-True $r.WaitRequired 'start requires supervisor wait'
    Assert-Equal $r.Status 'RUNNING_HEALTHY' 'start healthy'
    Assert-Equal $r.Fields['SERVER_VERSION'] '2.5.1' 'start reports checked server version'
    Assert-Equal $r.Fields['AUTH_WINDOWS'] 'OK' 'start reports checked Windows auth'
    Assert-Equal $r.Fields['AUTH_UPSTREAM'] 'OK' 'start reports checked upstream auth'
    Assert-Equal $r.Fields['ACTIVE_SESSIONS'] '0' 'start reports checked active session count'
    Assert-Equal $r.Fields['RUNNING_SHELLS'] '0' 'start reports checked running shell count'
    Assert-Equal $r.Fields['PENDING_PERMISSIONS'] '0' 'start reports checked pending permission count'
    Assert-Equal $r.Fields['PENDING_FORMS'] '0' 'start reports checked pending form count'
    Assert-Equal $script:Sim.PromptCount 1 'start prompts once'
    Assert-True (-not $script:Sim.LockBusy) 'start releases lifecycle mutex before WaitForExit'
    Assert-Equal $script:Sim.LockAcquireCount 1 'one transition lock'
    Assert-Equal $script:Sim.LockReleaseCount 1 'one transition release'
    Assert-True ($null -ne $script:Sim.LastProxyConfig) 'proxy config delivered through stdin seam'
    Assert-Equal ([int]($script:Sim.LastProxyConfig.maxClientConnections)) 16 'proxy config maxClientConnections 16'
    Assert-Equal ([int]($script:Sim.LastProxyConfig.maxChildProcesses)) 16 'proxy config maxChildProcesses 16'
    Assert-True ([string]($script:Sim.LastProxyConfig.instanceId) -cmatch '^[0-9a-f]{64}$') 'instance id 64 hex'
    Assert-True ([string]($script:Sim.LastProxyConfig.stopRequestFile) -cmatch ('proxy-' + [regex]::Escape([string]($script:Sim.LastProxyConfig.instanceId)) + '\.stop$')) 'stop file bound to instance'
    $secretTexts = Get-SimFileTexts -Root $script:Paths.StateRoot
    Assert-NoSecret $secretTexts $script:Sim.Password 'OpenCode password never persisted under state root'
    $outputSecrets = @($r.Lines) + @($r.Fields.Values)
    Assert-NoSecret $outputSecrets $script:Sim.Password 'OpenCode password never printed in action fields/lines'
    if ($null -ne $script:Sim.LastProxyConfig.authPassword) { Assert-NoSecret $outputSecrets ([string]($script:Sim.LastProxyConfig.authPassword)) 'Windows password never printed' }
    $dpapiHash = (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile)
    $tlsHash = (Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'server.key'))
    $rStatus = Invoke-SimStatus
    Assert-Equal $rStatus.Status 'RUNNING_HEALTHY' 'status healthy after start'
    Assert-Equal $rStatus.Fields['PROXY_SUPERVISOR'] 'PRESENT' 'supervisor present'
    $serverPid = [int]($script:Sim.Server.Pid)
    $rStart2 = Invoke-SimStart
    Assert-Equal $rStart2.Status 'ALREADY_RUNNING' 'second start idempotent'
    Assert-True (-not $rStart2.WaitRequired) 'idempotent start does not wait'
    Assert-Equal $script:Sim.PromptCount 1 'second start does not prompt'
    Assert-Equal $script:Sim.StartCalls 1 'second start does not start Server'
    Assert-Equal $script:Sim.NextProxyPid 7001 'second start does not start another Proxy'
    Assert-Equal $serverPid ([int]($script:Sim.Server.Pid)) 'server PID unchanged'
    Assert-Equal $dpapiHash (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile) 'DPAPI secret not overwritten by second start'
    $rRecover = Invoke-SimRecover
    Assert-Equal $rRecover.Status 'RUNNING_HEALTHY' 'recover healthy no-op'
    Assert-True (-not $rRecover.WaitRequired) 'recover healthy no-op does not wait'

    # 3. Existing DPAPI secret is reused, not rotated.
    Reset-Sim
    Initialize-OCPilotState -Paths $script:Paths
    $existing = 'EXISTING_WINDOWS_AUTH_SECRET_1234567890abcd'
    $existing = $existing.Substring(0, 43).PadRight(43, 'x')
    Write-OCDpapiFile -Path $script:Paths.AuthSecretFile -PlainText $existing
    $preDpapi = Get-OCFileSha256 -Path $script:Paths.AuthSecretFile
    $r = Invoke-SimStart
    Assert-Equal (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile) $preDpapi 'existing DPAPI file bytes preserved'
    Assert-Equal ([string]($script:Sim.LastProxyConfig.authPassword)) $existing 'existing Windows auth secret reused'
    Assert-Equal $script:Sim.PromptCount 1 'OpenCode password still interactive only'
    Assert-NoSecret (Get-SimFileTexts -Root $script:Paths.StateRoot) $script:Sim.Password 'OpenCode password not in state files after reuse'

    # 4. Partial start: proxy readiness failure cleans own proxy and leaves Server only; Recover restores Proxy without stopping Server.
    Reset-Sim
    $script:Sim.HttpMode = 'html200'
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_PARTIAL_SERVER_ONLY'
    Assert-True ($null -ne $script:Sim.Server) 'Server remains after partial start'
    $savedServer = $script:Sim.Server
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'failed Proxy was gracefully requested to stop'
    Assert-Equal @($script:Sim.Listeners).Count 0 'failed Proxy listener removed'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.InstanceFile)) 'failed Proxy metadata cleaned'
    Assert-True (-not $script:Sim.LockBusy) 'mutex released after partial start'
    $rStatus = Invoke-SimStatus
    Assert-Equal $rStatus.Status 'PARTIAL_SERVER_ONLY' 'status reports server-only partial'
    Assert-Equal $script:Sim.PromptCount 1 'status does not prompt'
    $script:Sim.HttpMode = 'ok'
    $script:Sim.Events.Clear()
    $rRec = Invoke-SimRecover
    Assert-True $rRec.WaitRequired 'recover missing proxy waits'
    Assert-Equal $rRec.Status 'RUNNING_HEALTHY' 'recover missing proxy healthy'
    Assert-Equal $script:Sim.PromptCount 2 'recover missing proxy prompts for OpenCode password'
    Assert-Equal $script:Sim.StartCalls 1 'recover missing proxy did not start Server'
    Assert-Equal $script:Sim.TerminateCalls 0 'recover missing proxy did not stop Server'
    Assert-Equal ([int]($script:Sim.Server.Pid)) ([int]($savedServer.Pid)) 'healthy Server PID preserved'
    Assert-Equal $script:Sim.LockAcquireCount $script:Sim.LockReleaseCount 'mutex balanced on recover wait'

    # 5. Start server failure before Proxy; no proxy started.
    Reset-Sim
    $script:Sim.StartFail = $true
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_SERVER_FAILED'
    Assert-True ($null -eq $script:Sim.Server) 'no Server after failed start'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'no Proxy after failed Server start'
    Assert-True (-not $script:Sim.LockBusy) 'mutex released after start failure'

    # 6. Start partial states fail closed without prompt/duplicates.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_PARTIAL_USE_RECOVER'
    Assert-Equal $script:Sim.PromptCount 0 'partial server-only Start does not prompt'
    Assert-Equal $script:Sim.StartCalls 0 'partial server-only Start does not start duplicate Server'
    Reset-Sim
    $script:Sim.Server = $null
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_PARTIAL_USE_RECOVER'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'no duplicate Proxy'

    # 7. Legacy Proxy detection and one-time owner transition (no auto kill/runtime change).
    foreach ($Case in @('Status','Start','Stop','Recover')) {
        Reset-Sim
        $script:Sim.Server = New-SimServer
        Initialize-OCPilotState -Paths $script:Paths
        $null = Ensure-OCPilotTLS -Paths $script:Paths -ProxyExe $script:Paths.ProxyExe
        [IO.File]::WriteAllText($script:Paths.ProxyExe, 'TEST-PROXY-BINARY', (New-Object Text.UTF8Encoding($false)))
        $legacyStart = [DateTime]::UtcNow.AddMinutes(-5)
        $script:Sim.ProxyProcesses = @([pscustomobject]@{ Pid = 7777; ExecutablePath = $script:Paths.ProxyExe; PathMatches = $true; OwnerMatches = $true; SessionMatches = $true; StartTimeUtc = $legacyStart })
        $script:Sim.Listeners = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 14096; OwningProcess = 7777 })
        $beforeMeta = Test-Path -LiteralPath $script:Paths.InstanceFile
        if ($Case -eq 'Status') {
            $res = Invoke-SimStatus
            Assert-Equal $res.Status 'LEGACY_PROXY_DETECTED' 'legacy status detected'
            Assert-Equal $res.Fields['LEGACY_PROXY'] '1' 'legacy marker'
        } elseif ($Case -eq 'Start') {
            Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_LEGACY_PROXY_DETECTED'
        } elseif ($Case -eq 'Stop') {
            Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_LEGACY_PROXY_DETECTED'
        } else {
            Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_LEGACY_PROXY_DETECTED'
        }
        Assert-Equal $script:Sim.HttpCalls 0 ('legacy Proxy never authenticated/contacted for ' + $Case)
        Assert-Equal $script:Sim.PromptCount 0 ('legacy case does not prompt for ' + $Case)
        Assert-Equal @($script:Sim.StopRequests).Count 0 ('legacy case writes no stop request for ' + $Case)
        Assert-Equal @($script:Sim.ProxyProcesses).Count 1 ('legacy process never killed for ' + $Case)
        Assert-Equal $script:Sim.TerminateCalls 0 ('legacy case never stops Server for ' + $Case)
        Assert-Equal (Test-Path -LiteralPath $script:Paths.InstanceFile) $beforeMeta ('legacy case leaves lifecycle metadata unchanged for ' + $Case)
    }
    # After owner Ctrl+C (manual): legacy process/listener gone, healthy Server preserved; Recover starts new Proxy.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Initialize-OCPilotState -Paths $script:Paths
    [IO.File]::WriteAllText($script:Paths.ProxyExe, 'TEST-PROXY-BINARY', (New-Object Text.UTF8Encoding($false)))
    $null = Ensure-OCPilotTLS -Paths $script:Paths -ProxyExe $script:Paths.ProxyExe
    Write-OCPrivateTextFileAtomic -Path $script:Paths.AuthSecretFile -Label 'windows-auth-dpapi' -Text ('TESTDPAPI:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(('S' * 43))))
    $dpapiHash = Get-OCFileSha256 -Path $script:Paths.AuthSecretFile
    $tlsHash = Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'server.key')
    $r = Invoke-SimRecover
    Assert-True $r.WaitRequired 'post-legacy recover starts new Proxy'
    Assert-Equal $r.Status 'RUNNING_HEALTHY' 'post-legacy recover healthy'
    Assert-Equal $script:Sim.TerminateCalls 0 'post-legacy recover did not stop healthy Server'
    Assert-Equal $script:Sim.StartCalls 0 'post-legacy recover did not start another Server'
    Assert-Equal $dpapiHash (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile) 'legacy transition preserves DPAPI'
    Assert-Equal $tlsHash (Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'server.key')) 'legacy transition preserves TLS'

    # 8. Stop active-work gate refuses all active signals and unknown API without mutation.
    Reset-Sim
    $null = Invoke-SimStart
    $promptsBefore = $script:Sim.PromptCount
    $activeCases = @(
        @{ Prop = 'Active'; Value = 1; Code = 'OPENCODE_STOP_ACTIVE_SESSIONS' },
        @{ Prop = 'Shell'; Value = 1; Code = 'OPENCODE_STOP_ACTIVE_SHELLS' },
        @{ Prop = 'Permission'; Value = 1; Code = 'OPENCODE_STOP_PENDING_PERMISSIONS' },
        @{ Prop = 'Form'; Value = 1; Code = 'OPENCODE_STOP_PENDING_FORMS' },
        @{ Prop = 'ShapeInvalid'; Value = $true; Code = 'OPENCODE_STOP_ACTIVE_CHECK_UNKNOWN' },
        @{ Prop = 'AuthFail'; Value = $true; Code = 'OPENCODE_STOP_ACTIVE_CHECK_UNKNOWN' },
        @{ Prop = 'FailAll'; Value = $true; Code = 'OPENCODE_STOP_ACTIVE_CHECK_UNKNOWN' }
    )
    foreach ($ac in $activeCases) {
        $script:Sim.Probe.Active = 0; $script:Sim.Probe.Shell = 0; $script:Sim.Probe.Permission = 0; $script:Sim.Probe.Form = 0
        $script:Sim.Probe.ShapeInvalid = $false; $script:Sim.Probe.AuthFail = $false; $script:Sim.Probe.FailAll = $false
        $script:Sim.Probe.($ac.Prop) = $ac.Value
        Assert-ThrowsCode { Invoke-SimStop } $ac.Code
        Assert-Equal @($script:Sim.ProxyProcesses).Count 1 ('Proxy unchanged after blocked Stop ' + $ac.Code)
        Assert-True ($null -ne $script:Sim.Server) 'Server unchanged after blocked Stop'
        Assert-Equal $script:Sim.TerminateCalls 0 'no Server terminate after blocked Stop'
        Assert-Equal @($script:Sim.StopRequests).Count 0 'no Proxy stop request after blocked Stop'
    }
    $script:Sim.Probe.Active = 0; $script:Sim.Probe.Shell = 0; $script:Sim.Probe.Permission = 0; $script:Sim.Probe.Form = 0
    $script:Sim.Probe.ShapeInvalid = $false; $script:Sim.Probe.AuthFail = $false; $script:Sim.Probe.FailAll = $false
    $script:Sim.Descendants = @([pscustomobject]@{ pid = 6000; ppid = 5000; comm = 'bash' })
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_SERVER_CHILDREN'
    Assert-Equal $script:Sim.TerminateCalls 0 'no terminate with server child'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'no proxy stop with server child'
    $script:Sim.Descendants = @()
    Assert-Equal $script:Sim.LockAcquireCount $script:Sim.LockReleaseCount 'mutex balanced after blocked stops'

    # 9. Stop active recheck after Proxy close refuses to stop Server; second attempt with idle passes.
    Reset-Sim
    $null = Invoke-SimStart
    $serverPid = [int]($script:Sim.Server.Pid)
    $proxyPid = [int]($script:Sim.ProxyProcesses[0].Pid)
    $script:Sim.OnProxyStopped = { param() $script:Sim.Probe.Active = 1 }
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_RECHECK_ACTIVE_WORK'
    Assert-Equal @($script:Sim.StopRequests).Count 1 'recheck test closed Proxy exactly once'
    Assert-Equal ([int]($script:Sim.StopRequests[0].pid)) $proxyPid 'stop request bound to running Proxy PID'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'Proxy stopped before recheck'
    Assert-True ($null -ne $script:Sim.Server) 'Server left running when recheck finds active work'
    Assert-Equal $script:Sim.TerminateCalls 0 'Server not terminated after recheck failure'
    $rStatus = Invoke-SimStatus
    Assert-Equal $rStatus.Status 'PARTIAL_SERVER_ONLY' 'recheck failure leaves diagnosed partial state'
    # Recheck unknown path
    $script:Sim.Probe.Active = 0
    $script:Sim.OnProxyStopped = $null
    # Re-start a proxy via Recover (server preserved) to test unknown recheck too.
    $rRec = Invoke-SimRecover
    Assert-True $rRec.WaitRequired 'recover after partial stop restarts missing Proxy'
    $script:Sim.OnProxyStopped = { param() $script:Sim.Probe.AuthFail = $true }
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_RECHECK_UNKNOWN'
    Assert-True ($null -ne $script:Sim.Server) 'Server remains when recheck API unavailable'
    $script:Sim.Probe.AuthFail = $false
    $script:Sim.OnProxyStopped = $null
    $script:Sim.StopRequests = @()
    # Now Proxy absent, Server present; Stop asks password, checks twice directly, stops Server.
    $r = Invoke-SimStop
    Assert-Equal $r.Status 'STOPPED_CLEAN' 'Stop succeeds when idle'
    Assert-Equal $r.ExitCode 0 'Stop exit 0'
    Assert-True ($null -eq $script:Sim.Server) 'Server stopped'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'Proxy absent'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.InstanceFile)) 'metadata cleaned after stop'
    Assert-NoSecret (Get-SimFileTexts -Root $script:Paths.StateRoot) $script:Sim.Password 'OpenCode password not persisted by Stop'
    Assert-True (-not $script:Sim.LockBusy) 'mutex released after stop'

    # 10. Stop proxy timeout: fail closed, Server remains.
    Reset-Sim
    $null = Invoke-SimStart
    $script:Sim.StopProxyTimeout = $true
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_PROXY_TIMEOUT'
    Assert-True ($null -ne $script:Sim.Server) 'Server stays running on Proxy timeout'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'Proxy remains on stop timeout'
    Assert-Equal $script:Sim.TerminateCalls 0 'no Server terminate on Proxy timeout'
    $script:Sim.StopProxyTimeout = $false
    $r = Invoke-SimStop
    Assert-Equal $r.Status 'STOPPED_CLEAN' 'Stop succeeds after timeout cleared'

    # 11. Stop server timeout: Proxy stopped, Server remains, no SIGKILL.
    Reset-Sim
    $null = Invoke-SimStart
    $script:Sim.TerminateIgnore = $true
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_SERVER_TIMEOUT'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'Proxy stopped before Server timeout'
    Assert-True ($null -ne $script:Sim.Server) 'Server remains after timeout'
    Assert-True (-not $script:Sim.LockBusy) 'mutex released after timeout'
    $script:Sim.TerminateIgnore = $false
    $r = Invoke-SimStop
    Assert-Equal $r.Status 'STOPPED_CLEAN' 'Stop succeeds after timeout cleared'

    # 12. Stop password prompt failure: no mutation.
    Reset-Sim
    $null = Invoke-SimStart
    $script:Sim.PromptFail = $true
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_PASSWORD_REQUIRED'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'Proxy unchanged on password failure'
    Assert-True ($null -ne $script:Sim.Server) 'Server unchanged on password failure'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'no stop request on password failure'
    Assert-Equal $script:Sim.TerminateCalls 0 'no terminate on password failure'
    $script:Sim.PromptFail = $false

    # 13. Status endpoint validation: HTML 200 never PASS; auth/PID/shape failures report partial.
    Reset-Sim
    $null = Invoke-SimStart
    $cases = @(
        @{ Mode = 'html200'; ExpectedHealth = 'UNHEALTHY' },
        @{ Mode = 'invalid_json'; ExpectedHealth = 'UNHEALTHY' },
        @{ Mode = 'challenge_invalid'; ExpectedHealth = 'UNHEALTHY' },
        @{ Mode = 'windows_auth_fail'; ExpectedHealth = 'UNHEALTHY' },
        @{ Mode = 'upstream_auth_fail'; ExpectedHealth = 'UNHEALTHY' },
        @{ Mode = 'upstream_down'; ExpectedHealth = 'UNHEALTHY' },
        @{ Mode = 'endpoint_fail'; ExpectedHealth = 'PROXY_READY' }
    )
    foreach ($c in $cases) {
        $script:Sim.HttpMode = $c.Mode
        $st = Invoke-SimStatus
        Assert-Equal $st.Status 'PARTIAL_UNHEALTHY' ('status partial for ' + $c.Mode)
        if ($c.Mode -eq 'upstream_auth_fail') {
            Assert-Equal $st.Fields['AUTH_WINDOWS'] 'OK' 'upstream auth failure keeps Windows auth OK'
            Assert-Equal $st.Fields['AUTH_UPSTREAM'] 'FAILED' 'upstream auth failure reported'
        }
        if ($c.Mode -eq 'windows_auth_fail') { Assert-Equal $st.Fields['AUTH_WINDOWS'] 'FAILED' 'Windows auth failure reported' }
    }
    $script:Sim.HttpMode = 'ok'
    $script:Sim.ProxyInfoPid = [int]($script:Sim.Server.Pid) + 99
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_UNHEALTHY' 'PID mismatch not healthy'
    $script:Sim.ProxyInfoPid = $null
    $script:Sim.HttpMode = 'bad_active_shape'
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_UNHEALTHY' 'invalid active JSON shape not healthy'
    $script:Sim.HttpMode = 'ok'

    # 14. Stale metadata cleanup, invalid metadata, PID reuse refusal.
    Reset-Sim
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    # No process/listener -> stale metadata.
    $script:Sim.ProxyProcesses = @(); $script:Sim.Listeners = @()
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_STALE_STATE' 'stale metadata diagnosed'
    $r = Invoke-SimRecover
    Assert-Equal $r.Status 'STOPPED_CLEAN' 'recover cleans valid stale metadata to stopped'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.InstanceFile)) 'stale metadata cleaned'
    # Start also cleans stale metadata before clean start.
    Reset-Sim
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.ProxyProcesses = @(); $script:Sim.Listeners = @()
    $r = Invoke-SimStart
    Assert-Equal $r.Status 'RUNNING_HEALTHY' 'start can recover from valid stale metadata'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'start created one Proxy after stale cleanup'
    # PID reuse / start time mismatch -> conflict, no stop.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.ProxyProcesses[0].StartTimeUtc = $script:Sim.ProxyProcesses[0].StartTimeUtc.AddSeconds(-30)
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'CONFLICT_UNKNOWN' 'PID/start-time reuse is conflict'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_CONFLICT_UNKNOWN'
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_CONFLICT_UNKNOWN'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'PID reuse sends no stop request'
    Assert-Equal $script:Sim.TerminateCalls 0 'PID reuse terminates nothing'
    Assert-True (Test-Path -LiteralPath $script:Paths.InstanceFile) 'PID reuse metadata not deleted'
    # Invalid metadata fails closed and is not deleted.
    Reset-Sim
    Initialize-OCPilotState -Paths $script:Paths
    [IO.File]::WriteAllText($script:Paths.InstanceFile, '{bad', (New-Object Text.UTF8Encoding($false)))
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_STALE_STATE' 'invalid metadata diagnosed partial'
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_STALE_STATE_INVALID'
    Assert-True (Test-Path -LiteralPath $script:Paths.InstanceFile) 'invalid metadata not deleted'

    # 15. Orphans/conflicts: duplicate proxy, unknown listener, non-loopback, duplicate server, extra service, relays.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.ProxyProcesses += [pscustomobject]@{ Pid = 7001; ExecutablePath = $script:Paths.ProxyExe; PathMatches = $true; OwnerMatches = $true; SessionMatches = $true; StartTimeUtc = [DateTime]::UtcNow }
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'CONFLICT_UNKNOWN' 'duplicate Proxy conflict'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_CONFLICT_UNKNOWN'
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_CONFLICT_UNKNOWN'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'duplicate proxy no stop request'
    Reset-Sim
    $script:Sim.Server = New-SimServer
    $script:Sim.Listeners = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 14096; OwningProcess = 9999 })
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'CONFLICT_UNKNOWN' 'unknown listener conflict'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_CONFLICT_UNKNOWN'
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.Listeners = @([pscustomobject]@{ LocalAddress = '0.0.0.0'; LocalPort = 14096; OwningProcess = 7000 })
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'CONFLICT_UNKNOWN' 'non-loopback listener conflict'
    Reset-Sim
    $script:Sim.Server = New-SimServer
    $script:Sim.DuplicateServer = $true
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'CONFLICT_UNKNOWN' 'duplicate Server conflict'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_CONFLICT_UNKNOWN'
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.ExtraOpenCode = @([pscustomobject]@{ pid = 5001; ppid = 1; kind = 'service'; startTicks = '1' })
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'CONFLICT_UNKNOWN' 'extra serve --service conflict'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_CONFLICT_UNKNOWN'
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.RelayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1; startTicks = '11' }, [pscustomobject]@{ pid = 9002; ppid = 1; startTicks = '12' })
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'RUNNING_HEALTHY' 'relay processes reported without false conflict'
    Assert-Equal $st.Fields['RELAY_PROCESSES'] '2' 'relay count reported'
    Assert-Equal $script:Sim.NodeCalls.terminate 0 'relay processes never killed'

    # 16. Interrupted supervisor: status/Recover do not force-stop healthy proxy; Stop still works; Start does not duplicate.
    Reset-Sim
    $null = Invoke-SimStart
    $script:Sim.SupervisorPresent = $false
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_RUNNING_SUPERVISOR_ABSENT' 'supervisor absent status partial'
    Assert-Equal $st.Fields['PROXY_SUPERVISOR'] 'ABSENT' 'supervisor absent field'
    $rRec = Invoke-SimRecover
    Assert-Equal $rRec.Status 'PARTIAL_RUNNING_SUPERVISOR_ABSENT' 'recover leaves healthy proxy intact when supervisor absent'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'no forced proxy stop on supervisor absent'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'recover supervisor absent writes no stop request'
    $rStart = Invoke-SimStart
    Assert-Equal $rStart.Status 'PARTIAL_RUNNING_SUPERVISOR_ABSENT' 'repeat Start does not duplicate orphan-supervised proxy'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'still one Proxy'
    $rStop = Invoke-SimStop
    Assert-Equal $rStop.Status 'STOPPED_CLEAN' 'Stop works after supervisor interruption'

    # 17. Mutex transition serialization; Status works while transition lock busy; Wait outside lock.
    Reset-Sim
    $script:Sim.LockBusy = $true
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_LIFECYCLE_BUSY'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_LIFECYCLE_BUSY'
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_LIFECYCLE_BUSY'
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'STOPPED_CLEAN' 'status works while another transition holds mutex'
    $script:Sim.LockBusy = $false
    $r = Invoke-SimStart
    Assert-True $r.WaitRequired 'start waits'
    Assert-True (-not $script:Sim.LockBusy) 'waiting supervisor does not hold mutex'
    Assert-Equal $r.WaitProcess.Id ([int]($script:Sim.ProxyProcesses[0].Pid)) 'WaitProcess is proxy PID'
    # While supervisor is conceptually waiting, separate Stop can acquire transition lock.
    $rStop = Invoke-SimStop
    Assert-Equal $rStop.Status 'STOPPED_CLEAN' 'separate Stop works while Start supervisor is waiting'

    # 18. Container stopped with partial Proxy; no Docker start; Stop/Recover clean exact proxy; Start refuses.
    Reset-Sim
    $null = Invoke-SimStart
    $dpapiHash = Get-OCFileSha256 -Path $script:Paths.AuthSecretFile
    $tlsHash = Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'ca.crt')
    $script:Sim.Guard.Running = $false
    $script:Sim.Server = $null
    $script:Sim.Listeners = @($script:Sim.Listeners | Where-Object { [int]$_.OwningProcess -eq [int]($script:Sim.ProxyProcesses[0].Pid) })
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_PROXY_CONTAINER_STOPPED' 'container stopped with proxy partial'
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_CONTAINER_NOT_RUNNING_NO_START'
    Assert-Equal $script:Sim.StartCalls 1 'Start never starts container/Server when container stopped'
    $r = Invoke-SimStop
    Assert-Equal $r.Status 'STOPPED_CONTAINER_STOPPED' 'Stop cleans proxy when container stopped'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'container-stopped Stop stopped exact proxy'
    Assert-Equal $dpapiHash (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile) 'container-stopped Stop preserves DPAPI'
    Assert-Equal $tlsHash (Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'ca.crt')) 'container-stopped Stop preserves TLS'

    # 19. Recover missing Proxy keeps healthy Server with active work; Recover auth failure doesn't mutate.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Initialize-OCPilotState -Paths $script:Paths
    [IO.File]::WriteAllText($script:Paths.ProxyExe, 'TEST-PROXY-BINARY', (New-Object Text.UTF8Encoding($false)))
    $null = Ensure-OCPilotTLS -Paths $script:Paths -ProxyExe $script:Paths.ProxyExe
    $script:Sim.Probe.Active = 1
    $script:Sim.ActiveSessions = 1
    $script:Sim.Probe.AuthFail = $true
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_RECOVER_SERVER_HEALTH_UNKNOWN'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'recover auth failure does not start Proxy'
    Assert-True ($null -ne $script:Sim.Server) 'recover auth failure leaves Server untouched'
    $script:Sim.Probe.AuthFail = $false
    $r = Invoke-SimRecover
    Assert-True $r.WaitRequired 'recover missing proxy with active work starts Proxy'
    Assert-Equal $r.Status 'RUNNING_HEALTHY' 'recover missing proxy active work healthy'
    Assert-Equal $script:Sim.TerminateCalls 0 'active Server not stopped by missing-proxy recover'
    Assert-Equal $script:Sim.ConfirmationCount 0 'missing-proxy recovery requires no replacement confirmation'
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'RUNNING_HEALTHY' 'status healthy while active work exists'
    Assert-Equal $st.Fields['ACTIVE_SESSIONS'] '1' 'status reports active count'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_ACTIVE_SESSIONS'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'active Stop leaves Proxy running'

    # 20. Recover Server absent + exact managed Proxy: stop Proxy, start Server, start new Proxy; preserve state.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $dpapiHash = Get-OCFileSha256 -Path $script:Paths.AuthSecretFile
    $tlsHash = Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'server.key')
    $script:Sim.Server = $null
    $script:Sim.Events.Clear()
    $r = Invoke-SimRecover
    Assert-True $r.WaitRequired 'recover restores Server and Proxy'
    Assert-Equal $r.Status 'RUNNING_HEALTHY' 'recovered running'
    Assert-Equal $script:Sim.TerminateCalls 0 'recover did not terminate nonexistent Server'
    Assert-Equal $script:Sim.StartCalls 1 'recover started one Server'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'recover left one Proxy'
    Assert-Equal @($script:Sim.StopRequests).Count 1 'old Proxy stopped once'
    Assert-Equal $dpapiHash (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile) 'recover preserves DPAPI'
    Assert-Equal $tlsHash (Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'server.key')) 'recover preserves TLS'
    $events = ($script:Sim.Events -join ',')
    Assert-Match $events 'start' 'recover event sequence includes Server start'

    # 21. Recover stale container pin restarts Proxy only, preserving healthy Server and state.
    Reset-Sim
    $null = Invoke-SimStart
    $serverPid = [int]($script:Sim.Server.Pid)
    $oldInstance = [string]($script:Sim.LastProxyConfig.instanceId)
    $script:Sim.Guard.ContainerId = ('b' * 64)
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_UNHEALTHY' 'stale container pin status partial'
    Assert-Equal $st.Fields['PROXY_CONTAINER_PIN'] 'STALE' 'stale pin field'
    $dpapiHash = Get-OCFileSha256 -Path $script:Paths.AuthSecretFile
    $r = Invoke-SimRecover
    Assert-True $r.WaitRequired 'recover stale pin starts new Proxy'
    Assert-Equal $r.Status 'RUNNING_HEALTHY' 'recover stale pin healthy'
    Assert-Equal $script:Sim.TerminateCalls 0 'stale pin recover preserves Server'
    Assert-Equal $script:Sim.StartCalls 1 'stale pin recover does not start another Server'
    Assert-Equal ([int]($script:Sim.Server.Pid)) $serverPid 'stale pin recover preserves Server PID'
    Assert-True ([string]$r.InstanceId -cne $oldInstance) 'stale pin recover allocates new Proxy instance'
    Assert-Equal ([string]($script:Sim.LastProxyConfig.containerId)) ('b' * 64) 'new Proxy pinned current container'
    Assert-Equal $dpapiHash (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile) 'stale pin recover preserves DPAPI'
    Assert-Equal $script:Sim.ConfirmationCount 1 'stale pin recover required owner confirmation'
    Assert-Equal $script:Sim.TerminateCalls 0 'stale pin recovery never terminates Server'

    # 22. TLS trust failure after Server start is a diagnosed partial failure; Recover can finish.
    Reset-Sim
    $script:Sim.TlsTrusted = $false
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_PARTIAL_SERVER_ONLY'
    Assert-True ($null -ne $script:Sim.Server) 'TLS refusal leaves exact Server-only partial'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'TLS refusal never starts Proxy'
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_SERVER_ONLY' 'TLS failure status partial server only'
    $script:Sim.TlsTrusted = $true
    $r = Invoke-SimRecover
    Assert-True $r.WaitRequired 'recover starts Proxy after TLS trust restored'
    Assert-Equal $r.Status 'RUNNING_HEALTHY' 'TLS recovery healthy'
    Assert-Equal $script:Sim.TerminateCalls 0 'TLS recovery preserves Server'

    # 23. Stale metadata with healthy Server: Stop still requires password/idle checks, stops Server and cleans stale state.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.ProxyProcesses = @(); $script:Sim.Listeners = @()
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_STALE_STATE' 'stale metadata + server status partial'
    $r = Invoke-SimStop
    Assert-Equal $r.Status 'STOPPED_CLEAN' 'Stop stops Server and cleans stale metadata'
    Assert-True ($null -eq $script:Sim.Server) 'Server stopped in stale metadata case'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.InstanceFile)) 'stale metadata cleaned by Stop'


    # 23c. Regression: malformed diagnostics and replacement/orphan relays cannot produce STOPPED_CLEAN.
    Reset-Sim
    $script:Sim.InspectOverride = [pscustomobject]@{
        ok = $true; extraOpenCode = @(); listeners = @(); relayProcesses = @();
        exactServers = @([pscustomobject]@{ pid = 5000; ppid = 0; uid = 1000; startTicks = '123' })
    }
    Assert-ThrowsCode { Get-OCServerSnapshot -Guard $script:Sim.Guard -Paths $script:Paths } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-ThrowsCode { Invoke-SimStatus } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    $script:Sim.InspectOverride = [pscustomobject]@{
        ok = $true; exactServers = @(); extraOpenCode = @(); listeners = @()
    }
    Assert-ThrowsCode { Get-OCServerSnapshot -Guard $script:Sim.Guard -Paths $script:Paths } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    $script:Sim.InspectOverride = [pscustomobject]@{
        ok = $true; extraOpenCode = @(); relayProcesses = @();
        exactServers = @([pscustomobject]@{ pid = 5000; ppid = 0; uid = 1000; startTicks = '123'; descendants = @() });
        listeners = @([pscustomobject]@{ address = '127.0.0.1'; port = 4096; pid = 5000 })
    }
    Assert-ThrowsCode { Get-OCServerSnapshot -Guard $script:Sim.Guard -Paths $script:Paths } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    $script:Sim.InspectOverride = [pscustomobject]@{
        ok = $true; extraOpenCode = @();
        exactServers = @([pscustomobject]@{ pid = 5000; ppid = 0; uid = 1000; startTicks = '123'; descendants = @() });
        listeners = @([pscustomobject]@{ family = 'tcp'; address = '127.0.0.1'; port = 4096; pid = 5000 });
        relayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1 })
    }
    Assert-ThrowsCode { Get-OCServerSnapshot -Guard $script:Sim.Guard -Paths $script:Paths } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    $script:Sim.InspectOverride = [pscustomobject]@{
        ok = $true; extraOpenCode = @(); relayProcesses = @();
        exactServers = @([pscustomobject]@{ pid = '5000'; ppid = 0; uid = 1000; startTicks = '123'; descendants = @() });
        listeners = @()
    }
    Assert-ThrowsCode { Get-OCServerSnapshot -Guard $script:Sim.Guard -Paths $script:Paths } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    $script:Sim.InspectOverride = [pscustomobject]@{
        ok = $true; extraOpenCode = @(); relayProcesses = @();
        exactServers = @([pscustomobject]@{ pid = 5000; ppid = 0; uid = 1000; startTicks = '123'; descendants = @() });
        listeners = @([pscustomobject]@{ family = 'tcp'; address = '127.0.0.1'; port = $true; pid = 5000 })
    }
    Assert-ThrowsCode { Get-OCServerSnapshot -Guard $script:Sim.Guard -Paths $script:Paths } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    $script:Sim.InspectOverride = $null

    Reset-Sim
    $script:Sim.Server = New-SimServer -ProcessId 5000
    Assert-ThrowsCode { Wait-OCServerStopped -Guard $script:Sim.Guard -Paths $script:Paths -ExpectedPid 4999 -TimeoutMs 80 } 'OPENCODE_STOP_SERVER_REPLACED'
    Assert-ThrowsCode { Wait-OCServerStopped -Guard $script:Sim.Guard -Paths $script:Paths -ExpectedPid 0 -TimeoutMs 80 } 'OPENCODE_STOP_SERVER_REPLACED'
    $script:Sim.DuplicateServer = $true
    Assert-ThrowsCode { Wait-OCServerStopped -Guard $script:Sim.Guard -Paths $script:Paths -ExpectedPid 5000 -TimeoutMs 80 } 'OPENCODE_STOP_SERVER_REPLACED'
    $script:Sim.DuplicateServer = $false
    Assert-Equal $script:Sim.TerminateCalls 0 'replacement wait does not terminate anything'

    Reset-Sim
    $script:Sim.RelayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1; startTicks = '11' })
    Assert-ThrowsCode { Wait-OCServerStopped -Guard $script:Sim.Guard -Paths $script:Paths -ExpectedPid 0 -TimeoutMs 80 } 'OPENCODE_STOP_RELAY_PROCESSES_REMAIN'
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_ORPHAN_RELAY' 'status detects orphan relay without Server/Proxy'
    Assert-Equal $st.ExitCode 2 'orphan relay status exit 2'
    $oldStopServerTimeout = $script:OCStopServerTimeoutMs
    $script:OCStopServerTimeoutMs = 80
    try {
        Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_RELAY_PROCESSES_REMAIN'
    } finally { $script:OCStopServerTimeoutMs = $oldStopServerTimeout }
    Assert-Equal @($script:Sim.StopRequests).Count 0 'orphan relay stop refusal performs no mutation'

    Reset-Sim
    $null = Invoke-SimStart
    $script:Sim.OnProxyStopped = { param() $script:Sim.RelayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1; startTicks = '11' }) }
    $script:OCStopServerTimeoutMs = 80
    try {
        Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_RELAY_PROCESSES_REMAIN'
    } finally { $script:OCStopServerTimeoutMs = 300 }
    $script:Sim.OnProxyStopped = $null

    Reset-Sim
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    Assert-ThrowsCode { Wait-OCProxyFullyStopped -Paths $script:Paths -Guard $script:Sim.Guard -TimeoutMs 60 } 'OPENCODE_STOP_PROXY_STATE_UNKNOWN'

    # 23d. Regression: metadata cleanup is serialized and re-checks instanceId; atomic publish preserves old state on ACL failure.
    Reset-Sim
    $rOld = Invoke-SimStart
    $oldInstanceA = [string]($rOld.InstanceId)
    Add-SimManagedProxy -ProxyId 7001 -ServerPid 5000 -InstanceId ('c' * 64)
    $metaBHash = Get-OCFileSha256 -Path $script:Paths.InstanceFile
    $snapB = Get-OCProxySnapshot -Paths $script:Paths -Guard $script:Sim.Guard
    $stopBPath = Send-OCProxyStopRequest -Paths $script:Paths -Snapshot $snapB
    $stopBHash = Get-OCFileSha256 -Path $stopBPath
    $waitOld = Wait-OCSupervisedProxy -Paths $script:Paths -Transition $rOld
    Assert-Equal $waitOld.Status 'PROXY_EXITED_CLEAN' 'old supervisor exits cleanly'
    Assert-True (Test-Path -LiteralPath $script:Paths.InstanceFile) 'old supervisor does not delete new instance metadata'
    Assert-Equal (Get-OCFileSha256 -Path $script:Paths.InstanceFile) $metaBHash 'new instance metadata bytes unchanged'
    Assert-True (Test-Path -LiteralPath $stopBPath) 'old supervisor does not delete new instance stop request'
    Assert-Equal (Get-OCFileSha256 -Path $stopBPath) $stopBHash 'new instance stop request bytes unchanged'
    Assert-True (-not $script:Sim.LockBusy) 'cleanup lock released'
    Assert-True ($oldInstanceA -cne [string]($snapB.Metadata.InstanceId)) 'test used distinct instances'

    Reset-Sim
    $rBusy = Invoke-SimStart
    $script:Sim.LockBusy = $true
    $busyWait = Wait-OCSupervisedProxy -Paths $script:Paths -Transition $rBusy
    Assert-Equal $busyWait.Status 'PROXY_EXITED_CLEAN' 'supervisor wait still returns when cleanup busy'
    Assert-True (Test-Path -LiteralPath $script:Paths.InstanceFile) 'cleanup skipped while transition mutex is busy'
    $script:Sim.LockBusy = $false
    $cleanupWait = Wait-OCSupervisedProxy -Paths $script:Paths -Transition $rBusy
    Assert-Equal $cleanupWait.Status 'PROXY_EXITED_CLEAN' 'supervisor wait cleanup retry succeeds'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.InstanceFile)) 'own stale metadata removed after lock release'

    Reset-Sim
    Initialize-OCPilotState -Paths $script:Paths
    $atomicPath = Join-Path $script:Paths.StateRoot 'atomic-state.txt'
    Write-OCPrivateTextFileAtomic -Path $atomicPath -Label 'atomic' -Text 'old-value'
    Write-OCPrivateTextFileAtomic -Path $atomicPath -Label 'atomic' -Text 'new-value'
    Assert-Equal ([IO.File]::ReadAllText($atomicPath)) 'new-value' 'atomic publish updates content'
    $temps = @(Get-ChildItem -LiteralPath $script:Paths.StateRoot -Filter 'atomic-state.txt.tmp-*' -Force)
    Assert-Equal $temps.Count 0 'atomic publish leaves no temp files'
    $script:Sim.AclFailLabel = 'atomic'
    Assert-ThrowsCode { Write-OCPrivateTextFileAtomic -Path $atomicPath -Label 'atomic' -Text 'must-not-replace' } 'OPENCODE_ACL_TEST_FAILURE'
    Assert-Equal ([IO.File]::ReadAllText($atomicPath)) 'new-value' 'ACL failure preserves existing target atomically'
    $script:Sim.AclFailLabel = ''

    # 23e. Regression: direct probe requires negative unauthenticated check and supported OpenCode version.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    $script:Sim.Probe.UnauthFail = $true
    Assert-ThrowsCode { Invoke-OCServerDirectProbe -Guard $script:Sim.Guard -Paths $script:Paths -Password $script:Sim.Password -ExpectedPid 5000 } 'OPENCODE_SERVER_UNAUTHENTICATED_CHECK_FAILED'
    $script:Sim.Probe.UnauthFail = $false
    $directProbe = Invoke-OCServerDirectProbe -Guard $script:Sim.Guard -Paths $script:Paths -Password $script:Sim.Password -ExpectedPid 5000
    Assert-Equal $directProbe.Info.Version '2.5.1' 'supported direct probe version accepted'
    $script:Sim.Probe.Version = '99.99.99'
    Assert-ThrowsCode { Invoke-OCServerDirectProbe -Guard $script:Sim.Guard -Paths $script:Paths -Password $script:Sim.Password -ExpectedPid 5000 } 'OPENCODE_SERVER_VERSION_UNSUPPORTED'
    Assert-ThrowsCode { Assert-OCServerInfoObject -Object ([pscustomobject]@{ version = '99.99.99'; pid = 5000 }) -ExpectedPid 5000 } 'OPENCODE_SERVER_VERSION_UNSUPPORTED'
    $script:Sim.Probe.Version = '2.5.1'
    Reset-Sim
    $null = Invoke-SimStart
    $script:Sim.ProxyInfoVersion = '99.99.99'
    $st = Invoke-SimStatus
    Assert-Equal $st.Status 'PARTIAL_UNHEALTHY' 'unsupported version from HTTPS endpoint is not PASS'
    $script:Sim.ProxyInfoVersion = '2.5.1'
    Reset-Sim
    $null = Invoke-SimStart
    $script:Sim.Probe.UnauthFail = $true
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_ACTIVE_CHECK_UNKNOWN'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'unauth probe failure does not stop Proxy'
    Assert-True ($null -ne $script:Sim.Server) 'unauth probe failure does not stop Server'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'unauth probe failure writes no stop request'
    Assert-Equal $script:Sim.TerminateCalls 0 'unauth probe failure sends no SIGTERM'
    $script:Sim.Probe.UnauthFail = $false

    # 23f. Regression: existing ACL drift is fail-closed and never repaired in place; TLS files preserved.
    Reset-Sim
    Initialize-OCPilotState -Paths $script:Paths
    $setBefore = [int]($script:Sim.AclSetCount)
    $script:Sim.AclFailLabel = 'state-root'
    Assert-ThrowsCode { Initialize-OCPrivateDirectory -Path $script:Paths.StateRoot -Label 'state-root' } 'OPENCODE_ACL_TEST_FAILURE'
    Assert-Equal $script:Sim.AclSetCount $setBefore 'existing directory ACL drift is not repaired'
    $script:Sim.AclFailLabel = ''
    Write-OCDpapiFile -Path $script:Paths.AuthSecretFile -PlainText ('D' * 43)
    $dpapiBefore = Get-OCFileSha256 -Path $script:Paths.AuthSecretFile
    $script:Sim.AclFailLabel = 'windows-auth-dpapi'
    Assert-ThrowsCode { Get-OCWindowsAuthSecret -Paths $script:Paths -CreateIfMissing $true } 'OPENCODE_ACL_TEST_FAILURE'
    Assert-Equal (Get-OCFileSha256 -Path $script:Paths.AuthSecretFile) $dpapiBefore 'existing DPAPI bytes preserved on ACL drift'
    $script:Sim.AclFailLabel = ''

    Reset-Sim
    Initialize-OCPilotState -Paths $script:Paths
    Initialize-OCPrivateDirectory -Path $script:Paths.TLSRoot -Label 'tls-root'
    foreach ($pair in @(@('ca.crt', 'TEST-EXISTING-CA'), @('server.crt', 'TEST-EXISTING-CERT'), @('server.key', 'TEST-EXISTING-KEY'))) {
        [IO.File]::WriteAllText((Join-Path $script:Paths.TLSRoot $pair[0]), $pair[1], (New-Object Text.UTF8Encoding($false)))
    }
    $fakeTlsProxy = New-FakeTLSProxyScript -Paths $script:Paths
    $caBefore = Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'ca.crt')
    $script:Sim.AclSetCount = 0; $script:Sim.AclSetLabels = @()
    $script:Sim.AclFailLabel = 'tls-ca'
    $global:LASTEXITCODE = 0
    Assert-ThrowsCode { & $script:RealEnsureOCPilotTLS -Paths $script:Paths -ProxyExe $fakeTlsProxy } 'OPENCODE_ACL_TEST_FAILURE'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:Paths.StateRoot 'fake-tls-invoked.marker'))) 'TLS ACL drift fails before invoking init'
    Assert-Equal (Get-OCFileSha256 -Path (Join-Path $script:Paths.TLSRoot 'ca.crt')) $caBefore 'existing TLS bytes preserved on ACL drift'
    Assert-Equal $script:Sim.AclSetCount 0 'existing TLS ACL is never rewritten'
    $script:Sim.AclFailLabel = ''

    Reset-Sim
    Initialize-OCPilotState -Paths $script:Paths
    Initialize-OCPrivateDirectory -Path $script:Paths.TLSRoot -Label 'tls-root'
    [IO.File]::WriteAllText((Join-Path $script:Paths.TLSRoot 'ca.crt'), 'TEST-EXISTING-CA', (New-Object Text.UTF8Encoding($false)))
    $fakeTlsProxy = New-FakeTLSProxyScript -Paths $script:Paths
    $script:Sim.AclSetCount = 0; $script:Sim.AclSetLabels = @()
    $global:LASTEXITCODE = 0
    $tlsResult = & $script:RealEnsureOCPilotTLS -Paths $script:Paths -ProxyExe $fakeTlsProxy
    Assert-True ([bool]$tlsResult.Trusted) 'TLS init returns trusted metadata'
    Assert-True (Test-Path -LiteralPath (Join-Path $script:Paths.StateRoot 'fake-tls-invoked.marker')) 'TLS init invoked for missing files'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $script:Paths.TLSRoot 'ca.crt'))) 'TEST-EXISTING-CA' 'existing TLS file untouched'
    Assert-Equal (($script:Sim.AclSetLabels) -join ',') 'tls-server-cert,tls-server-key' 'ACL applied only to newly created TLS files'
    Assert-Equal $script:Sim.AclSetCount 2 'exactly two new TLS files received ACL setup'

    # 23g. Regression: listener inspection distinguishes empty results from real CIM errors.
    Reset-Sim
    $script:Sim.RawListenerRows = @()
    $rows = @(& $script:RealGetOCListenerPort -Port 14096)
    Assert-Equal $rows.Count 0 'empty listener result is not an inspection error'
    $script:Sim.RawListenerRows = @(
        [pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 14096; State = 'Listen'; OwningProcess = 7000 },
        [pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 4096; State = 'Listen'; OwningProcess = 5000 },
        [pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 14096; State = 2; OwningProcess = 7001 },
        [pscustomobject]@{ LocalAddress = '127.0.0.1'; LocalPort = 14096; State = 'Established'; OwningProcess = 7002 }
    )
    $rows = @(& $script:RealGetOCListenerPort -Port 14096)
    Assert-Equal $rows.Count 2 'only matching listening rows returned'
    Assert-Equal $rows[0].OwningProcess 7000 'string Listen row preserved'
    Assert-Equal $rows[1].OwningProcess 7001 'numeric Listen state accepted'
    $script:Sim.RawListenerError = $true
    Assert-ThrowsCode { & $script:RealGetOCListenerPort -Port 14096 } 'OPENCODE_LISTENER_INSPECTION_FAILED'
    $script:Sim.RawListenerError = $false

    # 23h. Regression: Recover requires idle check and owner confirmation before replacing an unhealthy Proxy.
    Reset-Sim
    $null = Invoke-SimStart
    $serverPidProtected = [int]($script:Sim.Server.Pid)
    $proxyPidProtected = [int]($script:Sim.ProxyProcesses[0].Pid)
    $script:Sim.HttpMode = 'html200'
    $script:Sim.Probe.Active = 1
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'active work blocks Proxy replacement before stop'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'active work leaves old Proxy running'
    Assert-Equal ([int]($script:Sim.ProxyProcesses[0].Pid)) $proxyPidProtected 'old Proxy PID unchanged'
    Assert-Equal ([int]($script:Sim.Server.Pid)) $serverPidProtected 'active work leaves Server untouched'
    Assert-Equal $script:Sim.ConfirmationCount 0 'active work blocks before confirmation'
    Assert-Equal $script:Sim.TerminateCalls 0 'active replacement check never terminates Server'

    $script:Sim.Probe.Active = 0
    $script:Sim.Descendants = @([pscustomobject]@{ pid = 6000; ppid = 5000; comm = 'bash' })
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'server child blocks Proxy replacement'
    $script:Sim.Descendants = @()

    $script:Sim.ConfirmationYes = $false
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED'
    Assert-Equal $script:Sim.ConfirmationCount 1 'owner confirmation requested after idle check'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'declined confirmation stops nothing'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'declined confirmation leaves Proxy'
    Assert-Equal ([int]($script:Sim.ProxyProcesses[0].Pid)) $proxyPidProtected 'declined confirmation preserves Proxy PID'

    $script:Sim.ConfirmationYes = $true
    $script:Sim.OnConfirm = { param() $script:Sim.HttpMode = 'ok' }
    $rRecConf = Invoke-SimRecover
    Assert-True $rRecConf.WaitRequired 'confirmed unhealthy Proxy replacement starts new Proxy'
    Assert-Equal $rRecConf.Status 'RUNNING_HEALTHY' 'confirmed replacement healthy'
    Assert-Equal $script:Sim.ConfirmationCount 2 'replacement owner confirmation recorded'
    Assert-Equal @($script:Sim.StopRequests).Count 1 'old Proxy gracefully stopped once'
    Assert-Equal ([int]($script:Sim.StopRequests[0].pid)) $proxyPidProtected 'old Proxy stop bound to exact PID'
    Assert-Equal ([int]($script:Sim.Server.Pid)) $serverPidProtected 'replacement preserves healthy Server PID'
    Assert-Equal $script:Sim.TerminateCalls 0 'replacement does not stop Server'
    Assert-Equal $script:Sim.StartCalls 1 'replacement does not start another Server'

    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.Server = $null
    $script:Sim.ConfirmationYes = $false
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'absent-Server replacement decline preserves Proxy'
    Assert-Equal $script:Sim.StartCalls 0 'absent-Server replacement decline starts no Server'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'absent-Server replacement decline writes no stop request'

    # 23i. Regression: unified orphan-relay/STOPPED_CLEAN criteria and unreliable diagnostics across actions.
    Reset-Sim
    $stEmpty = Invoke-SimStatus
    Assert-Equal $stEmpty.Status 'STOPPED_CLEAN' 'verified empty inventory status clean'
    Assert-Equal $stEmpty.ExitCode 0 'verified empty inventory status exit 0'
    Assert-Equal $stEmpty.Fields['RELAY_PROCESSES'] '0' 'verified empty inventory reports zero relay count'
    $recEmpty = Invoke-SimRecover
    Assert-Equal $recEmpty.Status 'STOPPED_CLEAN' 'verified empty inventory recover clean'
    Assert-Equal $recEmpty.ExitCode 0 'verified empty inventory recover exit 0'
    Assert-Equal $recEmpty.Fields['RELAY_PROCESSES'] '0' 'verified empty inventory recover reports zero relay count'
    $startEmpty = Invoke-SimStart
    Assert-Equal $startEmpty.Status 'RUNNING_HEALTHY' 'verified empty inventory start succeeds'
    Assert-Equal $script:Sim.StartCalls 1 'verified empty inventory start called server start once'

    Reset-Sim
    $script:Sim.RelayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1; startTicks = '11' })
    $stOrphan = Invoke-SimStatus
    Assert-Equal $stOrphan.Status 'PARTIAL_ORPHAN_RELAY' 'orphan relay status detected'
    Assert-Equal $stOrphan.ExitCode 2 'orphan relay status exit 2'
    Assert-Equal $stOrphan.Fields['RELAY_PROCESSES'] '1' 'orphan relay status reports count 1'
    $recOrphan = Invoke-SimRecover
    Assert-Equal $recOrphan.Status 'PARTIAL_ORPHAN_RELAY' 'orphan relay recover refuses with partial status'
    Assert-Equal $recOrphan.ExitCode 2 'orphan relay recover exit 2'
    Assert-Equal $recOrphan.Fields['RELAY_PROCESSES'] '1' 'orphan relay recover reports count 1'
    Assert-True (-not $recOrphan.WaitRequired) 'orphan relay recover starts no supervisor'
    Assert-Equal $script:Sim.PromptCount 0 'orphan relay recover prompts nothing'
    Assert-Equal $script:Sim.StartCalls 0 'orphan relay recover starts no Server'
    Assert-Equal $script:Sim.TerminateCalls 0 'orphan relay recover terminates nothing'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'orphan relay recover writes no stop request'
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_RELAY_PROCESSES_REMAIN'
    Assert-Equal $script:Sim.PromptCount 0 'orphan relay start prompts nothing'
    Assert-Equal $script:Sim.StartCalls 0 'orphan relay start starts no Server'
    Assert-Equal $script:Sim.TerminateCalls 0 'orphan relay start terminates nothing'
    Assert-Equal $script:Sim.NodeCalls.start 0 'orphan relay start invokes no start helper'
    Assert-Equal $script:Sim.NodeCalls.terminate 0 'orphan relay start invokes no terminate helper'
    Assert-True (-not $script:Sim.LockBusy) 'orphan relay start releases lifecycle mutex'
    $oldStopServerTimeout = $script:OCStopServerTimeoutMs
    $script:OCStopServerTimeoutMs = 80
    try {
        Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_STOP_RELAY_PROCESSES_REMAIN'
    } finally { $script:OCStopServerTimeoutMs = $oldStopServerTimeout }
    Assert-Equal $script:Sim.TerminateCalls 0 'orphan relay stop terminates nothing'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'orphan relay stop writes no stop request'
    Assert-True (-not $script:Sim.LockBusy) 'orphan relay stop releases lifecycle mutex'

    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.Server = $null
    $script:Sim.RelayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1; startTicks = '11' })
    $recOrphanProxy = Invoke-SimRecover
    Assert-Equal $recOrphanProxy.Status 'PARTIAL_ORPHAN_RELAY' 'orphan relay with managed Proxy still refuses recover'
    Assert-Equal $recOrphanProxy.ExitCode 2 'orphan relay with managed Proxy recover exit 2'
    Assert-Equal $recOrphanProxy.Fields['RELAY_PROCESSES'] '1' 'orphan relay with managed Proxy reports count 1'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 1 'orphan relay recover leaves managed Proxy running'
    Assert-Equal $script:Sim.ConfirmationCount 0 'orphan relay recover blocks before owner confirmation'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'orphan relay recover does not stop managed Proxy'
    Assert-Equal $script:Sim.StartCalls 0 'orphan relay recover does not start Server'

    Reset-Sim
    $script:Sim.InspectOverride = [pscustomobject]@{ ok = $false; error = 'INSPECT_HELPER_FAILED' }
    Assert-ThrowsCode { Invoke-SimStatus } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-ThrowsCode { Invoke-SimStop } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-Equal $script:Sim.PromptCount 0 'failed diagnostics transitions prompt nothing'
    Assert-Equal $script:Sim.StartCalls 0 'failed diagnostics transitions start nothing'
    Assert-Equal $script:Sim.TerminateCalls 0 'failed diagnostics transitions terminate nothing'
    Assert-Equal @($script:Sim.StopRequests).Count 0 'failed diagnostics transitions write no stop request'
    Assert-True (-not $script:Sim.LockBusy) 'failed diagnostics transitions release lifecycle mutex'
    $script:Sim.InspectOverride = [pscustomobject]@{
        ok = $true; exactServers = @(); extraOpenCode = @(); listeners = @()
    }
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-ThrowsCode { Invoke-SimRecover } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-Equal $script:Sim.StartCalls 0 'malformed diagnostics start starts nothing'
    Assert-Equal $script:Sim.NodeCalls.start 0 'malformed diagnostics start invokes no start helper'
    Assert-Equal $script:Sim.TerminateCalls 0 'malformed diagnostics transitions terminate nothing'
    Assert-Equal $script:Sim.PromptCount 0 'malformed diagnostics transitions prompt nothing'
    Assert-True (-not $script:Sim.LockBusy) 'malformed diagnostics transitions release lifecycle mutex'
    $script:Sim.InspectOverride = $null

    # 23j. Regression: post-prompt Start and post-stop Recover re-check actual state.
    Reset-Sim
    $script:Sim.Server = New-SimServer
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $script:Sim.Server = $null
    $script:Sim.OnProxyStopped = { param() $script:Sim.RelayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1; startTicks = '11' }) }
    $rRecPostStop = Invoke-SimRecover
    Assert-Equal $rRecPostStop.Status 'PARTIAL_ORPHAN_RELAY' 'recover after proxy stop detects new orphan relay'
    Assert-Equal $rRecPostStop.ExitCode 2 'recover after proxy stop orphan relay exit 2'
    Assert-Equal $rRecPostStop.Fields['RELAY_PROCESSES'] '1' 'recover after proxy stop reports orphan relay count'
    Assert-True (-not $rRecPostStop.WaitRequired) 'recover after proxy stop starts no supervisor'
    Assert-Equal $script:Sim.PromptCount 1 'recover after proxy stop read password once'
    Assert-Equal $script:Sim.ConfirmationCount 1 'recover after proxy stop requested replacement confirmation'
    Assert-Equal @($script:Sim.StopRequests).Count 1 'recover after proxy stop gracefully stopped managed Proxy once'
    Assert-Equal $script:Sim.StartCalls 0 'recover after proxy stop orphan relay starts no Server'
    Assert-Equal $script:Sim.NodeCalls.start 0 'recover after proxy stop orphan relay invokes no start helper'
    Assert-Equal $script:Sim.TerminateCalls 0 'recover after proxy stop orphan relay terminates nothing'
    Assert-True ($null -eq $script:Sim.Server) 'recover after proxy stop orphan relay leaves Server absent'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'recover after proxy stop orphan relay leaves Proxy stopped'
    Assert-True (-not $script:Sim.LockBusy) 'recover after proxy stop orphan relay releases mutex'
    $script:Sim.OnProxyStopped = $null

    Reset-Sim
    $script:Sim.OnPrompt = { param() $script:Sim.RelayProcesses = @([pscustomobject]@{ pid = 9001; ppid = 1; startTicks = '11' }) }
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_RELAY_PROCESSES_REMAIN'
    Assert-Equal $script:Sim.PromptCount 1 'start post-prompt orphan relay after password prompt'
    Assert-Equal $script:Sim.StartCalls 0 'start post-prompt orphan relay starts no Server'
    Assert-Equal $script:Sim.NodeCalls.start 0 'start post-prompt orphan relay invokes no start helper'
    Assert-Equal $script:Sim.TerminateCalls 0 'start post-prompt orphan relay terminates nothing'
    Assert-Equal @($script:Sim.ProxyProcesses).Count 0 'start post-prompt orphan relay starts no Proxy'
    Assert-True (-not $script:Sim.LockBusy) 'start post-prompt orphan relay releases mutex'

    Reset-Sim
    $script:Sim.OnPrompt = { param() $script:Sim.Server = New-SimServer -ProcessId 5555 }
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_START_PARTIAL_USE_RECOVER'
    Assert-Equal $script:Sim.PromptCount 1 'start post-prompt Server conflict after password prompt'
    Assert-Equal $script:Sim.StartCalls 0 'start post-prompt Server conflict starts no Server'
    Assert-Equal $script:Sim.NodeCalls.start 0 'start post-prompt Server conflict invokes no start helper'
    Assert-Equal $script:Sim.TerminateCalls 0 'start post-prompt Server conflict terminates nothing'
    Assert-True (-not $script:Sim.LockBusy) 'start post-prompt Server conflict releases mutex'

    Reset-Sim
    $script:Sim.OnPrompt = { param() $script:Sim.InspectOverride = [pscustomobject]@{ ok = $false; error = 'INSPECT_HELPER_FAILED' } }
    Assert-ThrowsCode { Invoke-SimStart } 'OPENCODE_CONTAINER_INSPECT_INVALID'
    Assert-Equal $script:Sim.PromptCount 1 'start post-prompt unreliable diagnostics after password prompt'
    Assert-Equal $script:Sim.StartCalls 0 'start post-prompt unreliable diagnostics starts no Server'
    Assert-Equal $script:Sim.NodeCalls.start 0 'start post-prompt unreliable diagnostics invokes no start helper'
    Assert-Equal $script:Sim.TerminateCalls 0 'start post-prompt unreliable diagnostics terminates nothing'
    Assert-True (-not $script:Sim.LockBusy) 'start post-prompt unreliable diagnostics releases mutex'
    $script:Sim.InspectOverride = $null

    # 23b. Foreground supervisor WaitForExit cleanup runs outside mutex and removes only its lifecycle files.
    Reset-Sim
    $rWait = Invoke-SimStart
    $oldInstance = [string]$rWait.InstanceId
    $script:Sim.ProxyProcesses = @()
    $script:Sim.Listeners = @()
    $script:Sim.LastProxyProcess.ExitCode = 0
    $waitResult = Wait-OCSupervisedProxy -Paths $script:Paths -Transition $rWait
    Assert-Equal $waitResult.Status 'PROXY_EXITED_CLEAN' 'supervisor reports clean proxy exit'
    Assert-Equal $waitResult.ExitCode 0 'supervisor clean exit code'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.InstanceFile)) 'supervisor wait cleanup removes own instance metadata'
    Assert-True (-not $script:Sim.LockBusy) 'supervisor wait cleanup does not hold mutex'
    Assert-Equal $oldInstance ([string]$waitResult.Fields['PROXY_INSTANCE']) 'wait result reports exact instance'

    # 23k. Regression: Start env helper includes persistent cache/tmp/npm env and no secret output.
    $startJs = [IO.File]::ReadAllText((Join-Path $Here 'opencode-proxy/helpers/start.js'), [Text.Encoding]::UTF8)
    foreach ($needle in @(
        "XDG_CACHE_HOME: '/workspace/repo/.fortis-opencode/cache'",
        "TMPDIR: '/workspace/repo/.fortis-opencode/tmp'",
        "npm_config_cache: '/workspace/repo/.fortis-opencode/npm-cache'",
        "HOME: '/home/node'",
        "XDG_CONFIG_HOME: '/workspace/repo/.fortis-opencode/config'",
        "XDG_DATA_HOME: '/workspace/repo/.fortis-opencode/data'",
        "XDG_STATE_HOME: '/workspace/repo/.fortis-opencode/state'",
        "OPENCODE_PASSWORD: input.password",
        'ensurePrivateDir',
        "error: 'ENV_DIR_INVALID'"
    )) {
        Assert-True ($startJs.Contains($needle)) ("start.js missing expected token: " + $needle)
    }
    Assert-True (-not $startJs.Contains("writeSync(1, JSON.stringify(input")) 'start.js never serializes input/env to output'
    Assert-True (-not $startJs.Contains('JSON.stringify(env')) 'start.js never serializes env secrets to output'

    # 23l. Regression: vanished CIM row/proxy exit race is skipped or coded, never raw UNEXPECTED.
    Reset-Sim
    $validOwner = @{ Sid = [string]$script:Sim.ProxyOwnerSid; ReturnValue = 0 }
    $script:Sim.CimItems = @(New-SimCimProcess -ProcessId 7001 -ExecutablePath $script:Paths.ProxyExe -InvokeError 'ManagementException: process not found')
    $script:Sim.VanishedPidMap[7001] = $true
    $procs = @(& $script:RealGetOCProxyProcesses -Paths $script:Paths)
    Assert-Equal @($procs).Count 0 'vanished InvokeMethod CIM row skipped'

    $script:Sim.CimItems = @(New-SimCimProcess -ProcessId 7002 -ExecutablePath $script:Paths.ProxyExe -OwnerResult @{ Sid = $null; ReturnValue = 2 })
    $script:Sim.VanishedPidMap[7002] = $true
    $procs = @(& $script:RealGetOCProxyProcesses -Paths $script:Paths)
    Assert-Equal @($procs).Count 0 'vanished nonzero-owner CIM row skipped'

    $script:Sim.CimItems = @(New-SimCimProcess -ProcessId 7003 -ExecutablePath $script:Paths.ProxyExe -OwnerResult $validOwner)
    $script:Sim.ProcessStateMap[7003] = [pscustomobject]@{ Exists = $false; StartTimeUtc = $null; SessionId = 0 }
    $procs = @(& $script:RealGetOCProxyProcesses -Paths $script:Paths)
    Assert-Equal @($procs).Count 0 'process disappeared before GetProcessById skipped'

    $script:Sim.CimItems = @(New-SimCimProcess -ProcessId 7004 -ExecutablePath $script:Paths.ProxyExe -InvokeError 'Access denied')
    $script:Sim.VanishedPidMap[7004] = $false
    Assert-ThrowsCode { & $script:RealGetOCProxyProcesses -Paths $script:Paths | Out-Null } 'OPENCODE_PROCESS_INSPECTION_FAILED'

    $script:Sim.CimItems = @(New-SimCimProcess -ProcessId 7005 -ExecutablePath $script:Paths.ProxyExe -OwnerResult $validOwner)
    $script:Sim.ProcessStateMap[7005] = (New-Object System.InvalidOperationException 'raw .NET failure')
    Assert-ThrowsCode { & $script:RealGetOCProxyProcesses -Paths $script:Paths | Out-Null } 'OPENCODE_PROCESS_INSPECTION_FAILED'

    $script:Sim.CimItems = @(New-SimCimProcess -ProcessId 7006 -ExecutablePath $script:Paths.ProxyExe -OwnerResult $validOwner)
    $script:Sim.ProcessStateMap[7006] = [pscustomobject]@{ Exists = $true; StartTimeUtc = [DateTime]::UtcNow; SessionId = 1 }
    $procs = @(& $script:RealGetOCProxyProcesses -Paths $script:Paths)
    Assert-Equal @($procs).Count 1 'live verified proxy row still returned'
    Assert-Equal ([int]$procs[0].Pid) 7006 'live proxy pid preserved'
    Assert-True ([bool]$procs[0].PathMatches) 'live proxy path matched'
    Assert-True ([bool]$procs[0].OwnerMatches) 'live proxy owner matched'
    Assert-True ([bool]$procs[0].SessionMatches) 'live proxy session matched'

    Reset-Sim
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $snapBefore = Get-OCProxySnapshot -Paths $script:Paths -Guard $script:Sim.Guard
    Assert-Equal $snapBefore.Kind 'Managed' 'proxy poll fixture starts managed'
    $script:Sim.ProxyQueryCount = 0
    $script:Sim.OnProxyProcessQuery = {
        $script:Sim.ProxyQueryCount++
        if ($script:Sim.ProxyQueryCount -ge 1) {
            $script:Sim.ProxyProcesses = @()
            $script:Sim.Listeners = @()
        }
    }
    try {
        $pollResult = & $script:RealWaitOCProxyInstanceStopped -Paths $script:Paths -Guard $script:Sim.Guard -Snapshot $snapBefore -TimeoutMs 200
        Assert-Equal $pollResult.Kind 'StaleMetadata' 'proxy exit during poll returns stale metadata'
        Assert-Equal ([string]$pollResult.Metadata.InstanceId) ([string]$snapBefore.Metadata.InstanceId) 'poll keeps exact proxy instance'
    } finally { $script:Sim.OnProxyProcessQuery = $null }

    Reset-Sim
    Add-SimManagedProxy -ProxyId 7000 -ServerPid 5000
    $snapBefore = Get-OCProxySnapshot -Paths $script:Paths -Guard $script:Sim.Guard
    $script:Sim.OnProxyProcessQuery = { throw (New-Object System.InvalidOperationException 'raw CIM poll failure') }
    try {
        Assert-ThrowsCode { & $script:RealWaitOCProxyInstanceStopped -Paths $script:Paths -Guard $script:Sim.Guard -Snapshot $snapBefore -TimeoutMs 200 } 'OPENCODE_PROCESS_INSPECTION_FAILED'
    } finally { $script:Sim.OnProxyProcessQuery = $null }

    $inspectJs = [IO.File]::ReadAllText((Join-Path $Here 'opencode-proxy/helpers/inspect.js'), [Text.Encoding]::UTF8)
    foreach ($needle in @(
        'isExpectedPtyDaemon', 'EXPECTED_PTY_RUNTIME', 'PTY_EXE_PATTERN',
        'expectedPtyPids', 'exactServerPids', 'XDG_CACHE_HOME', 'npm_config_cache'
    )) {
        Assert-True ($inspectJs.Contains($needle)) ("inspect.js missing expected token: " + $needle)
    }

    # 23m. Regression: safe OPENCODE_ERROR_DETAIL label only; raw/unsafe detail rejected.
    $detailOut = @(Write-OCErrorResult -Action 'Stop' -Code 'OPENCODE_REPARSE_POINT_FORBIDDEN' -Detail 'OPENCODE_REPARSE_POINT_FORBIDDEN=proxy-stop-request')
    Assert-True (@($detailOut | Where-Object { $_ -ceq 'OPENCODE_ERROR=OPENCODE_REPARSE_POINT_FORBIDDEN' }).Count -eq 1) 'error code output unchanged with safe detail'
    Assert-True (@($detailOut | Where-Object { $_ -ceq 'OPENCODE_ERROR_DETAIL=OPENCODE_REPARSE_POINT_FORBIDDEN=proxy-stop-request' }).Count -eq 1) 'safe coded label emitted as error detail'
    Assert-Equal (Get-OCErrorDetail -Message 'OPENCODE_ACL_SET_FAILED=tls-server-key') 'OPENCODE_ACL_SET_FAILED=tls-server-key' 'safe label with hyphens accepted'
    Assert-Equal (Get-OCErrorDetail -Message 'OPENCODE_HELPER_HASH_MISMATCH=helpers/start.js') 'OPENCODE_HELPER_HASH_MISMATCH=helpers/start.js' 'safe label with slash/dot accepted'
    Assert-Equal (Get-OCErrorDetail -Message 'OPENCODE_REPARSE_POINT_FORBIDDEN') '' 'code without label not emitted as detail'
    $badDetails = @(
        'Exception calling "InvokeMethod" on "ManagementObject" with "1" argument(s): "Access denied"',
        'OPENCODE_FOO=bar baz',
        'OPENCODE_FOO=C:\Users\secret\file',
        'password=hunter2',
        'Bearer abc.def-ghi',
        "OPENCODE_FOO=bar`nSECRET=x",
        "OPENCODE_FOO=bar`rSECRET=x",
        'OPENCODE_FOO=bar=secret',
        'OPENCODE_FOO=',
        'OPENCODE_FOO=bar:baz',
        'OPENCODE_FOO=bar;baz',
        'OPENCODE_FOO/bar=baz'
    )
    foreach ($badDetail in $badDetails) {
        $badOut = @(Write-OCErrorResult -Action 'Stop' -Code 'OPENCODE_FOO' -Detail $badDetail)
        Assert-True (@($badOut | Where-Object { $_ -like 'OPENCODE_ERROR_DETAIL=*' }).Count -eq 0) ('unsafe detail rejected: ' + $badDetail)
        Assert-True (@($badOut | Where-Object { $_ -ceq 'OPENCODE_ERROR=OPENCODE_FOO' }).Count -eq 1) 'unsafe detail keeps error code unchanged'
        Assert-True (@($badOut | Where-Object { $_ -ceq 'OPENCODE_STATUS=FAIL' }).Count -eq 1) 'unsafe detail keeps status unchanged'
    }

    # 24. Preservation sentinel and mutex/state after all flows; secret canary in failure outputs absent.
    Reset-Sim
    Initialize-OCPilotState -Paths $script:Paths
    $sentinel = Join-Path $script:Paths.StateRoot 'user-data.sentinel'
    [IO.File]::WriteAllText($sentinel, 'DO-NOT-TOUCH-USER-DATA', (New-Object Text.UTF8Encoding($false)))
    $sentinelHash = Get-OCFileSha256 -Path $sentinel
    $null = Invoke-SimStart
    $st = Invoke-SimStatus
    $null = Invoke-SimStop
    Assert-Equal $sentinelHash (Get-OCFileSha256 -Path $sentinel) 'user sentinel untouched'
    $errOutput = ''
    try { $script:Sim.StartFail = $true; Invoke-SimStart | Out-Null } catch { $errOutput = [string]$_.Exception.Message }
    Assert-NoSecret $errOutput $script:Sim.Password 'error text contains no OpenCode password'

    Write-Output ('OPENCODE_LIFECYCLE_SYNTHETIC_TESTS_PASS assertions=' + $script:TestCount)
}
finally {
    $env:LOCALAPPDATA = $OldLocal
    $env:USERPROFILE = $OldProfile
    $env:TMPDIR = $OldTmp
    try { Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}
