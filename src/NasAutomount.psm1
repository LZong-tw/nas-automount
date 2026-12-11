$script:LogDir = Join-Path $env:LOCALAPPDATA 'nas-automount'
$script:LogFile = Join-Path $script:LogDir 'mount.log'

function Write-NasLog {
    param([Parameter(Mandatory)][string]$Message)
    if (-not (Test-Path $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null }
    if ((Test-Path $script:LogFile) -and (Get-Item $script:LogFile).Length -gt 1MB) {
        Move-Item $script:LogFile "$script:LogFile.old" -Force
    }
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Add-Content -Path $script:LogFile -Value $line -Encoding utf8
    Write-Verbose $line
}

function ConvertTo-NormalizedMac {
    param([string]$Mac)
    if (-not $Mac) { return $null }
    ($Mac -replace '[^0-9A-Fa-f]', '').ToLowerInvariant()
}

function Get-UncHost {
    param([Parameter(Mandatory)][string]$Unc)
    ($Unc.TrimStart('\') -split '\\')[0]
}

function Test-TcpPort {
    param(
        [Parameter(Mandatory)][string]$Address,
        [int]$Port = 445,
        [int]$TimeoutMs = 1500
    )
    $client = [Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync($Address, $Port)
        $task.Wait($TimeoutMs) -and $task.Status -eq 'RanToCompletion'
    } catch {
        $false
    } finally {
        $client.Dispose()
    }
}

# MACs of the default gateways on every connected interface. Used to decide
# whether we are on the home network before sending credentials to a LAN IP.
function Get-DefaultGatewayMac {
    $gateways = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Where-Object NextHop -ne '0.0.0.0' |
        Select-Object -ExpandProperty NextHop -Unique

    foreach ($gw in $gateways) {
        $lookup = {
            Get-NetNeighbor -IPAddress $gw -ErrorAction SilentlyContinue |
                Where-Object { $_.State -notin 'Unreachable', 'Incomplete' -and $_.LinkLayerAddress -and $_.LinkLayerAddress -ne '00-00-00-00-00-00' } |
                Select-Object -First 1
        }
        $neighbor = & $lookup
        if (-not $neighbor) {
            $null = Test-Connection -TargetName $gw -Count 1 -TimeoutSeconds 1 -Quiet -ErrorAction SilentlyContinue
            $neighbor = & $lookup
        }
        if ($neighbor) { ConvertTo-NormalizedMac $neighbor.LinkLayerAddress }
    }
}

# Returns the first host whose network condition holds and whose SMB port answers.
# A host with requireGatewayMac is never probed unless one of the current gateways
# matches, so a look-alike IP on someone else's network never sees our credentials.
function Select-NasHost {
    param(
        [Parameter(Mandatory)][object[]]$Hosts,
        [AllowEmptyCollection()][string[]]$GatewayMacs = @(),
        [scriptblock]$TestPort = { param($Address) Test-TcpPort -Address $Address }
    )
    $current = @($GatewayMacs | Where-Object { $_ } | ForEach-Object { ConvertTo-NormalizedMac $_ })

    foreach ($candidate in $Hosts) {
        $required = @()
        if ($candidate.PSObject.Properties['requireGatewayMac']) {
            $required = @($candidate.requireGatewayMac | Where-Object { $_ } | ForEach-Object { ConvertTo-NormalizedMac $_ })
        }
        if ($required.Count -and -not ($required | Where-Object { $_ -in $current })) { continue }
        if (& $TestPort $candidate.address) { return $candidate }
    }
    $null
}

function Get-MountAction {
    param(
        [string]$CurrentRemote,
        [string]$DesiredRemote,
        [bool]$CurrentReachable
    )
    if (-not $DesiredRemote) { return 'None' }
    if (-not $CurrentRemote) { return 'Map' }
    if ($CurrentRemote -eq $DesiredRemote) { return 'None' }
    # Still working through the other path: only switch if nothing is open on it.
    if ($CurrentReachable) { return 'SwitchIfIdle' }
    'Replace'
}

function Invoke-Net {
    param([string[]]$Arguments, [string]$Stdin = 'N')
    $output = $Stdin | & net.exe @Arguments 2>&1
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String).Trim() }
}

function Mount-NasShare {
    param(
        [Parameter(Mandatory)][string]$Letter,
        [Parameter(Mandatory)][string]$Remote
    )
    $r = Invoke-Net -Arguments @('use', $Letter, $Remote, '/persistent:no')
    if ($r.ExitCode -eq 0) { Write-NasLog "$Letter mapped to $Remote" }
    else { Write-NasLog "$Letter map to $Remote failed: $($r.Output)" }
    $r.ExitCode -eq 0
}

function Invoke-NasAutomount {
    param(
        [Parameter(Mandatory)]$Config,
        [int]$Attempts = 12,
        [int]$DelaySeconds = 10
    )
    $target = $null
    for ($i = 1; $i -le $Attempts; $i++) {
        $target = Select-NasHost -Hosts $Config.hosts -GatewayMacs @(Get-DefaultGatewayMac)
        if ($target) { break }
        Write-NasLog "no NAS address reachable (attempt $i/$Attempts)"
        if ($i -lt $Attempts) { Start-Sleep -Seconds $DelaySeconds }
    }
    if (-not $target) { Write-NasLog 'giving up'; return }
    Write-NasLog "using $($target.name) ($($target.address))"

    foreach ($drive in $Config.drives) {
        $letter = '{0}:' -f $drive.letter.TrimEnd(':').ToUpperInvariant()
        $desired = '\\{0}\{1}' -f $target.address, $drive.share
        $current = Get-SmbMapping -LocalPath $letter -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty RemotePath
        $reachable = [bool]($current -and (Test-TcpPort -Address (Get-UncHost $current)))

        switch (Get-MountAction -CurrentRemote $current -DesiredRemote $desired -CurrentReachable $reachable) {
            'None' { Write-NasLog "$letter already on $desired" }
            'Map' { Mount-NasShare -Letter $letter -Remote $desired | Out-Null }
            'SwitchIfIdle' {
                # net use answers its own "open files, continue?" prompt with N from stdin.
                $r = Invoke-Net -Arguments @('use', $letter, '/delete') -Stdin 'N'
                if ($r.ExitCode -eq 0) { Mount-NasShare -Letter $letter -Remote $desired | Out-Null }
                else { Write-NasLog "$letter in use on $current, keeping it" }
            }
            'Replace' {
                Invoke-Net -Arguments @('use', $letter, '/delete', '/y') | Out-Null
                Mount-NasShare -Letter $letter -Remote $desired | Out-Null
            }
        }
    }
}

function Write-NasCredential {
    param(
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][pscredential]$Credential
    )
    if (-not ('NasAutomount.Cred' -as [type])) {
        Add-Type -Namespace NasAutomount -Name Cred -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct CREDENTIAL {
    public int Flags;
    public int Type;
    public string TargetName;
    public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public int CredentialBlobSize;
    public IntPtr CredentialBlob;
    public int Persist;
    public int AttributeCount;
    public IntPtr Attributes;
    public string TargetAlias;
    public string UserName;
}
[DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool CredWrite(ref CREDENTIAL credential, int flags);
'@
    }
    # CredWrite instead of cmdkey so the password never appears on a command line.
    $blob = [Runtime.InteropServices.Marshal]::SecureStringToCoTaskMemUnicode($Credential.Password)
    try {
        $cred = [NasAutomount.Cred+CREDENTIAL]::new()
        $cred.Type = 2      # CRED_TYPE_DOMAIN_PASSWORD, what Windows SMB looks up
        $cred.Persist = 2   # CRED_PERSIST_LOCAL_MACHINE
        $cred.TargetName = $Target
        $cred.UserName = $Credential.UserName
        $cred.CredentialBlob = $blob
        $cred.CredentialBlobSize = $Credential.Password.Length * 2
        if (-not [NasAutomount.Cred]::CredWrite([ref]$cred, 0)) {
            throw "CredWrite for $Target failed: $([ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error()).Message)"
        }
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeCoTaskMemUnicode($blob)
    }
}

function Test-NasCredential {
    param(
        [Parameter(Mandatory)][string]$Address,
        [Parameter(Mandatory)][string]$Share,
        [Parameter(Mandatory)][pscredential]$Credential
    )
    $name = 'nasauto' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    try {
        New-PSDrive -Name $name -PSProvider FileSystem -Root "\\$Address\$Share" -Credential $Credential -ErrorAction Stop | Out-Null
        Get-ChildItem "${name}:\" -ErrorAction Stop | Select-Object -First 1 | Out-Null
    } finally {
        Remove-PSDrive -Name $name -Force -ErrorAction SilentlyContinue
    }
}

# Checks the password against the NAS before anything is stored, so a typo
# fails here instead of silently at the next logon.
function Save-NasCredential {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][pscredential]$Credential,
        [scriptblock]$SelectHost = { param($Hosts) Select-NasHost -Hosts $Hosts -GatewayMacs @(Get-DefaultGatewayMac) },
        [scriptblock]$TestCredential = { param($Address, $Share, $Cred) Test-NasCredential -Address $Address -Share $Share -Credential $Cred },
        [scriptblock]$WriteCredential = { param($Target, $Cred) Write-NasCredential -Target $Target -Credential $Cred }
    )
    $target = & $SelectHost $Config.hosts
    if (-not $target) { throw 'No NAS address is reachable, so the password cannot be checked. Nothing was saved.' }

    $share = @($Config.drives)[0].share
    try {
        & $TestCredential $target.address $share $Credential
    } catch {
        throw "Login to \\$($target.address)\$share as $($Credential.UserName) failed: $($_.Exception.Message) Nothing was saved."
    }

    foreach ($h in $Config.hosts) { & $WriteCredential $h.address $Credential }
    $target
}

