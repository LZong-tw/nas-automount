BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\src\NasAutomount.psm1') -Force

    $script:Lan = [pscustomobject]@{ name = 'lan'; address = '192.168.1.10'; requireGatewayMac = @('AA:BB:CC:DD:EE:FF') }
    $script:Ts = [pscustomobject]@{ name = 'tailscale'; address = '100.64.0.10' }
    $script:HomeMac = 'aa-bb-cc-dd-ee-ff'
}

Describe 'ConvertTo-NormalizedMac' {
    It 'treats colon, dash and case variants as equal' {
        ConvertTo-NormalizedMac 'AA:BB:CC:DD:EE:FF' | Should -Be 'aabbccddeeff'
        ConvertTo-NormalizedMac 'aa-bb-cc-dd-ee-ff' | Should -Be 'aabbccddeeff'
    }
}

Describe 'Get-UncHost' {
    It 'extracts the server part' {
        Get-UncHost '\\100.64.0.10\homes' | Should -Be '100.64.0.10'
        Get-UncHost '\\nas.example\a\b' | Should -Be 'nas.example'
    }
}

Describe 'Select-NasHost' {
    It 'uses the LAN address at home when it answers' {
        $r = Select-NasHost -Hosts $Lan, $Ts -GatewayMacs $HomeMac -TestPort { $true }
        $r.name | Should -Be 'lan'
    }

    It 'never probes the LAN address away from home' {
        $script:probed = @()
        $r = Select-NasHost -Hosts $Lan, $Ts -GatewayMacs '11-22-33-44-55-66' -TestPort {
            param($a) $script:probed += $a; $true
        }
        $r.name | Should -Be 'tailscale'
        $script:probed | Should -Not -Contain '192.168.1.10'
    }

    It 'never probes the LAN address when the gateway is unknown' {
        $script:probed = @()
        $r = Select-NasHost -Hosts $Lan, $Ts -GatewayMacs @() -TestPort {
            param($a) $script:probed += $a; $true
        }
        $r.name | Should -Be 'tailscale'
        $script:probed | Should -Not -Contain '192.168.1.10'
    }

    It 'falls back to Tailscale at home when the LAN address does not answer' {
        $r = Select-NasHost -Hosts $Lan, $Ts -GatewayMacs $HomeMac -TestPort { param($a) $a -ne '192.168.1.10' }
        $r.name | Should -Be 'tailscale'
    }

    It 'matches any of several gateways' {
        $r = Select-NasHost -Hosts $Lan, $Ts -GatewayMacs '11-22-33-44-55-66', $HomeMac -TestPort { $true }
        $r.name | Should -Be 'lan'
    }

    It 'returns nothing when no host answers' {
        Select-NasHost -Hosts $Lan, $Ts -GatewayMacs $HomeMac -TestPort { $false } | Should -BeNullOrEmpty
    }
}

Describe 'Get-MountAction' {
    It 'maps when nothing is mapped' {
        Get-MountAction -CurrentRemote $null -DesiredRemote '\\a\s' -CurrentReachable $false | Should -Be 'Map'
    }
    It 'leaves a correct mapping alone, ignoring case' {
        Get-MountAction -CurrentRemote '\\NAS\Homes' -DesiredRemote '\\nas\homes' -CurrentReachable $true | Should -Be 'None'
    }
    It 'only switches a working mapping if idle' {
        Get-MountAction -CurrentRemote '\\100.64.0.10\s' -DesiredRemote '\\192.168.1.10\s' -CurrentReachable $true | Should -Be 'SwitchIfIdle'
    }
    It 'replaces a dead mapping' {
        Get-MountAction -CurrentRemote '\\old.example\s' -DesiredRemote '\\100.64.0.10\s' -CurrentReachable $false | Should -Be 'Replace'
    }
    It 'does nothing without a target' {
        Get-MountAction -CurrentRemote '\\a\s' -DesiredRemote $null -CurrentReachable $false | Should -Be 'None'
    }
}

