#requires -Version 5.1
<#
Fortis OpenCode Lifecycle core (Windows PowerShell 5.1 x64).

Actions:
  Status  read-only inspection and authenticated endpoint checks; never starts a server or mutates runtime
  Start   start Server (if absent), wait for readiness, start HTTPS Proxy; visible foreground supervisor waits outside lifecycle mutex
  Stop    verify active work, close Proxy gracefully, re-check active work via authenticated direct probe, stop Server
  Recover diagnose and repair only known partial states; never kills unconfirmed/legacy processes
  Functions dot-source functions for isolated synthetic tests

Security boundaries:
- Reuses canonical Script Center resolver and shared FortisContainerPolicy.ps1; never changes Guard/Docker/Repo.
- Lifecycle mutex serializes state transitions only; it is released before the foreground WaitForExit.
- Graceful proxy stop is bound to one random instanceId/PID/start-time; stale/replayed requests are ignored by Go.
- OpenCode password is interactive only (not persisted); Windows Basic password uses existing CurrentUser DPAPI state and is preserved.
- No generic Stop-Process/taskkill by image name; no SIGKILL on unconfirmed/running OpenCode or Proxy processes.
- No plaintext relay; fixed loopback endpoints and fixed shell-free container helpers only.
#>
[CmdletBinding()]
param(
    [ValidateSet('Status','Start','Stop','Recover','Functions')]
    [string]$Action = 'Status',
    [string]$GoExecutable = '',
    [string]$GoExecutableSha256 = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$script:OCSchemaVersion = 1
$script:OCProtocolVersion = 1
$script:OCExpectedDockerContext = 'desktop-linux'
$script:OCExpectedDockerEndpoint = 'npipe:////./pipe/dockerDesktopLinuxEngine'
$script:OCListenPort = 14096
$script:OCServerPort = 4096
$script:OCMutexName = 'Local\FortisOpenCode.Lifecycle'
$script:OCAuthRealm = 'Fortis OpenCode Proxy'
$script:OCSupportedServerVersion = '2.5.1'
$script:OCProductionFiles = @(
    'main.go', 'config.go', 'auth.go', 'tls.go', 'transport.go',
    'listener.go', 'proxy.go', 'lifecycle.go'
)
$script:OCHelperFiles = @(
    'helpers/inspect.js', 'helpers/probe.js', 'helpers/start.js', 'helpers/terminate.js'
)
$script:OCSourceHashes = @{
    'go.mod'                 = '8214275c47e8c360fc9aa396c52bf95ea4f5967ed8189e40e9893330b69a4fcf'
    'main.go'                = '4af96b2d658686586bfe9aa10cde04c2c6e97c23cc26a560a0374e5aabee20a9'
    'config.go'              = '9ff9717ec5833c5885dc132bef98b5eaa579c2ffec7eba45ddfa05fd2e17faa2'
    'auth.go'                = '77c4a9d5841b826baca5f0e8c123ba3cb2eebcd8c1f976316ac8c4adbc9e665b'
    'tls.go'                 = '40673f7083321941ea7594287fb15dd43aff01bc525aa08a941cb1212d605aa0'
    'transport.go'           = '8ef9f1d210fc0d34225dd3a21ca271544dcbd97281defb7acbf269bfbfe9b500'
    'listener.go'            = 'a96ea02d58f04b77a5ada91688346efa08f97d024d955fca6849e0e91b5e27f9'
    'proxy.go'               = '1ae8ce3c8609f4f39517e7abfe40de0c57be572a7ee91fa4618f1d25a888909c'
    'lifecycle.go'           = '02bbbcdbc7260c1f8db38deb007df70ed97dc66f1d01fd09b8029b6228352c95'
    'helpers/inspect.js'     = '28b971a8990139dc137202a42099afec241a7bbfa8573f9ca3264706be46bb25'
    'helpers/probe.js'       = '7afb67796bd81c29b04dc0f18063b27ff78d85639c535bf96320692c40100d5e'
    'helpers/start.js'       = '3341b6d801211fdc455153c7692939c440c61a308d921544a9d4d93dba267909'
    'helpers/terminate.js'   = 'd9acfb04667c549e59451c3130e3a691d73745cf9ead2a00a6430c7f128f6557'
}
$script:OCDPAPIEntropy = 'FortisOpenCodeProxyPilot.v1'
$script:OCPollIntervalMs = 200
$script:OCServerReadyTimeoutMs = 20000
$script:OCProxyReadyTimeoutMs = 20000
$script:OCStopProxyTimeoutMs = 15000
$script:OCStopServerTimeoutMs = 20000

function Get-OCExceptionCode {
    param($ErrorRecord)
    $msg = ''
    if ($null -ne $ErrorRecord -and $null -ne $ErrorRecord.Exception) {
        $msg = [string]$ErrorRecord.Exception.Message
    }
    if ($msg -match '^(OPENCODE_[A-Z0-9_]+)') { return $Matches[1] }
    return 'OPENCODE_UNEXPECTED_ERROR'
}

function Get-OCUtcNowText {
    return [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-OCUtcDate {
    param([string]$Text, [string]$Label)
    try {
        return [DateTime]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    } catch {
        throw ('OPENCODE_DATE_INVALID=' + $Label)
    }
}

function ConvertTo-OCJsonText {
    param($Object)
    return (ConvertTo-Json -InputObject $Object -Compress -Depth 8)
}

function ConvertFrom-OCJsonStrict {
    param([string]$Text, [string]$Label, [int]$MaxBytes = 1048576)
    if ($null -eq $Text -or $Text.Length -eq 0 -or $Text.Length -gt $MaxBytes) {
        throw ('OPENCODE_JSON_INVALID=' + $Label)
    }
    $trim = $Text.Trim()
    if ($trim.Length -eq 0 -or $trim[0] -ne '{') {
        throw ('OPENCODE_JSON_NOT_OBJECT=' + $Label)
    }
    try {
        $value = ConvertFrom-Json -InputObject $trim -ErrorAction Stop
    } catch {
        throw ('OPENCODE_JSON_INVALID=' + $Label)
    }
    if ($null -eq $value -or $value -is [System.Array] -or $value -is [string] -or
        $value -is [System.ValueType]) {
        throw ('OPENCODE_JSON_NOT_OBJECT=' + $Label)
    }
    return $value
}

function Get-OCField {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $Default }
    return $prop.Value
}

function Assert-OCExactPropertySet {
    param($Object, [string[]]$Required, [string]$Label)
    if ($null -eq $Object -or $Object -is [System.Array] -or $Object -is [string] -or
        $Object -is [System.ValueType]) {
        throw ('OPENCODE_JSON_NOT_OBJECT=' + $Label)
    }
    $names = @($Object.PSObject.Properties | ForEach-Object { [string]$_.Name })
    $missing = @($Required | Where-Object { $names -cnotcontains $_ })
    $extra = @($names | Where-Object { $Required -cnotcontains $_ })
    if ($missing.Count -ne 0 -or $extra.Count -ne 0) {
        throw ('OPENCODE_JSON_SHAPE_INVALID=' + $Label)
    }
}

function Test-OCSha256Hex {
    param([string]$Value)
    return ($Value -cmatch '^[0-9a-f]{64}$')
}

function Get-OCFileSha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-OCPaths {
    $localAppData = [Environment]::GetEnvironmentVariable('LOCALAPPDATA', 'Process')
    if ([string]::IsNullOrWhiteSpace($localAppData)) { throw 'OPENCODE_LOCALAPPDATA_MISSING' }
    $stateRoot = [IO.Path]::GetFullPath((Join-Path $localAppData 'Fortis\OpenCodeProxyPilot')).TrimEnd('\', '/')
    $userProfile = [Environment]::GetEnvironmentVariable('USERPROFILE', 'Process')
    if ([string]::IsNullOrWhiteSpace($userProfile)) { $userProfile = [Environment]::GetFolderPath('UserProfile') }
    $scriptCenterRoot = ''
    if (-not [string]::IsNullOrWhiteSpace($userProfile)) {
        $scriptCenterRoot = [IO.Path]::GetFullPath((Join-Path $userProfile 'Repos\script-control-center')).TrimEnd('\', '/')
    }
    return [pscustomobject]@{
        StateRoot        = $stateRoot
        BuildRoot        = (Join-Path $stateRoot 'bin')
        TLSRoot          = (Join-Path $stateRoot 'tls')
        GoCacheRoot      = (Join-Path $stateRoot 'gocache')
        GoModCacheRoot   = (Join-Path $stateRoot 'gomodcache')
        GoTmpRoot        = (Join-Path $stateRoot 'gotmp')
        GoPathRoot       = (Join-Path $stateRoot 'gopath')
        LifecycleRoot    = (Join-Path $stateRoot 'lifecycle')
        AuthSecretFile   = (Join-Path $stateRoot 'windows-auth.dpapi')
        ProxyExe         = (Join-Path (Join-Path $stateRoot 'bin') 'fortis-opencode-proxy.exe')
        ProxyBuildTemp   = (Join-Path (Join-Path $stateRoot 'bin') 'fortis-opencode-proxy.build.exe')
        InstanceFile     = (Join-Path (Join-Path $stateRoot 'lifecycle') 'proxy-instance.json')
        ScriptCenterRoot = $scriptCenterRoot
        ProxySourceRoot  = (Join-Path $PSScriptRoot 'opencode-proxy')
    }
}

# ---------------------------------------------------------------------------
# Private filesystem, ACL and reparse checks
# ---------------------------------------------------------------------------

function Assert-OCNoReparsePointPath {
    param([string]$Path, [string]$Label)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw ('OPENCODE_REPARSE_PATH_EMPTY=' + $Label) }
    $current = [IO.Path]::GetFullPath($Path)
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw ('OPENCODE_REPARSE_POINT_FORBIDDEN=' + $Label)
            }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -ceq $current) { break }
        $current = $parent
    }
}

function Set-OCPrivateAcl {
    param([string]$Path, [string]$Label, [bool]$Directory)
    Assert-OCNoReparsePointPath -Path $Path -Label $Label
    $ownerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    try {
        if ($Directory) {
            $acl = New-Object System.Security.AccessControl.DirectorySecurity
            $inheritFlags = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
                           [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
        } else {
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $inheritFlags = [System.Security.AccessControl.InheritanceFlags]::None
        }
        $acl.SetOwner($ownerSid)
        $acl.SetAccessRuleProtection($true, $false)
        $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
        $ownerRule = New-Object -TypeName System.Security.AccessControl.FileSystemAccessRule -ArgumentList @(
            $ownerSid, [System.Security.AccessControl.FileSystemRights]::FullControl,
            $inheritFlags, [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow
        )
        $systemRule = New-Object -TypeName System.Security.AccessControl.FileSystemAccessRule -ArgumentList @(
            $systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl,
            $inheritFlags, [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow
        )
        $null = $acl.AddAccessRule($ownerRule)
        $null = $acl.AddAccessRule($systemRule)
        if ($Directory) {
            [IO.Directory]::SetAccessControl($Path, $acl)
        } else {
            [IO.File]::SetAccessControl($Path, $acl)
        }
    } catch {
        throw ('OPENCODE_ACL_SET_FAILED=' + $Label)
    }
}

function Assert-OCPrivateAcl {
    param([string]$Path, [string]$Label)
    Assert-OCNoReparsePointPath -Path $Path -Label $Label
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw ('OPENCODE_REPARSE_POINT_FORBIDDEN=' + $Label)
    }
    $isDir = [bool]$item.PSIsContainer
    if ($isDir) { $acl = [IO.Directory]::GetAccessControl($Path) }
    else { $acl = [IO.File]::GetAccessControl($Path) }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($ownerSid -cne $currentSid) { throw ('OPENCODE_ACL_OWNER_MISMATCH=' + $Label) }
    if (-not $acl.AreAccessRulesProtected) { throw ('OPENCODE_ACL_INHERITANCE_NOT_DISABLED=' + $Label) }
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if ($rules.Count -eq 0) { throw ('OPENCODE_ACL_EMPTY=' + $Label) }
    $allowed = @($currentSid, 'S-1-5-18')
    $requiredInheritance = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
                           [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    foreach ($rule in $rules) {
        if ($rule.IsInherited) { throw ('OPENCODE_ACL_INHERITED_RULE=' + $Label) }
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
            throw ('OPENCODE_ACL_NON_ALLOW_RULE=' + $Label)
        }
        if ($rule.FileSystemRights -ne [System.Security.AccessControl.FileSystemRights]::FullControl) {
            throw ('OPENCODE_ACL_RIGHTS_UNEXPECTED=' + $Label)
        }
        if ($rule.PropagationFlags -ne [System.Security.AccessControl.PropagationFlags]::None) {
            throw ('OPENCODE_ACL_PROPAGATION_UNEXPECTED=' + $Label)
        }
        $sid = $rule.IdentityReference.Value
        if ($allowed -notcontains $sid) { throw ('OPENCODE_ACL_UNEXPECTED_PRINCIPAL=' + $Label) }
        if ($sid -ceq $currentSid) {
            if ($isDir) {
                if (($rule.InheritanceFlags -band $requiredInheritance) -ne $requiredInheritance) {
                    throw ('OPENCODE_ACL_INHERITANCE_FLAGS_INVALID=' + $Label)
                }
            } elseif ($rule.InheritanceFlags -ne [System.Security.AccessControl.InheritanceFlags]::None) {
                throw ('OPENCODE_ACL_INHERITANCE_FLAGS_INVALID=' + $Label)
            }
        }
    }
}

function Initialize-OCPrivateDirectory {
    param([string]$Path, [string]$Label)
    Assert-OCNoReparsePointPath -Path $Path -Label $Label
    $existed = Test-Path -LiteralPath $Path
    if (-not $existed) {
        $null = New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop
        Assert-OCNoReparsePointPath -Path $Path -Label $Label
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (-not $item.PSIsContainer) { throw ('OPENCODE_STATE_PATH_NOT_DIRECTORY=' + $Label) }
        Set-OCPrivateAcl -Path $Path -Label $Label -Directory $true
        Assert-OCPrivateAcl -Path $Path -Label $Label
        return
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $item.PSIsContainer) { throw ('OPENCODE_STATE_PATH_NOT_DIRECTORY=' + $Label) }
    # Existing state objects must already satisfy the expected protection.
    # Never repair an unexpected ACL in place: fail closed for owner review.
    Assert-OCPrivateAcl -Path $Path -Label $Label
}

function Set-OCNewPrivateFileAcl {
    param([string]$Path, [string]$Label)
    Assert-OCNoReparsePointPath -Path $Path -Label $Label
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ('OPENCODE_PROTECTED_FILE_MISSING=' + $Label)
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer) { throw ('OPENCODE_EXPECTED_FILE=' + $Label) }
    Set-OCPrivateAcl -Path $Path -Label $Label -Directory $false
    Assert-OCPrivateAcl -Path $Path -Label $Label
}

function Protect-OCPrivateFile {
    param([string]$Path, [string]$Label)
    # Existing objects are verified, never re-ACLed in place.
    Assert-OCPrivateFile -Path $Path -Label $Label
}

function Initialize-OCAtomicFileHelper {
    if ('FortisOpenCodeAtomicFile' -as [type]) { return }
    try {
        Add-Type -TypeDefinition @'
using System.IO;
public static class FortisOpenCodeAtomicFile {
    public static void Replace(string source, string destination) {
        File.Replace(source, destination, null);
    }
}
'@ -ErrorAction Stop
    } catch {
        throw 'OPENCODE_ATOMIC_FILE_HELPER_FAILED'
    }
}

function Assert-OCPrivateFile {
    param([string]$Path, [string]$Label)
    Assert-OCNoReparsePointPath -Path $Path -Label $Label
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ('OPENCODE_PROTECTED_FILE_MISSING=' + $Label)
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer) { throw ('OPENCODE_EXPECTED_FILE=' + $Label) }
    Assert-OCPrivateAcl -Path $Path -Label $Label
}

function Initialize-OCPilotState {
    param($Paths)
    Initialize-OCPrivateDirectory -Path $Paths.StateRoot -Label 'state-root'
    Initialize-OCPrivateDirectory -Path $Paths.BuildRoot -Label 'build-root'
    Initialize-OCPrivateDirectory -Path $Paths.TLSRoot -Label 'tls-root'
    Initialize-OCPrivateDirectory -Path $Paths.GoCacheRoot -Label 'gocache-root'
    Initialize-OCPrivateDirectory -Path $Paths.GoModCacheRoot -Label 'gomodcache-root'
    Initialize-OCPrivateDirectory -Path $Paths.GoTmpRoot -Label 'gotmp-root'
    Initialize-OCPrivateDirectory -Path $Paths.GoPathRoot -Label 'gopath-root'
    Initialize-OCPrivateDirectory -Path $Paths.LifecycleRoot -Label 'lifecycle-root'
}