# Current mappings, including persistent ones Windows has not reconnected yet.
function Get-DriveMapping {
    $list = @(Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object LocalPath |
        ForEach-Object { [pscustomobject]@{ LocalPath = $_.LocalPath; RemotePath = $_.RemotePath } })
    foreach ($key in Get-ChildItem HKCU:\Network -ErrorAction SilentlyContinue) {
        $list += [pscustomobject]@{ LocalPath = "$($key.PSChildName):"; RemotePath = $key.GetValue('RemotePath') }
    }
    $list
}

# Not $Config.hosts.address: on an array that resolves to Array.Address(), not each host's address.
function Get-NasName {
    param([Parameter(Mandatory)][pscustomobject]$Config)
    @($Config.hosts | ForEach-Object { $_.address }) +
        @($Config.PSObject.Properties['aliases'].Value | Where-Object { $_ })
}

# Turns mappings that point at the NAS into config "drives" entries. A server
# matches by its full name or, for FQDNs like LZong-NAS.local, by its first label.
function Find-NasDrive {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Mapping,
        [Parameter(Mandatory)][string[]]$NasName
    )
    $names = $NasName | ForEach-Object { $_.ToLowerInvariant() }
    $byLetter = [ordered]@{}
    foreach ($m in $Mapping) {
        if ($m.LocalPath -notmatch '^([A-Za-z]):?$') { continue }
        $letter = $Matches[1].ToUpperInvariant()
        if ($byLetter.Contains($letter)) { continue }
        if ("$($m.RemotePath)" -notmatch '^\\\\([^\\]+)\\(.+?)\\*$') { continue }
        $server = $Matches[1].ToLowerInvariant()
        $share = $Matches[2]
        if ($names -notcontains $server -and $names -notcontains ($server -split '\.')[0]) { continue }
        $byLetter[$letter] = [pscustomobject]@{ letter = $letter; share = $share }
    }
    $byLetter.Values | Sort-Object letter
}