Describe 'Save-NasCredential' {
    BeforeAll {
        $script:Config = [pscustomobject]@{
            hosts = @($Lan, $Ts)
            drives = @([pscustomobject]@{ letter = 'Z'; share = 'homes' })
        }
        $script:Cred = [pscredential]::new('user', (ConvertTo-SecureString 'pw' -AsPlainText -Force))
    }
    BeforeEach {
        $script:written = @()
        $script:tested = @()
    }

    It 'saves nothing when the password is rejected' {
        {
            Save-NasCredential -Config $Config -Credential $Cred `
                -SelectHost { $Ts } `
                -TestCredential { throw 'The user name or password is incorrect.' } `
                -WriteCredential { param($t) $script:written += $t }
        } | Should -Throw '*password is incorrect*Nothing was saved*'
        $script:written | Should -BeNullOrEmpty
    }

    It 'saves nothing and skips the check when no host is reachable' {
        {
            Save-NasCredential -Config $Config -Credential $Cred `
                -SelectHost { $null } `
                -TestCredential { param($a) $script:tested += $a } `
                -WriteCredential { param($t) $script:written += $t }
        } | Should -Throw '*Nothing was saved*'
        $script:tested | Should -BeNullOrEmpty
        $script:written | Should -BeNullOrEmpty
    }

    It 'checks the selected host, then saves for every host' {
        $r = Save-NasCredential -Config $Config -Credential $Cred `
            -SelectHost { $Ts } `
            -TestCredential { param($a, $s) $script:tested += "\\$a\$s" } `
            -WriteCredential { param($t) $script:written += $t }
        $r.name | Should -Be 'tailscale'
        $script:tested | Should -Be @('\\100.64.0.10\homes')
        $script:written | Should -Be @('192.168.1.10', '100.64.0.10')
    }
}

Describe 'Get-NasName' {
    It 'returns every host address plus the aliases' {
        $config = '{"hosts":[{"address":"192.168.1.10"},{"address":"100.64.0.10"}],"aliases":["nas"]}' | ConvertFrom-Json
        Get-NasName -Config $config | Should -Be '192.168.1.10', '100.64.0.10', 'nas'
    }
    It 'works without aliases' {
        $config = '{"hosts":[{"address":"192.168.1.10"},{"address":"100.64.0.10"}]}' | ConvertFrom-Json
        Get-NasName -Config $config | Should -Be '192.168.1.10', '100.64.0.10'
    }
}

Describe 'Find-NasDrive' {
    BeforeAll {
        $script:names = 'nas', 'nas.example.com', '192.168.1.10', '100.64.0.10'
        function script:Map($local, $remote) { [pscustomobject]@{ LocalPath = $local; RemotePath = $remote } }
    }
    It 'keeps only mappings to the NAS, by any of its names' {
        $r = Find-NasDrive -NasName $names -Mapping @(
            (Map 'Z:' '\\nas.example.com\homes'),
            (Map 'M:' '\\192.168.1.10\music'),
            (Map 'X:' '\\otherpc\share'),
            (Map 'Q:' '\\100.64.0.10\video')
        )
        $r.letter | Should -Be 'M', 'Q', 'Z'
        ($r | Where-Object letter -eq 'Z').share | Should -Be 'homes'
    }
    It 'matches a short name against an FQDN case-insensitively' {
        (Find-NasDrive -NasName $names -Mapping @(Map 'P:' '\\NAS.local\photo')).share | Should -Be 'photo'
    }
    It 'does not match a server that only shares a domain suffix' {
        Find-NasDrive -NasName $names -Mapping @(Map 'P:' '\\other.example.com\photo') | Should -BeNullOrEmpty
    }
    It 'keeps subfolders and drops a trailing backslash' {
        (Find-NasDrive -NasName $names -Mapping @(Map 'P:' '\\nas\photo\2024\')).share | Should -Be 'photo\2024'
    }
    It 'takes the first entry for a letter seen twice' {
        $r = @(Find-NasDrive -NasName $names -Mapping @((Map 'z:' '\\nas\homes'), (Map 'Z' '\\nas\music')))
        $r.Count | Should -Be 1
        $r[0].letter | Should -Be 'Z'
        $r[0].share | Should -Be 'homes'
    }
    It 'skips mappings without a drive letter or share' {
        Find-NasDrive -NasName $names -Mapping @((Map '' '\\nas\homes'), (Map 'Y:' '\\nas'), (Map 'W:' $null)) |
            Should -BeNullOrEmpty
    }
}

Describe 'Resolve-StablePwshPath' {
    BeforeAll {
        $script:aliasDir = Join-Path $TestDrive 'WindowsApps'
        New-Item -ItemType Directory $aliasDir | Out-Null
        New-Item -ItemType File (Join-Path $aliasDir 'pwsh.exe') | Out-Null
        New-Item -ItemType File (Join-Path $aliasDir 'pwsh-preview.exe') | Out-Null
        $script:store = 'C:\Program Files\WindowsApps\Microsoft.PowerShell_7.7.1.0_x64__8wekyb3d8bbwe\pwsh.exe'
    }
    It 'swaps a versioned Store path for the alias' {
        Resolve-StablePwshPath $store -AliasDir $aliasDir | Should -Be (Join-Path $aliasDir 'pwsh.exe')
    }
    It 'uses the preview alias for Store preview builds' {
        Resolve-StablePwshPath 'C:\Program Files\WindowsApps\Microsoft.PowerShellPreview_7.8.0.0_x64__8wekyb3d8bbwe\pwsh.exe' -AliasDir $aliasDir |
            Should -Be (Join-Path $aliasDir 'pwsh-preview.exe')
    }
    It 'leaves an MSI install path alone' {
        Resolve-StablePwshPath 'C:\Program Files\PowerShell\7\pwsh.exe' -AliasDir $aliasDir | Should -Be 'C:\Program Files\PowerShell\7\pwsh.exe'
    }
    It 'keeps the Store path when the alias is missing' {
        Resolve-StablePwshPath $store -AliasDir (Join-Path $TestDrive 'none') | Should -Be $store
    }
}

Describe 'New-NasTaskXml' {
    BeforeAll {
        $script:xml = [xml](New-NasTaskXml -UserId 'PC\me&you' -PwshPath 'C:\Program Files\PowerShell\7\pwsh.exe' -ScriptPath 'C:\x y\Mount-NasDrives.ps1')
        $script:ns = @{ t = 'http://schemas.microsoft.com/windows/2004/02/mit/task' }
    }
    It 'is valid XML with the user escaped' {
        (Select-Xml -Xml $xml -XPath '//t:Principal/t:UserId' -Namespace $ns).Node.InnerText | Should -Be 'PC\me&you'
    }
    It 'runs hidden pwsh on the script with quoted paths' {
        (Select-Xml -Xml $xml -XPath '//t:Exec/t:Command' -Namespace $ns).Node.InnerText | Should -Be 'conhost.exe'
        $arguments = (Select-Xml -Xml $xml -XPath '//t:Exec/t:Arguments' -Namespace $ns).Node.InnerText
        $arguments | Should -BeLike '--headless "C:\Program Files\PowerShell\7\pwsh.exe"*'
        $arguments | Should -BeLike '*-File "C:\x y\Mount-NasDrives.ps1"'
    }
    It 'triggers at logon and on network connect' {
        Select-Xml -Xml $xml -XPath '//t:LogonTrigger' -Namespace $ns | Should -Not -BeNullOrEmpty
        (Select-Xml -Xml $xml -XPath '//t:EventTrigger/t:Subscription' -Namespace $ns).Node.InnerText | Should -BeLike '*EventID=10000*'
    }
}