function Write-OCPrivateTextFileAtomic {
    param([string]$Path, [string]$Label, [string]$Text)
    Assert-OCNoReparsePointPath -Path $Path -Label $Label
    $parent = [IO.Path]::GetDirectoryName($Path)
    if ([string]::IsNullOrWhiteSpace($parent)) { throw ('OPENCODE_PATH_INVALID=' + $Label) }
    $targetExisted = Test-Path -LiteralPath $Path
    if ($targetExisted) { Assert-OCPrivateFile -Path $Path -Label $Label }
    $temp = $Path + '.tmp-' + [Guid]::NewGuid().ToString('N')
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($temp, $Text, $utf8)
        Set-OCNewPrivateFileAcl -Path $temp -Label ($Label + '-tmp')
        if ($targetExisted) {
            Initialize-OCAtomicFileHelper
            [FortisOpenCodeAtomicFile]::Replace($temp, $Path)
        } else {
            [IO.File]::Move($temp, $Path)
        }
        Assert-OCPrivateFile -Path $Path -Label $Label
    } finally {
        if (Test-Path -LiteralPath $temp) {
            try { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Remove-OCPrivateFileVerified {
    param([string]$Path, [string]$Label)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    Assert-OCPrivateFile -Path $Path -Label $Label
    Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
}

# ---------------------------------------------------------------------------
# Secret helpers (OpenCode password is never persisted)
# ---------------------------------------------------------------------------

function Read-OCPlainSecret {
    param([string]$Prompt)
    if (-not [Environment]::UserInteractive) { throw 'OPENCODE_PASSWORD_PROMPT_UNAVAILABLE' }
    try {
        $secure = Read-Host -Prompt $Prompt -AsSecureString
    } catch {
        throw 'OPENCODE_PASSWORD_PROMPT_UNAVAILABLE'
    }
    if ($null -eq $secure -or $secure.Length -eq 0) { throw 'OPENCODE_PASSWORD_REQUIRED' }
    $bstr = [IntPtr]::Zero
    try {
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        if ($bstr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        $secure.Dispose()
    }
    if ([string]::IsNullOrEmpty($plain) -or $plain -match '[\x00\r\n]') {
        $plain = $null
        throw 'OPENCODE_PASSWORD_INVALID'
    }
    return $plain
}

function Read-OCConfirmation {
    param([string]$Prompt)
    if (-not [Environment]::UserInteractive) { throw 'OPENCODE_CONFIRMATION_UNAVAILABLE' }
    try {
        $answer = Read-Host -Prompt $Prompt
    } catch {
        throw 'OPENCODE_CONFIRMATION_UNAVAILABLE'
    }
    return ([string]$answer -ceq 'YES')
}

function Initialize-OCSecurityAssembly {
    if (-not ('System.Security.Cryptography.ProtectedData' -as [type])) {
        Add-Type -AssemblyName System.Security -ErrorAction Stop | Out-Null
    }
}

function Read-OCDpapiFile {
    param([string]$Path)
    Assert-OCPrivateFile -Path $Path -Label 'windows-auth-dpapi'
    $encoded = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8).Trim()
    if ($encoded.Length -eq 0 -or $encoded.Length -gt 8192) { throw 'OPENCODE_WINDOWS_AUTH_DPAPI_INVALID' }
    try {
        $cipher = [Convert]::FromBase64String($encoded)
        Initialize-OCSecurityAssembly
        $entropy = [Text.Encoding]::UTF8.GetBytes($script:OCDPAPIEntropy)
        $plainBytes = [Security.Cryptography.ProtectedData]::Unprotect(
            $cipher, $entropy, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $plain = [Text.Encoding]::UTF8.GetString($plainBytes)
    } catch {
        throw 'OPENCODE_WINDOWS_AUTH_DPAPI_INVALID'
    }
    if ($plain -cnotmatch '^[A-Za-z0-9_-]{43}$') { throw 'OPENCODE_WINDOWS_AUTH_DPAPI_INVALID' }
    return $plain
}

function Write-OCDpapiFile {
    param([string]$Path, [string]$PlainText)
    if ($PlainText -cnotmatch '^[A-Za-z0-9_-]{43}$') { throw 'OPENCODE_WINDOWS_AUTH_SECRET_INVALID' }
    Initialize-OCSecurityAssembly
    try {
        $entropy = [Text.Encoding]::UTF8.GetBytes($script:OCDPAPIEntropy)
        $plainBytes = [Text.Encoding]::UTF8.GetBytes($PlainText)
        $cipher = [Security.Cryptography.ProtectedData]::Protect(
            $plainBytes, $entropy, [Security.Cryptography.DataProtectionScope]::CurrentUser)
        $encoded = [Convert]::ToBase64String($cipher)
    } catch {
        throw 'OPENCODE_WINDOWS_AUTH_DPAPI_WRITE_FAILED'
    }
    Write-OCPrivateTextFileAtomic -Path $Path -Label 'windows-auth-dpapi' -Text $encoded
}

function New-OCWindowsAuthPassword {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $b64 = [Convert]::ToBase64String($bytes)
    $pass = $b64.Replace('+', '-').Replace('/', '_').TrimEnd('=')
    if ($pass -cnotmatch '^[A-Za-z0-9_-]{43}$') { throw 'OPENCODE_WINDOWS_AUTH_GENERATE_FAILED' }
    return $pass
}

function Get-OCWindowsAuthSecret {
    param($Paths, [bool]$CreateIfMissing)
    if (Test-Path -LiteralPath $Paths.AuthSecretFile) {
        $secret = Read-OCDpapiFile -Path $Paths.AuthSecretFile
        return [pscustomobject]@{ Secret = $secret; Path = $Paths.AuthSecretFile; Created = $false }
    }
    if (-not $CreateIfMissing) { throw 'OPENCODE_WINDOWS_AUTH_SECRET_MISSING' }
    $secret = New-OCWindowsAuthPassword
    Write-OCDpapiFile -Path $Paths.AuthSecretFile -PlainText $secret
    return [pscustomobject]@{ Secret = $secret; Path = $Paths.AuthSecretFile; Created = $true }
}

# ---------------------------------------------------------------------------
# Source integrity, trusted Go build and TLS state
# ---------------------------------------------------------------------------

function Assert-OCSourceIntegrity {
    param($Paths)
    Assert-OCNoReparsePointPath -Path $Paths.ProxySourceRoot -Label 'proxy-source-root'
    if (-not (Test-Path -LiteralPath $Paths.ProxySourceRoot -PathType Container)) {
        throw 'OPENCODE_PROXY_SOURCE_MISSING'
    }
    $expectedCount = $script:OCProductionFiles.Count + $script:OCHelperFiles.Count + 1
    if (@($script:OCSourceHashes.Keys).Count -ne $expectedCount) {
        throw 'OPENCODE_PROXY_SOURCE_MANIFEST_INVALID'
    }
    foreach ($rel in @($script:OCSourceHashes.Keys | Sort-Object)) {
        $path = Join-Path $Paths.ProxySourceRoot ($rel.Replace('/', '\'))
        Assert-OCNoReparsePointPath -Path $path -Label ('source-' + $rel)
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw ('OPENCODE_PROXY_SOURCE_MISSING=' + $rel)
        }
        if ((Get-OCFileSha256 -Path $path) -cne [string]$script:OCSourceHashes[$rel]) {
            throw ('OPENCODE_PROXY_SOURCE_HASH_MISMATCH=' + $rel)
        }
    }
    $goFiles = @(Get-ChildItem -LiteralPath $Paths.ProxySourceRoot -File -Filter '*.go' |
        ForEach-Object { [string]$_.Name })
    foreach ($name in $goFiles) {
        if ($script:OCProductionFiles -notcontains $name -and $name -notlike '*_test.go') {
            throw ('OPENCODE_PROXY_UNEXPECTED_GO_SOURCE=' + $name)
        }
    }
    $helperDir = Join-Path $Paths.ProxySourceRoot 'helpers'
    foreach ($file in @(Get-ChildItem -LiteralPath $helperDir -File -Force -ErrorAction Stop)) {
        $rel = 'helpers/' + [string]$file.Name
        if ($script:OCHelperFiles -notcontains $rel) {
            throw ('OPENCODE_PROXY_UNEXPECTED_HELPER=' + [string]$file.Name)
        }
    }
}

function Resolve-OCGoExecutable {
    param([string]$Path, [string]$ExpectedSha256)
    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        throw 'OPENCODE_GO_EXECUTABLE_REQUIRED'
    }
    if ($ExpectedSha256 -notmatch '^[0-9a-fA-F]{64}$') { throw 'OPENCODE_GO_EXECUTABLE_SHA256_REQUIRED' }
    if (-not [IO.Path]::IsPathRooted($Path)) { throw 'OPENCODE_GO_EXECUTABLE_ABSOLUTE_REQUIRED' }
    Assert-OCNoReparsePointPath -Path $Path -Label 'go-executable'
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw 'OPENCODE_GO_EXECUTABLE_INVALID'
    }
    if ((Get-OCFileSha256 -Path $item.FullName) -cne $ExpectedSha256.ToLowerInvariant()) {
        throw 'OPENCODE_GO_EXECUTABLE_HASH_MISMATCH'
    }
    return [string]$item.FullName
}

function Assert-OCGoPreflight {
    param($Paths, [string]$GoExecutable, [string]$GoExecutableSha256)
    $go = Resolve-OCGoExecutable -Path $GoExecutable -ExpectedSha256 $GoExecutableSha256
    Assert-OCSourceIntegrity -Paths $Paths
    $versionOutput = @(& $go version 2>&1)
    if ($LASTEXITCODE -ne 0) { throw 'OPENCODE_GO_VERSION_CHECK_FAILED' }
    $versionText = ($versionOutput -join "`n").Trim()
    if ($versionText -notmatch '^go version go1\.27\.[0-9]+ windows/amd64$') {
        throw 'OPENCODE_GO_VERSION_INVALID'
    }
    return $go
}

function Build-OCProxyBinary {
    param($Paths, [string]$GoExecutable, [string]$GoExecutableSha256)
    $go = Assert-OCGoPreflight -Paths $Paths -GoExecutable $GoExecutable -GoExecutableSha256 $GoExecutableSha256
    $saved = @{}
    $names = @('GOFLAGS','GOWORK','GOENV','GOTOOLCHAIN','GOPROXY','GOSUMDB','GO111MODULE',
        'GOVCS','GOPRIVATE','GONOPROXY','GONOSUMDB','GOINSECURE','GOAUTH','CGO_ENABLED',
        'GOOS','GOARCH','GOEXPERIMENT','GOCACHE','GOMODCACHE','GOTMPDIR','GOPATH')
    foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
    try {
        $values = @{
            GOFLAGS = ''; GOWORK = 'off'; GOENV = 'off'; GOTOOLCHAIN = 'local'; GOPROXY = 'off';
            GOSUMDB = 'off'; GO111MODULE = 'on'; GOVCS = ''; GOPRIVATE = ''; GONOPROXY = '';
            GONOSUMDB = ''; GOINSECURE = ''; GOAUTH = ''; CGO_ENABLED = '0'; GOOS = 'windows';
            GOARCH = 'amd64'; GOEXPERIMENT = ''; GOCACHE = $Paths.GoCacheRoot;
            GOMODCACHE = $Paths.GoModCacheRoot; GOTMPDIR = $Paths.GoTmpRoot; GOPATH = $Paths.GoPathRoot
        }
        foreach ($name in $names) {
            [Environment]::SetEnvironmentVariable($name, [string]$values[$name], 'Process')
        }
        Assert-OCNoReparsePointPath -Path $Paths.ProxyExe -Label 'proxy-exe'
        Assert-OCNoReparsePointPath -Path $Paths.ProxyBuildTemp -Label 'proxy-exe-build-temp'
        if (Test-Path -LiteralPath $Paths.ProxyBuildTemp) {
            Assert-OCPrivateFile -Path $Paths.ProxyBuildTemp -Label 'proxy-exe-build-temp'
            Remove-Item -LiteralPath $Paths.ProxyBuildTemp -Force -ErrorAction Stop
        }
        Push-Location -LiteralPath $Paths.ProxySourceRoot
        try {
            $buildOutput = @(& $go build -mod=readonly -trimpath -buildvcs=false -ldflags '-s -w' `
                -o $Paths.ProxyBuildTemp @($script:OCProductionFiles) 2>&1)
            $buildExit = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($buildExit -ne 0 -or -not (Test-Path -LiteralPath $Paths.ProxyBuildTemp -PathType Leaf)) {
            throw 'OPENCODE_PROXY_GO_BUILD_FAILED'
        }
        Set-OCNewPrivateFileAcl -Path $Paths.ProxyBuildTemp -Label 'proxy-exe-build-temp'
        if (Test-Path -LiteralPath $Paths.ProxyExe) {
            Assert-OCPrivateFile -Path $Paths.ProxyExe -Label 'proxy-exe-old'
            Remove-Item -LiteralPath $Paths.ProxyExe -Force -ErrorAction Stop
        }
        Move-Item -LiteralPath $Paths.ProxyBuildTemp -Destination $Paths.ProxyExe -Force -ErrorAction Stop
        Assert-OCPrivateFile -Path $Paths.ProxyExe -Label 'proxy-exe'
        return $Paths.ProxyExe
    } finally {
        foreach ($name in $names) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
        }
    }
}

function Test-OCPilotCATrusted {
    param([string]$Thumbprint)
    try {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('Root', 'CurrentUser')
        try {
            $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
            foreach ($stored in $store.Certificates) {
                if ($stored.Thumbprint -ceq $Thumbprint) { return $true }
            }
        } finally { $store.Close() }
    } catch { }
    return $false
}

function Get-OCPilotTLSMetadata {
    param($Paths)
    $ca = Join-Path $Paths.TLSRoot 'ca.crt'
    $cert = Join-Path $Paths.TLSRoot 'server.crt'
    $key = Join-Path $Paths.TLSRoot 'server.key'
    Assert-OCPrivateFile -Path $ca -Label 'tls-ca'
    Assert-OCPrivateFile -Path $cert -Label 'tls-server-cert'
    Assert-OCPrivateFile -Path $key -Label 'tls-server-key'
    try {
        $x509 = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ca)
        $raw = $x509.GetRawCertData()
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $derHash = ([BitConverter]::ToString($sha.ComputeHash($raw))).Replace('-', '').ToLowerInvariant()
        } finally { $sha.Dispose() }
        $thumb = ([string]$x509.Thumbprint).ToUpperInvariant()
    } catch {
        throw 'OPENCODE_PROXY_TLS_METADATA_INVALID'
    }
    return [pscustomobject]@{
        CA = $ca; Cert = $cert; Key = $key;
        CADERSHA256 = $derHash; CAPEMFileSHA256 = (Get-OCFileSha256 -Path $ca);
        CAThumbprint = $thumb; Trusted = (Test-OCPilotCATrusted -Thumbprint $thumb)
    }
}

function Ensure-OCPilotTLS {
    param($Paths, [string]$ProxyExe)
    Assert-OCNoReparsePointPath -Path $Paths.TLSRoot -Label 'tls-root'
    $ca = Join-Path $Paths.TLSRoot 'ca.crt'
    $cert = Join-Path $Paths.TLSRoot 'server.crt'
    $key = Join-Path $Paths.TLSRoot 'server.key'
    $tlsPairs = @(@($ca, 'tls-ca'), @($cert, 'tls-server-cert'), @($key, 'tls-server-key'))
    $existing = @{}
    foreach ($pair in $tlsPairs) {
        $existing[[string]$pair[0]] = (Test-Path -LiteralPath $pair[0])
        if ($existing[[string]$pair[0]]) {
            # Existing TLS objects are validated as-is; never repair ACL in place.
            Assert-OCPrivateFile -Path $pair[0] -Label $pair[1]
        }
    }
    $output = @(& $ProxyExe --init-tls $Paths.TLSRoot 2>&1)
    if ($LASTEXITCODE -ne 0) { throw 'OPENCODE_PROXY_TLS_INIT_FAILED' }
    $values = @{}
    foreach ($line in $output) {
        if ($line -is [string] -and $line -match '^([A-Z0-9_]+)=(.*)$') {
            $values[$Matches[1]] = $Matches[2]
        }
    }
    if (-not $values.ContainsKey('TLS_CA_DER_SHA256') -or $values['TLS_CA_DER_SHA256'] -cnotmatch '^[0-9a-f]{64}$' -or
        -not $values.ContainsKey('TLS_CA_PEM_SHA256') -or $values['TLS_CA_PEM_SHA256'] -cnotmatch '^[0-9a-f]{64}$' -or
        -not $values.ContainsKey('TLS_CA_THUMBPRINT') -or $values['TLS_CA_THUMBPRINT'] -cnotmatch '^[0-9A-F]{40}$') {
        throw 'OPENCODE_PROXY_TLS_FINGERPRINT_INVALID'
    }
    foreach ($pair in $tlsPairs) {
        if (-not (Test-Path -LiteralPath $pair[0] -PathType Leaf)) { throw 'OPENCODE_PROXY_TLS_FILES_MISSING' }
        if ($existing[[string]$pair[0]]) {
            Assert-OCPrivateFile -Path $pair[0] -Label $pair[1]
        } else {
            # ACL is applied only to files created by this operation.
            Set-OCNewPrivateFileAcl -Path $pair[0] -Label $pair[1]
        }
    }
    $trusted = Test-OCPilotCATrusted -Thumbprint ([string]$values['TLS_CA_THUMBPRINT'])
    if (-not $trusted) { throw 'OPENCODE_PROXY_TLS_CA_NOT_TRUSTED' }
    return [pscustomobject]@{
        CA = $ca; Cert = $cert; Key = $key;
        CADERSHA256 = [string]$values['TLS_CA_DER_SHA256'];
        CAPEMFileSHA256 = [string]$values['TLS_CA_PEM_SHA256'];
        CAThumbprint = [string]$values['TLS_CA_THUMBPRINT']; Trusted = $true
    }
}

# ---------------------------------------------------------------------------
# Guard context and fixed container Node helpers
# ---------------------------------------------------------------------------

function Get-OCTrustedGuardPath {
    param($Paths)
    $root = [string]$Paths.ScriptCenterRoot
    if ([string]::IsNullOrWhiteSpace($root)) { throw 'OPENCODE_SCRIPT_CENTER_ROOT_MISSING' }
    $resolver = Join-Path $root 'Get-TunnelWindowsMirror.ps1'
    if (-not (Test-Path -LiteralPath $resolver -PathType Leaf)) {
        throw 'OPENCODE_TRUSTED_RESOLVER_MISSING'
    }
    . $resolver
    if (-not (Get-Command Get-FortisTunnelWindowsMirror -ErrorAction SilentlyContinue)) {
        throw 'OPENCODE_TRUSTED_RESOLVER_UNAVAILABLE'
    }
    $mirror = Get-FortisTunnelWindowsMirror -ScriptCenterRoot $root
    if ($null -eq $mirror -or [string]::IsNullOrWhiteSpace([string]$mirror.Root)) {
        throw 'OPENCODE_TRUSTED_MIRROR_INVALID'
    }
    $guardPath = Join-Path ([string]$mirror.Root) 'launchers\shared\FortisContainerPolicy.ps1'
    if (-not (Test-Path -LiteralPath $guardPath -PathType Leaf)) { throw 'OPENCODE_GUARD_MISSING' }
    return $guardPath
}

function Assert-OCNoDockerEnvOverrides {
    foreach ($name in @('DOCKER_HOST','DOCKER_CONFIG','DOCKER_TLS_VERIFY','DOCKER_CERT_PATH')) {
        $value = [Environment]::GetEnvironmentVariable($name, 'Process')
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            throw ('OPENCODE_DOCKER_ENV_OVERRIDE=' + $name)
        }
    }
    $contextValue = [Environment]::GetEnvironmentVariable('DOCKER_CONTEXT', 'Process')
    if (-not [string]::IsNullOrWhiteSpace($contextValue) -and $contextValue -cne $script:OCExpectedDockerContext) {
        throw 'OPENCODE_DOCKER_ENV_OVERRIDE=DOCKER_CONTEXT'
    }
}

function Get-OCPinnedDockerTarget {
    param([string]$DockerPath)
    Assert-OCNoDockerEnvOverrides
    $contextOutput = @(& $DockerPath context show 2>$null)
    if ($LASTEXITCODE -ne 0 -or $contextOutput.Count -ne 1 -or
        ([string]$contextOutput[0]).Trim() -cne $script:OCExpectedDockerContext) {
        throw 'OPENCODE_DOCKER_CONTEXT_INVALID'
    }
    $endpointOutput = @(& $DockerPath context inspect --format '{{.Endpoints.docker.Host}}' $script:OCExpectedDockerContext 2>$null)
    if ($LASTEXITCODE -ne 0 -or $endpointOutput.Count -ne 1 -or
        ([string]$endpointOutput[0]).Trim() -cne $script:OCExpectedDockerEndpoint) {
        throw 'OPENCODE_DOCKER_ENDPOINT_INVALID'
    }
    return [pscustomobject]@{
        DockerPath = $DockerPath
        Context = $script:OCExpectedDockerContext
        Endpoint = $script:OCExpectedDockerEndpoint
    }
}

function Get-OCGuardSnapshot {
    param([bool]$RequireRunning)
    if (-not (Get-Command Assert-FortisWindowsOwner -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-FortisContainerContext -ErrorAction SilentlyContinue)) {
        throw 'OPENCODE_GUARD_NOT_LOADED'
    }
    $null = Assert-FortisWindowsOwner
    $dockerPath = Get-FortisDockerPath
    Assert-OCNoReparsePointPath -Path $dockerPath -Label 'docker-exe'
    $target = Get-OCPinnedDockerTarget -DockerPath $dockerPath
    $oldContext = [Environment]::GetEnvironmentVariable('DOCKER_CONTEXT', 'Process')
    try {
        [Environment]::SetEnvironmentVariable('DOCKER_CONTEXT', $target.Context, 'Process')
        $context = Get-FortisContainerContext -AllowStopped
        $running = [bool]$context.Info.State.Running
        $snapshot = $null
        if ($running) {
            $snapshot = Get-FortisLinuxRuntimeSnapshot -Context $context
        } elseif ($RequireRunning) {
            throw 'OPENCODE_CONTAINER_NOT_RUNNING_NO_START'
        }
    } finally {
        [Environment]::SetEnvironmentVariable('DOCKER_CONTEXT', $oldContext, 'Process')
    }
    if ($context.DockerPath -cne $target.DockerPath) { throw 'OPENCODE_DOCKER_PATH_CHANGED' }
    $after = Get-OCPinnedDockerTarget -DockerPath $target.DockerPath
    if ($after.Context -cne $target.Context -or $after.Endpoint -cne $target.Endpoint) {
        throw 'OPENCODE_DOCKER_TARGET_CHANGED'
    }
    if ([string]$context.ContainerId -cnotmatch '^[0-9a-f]{64}$') { throw 'OPENCODE_CONTAINER_ID_INVALID' }
    if ($running) {
        if ($null -eq $snapshot -or -not $snapshot.LinuxSecurityVerified -or -not $snapshot.DirectEntryAvailable) {
            throw 'OPENCODE_LINUX_RUNTIME_NOT_VERIFIED'
        }
    }
    return [pscustomobject]@{
        DockerPath = [string]$context.DockerPath
        DockerContext = [string]$target.Context
        DockerEndpoint = [string]$target.Endpoint
        ContainerId = [string]$context.ContainerId
        LinuxUser = [string]$script:FortisPolicy.LinuxUser
        LinuxNodePath = [string]$script:FortisPolicy.LinuxNodePath
        Running = $running
        LinuxSecurityVerified = [bool]$running
        DirectEntryAvailable = [bool]$running
    }
}

function ConvertTo-OCNodeEval {
    param([string]$NodeCode)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($NodeCode))
    return "eval(Buffer.from('" + $b64 + "','base64').toString('utf8'))"
}

function Get-OCContainerHelperSource {
    param($Paths, [string]$Mode)
    $map = @{
        inspect = 'helpers/inspect.js';
        probe = 'helpers/probe.js';
        start = 'helpers/start.js';
        terminate = 'helpers/terminate.js'
    }
    if (-not $map.ContainsKey($Mode)) { throw 'OPENCODE_CONTAINER_MODE_INVALID' }
    $rel = [string]$map[$Mode]
    $path = Join-Path $Paths.ProxySourceRoot ($rel.Replace('/', '\'))
    Assert-OCNoReparsePointPath -Path $path -Label ('helper-' + $Mode)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('OPENCODE_HELPER_MISSING=' + $Mode) }
    if ((Get-OCFileSha256 -Path $path) -cne [string]$script:OCSourceHashes[$rel]) {
        throw ('OPENCODE_HELPER_HASH_MISMATCH=' + $Mode)
    }
    return [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
}

function Invoke-OCContainerNode {
    param($Guard, $Paths, [string]$Mode, $InputObject = $null, [int]$TimeoutMs = 15000)
    $source = Get-OCContainerHelperSource -Paths $Paths -Mode $Mode
    $evalArg = ConvertTo-OCNodeEval -NodeCode $source
    if ([string]$Guard.LinuxUser -cnotmatch '^[1-9][0-9]{0,9}:[1-9][0-9]{0,9}$' -or
        [string]$Guard.ContainerId -cnotmatch '^[0-9a-f]{64}$' -or
        [string]$Guard.LinuxNodePath -cnotmatch '^/[A-Za-z0-9._/-]+$' -or
        [string]$Guard.DockerPath -notmatch '^[A-Za-z]:[\\/]') {
        throw 'OPENCODE_GUARD_FIELDS_INVALID'
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = [string]$Guard.DockerPath
    $psi.Arguments = 'exec -i --user ' + [string]$Guard.LinuxUser + ' ' + [string]$Guard.ContainerId +
        ' ' + [string]$Guard.LinuxNodePath + ' -e ' + $evalArg
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        if (-not $proc.Start()) { throw 'OPENCODE_CONTAINER_HELPER_START_FAILED' }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($null -ne $InputObject) {
            $json = ConvertTo-OCJsonText -Object $InputObject
            $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
            $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $proc.StandardInput.BaseStream.Flush()
        }
        try { $proc.StandardInput.Close() } catch { }
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
            try { $proc.WaitForExit(2000) } catch { }
            throw 'OPENCODE_CONTAINER_HELPER_TIMEOUT'
        }
        $output = $outTask.Result
        $null = $errTask.Result
        if ($proc.ExitCode -ne 0) { throw 'OPENCODE_CONTAINER_HELPER_FAILED' }
        $lines = @($output -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($lines.Count -eq 0) { throw 'OPENCODE_CONTAINER_HELPER_OUTPUT_INVALID' }
        return (ConvertFrom-OCJsonStrict -Text ([string]$lines[$lines.Count - 1]) -Label ('container-' + $Mode))
    } finally {
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
        try { $proc.Dispose() } catch { }
    }
}

# ---------------------------------------------------------------------------
# Windows process/listener inspection and proxy instance metadata
# ---------------------------------------------------------------------------

function Test-OCProcessVanished {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return $true }
    $proc = $null
    try {
        try {
            $proc = [Diagnostics.Process]::GetProcessById($ProcessId)
        } catch [System.ArgumentException] {
            return $true
        } catch {
            return $false
        }
        try {
            return [bool]$proc.HasExited
        } catch {
            return $false
        }
    } finally {
        if ($null -ne $proc) { try { $proc.Dispose() } catch { } }
    }
}

function Get-OCCurrentOwnerSid {
    try {
        return [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    } catch {
        throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
    }
}

function Get-OCCurrentSessionId {
    try {
        $current = [Diagnostics.Process]::GetCurrentProcess()
        try { return [int]$current.SessionId } finally { $current.Dispose() }
    } catch {
        throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
    }
}

function Get-OCProcessByIdState {
    param([int]$ProcessId)
    $proc = $null
    try {
        try {
            $proc = [Diagnostics.Process]::GetProcessById($ProcessId)
        } catch [System.ArgumentException] {
            return [pscustomobject]@{ Exists = $false; StartTimeUtc = $null; SessionId = 0 }
        } catch {
            if (Test-OCProcessVanished -ProcessId $ProcessId) {
                return [pscustomobject]@{ Exists = $false; StartTimeUtc = $null; SessionId = 0 }
            }
            throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
        }
        try {
            if ($proc.HasExited) {
                return [pscustomobject]@{ Exists = $false; StartTimeUtc = $null; SessionId = 0 }
            }
            return [pscustomobject]@{
                Exists = $true
                StartTimeUtc = $proc.StartTime.ToUniversalTime()
                SessionId = [int]$proc.SessionId
            }
        } catch {
            if (Test-OCProcessVanished -ProcessId $ProcessId) {
                return [pscustomobject]@{ Exists = $false; StartTimeUtc = $null; SessionId = 0 }
            }
            throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
        }
    } finally {
        if ($null -ne $proc) { try { $proc.Dispose() } catch { } }
    }
}

function Get-OCProxyCimItems {
    $query = "SELECT Handle, ProcessId, Name, ExecutablePath, ParentProcessId, SessionId FROM Win32_Process WHERE Name = 'fortis-opencode-proxy.exe'"
    $searcher = $null
    try {
        $searcher = New-Object System.Management.ManagementObjectSearcher($query)
        $items = @($searcher.Get())
        return [pscustomobject]@{ Items = @($items); Searcher = $searcher }
    } catch {
        if ($null -ne $searcher) { try { $searcher.Dispose() } catch { } }
        throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
    }
}

function Get-OCProxyProcesses {
    param($Paths)
    $source = $null
    try {
        $source = Get-OCProxyCimItems
        $items = @($source.Items)
        $ownSid = Get-OCCurrentOwnerSid
        $ownSession = Get-OCCurrentSessionId
        $expectedPath = [IO.Path]::GetFullPath($Paths.ProxyExe)
        $result = @()
        foreach ($item in $items) {
            $pidValue = 0
            try {
                try { $pidValue = [int]$item['ProcessId'] } catch { throw 'OPENCODE_PROCESS_INSPECTION_FAILED' }
                if ($pidValue -le 0) { throw 'OPENCODE_PROCESS_INSPECTION_FAILED' }
                $exePath = ''
                try { $exePath = [string]$item['ExecutablePath'] } catch {
                    if (Test-OCProcessVanished -ProcessId $pidValue) { continue }
                    throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
                }
                $owner = $null
                try {
                    $owner = $item.InvokeMethod('GetOwnerSid', $null, $null)
                } catch {
                    if (Test-OCProcessVanished -ProcessId $pidValue) { continue }
                    throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
                }
                if ($null -eq $owner -or $null -eq $owner['Sid'] -or $null -eq $owner['ReturnValue'] -or
                    [int]$owner['ReturnValue'] -ne 0) {
                    if (Test-OCProcessVanished -ProcessId $pidValue) { continue }
                    throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
                }
                $sid = [string]$owner['Sid']
                $state = Get-OCProcessByIdState -ProcessId $pidValue
                if (-not [bool]$state.Exists) { continue }
                $startUtc = $state.StartTimeUtc
                $sessionId = [int]$state.SessionId
                $pathMatch = $false
                try {
                    if (-not [string]::IsNullOrWhiteSpace($exePath)) {
                        $pathMatch = [string]::Equals([IO.Path]::GetFullPath($exePath), $expectedPath,
                            [StringComparison]::OrdinalIgnoreCase)
                    }
                } catch { $pathMatch = $false }
                $result += [pscustomobject]@{
                    Pid = $pidValue
                    ExecutablePath = $exePath
                    PathMatches = $pathMatch
                    OwnerSid = $sid
                    OwnerMatches = ($sid -ceq $ownSid)
                    SessionId = $sessionId
                    SessionMatches = ($sessionId -eq $ownSession)
                    StartTimeUtc = $startUtc
                }
            } catch {
                $code = Get-OCExceptionCode $_
                if ($code -cne 'OPENCODE_UNEXPECTED_ERROR') { throw $code }
                if (Test-OCProcessVanished -ProcessId $pidValue) { continue }
                throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
            } finally {
                if ($null -ne $item) { try { $item.Dispose() } catch { } }
            }
        }
        return @($result)
    } catch {
        $code = Get-OCExceptionCode $_
        if ($code -cne 'OPENCODE_UNEXPECTED_ERROR') { throw $code }
        throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
    } finally {
        if ($null -ne $source -and $null -ne $source.Searcher) {
            try { $source.Searcher.Dispose() } catch { }
        }
    }
}

function Get-OCNetTcpConnectionRows {
    try {
        # Enumerate the CIM class without a server-side no-match query: an absent
        # listener is a normal empty array, while a real CIM failure is an error.
        return @(Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName 'MSFT_NetTCPConnection' -ErrorAction Stop)
    } catch {
        throw 'OPENCODE_LISTENER_INSPECTION_FAILED'
    }
}

function Get-OCListenerPort {
    param([int]$Port)
    $rows = @(Get-OCNetTcpConnectionRows)
    $result = @()
    foreach ($c in $rows) {
        $localPort = 0
        try { $localPort = [int]$c.LocalPort } catch { throw 'OPENCODE_LISTENER_INSPECTION_FAILED' }
        if ($localPort -ne $Port) { continue }
        $isListen = ([string]$c.State -ieq 'Listen')
        if (-not $isListen) {
            try { $isListen = ([int]$c.State -eq 2) } catch { $isListen = $false }
        }
        if (-not $isListen) { continue }
        try {
            $result += [pscustomobject]@{
                LocalAddress = [string]$c.LocalAddress
                LocalPort = $localPort
                OwningProcess = [int]$c.OwningProcess
            }
        } catch {
            throw 'OPENCODE_LISTENER_INSPECTION_FAILED'
        }
    }
    return @($result)
}

function ConvertTo-OCPositiveInt {
    param($Value, [string]$Label)
    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string]) {
        throw ('OPENCODE_METADATA_INVALID=' + $Label)
    }
    $text = [string]$Value
    if ($text -cnotmatch '^[0-9]+$') { throw ('OPENCODE_METADATA_INVALID=' + $Label) }
    $number = 0
    if (-not [int]::TryParse($text, [ref]$number) -or $number -le 0) {
        throw ('OPENCODE_METADATA_INVALID=' + $Label)
    }
    return $number
}

function Get-OCStopRequestPath {
    param($Paths, [string]$InstanceId)
    if ($InstanceId -cnotmatch '^[0-9a-f]{64}$') { throw 'OPENCODE_INSTANCE_ID_INVALID' }
    return (Join-Path $Paths.LifecycleRoot ('proxy-' + $InstanceId + '.stop'))
}

function New-OCInstanceId {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return (([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant())
}

function Read-OCProxyInstanceMetadata {
    param($Paths)
    $path = [string]$Paths.InstanceFile
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ State = 'Absent'; Metadata = $null; ErrorCode = '' }
    }
    try {
        Assert-OCPrivateFile -Path $path -Label 'proxy-instance-metadata'
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.Length -le 0 -or $item.Length -gt 8192) { throw 'OPENCODE_METADATA_SIZE_INVALID' }
        $text = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        $obj = ConvertFrom-OCJsonStrict -Text $text -Label 'proxy-instance-metadata' -MaxBytes 8192
        $required = @('schemaVersion','instanceId','protocolVersion','pid','processStartUtc',
            'executablePath','executableSha256','stopRequestPath','supervisorPid',
            'supervisorStartUtc','containerId','startedAtUtc')
        Assert-OCExactPropertySet -Object $obj -Required $required -Label 'proxy-instance-metadata'
        $schema = ConvertTo-OCPositiveInt -Value (Get-OCField $obj 'schemaVersion') -Label 'schemaVersion'
        $protocol = ConvertTo-OCPositiveInt -Value (Get-OCField $obj 'protocolVersion') -Label 'protocolVersion'
        if ($schema -ne 1 -or $protocol -ne 1) { throw 'OPENCODE_METADATA_VERSION_INVALID' }
        $instanceId = [string](Get-OCField $obj 'instanceId' '')
        if ($instanceId -cnotmatch '^[0-9a-f]{64}$') { throw 'OPENCODE_METADATA_INSTANCE_INVALID' }
        $pidValue = ConvertTo-OCPositiveInt -Value (Get-OCField $obj 'pid') -Label 'pid'
        $processStartUtc = ConvertTo-OCUtcDate -Text ([string](Get-OCField $obj 'processStartUtc' '')) -Label 'processStartUtc'
        $executablePath = [IO.Path]::GetFullPath([string](Get-OCField $obj 'executablePath' '')).TrimEnd('\', '/')
        if (-not [string]::Equals($executablePath, [IO.Path]::GetFullPath($Paths.ProxyExe).TrimEnd('\', '/'),
            [StringComparison]::OrdinalIgnoreCase)) { throw 'OPENCODE_METADATA_EXECUTABLE_PATH_INVALID' }
        $exeSha = [string](Get-OCField $obj 'executableSha256' '')
        if (-not (Test-OCSha256Hex $exeSha)) { throw 'OPENCODE_METADATA_EXECUTABLE_HASH_INVALID' }
        $stopPath = [IO.Path]::GetFullPath([string](Get-OCField $obj 'stopRequestPath' '')).TrimEnd('\', '/')
        $expectedStop = [IO.Path]::GetFullPath((Get-OCStopRequestPath -Paths $Paths -InstanceId $instanceId)).TrimEnd('\', '/')
        if (-not [string]::Equals($stopPath, $expectedStop, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'OPENCODE_METADATA_STOP_PATH_INVALID'
        }
        $supervisorPid = ConvertTo-OCPositiveInt -Value (Get-OCField $obj 'supervisorPid') -Label 'supervisorPid'
        $supervisorStartUtc = ConvertTo-OCUtcDate -Text ([string](Get-OCField $obj 'supervisorStartUtc' '')) -Label 'supervisorStartUtc'
        $containerId = [string](Get-OCField $obj 'containerId' '')
        if ($containerId -cnotmatch '^[0-9a-f]{64}$') { throw 'OPENCODE_METADATA_CONTAINER_INVALID' }
        $startedAtUtc = ConvertTo-OCUtcDate -Text ([string](Get-OCField $obj 'startedAtUtc' '')) -Label 'startedAtUtc'
        return [pscustomobject]@{
            State = 'Present'
            ErrorCode = ''
            Metadata = [pscustomobject]@{
                InstanceId = $instanceId; Pid = $pidValue; ProcessStartUtc = $processStartUtc;
                ExecutablePath = $executablePath; ExecutableSha256 = $exeSha;
                StopRequestPath = $stopPath; SupervisorPid = $supervisorPid;
                SupervisorStartUtc = $supervisorStartUtc; ContainerId = $containerId;
                StartedAtUtc = $startedAtUtc
            }
        }
    } catch {
        return [pscustomobject]@{ State = 'Invalid'; Metadata = $null; ErrorCode = (Get-OCExceptionCode $_) }
    }
}

function Write-OCProxyInstanceMetadata {
    param($Paths, $Metadata)
    $stopPath = [IO.Path]::GetFullPath((Get-OCStopRequestPath -Paths $Paths -InstanceId ([string]$Metadata.instanceId))).TrimEnd('\', '/')
    $expected = [IO.Path]::GetFullPath([string]$Metadata.stopRequestPath).TrimEnd('\', '/')
    if (-not [string]::Equals($stopPath, $expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'OPENCODE_METADATA_STOP_PATH_INVALID'
    }
    if (-not (Test-OCSha256Hex ([string]$Metadata.executableSha256))) { throw 'OPENCODE_METADATA_EXECUTABLE_HASH_INVALID' }
    $json = ConvertTo-OCJsonText -Object $Metadata
    Write-OCPrivateTextFileAtomic -Path $Paths.InstanceFile -Label 'proxy-instance-metadata' -Text $json
}

function Test-OCSupervisorPresent {
    param($Metadata)
    try {
        $proc = [Diagnostics.Process]::GetProcessById([int]$Metadata.SupervisorPid)
        try {
            if ($proc.HasExited) { return $false }
            $started = $proc.StartTime.ToUniversalTime()
            return ([Math]::Abs(($started - [DateTime]$Metadata.SupervisorStartUtc).TotalSeconds) -le 2)
        } finally { $proc.Dispose() }
    } catch { return $false }
}

function Get-OCProxySnapshot {
    param($Paths, $Guard)
    $processes = @(Get-OCProxyProcesses -Paths $Paths)
    $listeners = @(Get-OCListenerPort -Port $script:OCListenPort)
    $conflicts = @()
    $badListeners = @($listeners | Where-Object {
        $_.LocalAddress -cne '127.0.0.1' -or [int]$_.LocalPort -ne $script:OCListenPort
    })
    $loopListeners = @($listeners | Where-Object {
        $_.LocalAddress -ceq '127.0.0.1' -and [int]$_.LocalPort -eq $script:OCListenPort
    })
    if ($badListeners.Count -gt 0) { $conflicts += 'PROXY_NON_LOOPBACK_OR_INVALID_LISTENER' }
    if ($listeners.Count -gt 1) { $conflicts += 'PROXY_MULTIPLE_LISTENERS' }
    $exactProcs = @()
    foreach ($p in $processes) {
        if (-not $p.PathMatches -or -not $p.OwnerMatches -or -not $p.SessionMatches) {
            $conflicts += 'PROXY_PROCESS_OWNERSHIP_OR_PATH_UNCONFIRMED'
        } else {
            $exactProcs += $p
        }
    }
    if ($exactProcs.Count -gt 1) { $conflicts += 'PROXY_DUPLICATE_PROCESS' }
    $metaResult = Read-OCProxyInstanceMetadata -Paths $Paths
    $kind = 'Stopped'
    $listener = $null
    $proxyProcess = $null
    $metadata = $null
    $legacyProcess = $null
    $supervisorPresent = $false
    $pinStale = $false
    $staleFiles = @()
    if ($conflicts.Count -gt 0) {
        $kind = 'Conflict'
    } elseif ($exactProcs.Count -eq 0) {
        if ($loopListeners.Count -gt 0) {
            $kind = 'Conflict'
            $conflicts += 'LISTENER_WITHOUT_VERIFIED_PROXY_PROCESS'
        } elseif ($metaResult.State -ceq 'Present') {
            $candidate = @($Paths.InstanceFile)
            $stopPath = [string]$metaResult.Metadata.StopRequestPath
            if (Test-Path -LiteralPath $stopPath) {
                try { Assert-OCPrivateFile -Path $stopPath -Label 'stale-stop-request' }
                catch {
                    $kind = 'Conflict'
                    $conflicts += 'STALE_LIFECYCLE_FILE_INVALID'
                    $candidate = @()
                }
                if ($kind -ne 'Conflict') { $candidate += $stopPath }
            }
            if ($kind -ne 'Conflict') {
                $kind = 'StaleMetadata'
                $metadata = $metaResult.Metadata
                $staleFiles = $candidate
            }
        } elseif ($metaResult.State -ceq 'Invalid') {
            $kind = 'StaleMetadataInvalid'
        } else {
            $kind = 'Stopped'
        }
    } else {
        $p = $exactProcs[0]
        $proxyProcess = $p
        if ($loopListeners.Count -eq 1) {
            if ([int]$loopListeners[0].OwningProcess -ne [int]$p.Pid) {
                $kind = 'Conflict'
                $conflicts += 'PROXY_LISTENER_OWNER_MISMATCH'
            } else {
                $listener = $loopListeners[0]
            }
        }
        if ($conflicts.Count -gt 0) {
            $kind = 'Conflict'
        } elseif ($metaResult.State -ceq 'Present') {
            $m = $metaResult.Metadata
            $matched = $false
            try {
                $startDelta = [Math]::Abs(($p.StartTimeUtc - [DateTime]$m.ProcessStartUtc).TotalSeconds)
                $actualHash = ''
                if (Test-Path -LiteralPath $p.ExecutablePath -PathType Leaf) {
                    $actualHash = Get-OCFileSha256 -Path $p.ExecutablePath
                }
                $matched = ($p.Pid -eq [int]$m.Pid -and $startDelta -le 2 -and
                    $actualHash -ceq [string]$m.ExecutableSha256 -and
                    $m.StopRequestPath -cmatch ('proxy-' + [regex]::Escape([string]$m.InstanceId) + '\.stop$'))
            } catch { $matched = $false }
            if (-not $matched) {
                $kind = 'Conflict'
                $conflicts += 'PROXY_INSTANCE_METADATA_MISMATCH'
            } else {
                $metadata = $m
                $supervisorPresent = [bool](Test-OCSupervisorPresent -Metadata $m)
                $pinStale = ([string]$m.ContainerId -cne [string]$Guard.ContainerId)
                $kind = if ($null -ne $listener) { 'Managed' } else { 'ManagedNoListener' }
            }
        } elseif ($metaResult.State -ceq 'Absent') {
            $kind = 'LegacyOrUnmanaged'
            $legacyProcess = $p
        } else {
            $kind = 'Conflict'
            $conflicts += 'PROXY_INSTANCE_METADATA_INVALID'
        }
    }
    return [pscustomobject]@{
        Kind = $kind
        Processes = $processes
        ExactProcesses = $exactProcs
        Listeners = $listeners
        Listener = $listener
        ProxyProcess = $proxyProcess
        LegacyProcess = $legacyProcess
        MetadataState = $metaResult.State
        Metadata = $metadata
        SupervisorPresent = $supervisorPresent
        ContainerPinStale = $pinStale
        StaleFiles = @($staleFiles)
        ConflictReasons = @($conflicts | Select-Object -Unique)
    }
}

function Remove-OCStaleLifecycleMetadata {
    param($Paths, $Snapshot)
    if ($Snapshot.Kind -cne 'StaleMetadata' -or $Snapshot.MetadataState -cne 'Present') {
        throw 'OPENCODE_STALE_STATE_NOT_CONFIRMED'
    }
    $removed = @()
    $expectedStop = [IO.Path]::GetFullPath((Get-OCStopRequestPath -Paths $Paths -InstanceId ([string]$Snapshot.Metadata.InstanceId))).TrimEnd('\', '/')
    foreach ($file in @($Snapshot.StaleFiles)) {
        $full = [IO.Path]::GetFullPath([string]$file).TrimEnd('\', '/')
        $isInstance = [string]::Equals($full, [IO.Path]::GetFullPath($Paths.InstanceFile).TrimEnd('\', '/'),
            [StringComparison]::OrdinalIgnoreCase)
        $isStop = [string]::Equals($full, $expectedStop, [StringComparison]::OrdinalIgnoreCase)
        if (-not $isInstance -and -not $isStop) { throw 'OPENCODE_STALE_FILE_OUTSIDE_LIFECYCLE' }
        if (Test-Path -LiteralPath $full) {
            Remove-OCPrivateFileVerified -Path $full -Label 'stale-lifecycle-state'
            $removed += $full
        }
    }
    return @($removed)
}

function Remove-OCLifecycleFilesForInstanceUnlocked {
    param($Paths, [string]$InstanceId)
    if ($InstanceId -cnotmatch '^[0-9a-f]{64}$') { return $false }
    $removed = $false
    $metaResult = Read-OCProxyInstanceMetadata -Paths $Paths
    if ($metaResult.State -ceq 'Present' -and [string]$metaResult.Metadata.InstanceId -ceq $InstanceId) {
        if (Test-Path -LiteralPath $Paths.InstanceFile) {
            Remove-OCPrivateFileVerified -Path $Paths.InstanceFile -Label 'proxy-instance-metadata'
            $removed = $true
        }
        $stopPath = [string]$metaResult.Metadata.StopRequestPath
        $expected = [IO.Path]::GetFullPath((Get-OCStopRequestPath -Paths $Paths -InstanceId $InstanceId)).TrimEnd('\', '/')
        if ([string]::Equals([IO.Path]::GetFullPath($stopPath).TrimEnd('\', '/'), $expected, [StringComparison]::OrdinalIgnoreCase)) {
            if (Test-Path -LiteralPath $stopPath) {
                Remove-OCPrivateFileVerified -Path $stopPath -Label 'proxy-stop-request'
                $removed = $true
            }
        }
    }
    return $removed
}

function Remove-OCLifecycleFilesForInstance {
    param($Paths, [string]$InstanceId)
    if ($InstanceId -cnotmatch '^[0-9a-f]{64}$') { return $false }
    $lock = $null
    try {
        $lock = Enter-OCLifecycleMutex
    } catch {
        # Another lifecycle transition owns serialized cleanup right now; never
        # delete shared metadata outside the lock.
        if ((Get-OCExceptionCode $_) -ceq 'OPENCODE_LIFECYCLE_BUSY') { return $false }
        throw
    }
    try {
        # Re-read metadata under the lock and remove only this exact instance.
        return (Remove-OCLifecycleFilesForInstanceUnlocked -Paths $Paths -InstanceId $InstanceId)
    } finally {
        Exit-OCLifecycleMutex -Lock $lock
    }
}

function Send-OCProxyStopRequest {
    param($Paths, $Snapshot)
    if ($Snapshot.Kind -notin @('Managed','ManagedNoListener') -or $null -eq $Snapshot.Metadata) {
        throw 'OPENCODE_PROXY_STOP_UNCONFIRMED'
    }
    $m = $Snapshot.Metadata
    if ([string]$m.InstanceId -cnotmatch '^[0-9a-f]{64}$') { throw 'OPENCODE_PROXY_STOP_UNCONFIRMED' }
    $expectedPath = [IO.Path]::GetFullPath((Get-OCStopRequestPath -Paths $Paths -InstanceId ([string]$m.InstanceId))).TrimEnd('\', '/')
    if (-not [string]::Equals(([IO.Path]::GetFullPath([string]$m.StopRequestPath)).TrimEnd('\', '/'),
        $expectedPath, [StringComparison]::OrdinalIgnoreCase)) { throw 'OPENCODE_PROXY_STOP_UNCONFIRMED' }
    $request = [ordered]@{
        schemaVersion = 1
        instanceId = [string]$m.InstanceId
        pid = [int]$m.Pid
        action = 'stop'
    }
    Write-OCPrivateTextFileAtomic -Path $expectedPath -Label 'proxy-stop-request' -Text (ConvertTo-OCJsonText -Object $request)
    return $expectedPath
}

function Wait-OCProxyInstanceStopped {
    param($Paths, $Guard, $Snapshot, [int]$TimeoutMs = 15000)
    $instanceId = [string]$Snapshot.Metadata.InstanceId
    $pidValue = [int]$Snapshot.Metadata.Pid
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        try { $current = Get-OCProxySnapshot -Paths $Paths -Guard $Guard } catch {
            $code = Get-OCExceptionCode $_
            if ($code -cne 'OPENCODE_UNEXPECTED_ERROR') { throw $code }
            throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
        }
        $stillMatching = $false
        foreach ($p in @($current.ExactProcesses)) {
            if ([int]$p.Pid -eq $pidValue) { $stillMatching = $true }
        }
        if ($stillMatching -or @($current.Listeners).Count -gt 0) {
            Start-Sleep -Milliseconds $script:OCPollIntervalMs
            continue
        }
        if ($current.Kind -eq 'StaleMetadata' -and $null -ne $current.Metadata -and
            [string]$current.Metadata.InstanceId -ceq $instanceId) {
            return $current
        }
        if ($current.Kind -eq 'Stopped') { return $current }
        # A different/new proxy instance appeared while waiting for this one.
        if ($current.Kind -in @('Managed','ManagedNoListener') -and $null -ne $current.Metadata -and
            [string]$current.Metadata.InstanceId -cne $instanceId) {
            throw 'OPENCODE_PROXY_INSTANCE_CHANGED'
        }
        if ($current.Kind -in @('LegacyOrUnmanaged','Conflict','StaleMetadataInvalid')) {
            throw 'OPENCODE_PROXY_STOP_STATE_UNCONFIRMED'
        }
        Start-Sleep -Milliseconds $script:OCPollIntervalMs
    }
    throw 'OPENCODE_STOP_PROXY_TIMEOUT'
}

function Invoke-OCProxyGracefulStop {
    param($Paths, $Guard, $Snapshot, [int]$TimeoutMs = 15000)
    [void](Send-OCProxyStopRequest -Paths $Paths -Snapshot $Snapshot)
    $after = Wait-OCProxyInstanceStopped -Paths $Paths -Guard $Guard -Snapshot $Snapshot -TimeoutMs $TimeoutMs
    $instanceId = [string]$Snapshot.Metadata.InstanceId
    try { [void](Remove-OCLifecycleFilesForInstanceUnlocked -Paths $Paths -InstanceId $instanceId) } catch { }
    return [pscustomobject]@{ Stopped = $true; InstanceId = $instanceId; Pid = [int]$Snapshot.Metadata.Pid }
}

# ---------------------------------------------------------------------------
# Verified HTTPS proxy endpoint and direct container API probe
# ---------------------------------------------------------------------------

function Invoke-OCProxyHttp {
    param([string]$Path, [string]$Username = 'opencode', [string]$Password = '', [int]$TimeoutMs = 5000)
    if ($Path -cnotmatch '^/api/(info|session/active|shell|permission/request|form)$') {
        return [pscustomobject]@{ StatusCode = 0; Body = ''; ContentType = ''; WwwAuthenticate = ''; ErrorCode = 'PATH_INVALID' }
    }
    $oldProtocol = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $request = [Net.HttpWebRequest]::Create('https://127.0.0.1:' + $script:OCListenPort + $Path)
        $request.Method = 'GET'
        $request.AllowAutoRedirect = $false
        $request.Timeout = $TimeoutMs
        $request.ReadWriteTimeout = $TimeoutMs
        $request.KeepAlive = $false
        $request.Proxy = $null
        $request.UserAgent = 'FortisOpenCodeLifecycle/1'
        if (-not [string]::IsNullOrEmpty($Password)) {
            $token = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Username + ':' + $Password))
            $request.Headers['Authorization'] = 'Basic ' + $token
        }
        $response = $null
        try {
            $response = $request.GetResponse()
        } catch [Net.WebException] {
            if ($null -ne $_.Exception.Response) { $response = $_.Exception.Response }
            else {
                return [pscustomobject]@{ StatusCode = 0; Body = ''; ContentType = ''; WwwAuthenticate = ''; ErrorCode = 'NETWORK_OR_TLS_ERROR' }
            }
        }
        try {
            $status = [int]$response.StatusCode
            $contentType = [string]$response.ContentType
            $www = [string]$response.Headers['WWW-Authenticate']
            $stream = $response.GetResponseStream()
            $ms = New-Object IO.MemoryStream
            try {
                $buffer = New-Object byte[] 8192
                $total = 0
                while ($true) {
                    $read = $stream.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    $total += $read
                    if ($total -gt 262144) { throw 'BODY_TOO_LARGE' }
                    $ms.Write($buffer, 0, $read)
                }
                $body = [Text.Encoding]::UTF8.GetString($ms.ToArray())
            } finally {
                $ms.Dispose()
                if ($null -ne $stream) { $stream.Dispose() }
            }
            return [pscustomobject]@{
                StatusCode = $status; Body = $body; ContentType = $contentType;
                WwwAuthenticate = $www; ErrorCode = ''
            }
        } finally {
            if ($null -ne $response) { try { $response.Close() } catch { } }
        }
    } catch {
        return [pscustomobject]@{ StatusCode = 0; Body = ''; ContentType = ''; WwwAuthenticate = ''; ErrorCode = 'NETWORK_OR_TLS_ERROR' }
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $oldProtocol
    }
}

function Assert-OCServerInfoObject {
    param($Object, $ExpectedPid = $null)
    if ($null -eq $Object -or $Object -is [System.Array] -or $Object -is [string] -or
        $Object -is [System.ValueType]) { throw 'OPENCODE_SERVER_INFO_SHAPE_INVALID' }
    $version = Get-OCField $Object 'version' $null
    $pidValue = Get-OCField $Object 'pid' $null
    if ($version -isnot [string] -or $version -cnotmatch '^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$') {
        throw 'OPENCODE_SERVER_INFO_VERSION_INVALID'
    }
    if ($version -cne $script:OCSupportedServerVersion) {
        throw 'OPENCODE_SERVER_VERSION_UNSUPPORTED'
    }
    if ($null -eq $pidValue -or $pidValue -is [string] -or $pidValue -is [bool]) {
        throw 'OPENCODE_SERVER_INFO_PID_INVALID'
    }
    $pidNumber = 0
    if (-not [int]::TryParse([string]$pidValue, [ref]$pidNumber) -or $pidNumber -le 0) {
        throw 'OPENCODE_SERVER_INFO_PID_INVALID'
    }
    if ($null -ne $ExpectedPid -and $pidNumber -ne [int]$ExpectedPid) {
        throw 'OPENCODE_SERVER_PID_MISMATCH'
    }
    return [pscustomobject]@{ Version = $version; Pid = $pidNumber }
}

function Get-OCJsonArrayCount {
    param($Object, [string]$Property, [string]$Label)
    if ($null -eq $Object) { throw ('OPENCODE_JSON_SHAPE_INVALID=' + $Label) }
    $prop = $Object.PSObject.Properties[$Property]
    if ($null -eq $prop) { throw ('OPENCODE_JSON_SHAPE_INVALID=' + $Label) }
    $value = $prop.Value
    if (-not ($value -is [System.Array])) { throw ('OPENCODE_JSON_SHAPE_INVALID=' + $Label) }
    return @($value).Count
}

function Get-OCJsonMapCount {
    param($Object, [string]$Property, [string]$Label)
    if ($null -eq $Object) { throw ('OPENCODE_JSON_SHAPE_INVALID=' + $Label) }
    $prop = $Object.PSObject.Properties[$Property]
    if ($null -eq $prop) { throw ('OPENCODE_JSON_SHAPE_INVALID=' + $Label) }
    $value = $prop.Value
    if ($null -eq $value -or $value -is [System.Array] -or $value -is [string] -or
        $value -is [System.ValueType]) { throw ('OPENCODE_JSON_SHAPE_INVALID=' + $Label) }
    return @($value.PSObject.Properties).Count
}

function Get-OCProxyHealthViaHttps {
    param($Paths, $Snapshot, $ExpectedServerPid = $null, [string]$WindowsSecret = '')
    $result = [pscustomobject]@{
        HealthOk = $false; ActiveCheckOk = $false; WindowsAuth = 'UNKNOWN'; UpstreamAuth = 'UNKNOWN';
        Version = ''; Pid = 0; ActiveSessions = $null; RunningShells = $null;
        PendingPermissions = $null; PendingForms = $null; ErrorCode = ''
    }
    if ($Snapshot.Kind -cne 'Managed' -or $null -eq $Snapshot.Listener) {
        $result.ErrorCode = 'PROXY_NOT_LISTENING_MANAGED_ENDPOINT'
        return $result
    }
    $tls = $null
    try { $tls = Get-OCPilotTLSMetadata -Paths $Paths } catch { $result.ErrorCode = 'TLS_METADATA_INVALID'; return $result }
    if (-not $tls.Trusted) { $result.ErrorCode = 'TLS_CA_NOT_TRUSTED'; return $result }
    if ([string]::IsNullOrEmpty($WindowsSecret)) {
        try {
            $sealed = Get-OCWindowsAuthSecret -Paths $Paths -CreateIfMissing $false
            $WindowsSecret = [string]$sealed.Secret
        } catch {
            $result.ErrorCode = 'WINDOWS_AUTH_SECRET_UNAVAILABLE'
            return $result
        }
    }
    $challenge = Invoke-OCProxyHttp -Path '/api/info' -Username 'opencode' -Password '' -TimeoutMs 5000
    if ($challenge.ErrorCode -ne '' -or [int]$challenge.StatusCode -ne 401 -or
        ([string]$challenge.WwwAuthenticate) -notmatch [regex]::Escape($script:OCAuthRealm)) {
        $result.ErrorCode = 'PROXY_UNAUTHENTICATED_CHALLENGE_INVALID'
        return $result
    }
    $infoResp = Invoke-OCProxyHttp -Path '/api/info' -Username 'opencode' -Password $WindowsSecret -TimeoutMs 5000
    if ($infoResp.ErrorCode -ne '') { $result.ErrorCode = 'PROXY_HTTP_ERROR'; return $result }
    $status = [int]$infoResp.StatusCode
    if ($status -eq 200) {
        try {
            $obj = ConvertFrom-OCJsonStrict -Text ([string]$infoResp.Body) -Label 'proxy-api-info' -MaxBytes 262144
            $info = Assert-OCServerInfoObject -Object $obj -ExpectedPid $ExpectedServerPid
        } catch {
            $result.ErrorCode = 'INVALID_JSON_OR_SERVER_INFO'
            return $result
        }
        $result.WindowsAuth = 'OK'
        $result.UpstreamAuth = 'OK'
        $result.HealthOk = $true
        $result.Version = $info.Version
        $result.Pid = $info.Pid
    } elseif ($status -eq 401) {
        $isUpstream = $false
        try {
            $obj = ConvertFrom-OCJsonStrict -Text ([string]$infoResp.Body) -Label 'proxy-auth-401' -MaxBytes 262144
            if ([string](Get-OCField $obj '_tag' '') -ceq 'UnauthorizedError') { $isUpstream = $true }
        } catch { $isUpstream = $false }
        if ($isUpstream) {
            $result.WindowsAuth = 'OK'
            $result.UpstreamAuth = 'FAILED'
        } else {
            $result.WindowsAuth = 'FAILED'
            $result.UpstreamAuth = 'UNKNOWN'
        }
        $result.ErrorCode = 'PROXY_OR_UPSTREAM_AUTH_FAILED'
        return $result
    } elseif ($status -eq 502) {
        $result.WindowsAuth = 'OK'
        $result.UpstreamAuth = 'UNKNOWN'
        $result.ErrorCode = 'UPSTREAM_UNAVAILABLE'
        return $result
    } else {
        $result.ErrorCode = 'PROXY_HEALTH_UNEXPECTED_STATUS'
        return $result
    }
    try {
        $activeResp = Invoke-OCProxyHttp -Path '/api/session/active' -Username 'opencode' -Password $WindowsSecret -TimeoutMs 5000
        $shellResp = Invoke-OCProxyHttp -Path '/api/shell' -Username 'opencode' -Password $WindowsSecret -TimeoutMs 5000
        $permResp = Invoke-OCProxyHttp -Path '/api/permission/request' -Username 'opencode' -Password $WindowsSecret -TimeoutMs 5000
        $formResp = Invoke-OCProxyHttp -Path '/api/form' -Username 'opencode' -Password $WindowsSecret -TimeoutMs 5000
        foreach ($r in @($activeResp, $shellResp, $permResp, $formResp)) {
            if ($r.ErrorCode -ne '' -or [int]$r.StatusCode -ne 200) { throw 'OPENCODE_ACTIVE_ENDPOINT_FAILED' }
        }
        $activeObj = ConvertFrom-OCJsonStrict -Text ([string]$activeResp.Body) -Label 'proxy-session-active' -MaxBytes 262144
        $shellObj = ConvertFrom-OCJsonStrict -Text ([string]$shellResp.Body) -Label 'proxy-shell' -MaxBytes 262144
        $permObj = ConvertFrom-OCJsonStrict -Text ([string]$permResp.Body) -Label 'proxy-permission' -MaxBytes 262144
        $formObj = ConvertFrom-OCJsonStrict -Text ([string]$formResp.Body) -Label 'proxy-form' -MaxBytes 262144
        $result.ActiveSessions = Get-OCJsonMapCount -Object $activeObj -Property 'data' -Label 'session-active'
        $result.RunningShells = Get-OCJsonArrayCount -Object $shellObj -Property 'data' -Label 'shell'
        $result.PendingPermissions = Get-OCJsonArrayCount -Object $permObj -Property 'data' -Label 'permission'
        $result.PendingForms = Get-OCJsonArrayCount -Object $formObj -Property 'data' -Label 'form'
        $result.ActiveCheckOk = $true
    } catch {
        $result.ActiveCheckOk = $false
    }
    return $result
}

function Invoke-OCServerDirectProbe {
    param($Guard, $Paths, [string]$Password, [int]$ExpectedPid)
    if ([string]::IsNullOrEmpty($Password) -or $Password -match '[\x00\r\n]') {
        throw 'OPENCODE_PASSWORD_INVALID'
    }
    $raw = Invoke-OCContainerNode -Guard $Guard -Paths $Paths -Mode 'probe' -InputObject @{ password = $Password } -TimeoutMs 20000
    if ((Get-OCField $raw 'ok' $false) -ne $true) {
        throw 'OPENCODE_SERVER_PROBE_FAILED'
    }
    $unauthRaw = Get-OCField $raw 'unauth' $null
    if ($null -eq $unauthRaw -or (Get-OCField $unauthRaw 'ok' $false) -ne $true) {
        throw 'OPENCODE_SERVER_UNAUTHENTICATED_CHECK_FAILED'
    }
    $infoRaw = Get-OCField $raw 'info' $null
    if ($null -eq $infoRaw -or (Get-OCField $infoRaw 'ok' $false) -ne $true) {
        $code = [string](Get-OCField $infoRaw 'code' '')
        if ($code -ceq 'AUTH_FAILED') { throw 'OPENCODE_SERVER_AUTH_FAILED' }
        if ($code -ceq 'VERSION_UNSUPPORTED') { throw 'OPENCODE_SERVER_VERSION_UNSUPPORTED' }
        throw 'OPENCODE_SERVER_HEALTH_FAILED'
    }
    $info = Assert-OCServerInfoObject -Object ([pscustomobject]@{
        version = [string](Get-OCField $infoRaw 'version' '')
        pid = Get-OCField $infoRaw 'pid' $null
    }) -ExpectedPid $ExpectedPid
    $sub = @{}
    foreach ($name in @('active','shell','permission','form')) {
        $entry = Get-OCField $raw $name $null
        if ($null -eq $entry) { $sub[$name] = [pscustomobject]@{ Ok = $false; Count = -1; Code = 'MISSING' }; continue }
        $ok = ((Get-OCField $entry 'ok' $false) -eq $true)
        $count = -1
        if ($ok) {
            $countValue = Get-OCField $entry 'count' $null
            if ($null -eq $countValue -or $countValue -is [bool] -or $countValue -is [string]) {
                $ok = $false
            } else {
                $parsed = 0
                if (-not [int]::TryParse([string]$countValue, [ref]$parsed) -or $parsed -lt 0) { $ok = $false }
                else { $count = $parsed }
            }
        }
        $sub[$name] = [pscustomobject]@{ Ok = $ok; Count = $count; Code = [string](Get-OCField $entry 'code' '') }
    }
    return [pscustomobject]@{
        Info = $info
        Active = $sub['active']; Shell = $sub['shell'];
        Permission = $sub['permission']; Form = $sub['form']
    }
}

function Assert-OCServerProbeHealthy {
    param($ProbeResult, [int]$ExpectedPid)
    $info = Assert-OCServerInfoObject -Object ([pscustomobject]@{
        version = [string]$ProbeResult.Info.Version
        pid = $ProbeResult.Info.Pid
    }) -ExpectedPid $ExpectedPid
    return $info
}

function Assert-OCServerIdleProbe {
    param($ProbeResult, [int]$ServerPid)
    $null = Assert-OCServerProbeHealthy -ProbeResult $ProbeResult -ExpectedPid $ServerPid
    foreach ($part in @($ProbeResult.Active, $ProbeResult.Shell, $ProbeResult.Permission, $ProbeResult.Form)) {
        if (-not $part.Ok -or $part.Count -lt 0) { throw 'OPENCODE_STOP_ACTIVE_CHECK_UNKNOWN' }
    }
    if ($ProbeResult.Active.Count -gt 0) { throw 'OPENCODE_STOP_ACTIVE_SESSIONS' }
    if ($ProbeResult.Shell.Count -gt 0) { throw 'OPENCODE_STOP_ACTIVE_SHELLS' }
    if ($ProbeResult.Permission.Count -gt 0) { throw 'OPENCODE_STOP_PENDING_PERMISSIONS' }
    if ($ProbeResult.Form.Count -gt 0) { throw 'OPENCODE_STOP_PENDING_FORMS' }
    return [pscustomobject]@{
        ActiveSessions = $ProbeResult.Active.Count; RunningShells = $ProbeResult.Shell.Count;
        PendingPermissions = $ProbeResult.Permission.Count; PendingForms = $ProbeResult.Form.Count
    }
}

function Get-OCRequiredField {
    param($Object, [string]$Name)
    if ($null -eq $Object -or $Object -is [System.Array] -or $Object -is [string] -or
        $Object -is [System.ValueType]) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
    return ,$prop.Value
}

function ConvertTo-OCNonNegativeInt {
    param($Value)
    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string]) {
        throw 'OPENCODE_CONTAINER_INSPECT_INVALID'
    }
    $text = [string]$Value
    if ($text -cnotmatch '^[0-9]+$') { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
    $number = 0
    if (-not [int]::TryParse($text, [ref]$number) -or $number -lt 0) {
        throw 'OPENCODE_CONTAINER_INSPECT_INVALID'
    }
    return $number
}

function ConvertTo-OCInspectPositiveInt {
    param($Value)
    $number = ConvertTo-OCNonNegativeInt -Value $Value
    if ($number -le 0) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
    return $number
}

function Get-OCServerSnapshot {
    param($Guard, $Paths)
    $conflicts = @()
    $exactServers = @()
    $extraOpenCode = @()
    $normalizedListeners = @()
    $relayProcesses = @()
    if (-not $Guard.Running) {
        return [pscustomobject]@{
            Kind = 'Absent'; ContainerRunning = $false; Server = $null; ExtraOpenCode = @();
            Listeners = @(); Listener4096 = $null; Descendants = @(); RelayProcesses = @();
            ConflictReasons = @(); DiagnosticsVerified = $false
        }
    }
    $raw = Invoke-OCContainerNode -Guard $Guard -Paths $Paths -Mode 'inspect' -TimeoutMs 15000
    $okValue = Get-OCRequiredField $raw 'ok'
    if ($okValue -isnot [bool] -or $okValue -ne $true) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
    foreach ($name in @('exactServers','extraOpenCode','listeners','relayProcesses')) {
        $value = Get-OCRequiredField $raw $name
        if (-not ($value -is [System.Array])) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
    }
    foreach ($e in @($raw.extraOpenCode)) {
        $ePid = ConvertTo-OCInspectPositiveInt -Value (Get-OCRequiredField $e 'pid')
        $ePpid = ConvertTo-OCNonNegativeInt -Value (Get-OCRequiredField $e 'ppid')
        $eKind = Get-OCRequiredField $e 'kind'
        $eTicks = Get-OCRequiredField $e 'startTicks'
        if ($eKind -isnot [string] -or [string]::IsNullOrWhiteSpace($eKind) -or
            $eTicks -isnot [string] -or $eTicks -cnotmatch '^[0-9]+$') {
            throw 'OPENCODE_CONTAINER_INSPECT_INVALID'
        }
        $extraOpenCode += [pscustomobject]@{ Pid = $ePid; Ppid = $ePpid; Kind = $eKind; StartTicks = $eTicks }
    }
    foreach ($s in @($raw.exactServers)) {
        $pidVal = ConvertTo-OCInspectPositiveInt -Value (Get-OCRequiredField $s 'pid')
        $ppidVal = ConvertTo-OCNonNegativeInt -Value (Get-OCRequiredField $s 'ppid')
        $uidVal = ConvertTo-OCInspectPositiveInt -Value (Get-OCRequiredField $s 'uid')
        $startTicks = Get-OCRequiredField $s 'startTicks'
        if ($uidVal -ne 1000 -or $startTicks -isnot [string] -or $startTicks -cnotmatch '^[0-9]+$') {
            throw 'OPENCODE_CONTAINER_INSPECT_INVALID'
        }
        $descRaw = Get-OCRequiredField $s 'descendants'
        if (-not ($descRaw -is [System.Array])) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
        $descList = @()
        foreach ($d in @($descRaw)) {
            $dPid = ConvertTo-OCInspectPositiveInt -Value (Get-OCRequiredField $d 'pid')
            $dPpid = ConvertTo-OCNonNegativeInt -Value (Get-OCRequiredField $d 'ppid')
            $dComm = Get-OCRequiredField $d 'comm'
            if ($dComm -isnot [string] -or [string]::IsNullOrWhiteSpace($dComm)) {
                throw 'OPENCODE_CONTAINER_INSPECT_INVALID'
            }
            $descList += [pscustomobject]@{ Pid = $dPid; Ppid = $dPpid; Comm = [string]$dComm }
        }
        $exactServers += [pscustomobject]@{
            Pid = $pidVal; Ppid = $ppidVal; Uid = $uidVal; StartTicks = [string]$startTicks;
            Descendants = @($descList)
        }
    }
    foreach ($l in @($raw.listeners)) {
        $lfam = Get-OCRequiredField $l 'family'
        $laddr = Get-OCRequiredField $l 'address'
        $lport = ConvertTo-OCInspectPositiveInt -Value (Get-OCRequiredField $l 'port')
        if ($lfam -isnot [string] -or @('tcp','tcp6') -notcontains $lfam -or
            $laddr -isnot [string] -or [string]::IsNullOrWhiteSpace($laddr) -or $laddr.Length -gt 64) {
            throw 'OPENCODE_CONTAINER_INSPECT_INVALID'
        }
        $pidProp = $l.PSObject.Properties['pid']
        if ($null -eq $pidProp) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
        $lpid = $null
        if ($null -ne $pidProp.Value) {
            $lpid = ConvertTo-OCInspectPositiveInt -Value $pidProp.Value
        }
        $normalizedListeners += [pscustomobject]@{
            Family = [string]$lfam; Address = [string]$laddr; Port = $lport; Pid = $lpid
        }
    }
    foreach ($rp in @($raw.relayProcesses)) {
        $rPid = ConvertTo-OCInspectPositiveInt -Value (Get-OCRequiredField $rp 'pid')
        $rPpid = ConvertTo-OCNonNegativeInt -Value (Get-OCRequiredField $rp 'ppid')
        $rTicks = Get-OCRequiredField $rp 'startTicks'
        if ($rTicks -isnot [string] -or $rTicks -cnotmatch '^[0-9]+$') {
            throw 'OPENCODE_CONTAINER_INSPECT_INVALID'
        }
        $relayProcesses += [pscustomobject]@{ Pid = $rPid; Ppid = $rPpid; StartTicks = [string]$rTicks }
    }
    if ($exactServers.Count -gt 1) { $conflicts += 'DUPLICATE_OPENCODE_SERVER' }
    if ($extraOpenCode.Count -gt 0) { $conflicts += 'UNEXPECTED_OPENCODE_PROCESS' }
    $server = $null
    $listener4096 = $null
    $descendants = @()
    if ($exactServers.Count -eq 1) {
        $server = $exactServers[0]
        $descendants = @($server.Descendants)
        $l4096 = @($normalizedListeners | Where-Object { $_.Port -eq $script:OCServerPort })
        if ($l4096.Count -ne 1 -or $l4096[0].Address -cne '127.0.0.1' -or
            $null -eq $l4096[0].Pid -or $l4096[0].Pid -ne $server.Pid) {
            $conflicts += 'SERVER_LISTENER_IDENTITY_INVALID'
        } else {
            $listener4096 = $l4096[0]
        }
        $otherServerListeners = @($normalizedListeners | Where-Object {
            $_.Pid -eq $server.Pid -and -not ($_.Port -eq $script:OCServerPort -and $_.Address -ceq '127.0.0.1')
        })
        if ($otherServerListeners.Count -gt 0) { $conflicts += 'UNEXPECTED_SERVER_LISTENER' }
    } else {
        $l4096 = @($normalizedListeners | Where-Object { $_.Port -eq $script:OCServerPort })
        if ($l4096.Count -gt 0) { $conflicts += 'UNEXPECTED_LISTENER_4096' }
    }
    $kind = 'Absent'
    if ($conflicts.Count -gt 0) { $kind = 'Conflict' }
    elseif ($exactServers.Count -eq 1) { $kind = 'Present' }
    return [pscustomobject]@{
        Kind = $kind; ContainerRunning = $true; Server = $server;
        ExtraOpenCode = @($extraOpenCode); Listeners = @($normalizedListeners);
        Listener4096 = $listener4096; Descendants = @($descendants);
        RelayProcesses = @($relayProcesses); ConflictReasons = @($conflicts | Select-Object -Unique);
        DiagnosticsVerified = $true
    }
}

function Start-OCServerProcess {
    param($Guard, $Paths, [string]$Password)
    if ([string]::IsNullOrEmpty($Password)) { throw 'OPENCODE_PASSWORD_REQUIRED' }
    $raw = Invoke-OCContainerNode -Guard $Guard -Paths $Paths -Mode 'start' -InputObject @{ password = $Password } -TimeoutMs 15000
    if ((Get-OCField $raw 'ok' $false) -ne $true) { throw 'OPENCODE_START_SERVER_FAILED' }
    $pidVal = Get-OCField $raw 'pid' $null
    try { $pidNum = ConvertTo-OCPositiveInt -Value $pidVal -Label 'started-server-pid' }
    catch { throw 'OPENCODE_START_SERVER_FAILED' }
    return $pidNum
}

function Stop-OCServerProcess {
    param($Guard, $Paths, $Server)
    $raw = Invoke-OCContainerNode -Guard $Guard -Paths $Paths -Mode 'terminate' -InputObject @{
        expectedPid = [int]$Server.Pid
        expectedStartTicks = [string]$Server.StartTicks
    } -TimeoutMs 15000
    if ((Get-OCField $raw 'ok' $false) -ne $true) { throw 'OPENCODE_STOP_SERVER_FAILED' }
    return [int]$Server.Pid
}

function Wait-OCServerReady {
    param($Guard, $Paths, [string]$Password, [int]$ExpectedPid, [int]$TimeoutMs = 20000)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    $lastCode = 'OPENCODE_START_SERVER_NOT_READY'
    while ([DateTime]::UtcNow -lt $deadline) {
        $snap = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
        if ($snap.Kind -eq 'Present' -and [int]$snap.Server.Pid -eq $ExpectedPid) {
            try {
                $probe = Invoke-OCServerDirectProbe -Guard $Guard -Paths $Paths -Password $Password -ExpectedPid $ExpectedPid
                $null = Assert-OCServerProbeHealthy -ProbeResult $probe -ExpectedPid $ExpectedPid
                return $snap
            } catch {
                $lastCode = Get-OCExceptionCode $_
            }
        }
        Start-Sleep -Milliseconds $script:OCPollIntervalMs
    }
    if ($lastCode -ceq 'OPENCODE_SERVER_AUTH_FAILED') { throw 'OPENCODE_START_SERVER_AUTH_FAILED' }
    throw 'OPENCODE_START_SERVER_NOT_READY'
}

function Wait-OCServerStopped {
    param($Guard, $Paths, [int]$ExpectedPid = 0, [int]$TimeoutMs = 20000)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    $lastReason = 'PROCESS_OR_LISTENER_PRESENT'
    while ([DateTime]::UtcNow -lt $deadline) {
        $snap = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
        if ($snap.Kind -eq 'Conflict' -and @($snap.ConflictReasons) -contains 'DUPLICATE_OPENCODE_SERVER') {
            throw 'OPENCODE_STOP_SERVER_REPLACED'
        }
        if ($snap.Kind -eq 'Present' -or ($snap.Kind -eq 'Conflict' -and $null -ne $snap.Server)) {
            if ($null -ne $snap.Server) {
                if ($ExpectedPid -le 0 -or [int]$snap.Server.Pid -ne $ExpectedPid) {
                    throw 'OPENCODE_STOP_SERVER_REPLACED'
                }
            }
            if ($snap.Kind -eq 'Conflict') { $lastReason = 'CONFLICT' }
            else { $lastReason = 'PROCESS_OR_LISTENER_PRESENT' }
            Start-Sleep -Milliseconds $script:OCPollIntervalMs
            continue
        }
        if ($snap.Kind -eq 'Conflict') {
            $lastReason = 'CONFLICT'
            Start-Sleep -Milliseconds $script:OCPollIntervalMs
            continue
        }
        if ($snap.Kind -eq 'Absent') {
            if ($null -ne $snap.Server -or $null -ne $snap.Listener4096 -or
                @($snap.ExtraOpenCode).Count -ne 0 -or @($snap.ConflictReasons).Count -ne 0) {
                $lastReason = 'CONFLICT'
                Start-Sleep -Milliseconds $script:OCPollIntervalMs
                continue
            }
            if (@($snap.RelayProcesses).Count -eq 0) { return $snap }
            $lastReason = 'RELAY_PROCESSES_REMAIN'
            Start-Sleep -Milliseconds $script:OCPollIntervalMs
            continue
        }
        Start-Sleep -Milliseconds $script:OCPollIntervalMs
    }
    if ($lastReason -ceq 'RELAY_PROCESSES_REMAIN') { throw 'OPENCODE_STOP_RELAY_PROCESSES_REMAIN' }
    if ($lastReason -ceq 'CONFLICT') { throw 'OPENCODE_STOP_SERVER_STATE_UNKNOWN' }
    throw 'OPENCODE_STOP_SERVER_TIMEOUT'
}

function Wait-OCProxyFullyStopped {
    param($Paths, $Guard, [int]$TimeoutMs = 15000)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        try { $snap = Get-OCProxySnapshot -Paths $Paths -Guard $Guard } catch {
            $code = Get-OCExceptionCode $_
            if ($code -cne 'OPENCODE_UNEXPECTED_ERROR') { throw $code }
            throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
        }
        if ($snap.Kind -eq 'Stopped' -and @($snap.ExactProcesses).Count -eq 0 -and
            @($snap.Listeners).Count -eq 0 -and [string]$snap.MetadataState -ceq 'Absent') {
            return $snap
        }
        if ($snap.Kind -eq 'Conflict') { throw 'OPENCODE_STOP_PROXY_STATE_UNKNOWN' }
        Start-Sleep -Milliseconds $script:OCPollIntervalMs
    }
    throw 'OPENCODE_STOP_PROXY_STATE_UNKNOWN'
}

function Get-OCProcessStartUtc {
    param($Process)
    try { return $Process.StartTime.ToUniversalTime() }
    catch { throw 'OPENCODE_PROCESS_START_TIME_UNAVAILABLE' }
}

function Start-OCProxyHostProcess {
    param($Paths, [string]$ProxyExe, [string]$ConfigJson)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ProxyExe
    $psi.Arguments = ''
    $psi.WorkingDirectory = $env:USERPROFILE
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $false
    $psi.RedirectStandardError = $false
    $psi.CreateNoWindow = $false
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    if (-not $proc.Start()) { throw 'OPENCODE_PROXY_START_FAILED' }
    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $writer = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, $utf8)
        try {
            $writer.Write($ConfigJson)
            $writer.Flush()
        } finally { $writer.Close() }
    } catch {
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
        try { $proc.Dispose() } catch { }
        throw 'OPENCODE_PROXY_CONFIG_WRITE_FAILED'
    }
    return $proc
}

function Wait-OCProxyReady {
    param($Paths, $Guard, [string]$WindowsSecret, [int]$ExpectedServerPid, [int]$StartedPid, [int]$TimeoutMs = 20000)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        try { $snap = Get-OCProxySnapshot -Paths $Paths -Guard $Guard } catch {
            $code = Get-OCExceptionCode $_
            if ($code -cne 'OPENCODE_UNEXPECTED_ERROR') { throw $code }
            throw 'OPENCODE_PROCESS_INSPECTION_FAILED'
        }
        if ($snap.Kind -eq 'Stopped' -or
            ($snap.Kind -eq 'StaleMetadata' -and $null -ne $snap.Metadata -and
             [int]$snap.Metadata.Pid -eq $StartedPid)) {
            throw 'OPENCODE_PROXY_NOT_READY'
        }
        if ($snap.Kind -eq 'Managed' -and $null -ne $snap.Metadata -and
            [int]$snap.Metadata.Pid -eq $StartedPid -and -not $snap.ContainerPinStale) {
            $health = Get-OCProxyHealthViaHttps -Paths $Paths -Snapshot $snap -ExpectedServerPid $ExpectedServerPid -WindowsSecret $WindowsSecret
            if ($health.HealthOk -and $health.ActiveCheckOk) {
                return [pscustomobject]@{ Snapshot = $snap; Health = $health }
            }
        }
        Start-Sleep -Milliseconds $script:OCPollIntervalMs
    }
    throw 'OPENCODE_PROXY_NOT_READY'
}

# ---------------------------------------------------------------------------
# Lifecycle transition mutex and action helpers
# ---------------------------------------------------------------------------

function Enter-OCLifecycleMutex {
    $mutex = New-Object System.Threading.Mutex($false, $script:OCMutexName)
    $owned = $false
    try {
        $owned = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $owned = $true
    }
    if (-not $owned) {
        try { $mutex.Dispose() } catch { }
        throw 'OPENCODE_LIFECYCLE_BUSY'
    }
    return [pscustomobject]@{ Mutex = $mutex; Owned = $true }
}

function Exit-OCLifecycleMutex {
    param($Lock)
    if ($null -eq $Lock) { return }
    if ($Lock.Owned) {
        try { $Lock.Mutex.ReleaseMutex() } catch { }
        $Lock.Owned = $false
    }
    try { $Lock.Mutex.Dispose() } catch { }
}

function New-OCActionResult {
    param([string]$Action, [string]$Status, [int]$ExitCode, $Fields = @{})
    $ordered = [ordered]@{}
    $ordered['ACTION'] = $Action
    $ordered['STATUS'] = $Status
    $ordered['EXIT'] = $ExitCode
    foreach ($key in @($Fields.Keys)) {
        $ordered[$key] = $Fields[$key]
    }
    $lines = @()
    foreach ($key in @($ordered.Keys)) {
        $value = $ordered[$key]
        if ($null -eq $value) { $value = 'UNKNOWN' }
        $lines += ('OPENCODE_' + $key + '=' + [string]$value)
    }
    return [pscustomobject]@{
        Action = $Action; Status = $Status; ExitCode = $ExitCode;
        WaitRequired = $false; Fields = $ordered; Lines = $lines
    }
}

function Write-OCActionResult {
    param($Result)
    foreach ($line in @($Result.Lines)) { Write-Output $line }
}

function Test-OCServerOrphanRelay {
    param($Server)
    if ($null -eq $Server) { return $false }
    if (-not [bool]$Server.DiagnosticsVerified) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
    return ($Server.Kind -eq 'Absent' -and @($Server.RelayProcesses).Count -gt 0)
}

function New-OCBaseFields {
    param($Guard, $Server, $Proxy)
    $fields = [ordered]@{
        CONTAINER_RUNNING = ([bool]$Guard.Running).ToString().ToLowerInvariant()
        SERVER_PROCESS = 'ABSENT'
        SERVER_PID = 'NONE'
        SERVER_VERSION = 'UNKNOWN'
        SERVER_LISTENER = 'ABSENT'
        PROXY_PROCESS = 'ABSENT'
        PROXY_PID = 'NONE'
        PROXY_LISTENER = 'ABSENT'
        PROXY_INSTANCE = 'NONE'
        PROXY_SUPERVISOR = 'UNKNOWN'
        PROXY_CONTAINER_PIN = 'UNKNOWN'
        AUTH_WINDOWS = 'UNKNOWN'
        AUTH_UPSTREAM = 'UNKNOWN'
        HEALTH = 'UNKNOWN'
        ACTIVE_SESSIONS = 'UNKNOWN'
        RUNNING_SHELLS = 'UNKNOWN'
        PENDING_PERMISSIONS = 'UNKNOWN'
        PENDING_FORMS = 'UNKNOWN'
        SERVER_CHILDREN = '0'
        RELAY_PROCESSES = 'UNKNOWN'
        LEGACY_PROXY = '0'
        STALE_STATE = '0'
    }
    if ($null -ne $Server) {
        if ([bool]$Server.DiagnosticsVerified) {
            $fields['RELAY_PROCESSES'] = [string]@($Server.RelayProcesses).Count
        }
        if ($Server.Kind -eq 'Present' -and $null -ne $Server.Server) {
            $fields['SERVER_PROCESS'] = 'PRESENT'
            $fields['SERVER_PID'] = [string]$Server.Server.Pid
            $fields['SERVER_LISTENER'] = '127.0.0.1:4096'
            $fields['SERVER_CHILDREN'] = [string]@($Server.Descendants).Count
        } elseif ($Server.Kind -eq 'Conflict') {
            $fields['SERVER_PROCESS'] = 'CONFLICT'
        }
    }
    if ($null -ne $Proxy) {
        if ($Proxy.Kind -in @('Managed','ManagedNoListener')) {
            $fields['PROXY_PROCESS'] = 'PRESENT'
            if ($null -ne $Proxy.ProxyProcess) {
                $fields['PROXY_PID'] = [string]$Proxy.ProxyProcess.Pid
            } elseif ($null -ne $Proxy.Metadata) {
                $fields['PROXY_PID'] = [string]$Proxy.Metadata.Pid
            }
            if ($null -ne $Proxy.Listener) {
                $fields['PROXY_LISTENER'] = [string]$Proxy.Listener.LocalAddress + ':' + [string]$Proxy.Listener.LocalPort
            }
            if ($null -ne $Proxy.Metadata) {
                $fields['PROXY_INSTANCE'] = [string]$Proxy.Metadata.InstanceId
            }
            $fields['PROXY_SUPERVISOR'] = if ($Proxy.SupervisorPresent) { 'PRESENT' } else { 'ABSENT' }
            $fields['PROXY_CONTAINER_PIN'] = if ($Proxy.ContainerPinStale) { 'STALE' } else { 'MATCH' }
        } elseif ($Proxy.Kind -eq 'LegacyOrUnmanaged') {
            $fields['PROXY_PROCESS'] = 'LEGACY_UNMANAGED'
            $fields['LEGACY_PROXY'] = '1'
            if ($null -ne $Proxy.LegacyProcess) { $fields['PROXY_PID'] = [string]$Proxy.LegacyProcess.Pid }
        } elseif ($Proxy.Kind -eq 'Conflict') {
            $fields['PROXY_PROCESS'] = 'CONFLICT'
        } elseif ($Proxy.Kind -in @('StaleMetadata','StaleMetadataInvalid')) {
            $fields['STALE_STATE'] = if ($Proxy.Kind -eq 'StaleMetadata') { 'STALE_METADATA' } else { 'INVALID_METADATA' }
        }
    }
    return $fields
}

function Get-OCRelativeStatusExitCode {
    param([string]$Status)
    switch ($Status) {
        'RUNNING_HEALTHY' { return 0 }
        'STOPPED_CLEAN' { return 0 }
        'STOPPED_CONTAINER_STOPPED' { return 0 }
        'STOPPED' { return 0 }
        'ALREADY_RUNNING' { return 0 }
        default { return 2 }
    }
}

function Invoke-OCLifecycleStatus {
    param($Paths, $Guard)
    $server = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
    $proxy = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
    $fields = New-OCBaseFields -Guard $Guard -Server $server -Proxy $proxy
    $health = $null
    if ($server.Kind -eq 'Conflict' -or $proxy.Kind -eq 'Conflict') {
        $reasons = @(@($server.ConflictReasons) + @($proxy.ConflictReasons) |
            Where-Object { $_ } | Select-Object -Unique)
        if ($reasons.Count -gt 0) { $fields['CONFLICTS'] = ($reasons -join ',') }
        return New-OCActionResult -Action 'Status' -Status 'CONFLICT_UNKNOWN' -ExitCode 2 -Fields $fields
    }
    if ($proxy.Kind -eq 'LegacyOrUnmanaged') {
        $fields['NEXT_ACTION'] = 'Owner manually stops the existing legacy HTTPS proxy in its original visible console with Ctrl+C, verifies process/listener 14096 is gone, then runs OpenCode-Recover (preserves healthy Server) or OpenCode-Start. No automatic kill or runtime change was performed.'
        return New-OCActionResult -Action 'Status' -Status 'LEGACY_PROXY_DETECTED' -ExitCode 2 -Fields $fields
    }
    if ($proxy.Kind -in @('StaleMetadata','StaleMetadataInvalid')) {
        return New-OCActionResult -Action 'Status' -Status 'PARTIAL_STALE_STATE' -ExitCode 2 -Fields $fields
    }
    if (-not $Guard.Running) {
        if ($proxy.Kind -in @('Managed','ManagedNoListener')) {
            return New-OCActionResult -Action 'Status' -Status 'PARTIAL_PROXY_CONTAINER_STOPPED' -ExitCode 2 -Fields $fields
        }
        $fields['STALE_STATE'] = '0'
        return New-OCActionResult -Action 'Status' -Status 'STOPPED_CONTAINER_STOPPED' -ExitCode 0 -Fields $fields
    }
    if ($server.Kind -eq 'Absent' -and $proxy.Kind -eq 'Stopped') {
        if (Test-OCServerOrphanRelay -Server $server) {
            return New-OCActionResult -Action 'Status' -Status 'PARTIAL_ORPHAN_RELAY' -ExitCode 2 -Fields $fields
        }
        return New-OCActionResult -Action 'Status' -Status 'STOPPED_CLEAN' -ExitCode 0 -Fields $fields
    }
    if ($server.Kind -eq 'Present' -and $proxy.Kind -eq 'Stopped') {
        return New-OCActionResult -Action 'Status' -Status 'PARTIAL_SERVER_ONLY' -ExitCode 2 -Fields $fields
    }
    if ($server.Kind -eq 'Absent' -and $proxy.Kind -in @('Managed','ManagedNoListener')) {
        try {
            $health = Get-OCProxyHealthViaHttps -Paths $Paths -Snapshot $proxy -ExpectedServerPid $null
            $fields['HEALTH'] = if ($health.HealthOk) { 'PROXY_READY_SERVER_ABSENT' } else { 'UNHEALTHY' }
            $fields['AUTH_WINDOWS'] = $health.WindowsAuth
            $fields['AUTH_UPSTREAM'] = $health.UpstreamAuth
        } catch {
            $fields['HEALTH'] = 'UNKNOWN'
        }
        return New-OCActionResult -Action 'Status' -Status 'PARTIAL_PROXY_ONLY' -ExitCode 2 -Fields $fields
    }
    if ($server.Kind -eq 'Present' -and $proxy.Kind -in @('Managed','ManagedNoListener')) {
        if ($proxy.ContainerPinStale) {
            $fields['HEALTH'] = 'PROXY_CONTAINER_PIN_STALE'
            return New-OCActionResult -Action 'Status' -Status 'PARTIAL_UNHEALTHY' -ExitCode 2 -Fields $fields
        }
        try {
            $health = Get-OCProxyHealthViaHttps -Paths $Paths -Snapshot $proxy `
                -ExpectedServerPid ([int]$server.Server.Pid)
        } catch {
            $health = $null
        }
        if ($null -eq $health) {
            $fields['HEALTH'] = 'ENDPOINT_CHECK_FAILED'
            return New-OCActionResult -Action 'Status' -Status 'PARTIAL_UNHEALTHY' -ExitCode 2 -Fields $fields
        }
        $fields['AUTH_WINDOWS'] = $health.WindowsAuth
        $fields['AUTH_UPSTREAM'] = $health.UpstreamAuth
        $fields['HEALTH'] = if ($health.HealthOk) { 'PROXY_READY' } else { 'UNHEALTHY' }
        if ($health.HealthOk) {
            $fields['SERVER_VERSION'] = [string]$health.Version
        }
        if ($health.ActiveCheckOk) {
            $fields['ACTIVE_SESSIONS'] = [string]$health.ActiveSessions
            $fields['RUNNING_SHELLS'] = [string]$health.RunningShells
            $fields['PENDING_PERMISSIONS'] = [string]$health.PendingPermissions
            $fields['PENDING_FORMS'] = [string]$health.PendingForms
        }
        if (-not $health.HealthOk -or -not $health.ActiveCheckOk -or $null -eq $proxy.Listener) {
            if ($health.ErrorCode -ne '') { $fields['HEALTH_ERROR'] = $health.ErrorCode }
            return New-OCActionResult -Action 'Status' -Status 'PARTIAL_UNHEALTHY' -ExitCode 2 -Fields $fields
        }
        if (-not $proxy.SupervisorPresent) {
            return New-OCActionResult -Action 'Status' -Status 'PARTIAL_RUNNING_SUPERVISOR_ABSENT' -ExitCode 2 -Fields $fields
        }
        return New-OCActionResult -Action 'Status' -Status 'RUNNING_HEALTHY' -ExitCode 0 -Fields $fields
    }
    return New-OCActionResult -Action 'Status' -Status 'PARTIAL_UNKNOWN' -ExitCode 2 -Fields $fields
}

function Start-OCProxyForServer {
    param($Paths, $Guard, [string]$GoExecutable, [string]$GoExecutableSha256, [string]$OpenCodePassword, [int]$ExpectedServerPid)
    if ([string]::IsNullOrEmpty($OpenCodePassword) -or $OpenCodePassword -match '[\x00\r\n]') {
        throw 'OPENCODE_PASSWORD_INVALID'
    }
    $expectedServerPid = [int]$ExpectedServerPid
    if ($expectedServerPid -le 0) { throw 'OPENCODE_SERVER_PID_REQUIRED' }
    $started = $null
    $instanceId = ''
    $winSecretObj = $null
    $configJson = $null
    $proxyExe = ''
    try {
        Initialize-OCPilotState -Paths $Paths
        $proxyExe = Build-OCProxyBinary -Paths $Paths -GoExecutable $GoExecutable -GoExecutableSha256 $GoExecutableSha256
        $tls = Ensure-OCPilotTLS -Paths $Paths -ProxyExe $proxyExe
        $winSecretObj = Get-OCWindowsAuthSecret -Paths $Paths -CreateIfMissing $true
        if ([string]$winSecretObj.Secret -ceq $OpenCodePassword) { throw 'OPENCODE_PASSWORDS_NOT_INDEPENDENT' }
        $instanceId = New-OCInstanceId
        $stopPath = Get-OCStopRequestPath -Paths $Paths -InstanceId $instanceId
        if (Test-Path -LiteralPath $stopPath) { throw 'OPENCODE_STOP_REQUEST_PATH_EXISTS' }
        $config = [ordered]@{
            listenAddr = '127.0.0.1:' + $script:OCListenPort
            dockerPath = [string]$Guard.DockerPath
            dockerContext = [string]$Guard.DockerContext
            dockerEndpoint = [string]$Guard.DockerEndpoint
            containerId = [string]$Guard.ContainerId
            linuxUser = [string]$Guard.LinuxUser
            linuxNodePath = [string]$Guard.LinuxNodePath
            authUsername = 'opencode'
            authPassword = [string]$winSecretObj.Secret
            openCodePassword = $OpenCodePassword
            tlsCAFile = [string]$tls.CA
            tlsCertFile = [string]$tls.Cert
            tlsKeyFile = [string]$tls.Key
            instanceId = $instanceId
            stopRequestFile = $stopPath
            maxClientConnections = 16
            maxChildProcesses = 16
        }
        $configJson = ConvertTo-OCJsonText -Object $config
        $config = $null
        $started = Start-OCProxyHostProcess -Paths $Paths -ProxyExe $proxyExe -ConfigJson $configJson
        $configJson = $null
        $procStart = Get-OCProcessStartUtc -Process $started
        $currentProc = [Diagnostics.Process]::GetCurrentProcess()
        try { $supervisorStart = Get-OCProcessStartUtc -Process $currentProc }
        finally { $currentProc.Dispose() }
        $metadata = [ordered]@{
            schemaVersion = 1
            instanceId = $instanceId
            protocolVersion = 1
            pid = [int]$started.Id
            processStartUtc = $procStart.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
            executablePath = $proxyExe
            executableSha256 = (Get-OCFileSha256 -Path $proxyExe)
            stopRequestPath = $stopPath
            supervisorPid = $PID
            supervisorStartUtc = $supervisorStart.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
            containerId = [string]$Guard.ContainerId
            startedAtUtc = (Get-OCUtcNowText)
        }
        Write-OCProxyInstanceMetadata -Paths $Paths -Metadata $metadata
        $ready = Wait-OCProxyReady -Paths $Paths -Guard $Guard -WindowsSecret ([string]$winSecretObj.Secret) `
            -ExpectedServerPid $expectedServerPid -StartedPid ([int]$started.Id) -TimeoutMs $script:OCProxyReadyTimeoutMs
        return [pscustomobject]@{
            WaitRequired = $true; WaitProcess = $started; Paths = $Paths; InstanceId = $instanceId;
            ProxyPid = [int]$started.Id; ContainerId = [string]$Guard.ContainerId;
            Metadata = $metadata; Readiness = $ready; ExpectedServerPid = $expectedServerPid
        }
    } catch {
        $inner = Get-OCExceptionCode $_
        if ($null -eq $started) { throw $inner }
        $cleanup = 'UNSTOPPED'
        try {
            $snap = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
            if ($snap.Kind -in @('Managed','ManagedNoListener') -and $null -ne $snap.Metadata -and
                [string]$snap.Metadata.InstanceId -ceq $instanceId) {
                [void](Invoke-OCProxyGracefulStop -Paths $Paths -Guard $Guard -Snapshot $snap -TimeoutMs $script:OCStopProxyTimeoutMs)
                $cleanup = 'STOPPED'
            } elseif ($snap.Kind -eq 'StaleMetadata' -and $null -ne $snap.Metadata -and
                [string]$snap.Metadata.InstanceId -ceq $instanceId) {
                [void](Remove-OCStaleLifecycleMetadata -Paths $Paths -Snapshot $snap)
                $cleanup = 'STOPPED'
            } elseif ($snap.Kind -eq 'Stopped') {
                $cleanup = 'STOPPED'
            } else {
                $cleanup = 'UNCONFIRMED'
            }
        } catch { $cleanup = 'UNSTOPPED' }
        if ($cleanup -eq 'STOPPED') { throw 'OPENCODE_PROXY_START_FAILED' }
        throw 'OPENCODE_PROXY_START_PARTIAL_UNSTOPPED'
    } finally {
        $configJson = $null
        $winSecretObj = $null
    }
}

function New-OCRunningFields {
    param($Guard, $ServerPid, $ProxyPid, $InstanceId, $Health)
    return [ordered]@{
        CONTAINER_RUNNING = 'true'
        SERVER_PROCESS = 'PRESENT'
        SERVER_PID = [string]$ServerPid
        SERVER_VERSION = if ($null -ne $Health) { [string]$Health.Version } else { 'UNKNOWN' }
        SERVER_LISTENER = '127.0.0.1:4096'
        PROXY_PROCESS = 'PRESENT'
        PROXY_PID = [string]$ProxyPid
        PROXY_LISTENER = '127.0.0.1:14096'
        PROXY_INSTANCE = [string]$InstanceId
        PROXY_SUPERVISOR = 'PRESENT'
        PROXY_CONTAINER_PIN = 'MATCH'
        AUTH_WINDOWS = if ($null -ne $Health) { $Health.WindowsAuth } else { 'OK' }
        AUTH_UPSTREAM = if ($null -ne $Health) { $Health.UpstreamAuth } else { 'OK' }
        HEALTH = 'PROXY_READY'
        ACTIVE_SESSIONS = if ($null -ne $Health -and $null -ne $Health.ActiveSessions) { [string]$Health.ActiveSessions } else { 'UNKNOWN' }
        RUNNING_SHELLS = if ($null -ne $Health -and $null -ne $Health.RunningShells) { [string]$Health.RunningShells } else { 'UNKNOWN' }
        PENDING_PERMISSIONS = if ($null -ne $Health -and $null -ne $Health.PendingPermissions) { [string]$Health.PendingPermissions } else { 'UNKNOWN' }
        PENDING_FORMS = if ($null -ne $Health -and $null -ne $Health.PendingForms) { [string]$Health.PendingForms } else { 'UNKNOWN' }
        LEGACY_PROXY = '0'
        STALE_STATE = '0'
    }
}

function Invoke-OCStartTransition {
    param($Paths, $Guard, [string]$GoExecutable, [string]$GoExecutableSha256)
    $lock = Enter-OCLifecycleMutex
    try {
        if (-not $Guard.Running) { throw 'OPENCODE_CONTAINER_NOT_RUNNING_NO_START' }
        if (-not $Guard.LinuxSecurityVerified -or -not $Guard.DirectEntryAvailable) {
            throw 'OPENCODE_LINUX_RUNTIME_NOT_VERIFIED'
        }
        $server = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
        $proxy = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
        if ($proxy.Kind -eq 'LegacyOrUnmanaged') { throw 'OPENCODE_LEGACY_PROXY_DETECTED' }
        if ($proxy.Kind -eq 'StaleMetadataInvalid') { throw 'OPENCODE_STALE_STATE_INVALID' }
        if ($server.Kind -eq 'Conflict' -or $proxy.Kind -eq 'Conflict') { throw 'OPENCODE_CONFLICT_UNKNOWN' }
        if (-not [bool]$server.DiagnosticsVerified) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
        if (Test-OCServerOrphanRelay -Server $server) { throw 'OPENCODE_START_RELAY_PROCESSES_REMAIN' }
        if ($server.Kind -eq 'Present' -and $proxy.Kind -eq 'Managed' -and -not $proxy.ContainerPinStale) {
            $health = $null
            try {
                $health = Get-OCProxyHealthViaHttps -Paths $Paths -Snapshot $proxy `
                    -ExpectedServerPid ([int]$server.Server.Pid)
            } catch { $health = $null }
            if ($null -ne $health -and $health.HealthOk -and $health.ActiveCheckOk) {
                $status = if ($proxy.SupervisorPresent) { 'ALREADY_RUNNING' } else { 'PARTIAL_RUNNING_SUPERVISOR_ABSENT' }
                $fields = New-OCRunningFields -Guard $Guard -ServerPid $server.Server.Pid `
                    -ProxyPid $proxy.ProxyProcess.Pid -InstanceId $proxy.Metadata.InstanceId -Health $health
                if ($status -ne 'ALREADY_RUNNING') {
                    return New-OCActionResult -Action 'Start' -Status $status -ExitCode 2 -Fields $fields
                }
                return [pscustomobject]@{
                    WaitRequired = $false; Action = 'Start'; Status = $status; ExitCode = 0;
                    Fields = $fields; Lines = (New-OCActionResult -Action 'Start' -Status $status -ExitCode 0 -Fields $fields).Lines
                }
            }
            throw 'OPENCODE_START_PARTIAL_USE_RECOVER'
        }
        if ($server.Kind -eq 'Present' -or $proxy.Kind -in @('Managed','ManagedNoListener')) {
            throw 'OPENCODE_START_PARTIAL_USE_RECOVER'
        }
        if ($proxy.Kind -eq 'StaleMetadata') {
            if ($server.Kind -ne 'Absent') { throw 'OPENCODE_START_PARTIAL_USE_RECOVER' }
            [void](Remove-OCStaleLifecycleMetadata -Paths $Paths -Snapshot $proxy)
            $proxy = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
            if ($proxy.Kind -ne 'Stopped') { throw 'OPENCODE_START_PARTIAL_USE_RECOVER' }
        }
        if ($server.Kind -ne 'Absent' -or $proxy.Kind -ne 'Stopped') {
            throw 'OPENCODE_START_PARTIAL_USE_RECOVER'
        }
        $null = Assert-OCGoPreflight -Paths $Paths -GoExecutable $GoExecutable -GoExecutableSha256 $GoExecutableSha256
        $openCodePassword = $null
        try {
            $openCodePassword = Read-OCPlainSecret -Prompt 'OpenCode Server password (never echoed)'
            # Re-check actual state after interactive input before starting anything.
            $serverFresh = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
            $proxyFresh = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
            if ($proxyFresh.Kind -eq 'LegacyOrUnmanaged') { throw 'OPENCODE_LEGACY_PROXY_DETECTED' }
            if ($proxyFresh.Kind -eq 'StaleMetadataInvalid') { throw 'OPENCODE_STALE_STATE_INVALID' }
            if ($serverFresh.Kind -eq 'Conflict' -or $proxyFresh.Kind -eq 'Conflict') { throw 'OPENCODE_CONFLICT_UNKNOWN' }
            if (-not [bool]$serverFresh.DiagnosticsVerified) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
            if (Test-OCServerOrphanRelay -Server $serverFresh) { throw 'OPENCODE_START_RELAY_PROCESSES_REMAIN' }
            if ($serverFresh.Kind -ne 'Absent' -or $proxyFresh.Kind -ne 'Stopped') {
                throw 'OPENCODE_START_PARTIAL_USE_RECOVER'
            }
            $serverPid = Start-OCServerProcess -Guard $Guard -Paths $Paths -Password $openCodePassword
            try {
                $server = Wait-OCServerReady -Guard $Guard -Paths $Paths -Password $openCodePassword `
                    -ExpectedPid $serverPid -TimeoutMs $script:OCServerReadyTimeoutMs
            } catch {
                throw 'OPENCODE_START_SERVER_NOT_READY'
            }
            try {
                $trans = Start-OCProxyForServer -Paths $Paths -Guard $Guard -GoExecutable $GoExecutable `
                    -GoExecutableSha256 $GoExecutableSha256 -OpenCodePassword $openCodePassword `
                    -ExpectedServerPid ([int]$server.Server.Pid)
            } catch {
                $code = Get-OCExceptionCode $_
                if ($code -ceq 'OPENCODE_PROXY_START_PARTIAL_UNSTOPPED') { throw $code }
                throw 'OPENCODE_START_PARTIAL_SERVER_ONLY'
            }
            $fields = New-OCRunningFields -Guard $Guard -ServerPid $server.Server.Pid `
                -ProxyPid $trans.ProxyPid -InstanceId $trans.InstanceId -Health $trans.Readiness.Health
            $trans | Add-Member -NotePropertyName Action -NotePropertyValue 'Start' -Force
            $trans | Add-Member -NotePropertyName Status -NotePropertyValue 'RUNNING_HEALTHY' -Force
            $trans | Add-Member -NotePropertyName ExitCode -NotePropertyValue 0 -Force
            $trans | Add-Member -NotePropertyName Fields -NotePropertyValue $fields -Force
            $trans | Add-Member -NotePropertyName Lines -NotePropertyValue (New-OCActionResult -Action 'Start' -Status 'RUNNING_HEALTHY' -ExitCode 0 -Fields $fields).Lines -Force
            $trans | Add-Member -NotePropertyName ServerPid -NotePropertyValue ([int]$server.Server.Pid) -Force
            return $trans
        } finally {
            $openCodePassword = $null
        }
    } finally {
        Exit-OCLifecycleMutex -Lock $lock
    }
}

function Wait-OCSupervisedProxy {
    param($Paths, $Transition)
    $proc = $Transition.WaitProcess
    $exitCode = 1
    try {
        $proc.WaitForExit()
        $exitCode = [int]$proc.ExitCode
    } catch {
        $exitCode = 1
    }
    try { [void](Remove-OCLifecycleFilesForInstance -Paths $Paths -InstanceId ([string]$Transition.InstanceId)) } catch { }
    $status = if ($exitCode -eq 0) { 'PROXY_EXITED_CLEAN' } else { 'PROXY_EXITED_NONZERO' }
    $fields = [ordered]@{
        PROXY_PID = [string]$Transition.ProxyPid
        PROXY_INSTANCE = [string]$Transition.InstanceId
        PROXY_EXIT_CODE = [string]$exitCode
    }
    return New-OCActionResult -Action $Transition.Action -Status $status -ExitCode $(if ($exitCode -eq 0) { 0 } else { 1 }) -Fields $fields
}

function Invoke-OCRecoverTransition {
    param($Paths, $Guard, [string]$GoExecutable, [string]$GoExecutableSha256)
    $lock = Enter-OCLifecycleMutex
    try {
        $server = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
        $proxy = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
        if ($proxy.Kind -eq 'LegacyOrUnmanaged') { throw 'OPENCODE_LEGACY_PROXY_DETECTED' }
        if ($proxy.Kind -eq 'StaleMetadataInvalid') { throw 'OPENCODE_STALE_STATE_INVALID' }
        if ($server.Kind -eq 'Conflict' -or $proxy.Kind -eq 'Conflict') { throw 'OPENCODE_CONFLICT_UNKNOWN' }
        if ($Guard.Running) {
            if (-not [bool]$server.DiagnosticsVerified) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
            if (Test-OCServerOrphanRelay -Server $server) {
                $fields = New-OCBaseFields -Guard $Guard -Server $server -Proxy $proxy
                return New-OCActionResult -Action 'Recover' -Status 'PARTIAL_ORPHAN_RELAY' -ExitCode 2 -Fields $fields
            }
        }
        if ($proxy.Kind -eq 'StaleMetadata') {
            [void](Remove-OCStaleLifecycleMetadata -Paths $Paths -Snapshot $proxy)
            $proxy = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
            if ($proxy.Kind -ne 'Stopped') { throw 'OPENCODE_RECOVER_STALE_STATE_CHANGE' }
        }
        if (-not $Guard.Running) {
            if ($server.Kind -ne 'Absent') { throw 'OPENCODE_RECOVER_CONFLICT_UNKNOWN' }
            if ($proxy.Kind -in @('Managed','ManagedNoListener')) {
                if (-not (Read-OCConfirmation -Prompt 'Stop existing managed OpenCode HTTPS proxy while the container is stopped? Type YES to continue:')) {
                    throw 'OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED'
                }
                [void](Invoke-OCProxyGracefulStop -Paths $Paths -Guard $Guard -Snapshot $proxy -TimeoutMs $script:OCStopProxyTimeoutMs)
            } elseif ($proxy.Kind -ne 'Stopped') {
                throw 'OPENCODE_RECOVER_CONFLICT_UNKNOWN'
            }
            $fields = New-OCBaseFields -Guard $Guard -Server $null -Proxy $null
            return New-OCActionResult -Action 'Recover' -Status 'STOPPED_CONTAINER_STOPPED' -ExitCode 0 -Fields $fields
        }
        if ($server.Kind -eq 'Absent' -and $proxy.Kind -eq 'Stopped') {
            $fields = New-OCBaseFields -Guard $Guard -Server $server -Proxy $proxy
            return New-OCActionResult -Action 'Recover' -Status 'STOPPED_CLEAN' -ExitCode 0 -Fields $fields
        }
        if ($server.Kind -eq 'Present' -and $proxy.Kind -in @('Managed','ManagedNoListener')) {
            $healthy = $null
            if ($proxy.Kind -eq 'Managed' -and -not $proxy.ContainerPinStale) {
                try {
                    $healthy = Get-OCProxyHealthViaHttps -Paths $Paths -Snapshot $proxy `
                        -ExpectedServerPid ([int]$server.Server.Pid)
                } catch { $healthy = $null }
            }
            if ($null -ne $healthy -and $healthy.HealthOk -and $healthy.ActiveCheckOk) {
                $status = if ($proxy.SupervisorPresent) { 'RUNNING_HEALTHY' } else { 'PARTIAL_RUNNING_SUPERVISOR_ABSENT' }
                $fields = New-OCRunningFields -Guard $Guard -ServerPid $server.Server.Pid `
                    -ProxyPid $proxy.ProxyProcess.Pid -InstanceId $proxy.Metadata.InstanceId -Health $healthy
                if (-not $proxy.SupervisorPresent) { $fields['PROXY_SUPERVISOR'] = 'ABSENT' }
                return New-OCActionResult -Action 'Recover' -Status $status -ExitCode $(if ($status -eq 'RUNNING_HEALTHY') { 0 } else { 2 }) -Fields $fields
            }
            $openCodePassword = $null
            try {
                $openCodePassword = Read-OCPlainSecret -Prompt 'OpenCode Server password for recovery verification (never echoed)'
                try {
                    $probe = Invoke-OCServerDirectProbe -Guard $Guard -Paths $Paths -Password $openCodePassword `
                        -ExpectedPid ([int]$server.Server.Pid)
                    $null = Assert-OCServerProbeHealthy -ProbeResult $probe -ExpectedPid ([int]$server.Server.Pid)
                } catch {
                    throw 'OPENCODE_RECOVER_SERVER_HEALTH_UNKNOWN'
                }
                try {
                    $null = Assert-OCServerIdleProbe -ProbeResult $probe -ServerPid ([int]$server.Server.Pid)
                } catch {
                    $code = Get-OCExceptionCode $_
                    if ($code -match '^OPENCODE_STOP_(ACTIVE|PENDING)_') { throw 'OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK' }
                    throw 'OPENCODE_RECOVER_PROXY_REPLACE_UNKNOWN'
                }
                if (@($server.Descendants).Count -gt 0) { throw 'OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK' }
                if (-not (Read-OCConfirmation -Prompt 'Replace an unhealthy OpenCode HTTPS proxy while the OpenCode Server is running? Active-work check passed. Type YES to continue:')) {
                    throw 'OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED'
                }
                # Re-check exact health/idle and identity immediately before stopping old Proxy.
                try {
                    $probeAfter = Invoke-OCServerDirectProbe -Guard $Guard -Paths $Paths -Password $openCodePassword `
                        -ExpectedPid ([int]$server.Server.Pid)
                    $null = Assert-OCServerIdleProbe -ProbeResult $probeAfter -ServerPid ([int]$server.Server.Pid)
                } catch {
                    $code = Get-OCExceptionCode $_
                    if ($code -match '^OPENCODE_STOP_(ACTIVE|PENDING)_') { throw 'OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK' }
                    throw 'OPENCODE_RECOVER_PROXY_REPLACE_UNKNOWN'
                }
                $serverNow = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
                if ($serverNow.Kind -ne 'Present' -or $null -eq $serverNow.Server -or
                    [int]$serverNow.Server.Pid -ne [int]$server.Server.Pid -or
                    [string]$serverNow.Server.StartTicks -cne [string]$server.Server.StartTicks) {
                    throw 'OPENCODE_RECOVER_SERVER_STATE_CHANGED'
                }
                if (@($serverNow.Descendants).Count -gt 0) { throw 'OPENCODE_RECOVER_PROXY_REPLACE_ACTIVE_WORK' }
                [void](Invoke-OCProxyGracefulStop -Paths $Paths -Guard $Guard -Snapshot $proxy -TimeoutMs $script:OCStopProxyTimeoutMs)
                try {
                    $trans = Start-OCProxyForServer -Paths $Paths -Guard $Guard -GoExecutable $GoExecutable `
                        -GoExecutableSha256 $GoExecutableSha256 -OpenCodePassword $openCodePassword `
                        -ExpectedServerPid ([int]$server.Server.Pid)
                } catch {
                    throw 'OPENCODE_RECOVER_PARTIAL_SERVER_ONLY'
                }
                $fields = New-OCRunningFields -Guard $Guard -ServerPid $server.Server.Pid `
                    -ProxyPid $trans.ProxyPid -InstanceId $trans.InstanceId -Health $trans.Readiness.Health
                $trans | Add-Member -NotePropertyName Action -NotePropertyValue 'Recover' -Force
                $trans | Add-Member -NotePropertyName Status -NotePropertyValue 'RUNNING_HEALTHY' -Force
                $trans | Add-Member -NotePropertyName ExitCode -NotePropertyValue 0 -Force
                $trans | Add-Member -NotePropertyName Fields -NotePropertyValue $fields -Force
                $trans | Add-Member -NotePropertyName Lines -NotePropertyValue (New-OCActionResult -Action 'Recover' -Status 'RUNNING_HEALTHY' -ExitCode 0 -Fields $fields).Lines -Force
                $trans | Add-Member -NotePropertyName ServerPid -NotePropertyValue ([int]$server.Server.Pid) -Force
                return $trans
            } finally {
                $openCodePassword = $null
            }
        }
        if ($server.Kind -eq 'Present' -and $proxy.Kind -eq 'Stopped') {
            $openCodePassword = $null
            try {
                $openCodePassword = Read-OCPlainSecret -Prompt 'OpenCode Server password for proxy recovery (never echoed)'
                try {
                    $probe = Invoke-OCServerDirectProbe -Guard $Guard -Paths $Paths -Password $openCodePassword `
                        -ExpectedPid ([int]$server.Server.Pid)
                    $null = Assert-OCServerProbeHealthy -ProbeResult $probe -ExpectedPid ([int]$server.Server.Pid)
                } catch {
                    throw 'OPENCODE_RECOVER_SERVER_HEALTH_UNKNOWN'
                }
                try {
                    $trans = Start-OCProxyForServer -Paths $Paths -Guard $Guard -GoExecutable $GoExecutable `
                        -GoExecutableSha256 $GoExecutableSha256 -OpenCodePassword $openCodePassword `
                        -ExpectedServerPid ([int]$server.Server.Pid)
                } catch {
                    $code = Get-OCExceptionCode $_
                    if ($code -ceq 'OPENCODE_PROXY_START_PARTIAL_UNSTOPPED') { throw $code }
                    throw 'OPENCODE_RECOVER_PARTIAL_SERVER_ONLY'
                }
                $fields = New-OCRunningFields -Guard $Guard -ServerPid $server.Server.Pid `
                    -ProxyPid $trans.ProxyPid -InstanceId $trans.InstanceId -Health $trans.Readiness.Health
                $trans | Add-Member -NotePropertyName Action -NotePropertyValue 'Recover' -Force
                $trans | Add-Member -NotePropertyName Status -NotePropertyValue 'RUNNING_HEALTHY' -Force
                $trans | Add-Member -NotePropertyName ExitCode -NotePropertyValue 0 -Force
                $trans | Add-Member -NotePropertyName Fields -NotePropertyValue $fields -Force
                $trans | Add-Member -NotePropertyName Lines -NotePropertyValue (New-OCActionResult -Action 'Recover' -Status 'RUNNING_HEALTHY' -ExitCode 0 -Fields $fields).Lines -Force
                $trans | Add-Member -NotePropertyName ServerPid -NotePropertyValue ([int]$server.Server.Pid) -Force
                return $trans
            } finally {
                $openCodePassword = $null
            }
        }
        if ($server.Kind -eq 'Absent' -and $proxy.Kind -in @('Managed','ManagedNoListener')) {
            $openCodePassword = $null
            try {
                $openCodePassword = Read-OCPlainSecret -Prompt 'OpenCode Server password for recovery (never echoed)'
                if (-not (Read-OCConfirmation -Prompt 'Replace/stop existing managed OpenCode HTTPS proxy while Server is absent? Type YES to continue:')) {
                    throw 'OPENCODE_RECOVER_REPLACE_NOT_CONFIRMED'
                }
                [void](Invoke-OCProxyGracefulStop -Paths $Paths -Guard $Guard -Snapshot $proxy -TimeoutMs $script:OCStopProxyTimeoutMs)
                $serverCheck = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
                if (-not [bool]$serverCheck.DiagnosticsVerified) { throw 'OPENCODE_CONTAINER_INSPECT_INVALID' }
                if ($serverCheck.Kind -ne 'Absent') { throw 'OPENCODE_RECOVER_SERVER_STATE_CHANGED' }
                if (Test-OCServerOrphanRelay -Server $serverCheck) {
                    $proxyCheck = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
                    $fields = New-OCBaseFields -Guard $Guard -Server $serverCheck -Proxy $proxyCheck
                    return New-OCActionResult -Action 'Recover' -Status 'PARTIAL_ORPHAN_RELAY' -ExitCode 2 -Fields $fields
                }
                try {
                    $serverPid = Start-OCServerProcess -Guard $Guard -Paths $Paths -Password $openCodePassword
                    $server = Wait-OCServerReady -Guard $Guard -Paths $Paths -Password $openCodePassword `
                        -ExpectedPid $serverPid -TimeoutMs $script:OCServerReadyTimeoutMs
                } catch {
                    throw 'OPENCODE_RECOVER_SERVER_START_FAILED'
                }
                try {
                    $trans = Start-OCProxyForServer -Paths $Paths -Guard $Guard -GoExecutable $GoExecutable `
                        -GoExecutableSha256 $GoExecutableSha256 -OpenCodePassword $openCodePassword `
                        -ExpectedServerPid ([int]$server.Server.Pid)
                } catch {
                    $code = Get-OCExceptionCode $_
                    if ($code -ceq 'OPENCODE_PROXY_START_PARTIAL_UNSTOPPED') { throw $code }
                    throw 'OPENCODE_RECOVER_PARTIAL_SERVER_ONLY'
                }
                $fields = New-OCRunningFields -Guard $Guard -ServerPid $server.Server.Pid `
                    -ProxyPid $trans.ProxyPid -InstanceId $trans.InstanceId -Health $trans.Readiness.Health
                $trans | Add-Member -NotePropertyName Action -NotePropertyValue 'Recover' -Force
                $trans | Add-Member -NotePropertyName Status -NotePropertyValue 'RUNNING_HEALTHY' -Force
                $trans | Add-Member -NotePropertyName ExitCode -NotePropertyValue 0 -Force
                $trans | Add-Member -NotePropertyName Fields -NotePropertyValue $fields -Force
                $trans | Add-Member -NotePropertyName Lines -NotePropertyValue (New-OCActionResult -Action 'Recover' -Status 'RUNNING_HEALTHY' -ExitCode 0 -Fields $fields).Lines -Force
                $trans | Add-Member -NotePropertyName ServerPid -NotePropertyValue ([int]$server.Server.Pid) -Force
                return $trans
            } finally {
                $openCodePassword = $null
            }
        }
        throw 'OPENCODE_RECOVER_CONFLICT_UNKNOWN'
    } finally {
        Exit-OCLifecycleMutex -Lock $lock
    }
}

function Invoke-OCStopAction {
    param($Paths, $Guard)
    $lock = Enter-OCLifecycleMutex
    try {
        $server = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
        $proxy = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
        if ($proxy.Kind -eq 'LegacyOrUnmanaged') { throw 'OPENCODE_LEGACY_PROXY_DETECTED' }
        if ($proxy.Kind -eq 'StaleMetadataInvalid') { throw 'OPENCODE_STALE_STATE_INVALID' }
        if ($server.Kind -eq 'Conflict' -or $proxy.Kind -eq 'Conflict') { throw 'OPENCODE_STOP_CONFLICT_UNKNOWN' }
        if ($proxy.Kind -eq 'StaleMetadata' -and $server.Kind -eq 'Absent') {
            [void](Remove-OCStaleLifecycleMetadata -Paths $Paths -Snapshot $proxy)
            if ($Guard.Running) {
                [void](Wait-OCServerStopped -Guard $Guard -Paths $Paths -ExpectedPid 0 -TimeoutMs $script:OCStopServerTimeoutMs)
            }
            [void](Wait-OCProxyFullyStopped -Paths $Paths -Guard $Guard -TimeoutMs $script:OCStopProxyTimeoutMs)
            $fields = New-OCBaseFields -Guard $Guard -Server $null -Proxy $null
            $status = if ($Guard.Running) { 'STOPPED_CLEAN' } else { 'STOPPED_CONTAINER_STOPPED' }
            return New-OCActionResult -Action 'Stop' -Status $status -ExitCode 0 -Fields $fields
        }
        $openCodePassword = $null
        try {
            if ($server.Kind -eq 'Present') {
                try {
                    $openCodePassword = Read-OCPlainSecret -Prompt 'OpenCode Server password for active-work check (never echoed)'
                } catch {
                    throw 'OPENCODE_STOP_PASSWORD_REQUIRED'
                }
                try {
                    $probe = Invoke-OCServerDirectProbe -Guard $Guard -Paths $Paths -Password $openCodePassword `
                        -ExpectedPid ([int]$server.Server.Pid)
                } catch {
                    throw 'OPENCODE_STOP_ACTIVE_CHECK_UNKNOWN'
                }
                $null = Assert-OCServerIdleProbe -ProbeResult $probe -ServerPid ([int]$server.Server.Pid)
                if (@($server.Descendants).Count -gt 0) { throw 'OPENCODE_STOP_SERVER_CHILDREN' }
            }
            if ($proxy.Kind -in @('Managed','ManagedNoListener')) {
                [void](Invoke-OCProxyGracefulStop -Paths $Paths -Guard $Guard -Snapshot $proxy -TimeoutMs $script:OCStopProxyTimeoutMs)
            }
            if ($server.Kind -eq 'Present') {
                $server2 = Get-OCServerSnapshot -Guard $Guard -Paths $Paths
                if ($server2.Kind -ne 'Present' -or $null -eq $server2.Server -or
                    [int]$server2.Server.Pid -ne [int]$server.Server.Pid -or
                    [string]$server2.Server.StartTicks -cne [string]$server.Server.StartTicks) {
                    throw 'OPENCODE_STOP_RECHECK_IDENTITY_CHANGED'
                }
                try {
                    $probe2 = Invoke-OCServerDirectProbe -Guard $Guard -Paths $Paths -Password $openCodePassword `
                        -ExpectedPid ([int]$server2.Server.Pid)
                } catch {
                    throw 'OPENCODE_STOP_RECHECK_UNKNOWN'
                }
                try {
                    $null = Assert-OCServerIdleProbe -ProbeResult $probe2 -ServerPid ([int]$server2.Server.Pid)
                } catch {
                    $code = Get-OCExceptionCode $_
                    if ($code -ceq 'OPENCODE_STOP_ACTIVE_CHECK_UNKNOWN') { throw 'OPENCODE_STOP_RECHECK_UNKNOWN' }
                    if ($code -match '^OPENCODE_STOP_(ACTIVE|PENDING)_') { throw 'OPENCODE_STOP_RECHECK_ACTIVE_WORK' }
                    throw
                }
                if (@($server2.Descendants).Count -gt 0) { throw 'OPENCODE_STOP_RECHECK_SERVER_CHILDREN' }
                Stop-OCServerProcess -Guard $Guard -Paths $Paths -Server $server2.Server | Out-Null
                [void](Wait-OCServerStopped -Guard $Guard -Paths $Paths -ExpectedPid ([int]$server2.Server.Pid) -TimeoutMs $script:OCStopServerTimeoutMs)
            }
            if ($proxy.Kind -eq 'StaleMetadata') {
                $stale = Get-OCProxySnapshot -Paths $Paths -Guard $Guard
                if ($stale.Kind -eq 'StaleMetadata') { [void](Remove-OCStaleLifecycleMetadata -Paths $Paths -Snapshot $stale) }
            }
            # Final confirmation: no Server/Proxy, no matching listeners, no relay processes.
            if ($Guard.Running) {
                [void](Wait-OCServerStopped -Guard $Guard -Paths $Paths -ExpectedPid 0 -TimeoutMs $script:OCStopServerTimeoutMs)
            }
            [void](Wait-OCProxyFullyStopped -Paths $Paths -Guard $Guard -TimeoutMs $script:OCStopProxyTimeoutMs)
            $fields = New-OCBaseFields -Guard $Guard -Server $null -Proxy $null
            $status = if ($Guard.Running) { 'STOPPED_CLEAN' } else { 'STOPPED_CONTAINER_STOPPED' }
            return New-OCActionResult -Action 'Stop' -Status $status -ExitCode 0 -Fields $fields
        } finally {
            $openCodePassword = $null
        }
    } finally {
        Exit-OCLifecycleMutex -Lock $lock
    }
}

function Assert-OCNativeRuntime {
    if ($env:OS -cne 'Windows_NT' -or $PSVersionTable.PSEdition -cne 'Desktop' -or
        $PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1 -or
        -not [Environment]::Is64BitProcess) {
        throw 'OPENCODE_NATIVE_NONADMIN_PS51_X64_REQUIRED'
    }
}

function Get-OCErrorExitCode {
    param([string]$Code)
    if ($Code -match '^OPENCODE_(STOP_|START_|LIFECYCLE_BUSY|LEGACY_PROXY_DETECTED|CONFLICT_UNKNOWN|STALE_STATE_INVALID|RECOVER_)') {
        return 2
    }
    if ($Code -ceq 'OPENCODE_PROXY_START_PARTIAL_UNSTOPPED') { return 2 }
    return 1
}

function Get-OCErrorDetail {
    param([string]$Message)
    if ([string]::IsNullOrEmpty($Message)) { return '' }
    if ($Message.Contains("`r") -or $Message.Contains("`n")) { return '' }
    if ($Message -cnotmatch '^OPENCODE_[A-Z0-9_]+(?:=[A-Za-z0-9._/-]+)?$') { return '' }
    if (-not $Message.Contains('=')) { return '' }
    return $Message
}

function Write-OCErrorResult {
    param([string]$Action, [string]$Code, [string]$Detail = '')
    Write-Output ('OPENCODE_ACTION=' + $Action)
    Write-Output 'OPENCODE_STATUS=FAIL'
    Write-Output ('OPENCODE_ERROR=' + $Code)
    $safeDetail = Get-OCErrorDetail -Message $Detail
    if ($safeDetail -cne '') {
        Write-Output ('OPENCODE_ERROR_DETAIL=' + $safeDetail)
    }
    if ($Code -ceq 'OPENCODE_LEGACY_PROXY_DETECTED') {
        Write-Output 'OPENCODE_LEGACY_PROXY_DETECTED=1'
        Write-Output 'OPENCODE_NEXT_ACTION=Owner manually stops the existing legacy HTTPS proxy in its original visible console with Ctrl+C, verifies process/listener 14096 is gone, then runs OpenCode-Recover (preserves healthy Server) or OpenCode-Start. No automatic kill or runtime change was performed.'
    }
}

if ($Action -ceq 'Functions') { return }

try {
    Assert-OCNativeRuntime
    $paths = Get-OCPaths
    try {
        $guardPath = Get-OCTrustedGuardPath -Paths $paths
        . $guardPath
        $guard = Get-OCGuardSnapshot -RequireRunning $false
    } catch {
        throw 'OPENCODE_GUARD_OR_CONTAINER_FAILED'
    }
    switch ($Action) {
        'Status' {
            $result = Invoke-OCLifecycleStatus -Paths $paths -Guard $guard
            Write-OCActionResult -Result $result
            exit $result.ExitCode
        }
        'Start' {
            $result = Invoke-OCStartTransition -Paths $paths -Guard $guard `
                -GoExecutable $GoExecutable -GoExecutableSha256 $GoExecutableSha256
            Write-OCActionResult -Result $result
            if ($result.WaitRequired) {
                $waitResult = Wait-OCSupervisedProxy -Paths $paths -Transition $result
                Write-OCActionResult -Result $waitResult
                exit $waitResult.ExitCode
            }
            exit $result.ExitCode
        }
        'Stop' {
            $result = Invoke-OCStopAction -Paths $paths -Guard $guard
            Write-OCActionResult -Result $result
            exit $result.ExitCode
        }
        'Recover' {
            $result = Invoke-OCRecoverTransition -Paths $paths -Guard $guard `
                -GoExecutable $GoExecutable -GoExecutableSha256 $GoExecutableSha256
            Write-OCActionResult -Result $result
            if ($result.WaitRequired) {
                $waitResult = Wait-OCSupervisedProxy -Paths $paths -Transition $result
                Write-OCActionResult -Result $waitResult
                exit $waitResult.ExitCode
            }
            exit $result.ExitCode
        }
    }
} catch {
    $outerMessage = ''
    if ($null -ne $_.Exception) { $outerMessage = [string]$_.Exception.Message }
    $code = Get-OCExceptionCode $_
    Write-OCErrorResult -Action $Action -Code $code -Detail $outerMessage
    exit (Get-OCErrorExitCode -Code $code)
}