# Store-installed pwsh lives in a versioned folder that disappears on the next update.
# The app execution alias in WindowsApps keeps working across updates.
function Resolve-StablePwshPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$AliasDir = (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps')
    )
    if ($Path -match '\\WindowsApps\\Microsoft\.PowerShell(Preview)?_[^\\]+\\pwsh\.exe$') {
        $alias = Join-Path $AliasDir ($(if ($Matches[1]) { 'pwsh-preview.exe' } else { 'pwsh.exe' }))
        if (Test-Path $alias) { return $alias }
    }
    $Path
}

function New-NasTaskXml {
    param(
        [Parameter(Mandatory)][string]$UserId,
        [Parameter(Mandatory)][string]$PwshPath,
        [Parameter(Mandatory)][string]$ScriptPath
    )
    $esc = { param($s) [Security.SecurityElement]::Escape($s) }
    $user = & $esc $UserId
    $arguments = & $esc ('--headless "{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{1}"' -f $PwshPath, $ScriptPath)
    $query = & $esc '<QueryList><Query Id="0" Path="Microsoft-Windows-NetworkProfile/Operational"><Select Path="Microsoft-Windows-NetworkProfile/Operational">*[System[EventID=10000]]</Select></Query></QueryList>'
    @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Map NAS SMB drives over the LAN at home and over Tailscale elsewhere.</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>$user</UserId>
      <Delay>PT10S</Delay>
    </LogonTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Delay>PT5S</Delay>
      <Subscription>$query</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$user</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>conhost.exe</Command>
      <Arguments>$arguments</Arguments>
    </Exec>
  </Actions>
</Task>
"@
}

Export-ModuleMember -Function Write-NasLog, ConvertTo-NormalizedMac, Get-UncHost, Test-TcpPort,
    Get-DefaultGatewayMac, Select-NasHost, Get-MountAction, Invoke-NasAutomount,
    Write-NasCredential, Test-NasCredential, Save-NasCredential, Get-DriveMapping, Get-NasName, Find-NasDrive, Resolve-StablePwshPath, New-NasTaskXml
