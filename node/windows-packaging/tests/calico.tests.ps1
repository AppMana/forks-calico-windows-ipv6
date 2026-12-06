# Pester tests for calico.psm1's CNI-config-generation helpers.
#
# Runs on Linux (pwsh) or Windows. Windows-specific cmdlets used inside
# calico.psm1 (Get-NetAdapter, Get-Service, Get-ComputerInfo) are NOT
# called by the functions under test as long as we mock
# Get-IsDSRSupported and Get-IsContainerdRunning.

BeforeAll {
    $modulePath = "$PSScriptRoot/../CalicoWindows/libs/calico/calico.psm1"
    Import-Module $modulePath -Force
    $script:moduleName = (Get-Item $modulePath).BaseName

    # Set the env vars Build-CNIConfigSubstitutions reads. Tests can override
    # individual ones with their own $env:VAR = ... assignments.
    $env:KUBECONFIG = "C:\CalicoWindows\calico-kube-config"
    $env:K8S_SERVICE_CIDR = "10.96.0.0/12"
    $env:DNS_NAME_SERVERS = "10.96.0.10"
    $env:CALICO_DATASTORE_TYPE = "kubernetes"
    $env:ETCD_ENDPOINTS = ""
    $env:ETCD_KEY_FILE = ""
    $env:ETCD_CERT_FILE = ""
    $env:ETCD_CA_CERT_FILE = ""
    $env:CNI_IPAM_TYPE = "calico-ipam"
    $env:CALICO_NETWORKING_BACKEND = "windows-bgp"
    $env:VXLAN_VNI = "4096"
    $env:VXLAN_MAC_PREFIX = "0E-2A"
    $env:CALICO_DSR_DISABLE = $null
    $env:CALICO_HNS_DELETION_LOG = Join-Path ([IO.Path]::GetTempPath()) ("calico-hns-deletions-" + [guid]::NewGuid().ToString('N') + ".log")
}

Describe 'Host endpoint replacement refusal' {
    It 'keeps calico-node-windows unready through the readiness pending paths' {
        Get-CalicoHostEndpointRefusalPath | Should -Be 'C:\var\lib\calico\host-endpoint-replacement-refused.json'
        Get-CalicoNodeReadinessPendingPaths | Should -Contain (Get-CalicoHostEndpointRefusalPath)
    }
    It 'rejects readiness while a refusal is recorded' {
        $marker = Join-Path $TestDrive 'bridge-epoch.flag'
        $refusal = Join-Path $TestDrive 'host-endpoint-replacement-refused.json'
        [IO.File]::WriteAllText($marker, '{"NetworkID":"completed-network"}')
        $state = @{
            Networks = @([pscustomobject]@{Name='Calico'; Type='L2Bridge'; Id='completed-network'; ManagementIP='192.0.2.20'})
            Addresses = @([pscustomobject]@{IPAddress='192.0.2.20'; InterfaceIndex=9; AddressState='Preferred'})
            BootTime = (Get-Date).AddHours(-1); MarkerPath = $marker; PendingPaths = @($refusal)
            RoutingRunning = $true; IPv6 = $false; StartupCompleted = $true
        }
        Test-CalicoBGPNodeReadyState @state | Should -BeTrue
        [IO.File]::WriteAllText($refusal, '{"endpoint":"Calico_ep"}')
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
    }
    It 'changes the report trigger when a refusal is recorded or cleared' {
        $env:CALICO_HOST_ENDPOINT_REFUSAL = Join-Path $TestDrive 'refused.json'
        try {
            $before = Get-CalicoHnsReportTrigger
            [IO.File]::WriteAllText($env:CALICO_HOST_ENDPOINT_REFUSAL, '{"endpoint":"Calico_ep"}')
            $recorded = Get-CalicoHnsReportTrigger
            $recorded | Should -Not -Be $before
            Remove-Item $env:CALICO_HOST_ENDPOINT_REFUSAL
            Get-CalicoHnsReportTrigger | Should -Be $before
        } finally {
            Remove-Item Env:\CALICO_HOST_ENDPOINT_REFUSAL
        }
    }
}

Describe 'Completed BGP node readiness' {
    BeforeEach {
        $marker = Join-Path $TestDrive 'bridge-epoch.flag'
        $pending = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '-route-pending.json')
        [IO.File]::WriteAllText($marker, '{"NetworkID":"completed-network"}')
        $state = @{
            Networks = @([pscustomobject]@{Name='Calico'; Type='L2Bridge'; Id='completed-network'; ManagementIP='192.0.2.20'; ManagementIPv6='fd00:10::20'})
            Addresses = @([pscustomobject]@{IPAddress='192.0.2.20'; InterfaceIndex=9; AddressState='Preferred'}, [pscustomobject]@{IPAddress='fd00:10::20'; InterfaceIndex=9; AddressState='Preferred'})
            BootTime = (Get-Date).AddHours(-1)
            MarkerPath = $marker
            PendingPaths = @($pending)
            RoutingRunning = $true
            IPv6 = $true
            StartupCompleted = $true
        }
    }
    It 'accepts a completed current-boot bridge with management addresses and RRAS' {
        Test-CalicoBGPNodeReadyState @state | Should -BeTrue
    }
    It 'rejects a healthy prior-process bridge until this node process completes initialization' {
        $state.StartupCompleted = $false
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
        $state.StartupCompleted = $true
        Test-CalicoBGPNodeReadyState @state | Should -BeTrue
    }
    It 'rejects bootstrap-only state even if Felix is healthy' {
        $state.Networks[0].Name = 'External'
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
    }
    It 'rejects incomplete startup, then accepts its completion without repair' {
        Remove-Item $marker
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
        [IO.File]::WriteAllText($marker, '{"NetworkID":"completed-network"}')
        Test-CalicoBGPNodeReadyState @state | Should -BeTrue
    }
    It 'rejects a marker from an earlier boot or a different network' {
        $state.BootTime = (Get-Date).AddHours(1)
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
        $state.BootTime = (Get-Date).AddHours(-1)
        $state.Networks[0].Id = 'replacement-network'
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
    }
    It 'rejects outstanding route restoration and does not delete its checkpoint' {
        [IO.File]::WriteAllText($pending, 'pending')
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
        [IO.File]::ReadAllText($pending) | Should -Be 'pending'
    }
    It 'rejects missing or tentative management addresses during a rebind' {
        $state.Addresses = @($state.Addresses[1])
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
        $state.Addresses = @([pscustomobject]@{IPAddress='192.0.2.20'; InterfaceIndex=9; AddressState='Tentative'})
        $state.IPv6 = $false
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
    }
    It 'requires IPv6 on the same management interface only for dual stack' {
        $state.Addresses[1].InterfaceIndex = 10
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
        $state.IPv6 = $false
        Test-CalicoBGPNodeReadyState @state | Should -BeTrue
    }
    It 'rejects stopped routing or corrupt completion evidence' {
        $state.RoutingRunning = $false
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
        $state.RoutingRunning = $true
        [IO.File]::WriteAllText($marker, 'partial json')
        Test-CalicoBGPNodeReadyState @state | Should -BeFalse
    }
}

Describe 'Node process startup readiness lifecycle' {
    BeforeEach { $readyPath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json') }
    It 'publishes readiness only after initialization returns true' {
        Set-CalicoNodeStartupReady -Ready $true -Path $readyPath
        $initialize = {
            if (Test-CalicoNodeStartupReady -Path $readyPath) { throw 'prior readiness leaked into initialization' }
            return $true
        }.GetNewClosure()
        Invoke-CalicoNodeInitialization -ReadinessPath $readyPath -Initialize $initialize | Should -BeTrue
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeTrue
    }
    It 'withdraws prior readiness for failed initialization and accepts a successful retry' {
        Set-CalicoNodeStartupReady -Ready $true -Path $readyPath
        Invoke-CalicoNodeInitialization -ReadinessPath $readyPath -Initialize { return $false } | Should -BeFalse
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeFalse
        Invoke-CalicoNodeInitialization -ReadinessPath $readyPath -Initialize { return $true } | Should -BeTrue
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeTrue
    }
    It 'does not publish on exceptions or diagnostic stdout plus false' {
        Set-CalicoNodeStartupReady -Ready $true -Path $readyPath
        { Invoke-CalicoNodeInitialization -ReadinessPath $readyPath -Initialize { throw 'restoration failed' } } | Should -Throw '*restoration failed*'
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeFalse
        Invoke-CalicoNodeInitialization -ReadinessPath $readyPath -Initialize { 'diagnostic'; $false } | Should -BeFalse
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeFalse
    }
    It 'rejects stale process identity, corrupt markers and another container path' {
        Set-CalicoNodeStartupReady -Ready $true -Path $readyPath
        Test-CalicoNodeStartupReady -Path ($readyPath + '.other-container') | Should -BeFalse
        $record = Get-Content $readyPath -Raw | ConvertFrom-Json
        $record.StartTimeTicks = '1'
        $record | ConvertTo-Json | Set-Content $readyPath
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeFalse
        [IO.File]::WriteAllText($readyPath, 'incomplete json')
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeFalse
    }
    It 'withdraws readiness explicitly without deleting bridge recovery evidence' {
        $bridgeRecord = $readyPath + '.bridge'
        [IO.File]::WriteAllText($bridgeRecord, 'preserved bridge recovery evidence')
        Set-CalicoNodeStartupReady -Ready $true -Path $readyPath
        Set-CalicoNodeStartupReady -Ready $false -Path $readyPath
        Test-Path $readyPath | Should -BeFalse
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeFalse
        [IO.File]::ReadAllText($bridgeRecord) | Should -Be 'preserved bridge recovery evidence'
    }
    It 'rejects the record after its owning PowerShell process exits' {
        $child = Join-Path $TestDrive 'ready-child.ps1'
        $modulePath = (Get-Module $script:moduleName).Path.Replace("'", "''")
        $body = "Import-Module '$modulePath' -Force; Set-CalicoNodeStartupReady -Ready `$true -Path '" + $readyPath.Replace("'", "''") + "'"
        [IO.File]::WriteAllText($child, $body)
        $shell = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        & $shell -NoProfile -File $child | Out-Null
        $LASTEXITCODE | Should -Be 0
        Test-Path $readyPath | Should -BeTrue
        Test-CalicoNodeStartupReady -Path $readyPath | Should -BeFalse
    }
    It 'does not claim success when publishing readiness fails' {
        $missingParent = Join-Path $TestDrive 'does-not-exist/ready.json'
        { Invoke-CalicoNodeInitialization -ReadinessPath $missingParent -Initialize { return $true } } | Should -Throw
        Test-CalicoNodeStartupReady -Path $missingParent | Should -BeFalse
    }
}

Describe 'Required route helper import' {
    It 'terminates the actual startup entrypoint when the packaged helper is missing' {
        $source = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $tokens=$null; $parseErrors=$null
        $ast=[System.Management.Automation.Language.Parser]::ParseInput($source,[ref]$tokens,[ref]$parseErrors)
        $statements=@($ast.EndBlock.Statements | Where-Object { $_.Extent.Text.Contains('management_routes.ps1') })
        $statements.Count | Should -Be 1
        $entrypoint=Join-Path $TestDrive 'missing-helper.ps1'
        $body="Set-Location '"+$TestDrive.Replace("'","''")+"'`n"+$statements[0].Extent.Text+"`nWrite-Output 'UNSAFE_STARTUP_CONTINUED'"
        [IO.File]::WriteAllText($entrypoint,$body)
        $shell=[Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $ErrorActionPreference='Continue'
        $output=& $shell -NoProfile -File $entrypoint 2>&1
        $code=$LASTEXITCODE
        ($output | Out-String) | Should -Not -Match 'UNSAFE_STARTUP_CONTINUED'
        $code | Should -Not -Be 0
    }
}

Describe 'CNI package installation' {
    BeforeAll {
        $source = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$parseErrors)
        $script:cniInstallBlock = $ast.Find({param($n)
            $n -is [System.Management.Automation.Language.IfStatementAst] -and
            $n.Extent.Text.StartsWith('if ((Test-Path $cniSrc) -and ($cniSrc -ne $cniDst))')
        }, $true)
    }
    BeforeEach {
        $cniInstallBlock | Should -Not -BeNullOrEmpty
        $cniSrc = Join-Path $TestDrive 'source'
        $cniDst = Join-Path $TestDrive 'installed'
        $null = New-Item -ItemType Directory $cniSrc,$cniDst -Force
        foreach ($name in @('calico.exe','calico-ipam.exe')) {
            [IO.File]::WriteAllText((Join-Path $cniSrc $name), 'new binary')
            [IO.File]::WriteAllText((Join-Path $cniDst $name), 'old binary')
        }
    }
    It 'fails startup instead of claiming success after a failed CNI copy' {
        # Model the non-terminating Copy-Item sharing violation observed in
        # the real HostProcess rollout. Honor the caller's ErrorAction.
        Mock Copy-Item { Write-Error 'The file is being used by another process' }
        $ErrorActionPreference = 'Continue'
        { Invoke-Expression $cniInstallBlock.Extent.Text } | Should -Throw
        [IO.File]::ReadAllText((Join-Path $cniDst 'calico.exe')) | Should -Be 'old binary'
    }
    It 'stops the actual PowerShell script entrypoint after a locked copy' -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        $entrypoint = Join-Path $TestDrive 'cni-entrypoint.ps1'
        $body = "`$cniSrc='" + $cniSrc.Replace("'", "''") + "';`$cniDst='" + $cniDst.Replace("'", "''") + "';`n" + $cniInstallBlock.Extent.Text + "`nWrite-Output 'UNSAFE_STARTUP_CONTINUED'"
        [IO.File]::WriteAllText($entrypoint, $body)
        $handle = [IO.File]::Open((Join-Path $cniDst 'calico.exe'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $ErrorActionPreference = 'Continue'
            $output = & powershell.exe -NoProfile -Command "& '$($entrypoint.Replace("'", "''"))'" 2>&1
            $code = $LASTEXITCODE
            ($output | Out-String) | Should -Not -Match 'Installed CNI binaries|UNSAFE_STARTUP_CONTINUED'
            $code | Should -Not -Be 0
        } finally { $handle.Dispose() }
    }
    It 'installs both binaries on an ordinary successful upgrade' {
        $output = & { Invoke-Expression $cniInstallBlock.Extent.Text } 6>&1
        ($output | Out-String) | Should -Match 'Installed CNI binaries'
        foreach ($name in @('calico.exe','calico-ipam.exe')) {
            [IO.File]::ReadAllText((Join-Path $cniDst $name)) | Should -Be 'new binary'
        }
    }
    It 'fails safely with a real Windows sharing lock and succeeds after release' -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        $handle = [IO.File]::Open((Join-Path $cniDst 'calico.exe'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $ErrorActionPreference = 'Continue'
            { Invoke-Expression $cniInstallBlock.Extent.Text } | Should -Throw
            foreach ($name in @('calico.exe','calico-ipam.exe')) {
                [IO.File]::ReadAllText((Join-Path $cniDst $name)) | Should -Be 'old binary'
            }
        } finally { $handle.Dispose() }
        Invoke-Expression $cniInstallBlock.Extent.Text
        foreach ($name in @('calico.exe','calico-ipam.exe')) {
            [IO.File]::ReadAllText((Join-Path $cniDst $name)) | Should -Be 'new binary'
        }
    }

    It 'skips identical binaries without touching them' {
        foreach ($name in @('calico.exe','calico-ipam.exe')) {
            [IO.File]::WriteAllText((Join-Path $cniDst $name), 'new binary')
        }
        # Any copy or replace would fail; identical content must not need one.
        Mock Copy-Item { Write-Error 'The process cannot access the file because it is being used by another process' }
        $ErrorActionPreference = 'Continue'
        $output = & { Invoke-Expression $cniInstallBlock.Extent.Text } 6>&1
        ($output | Out-String) | Should -Match 'already current'
        Get-ChildItem $cniDst | Where-Object Name -notin @('calico.exe','calico-ipam.exe') | Should -BeNullOrEmpty
    }
    It 'removes renamed-aside binaries that nothing is running' {
        $aside = Join-Path $cniDst ('calico.exe.old-' + [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($aside, 'older binary')
        Invoke-Expression $cniInstallBlock.Extent.Text
        Test-Path $aside | Should -BeFalse
    }
    It 'skips an identical binary while a running CNI process holds it' -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        $image = Join-Path $env:SystemRoot 'System32\PING.EXE'
        foreach ($dir in @($cniSrc, $cniDst)) {
            Copy-Item $image (Join-Path $dir 'calico.exe') -Force
            [IO.File]::WriteAllText((Join-Path $dir 'calico-ipam.exe'), 'ipam binary')
        }
        $running = Start-Process -FilePath (Join-Path $cniDst 'calico.exe') -ArgumentList '-n','60','127.0.0.1' -WindowStyle Hidden -PassThru
        try {
            Start-Sleep -Milliseconds 500
            $running.HasExited | Should -BeFalse
            $output = & { Invoke-Expression $cniInstallBlock.Extent.Text } 6>&1
            ($output | Out-String) | Should -Match 'already current'
            $running.HasExited | Should -BeFalse
        } finally { $running | Stop-Process -Force -ErrorAction SilentlyContinue; $running.WaitForExit() }
    }
    It 'replaces a changed binary while a running CNI process holds the old one' -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        Copy-Item (Join-Path $env:SystemRoot 'System32\PING.EXE') (Join-Path $cniDst 'calico.exe') -Force
        $running = Start-Process -FilePath (Join-Path $cniDst 'calico.exe') -ArgumentList '-n','60','127.0.0.1' -WindowStyle Hidden -PassThru
        try {
            Start-Sleep -Milliseconds 500
            $running.HasExited | Should -BeFalse
            $output = & { Invoke-Expression $cniInstallBlock.Extent.Text } 6>&1
            ($output | Out-String) | Should -Match 'Installed CNI binaries'
            foreach ($name in @('calico.exe','calico-ipam.exe')) {
                [IO.File]::ReadAllText((Join-Path $cniDst $name)) | Should -Be 'new binary'
            }
            $running.HasExited | Should -BeFalse
            @(Get-ChildItem $cniDst -Filter 'calico.exe.old-*').Count | Should -Be 1
        } finally { $running | Stop-Process -Force -ErrorAction SilentlyContinue; $running.WaitForExit() }
        # The next start removes the aside copy once its process has exited.
        Invoke-Expression $cniInstallBlock.Extent.Text
        Get-ChildItem $cniDst -Filter '*.old-*' | Should -BeNullOrEmpty
    }
}

Describe 'HNS hook package installation' {
    It 'does not claim a locked DLL was installed' -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        $source = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$parseErrors)
        $block = $ast.Find({param($n)
            $n -is [System.Management.Automation.Language.IfStatementAst] -and
            $n.Extent.Text.StartsWith('if ((Test-Path $dllSrc) -and (Test-Path $injSrc))')
        }, $true)
        $block | Should -Not -BeNullOrEmpty
        $dllSrc = Join-Path $TestDrive 'source.dll'
        $injSrc = Join-Path $TestDrive 'source.exe'
        $hookDstDir = Join-Path $TestDrive 'installed'
        $null = New-Item -ItemType Directory $hookDstDir -Force
        $_hookPaths = @{DllPath=(Join-Path $hookDstDir 'hook.dll'); InjectorPath=(Join-Path $hookDstDir 'injector.exe'); InstallDir=$hookDstDir}
        [IO.File]::WriteAllText($dllSrc, 'new DLL bytes')
        [IO.File]::WriteAllText($injSrc, 'new injector bytes')
        [IO.File]::WriteAllText($_hookPaths.DllPath, 'old DLL bytes')
        [IO.File]::WriteAllText($_hookPaths.InjectorPath, 'old injector bytes')
        $handle = [IO.File]::Open($_hookPaths.DllPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $ErrorActionPreference = 'Continue'
            $output = & { Invoke-Expression $block.Extent.Text } 6>&1 2>$null
            ($output | Out-String) | Should -Not -Match 'Installed hns-ipv6 hook artifacts'
            [IO.File]::ReadAllText($_hookPaths.DllPath) | Should -Be 'old DLL bytes'
            [IO.File]::ReadAllText($_hookPaths.InjectorPath) | Should -Be 'old injector bytes'
            $staged = @(Get-ChildItem (Join-Path $hookDstDir 'pending') -Recurse -File)
            $staged.Count | Should -Be 2
            [IO.File]::ReadAllText(($staged | Where-Object Name -eq 'hns-ipv6-hook.dll').FullName) | Should -Be 'new DLL bytes'
            [IO.File]::ReadAllText(($staged | Where-Object Name -eq 'hns-ipv6-injector.exe').FullName) | Should -Be 'new injector bytes'
        } finally { $handle.Dispose() }
        # Model the next normal startup after the old DLL mapping is gone.
        $output = & { Invoke-Expression $block.Extent.Text } 6>&1
        ($output | Out-String) | Should -Match 'Installed hns-ipv6 hook artifacts'
        [IO.File]::ReadAllText($_hookPaths.DllPath) | Should -Be 'new DLL bytes'
        [IO.File]::ReadAllText($_hookPaths.InjectorPath) | Should -Be 'new injector bytes'
        # A loaded, byte-identical DLL needs no write and no pending restart.
        $handle = [IO.File]::Open($_hookPaths.DllPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $result = Install-CalicoHnsHookArtifacts -DllSource $dllSrc -InjectorSource $injSrc -Paths $_hookPaths
            $result.Status | Should -Be 'Installed'
        } finally { $handle.Dispose() }
    }

    It 'verifies a fresh install and rejects missing input before modifying it' {
        $dll = Join-Path $TestDrive 'input.dll'
        $injector = Join-Path $TestDrive 'input.exe'
        $directory = Join-Path $TestDrive 'destination'
        $paths = @{InstallDir=$directory; DllPath=(Join-Path $directory 'hook.dll'); InjectorPath=(Join-Path $directory 'injector.exe')}
        [IO.File]::WriteAllText($dll, 'DLL bytes')
        [IO.File]::WriteAllText($injector, 'injector bytes')
        $result = Install-CalicoHnsHookArtifacts -DllSource $dll -InjectorSource $injector -Paths $paths
        $result.Status | Should -Be 'Installed'
        (Get-FileHash $paths.DllPath).Hash | Should -Be $result.DllSHA256
        (Get-FileHash $paths.InjectorPath).Hash | Should -Be $result.InjectorSHA256
        { Install-CalicoHnsHookArtifacts -DllSource $dll -InjectorSource (Join-Path $TestDrive 'absent.exe') -Paths $paths } | Should -Throw
        [IO.File]::ReadAllText($paths.DllPath) | Should -Be 'DLL bytes'
    }

    It 'does not label access denied as a pending sharing-lock update' {
        $dll = Join-Path $TestDrive 'denied.dll'
        $injector = Join-Path $TestDrive 'denied.exe'
        [IO.File]::WriteAllText($dll, 'DLL bytes')
        [IO.File]::WriteAllText($injector, 'injector bytes')
        $paths = @{InstallDir=$TestDrive; DllPath=(Join-Path $TestDrive 'hook.dll'); InjectorPath=(Join-Path $TestDrive 'injector.exe')}
        Mock Copy-Item -ModuleName calico { throw [IO.IOException]::new('access denied', -2147024891) }
        { Install-CalicoHnsHookArtifacts -DllSource $dll -InjectorSource $injector -Paths $paths } | Should -Throw '*access denied*'
        Test-Path (Join-Path $TestDrive 'pending') | Should -BeFalse
    }
}

Describe 'Overlay bootstrap preserves administrator management routes' {
    BeforeAll {
        $text = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $text += "`n" + (Get-Content "$PSScriptRoot/../../../libcalico-go/lib/winutils/management_routes.ps1" -Raw)
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'node-service parse failed' }
        $functions = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Initialize-OverlayBootstrapNetwork'
        }, $true))
        if ($functions.Count -ne 1) { throw 'expected production overlay bootstrap function' }
        foreach ($helper in @('Get-ManagementRouteSnapshot', 'Restore-ManagementRoutes', 'Begin-ManagementRouteTransition', 'Complete-ManagementRouteTransition', 'Initialize-L2BridgeBootstrapNetwork')) {
            $definition = $ast.Find({ param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $helper
            }, $true)
            if ($definition) { Invoke-Expression $definition.Extent.Text }
        }
        Invoke-Expression $functions[0].Extent.Text
        function Get-HnsNetwork { $script:networks }
        function Get-HnsEndpoint { $script:routeEndpoints }
        function Get-ManagementRouteCheckpointPath { $script:checkpoint }
        function New-NetFirewallRule { }
        function Resolve-CurrentDesiredManagementPair { @{V4=@{Address='192.0.2.20'};V6=@{Address=$null}} }
        function Test-CalicoHnsNetworkNeedsStartupRecreate { $false }
        function Inject-HnsMgmtIpHook { }
        function Get-VMSwitch { }
        function Get-NetIPAddress {
            [pscustomobject]@{IPAddress=$script:managementIP;InterfaceIndex=$script:managementIndex;AddressFamily='IPv4'}
            $script:extraAddresses
        }
        function Get-NetRoute {
            param($InterfaceIndex, $PolicyStore)
            $script:routes | Where-Object { !$InterfaceIndex -or $_.InterfaceIndex -eq $InterfaceIndex }
        }
        function New-NetRoute {
            param($DestinationPrefix, $NextHop, $InterfaceIndex, $RouteMetric, $PolicyStore)
            $script:routeWrites++
            if ($script:suppressRouteWrite) { return }
            $script:routes += [pscustomobject]@{
                DestinationPrefix=$DestinationPrefix; NextHop=$NextHop;
                InterfaceIndex=$InterfaceIndex; RouteMetric=$RouteMetric; Protocol='NetMgmt'
            }
        }
        function New-HNSNetwork {
            param($Type)
            # Model the documented HNS vSwitch transition and the observed lab
            # failure: the IP migrates to vEthernet but static routes do not.
            $script:managementIndex = 6
            $script:routes = @()
            $script:networks = @([pscustomobject]@{Name='External';Type=$Type})
            if ($script:interruptCreation) { throw 'simulated interruption after HNS transition' }
            return @{Success=$true}
        }
        function Wait-ForManagementIP {
            if ($script:waitFailure) { throw 'simulated interruption while waiting for management address' }
            '192.0.2.20'
        }
    }
    BeforeEach {
        $script:managementIP = '192.0.2.20'
        $script:checkpoint = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        $script:interruptCreation = $false
        $script:waitFailure = $false
        $script:suppressRouteWrite = $false
        $script:extraAddresses = @()
        $script:routeEndpoints = @()
        $script:routeWrites = 0
        $script:managementIndex = 4
        $script:networks = @()
        $script:routes = @([pscustomobject]@{
            DestinationPrefix='198.51.100.0/24';NextHop='192.0.2.10';
            InterfaceIndex=4;RouteMetric=42;Protocol='NetMgmt'
        })
    }
    It 'does not rewrite an intact administrator route' {
        $saved = @(Get-ManagementRouteSnapshot)
        Restore-ManagementRoutes $saved
        $script:routeWrites | Should -Be 0
        $script:routes.Count | Should -Be 1
    }
    It 'preserves an automatic host route alongside saved administrator intent (<Address>, missing=<Missing>)' -TestCases @(
        @{Address='192.0.2.20';Prefix='192.0.2.20/32';OnLink='0.0.0.0';Missing=$false},
        @{Address='192.0.2.20';Prefix='192.0.2.20/32';OnLink='0.0.0.0';Missing=$true},
        @{Address='2001:db8::20';Prefix='2001:db8::20/128';OnLink='::';Missing=$false},
        @{Address='2001:db8::20';Prefix='2001:db8::20/128';OnLink='::';Missing=$true}
    ) {
        param($Address,$Prefix,$OnLink,$Missing)
        $script:managementIP = $Address
        $script:routes[0].DestinationPrefix = $Prefix
        if ($OnLink -eq '::') { $script:routes[0].NextHop = '2001:db8::1' }
        $saved = @(Get-ManagementRouteSnapshot)
        if ($Missing) { $script:routes = @() }
        $automatic = [pscustomobject]@{DestinationPrefix=$Prefix;NextHop=$OnLink;InterfaceIndex=4;RouteMetric=256;Protocol='Local'}
        $script:routes += $automatic
        Restore-ManagementRoutes $saved
        $script:routeWrites | Should -Be ([int]$Missing)
        $script:routes.Count | Should -Be 2
        @($script:routes | Where-Object Protocol -eq Local).Count | Should -Be 1
        $automatic.NextHop | Should -Be $OnLink
        $automatic.RouteMetric | Should -Be 256
    }
    It 'rejects an unreadable checkpoint before changing HNS or losing current routes' {
        Set-Content $script:checkpoint -Value 'not-json'
        { Initialize-OverlayBootstrapNetwork } | Should -Throw
        $script:managementIndex | Should -Be 4
        $script:routes.Count | Should -Be 1
        $script:routeWrites | Should -Be 0
    }
    It 'preserves administrator routes through the initial L2Bridge bootstrap too' {
        Initialize-L2BridgeBootstrapNetwork | Should -Be '192.0.2.20'
        $script:routes.Count | Should -Be 1
        $script:routes[0].DestinationPrefix | Should -Be '198.51.100.0/24'
        $script:routes[0].NextHop | Should -Be '192.0.2.10'
        $script:routes[0].InterfaceIndex | Should -Be 6
        $script:routes[0].RouteMetric | Should -Be 42
    }
    It 'recovers the L2Bridge route checkpoint when bootstrap resumes after HNS creation' {
        $script:waitFailure = $true
        { Initialize-L2BridgeBootstrapNetwork } | Should -Throw '*simulated interruption*'
        $script:routes.Count | Should -Be 0
        Test-Path $script:checkpoint | Should -BeTrue
        $script:waitFailure = $false
        Initialize-L2BridgeBootstrapNetwork | Should -Be '192.0.2.20'
        $script:routes.Count | Should -Be 1
        $script:routes[0].InterfaceIndex | Should -Be 6
        Test-Path $script:checkpoint | Should -BeFalse
    }
    It 'rejects a conflicting route without overwriting it' {
        $saved = @(Get-ManagementRouteSnapshot)
        $script:routes[0].NextHop = '192.0.2.30'
        { Restore-ManagementRoutes $saved } | Should -Throw '*conflicting management route*'
        $script:routeWrites | Should -Be 0
        $script:routes[0].NextHop | Should -Be '192.0.2.30'
    }
    It 'does not transfer a route to an ambiguous address owner' {
        $saved = @(Get-ManagementRouteSnapshot)
        $script:extraAddresses = @([pscustomobject]@{IPAddress='192.0.2.20';InterfaceIndex=9})
        { Restore-ManagementRoutes $saved } | Should -Throw '*uniquely resolve*'
        $script:routeWrites | Should -Be 0
    }
    It 'does not adopt dynamically learned routes' {
        $script:routes[0].Protocol = 'Bgp'
        @(Get-ManagementRouteSnapshot).Count | Should -Be 0
    }
    It 'does not adopt the HNS host endpoint default route as management intent' {
        $script:extraAddresses = @([pscustomobject]@{IPAddress='10.244.163.2';InterfaceIndex=8})
        $script:routeEndpoints = @([pscustomobject]@{IPAddress='10.244.163.2';Name='Calico_ep'})
        $script:routes += [pscustomobject]@{DestinationPrefix='0.0.0.0/0';NextHop='10.244.163.1';InterfaceIndex=8;RouteMetric=256;Protocol='NetMgmt'}
        $saved = @(Get-ManagementRouteSnapshot)
        $saved.Count | Should -Be 1
        $saved[0].Addresses | Should -Contain '192.0.2.20'
    }
    It 'does not block management recovery on a previously checkpointed HNS endpoint' {
        $saved = @(Get-ManagementRouteSnapshot)
        $saved += [pscustomobject]@{Addresses=@('10.244.163.2');DestinationPrefix='0.0.0.0/0';NextHop='10.244.163.1';RouteMetric=256}
        $script:routeEndpoints = @([pscustomobject]@{IPAddress='10.244.163.2';Name='Calico_ep'})
        # The endpoint still belongs to HNS but its address is not available
        # during post-reboot reconciliation. It must not become our route.
        Restore-ManagementRoutes $saved
        $script:routeWrites | Should -Be 0
    }
    It 'recovers saved route intent after interruption instead of snapshotting the damaged table' {
        $script:interruptCreation = $true
        { Initialize-OverlayBootstrapNetwork } | Should -Throw '*simulated interruption*'
        $script:routes.Count | Should -Be 0
        Test-Path $script:checkpoint | Should -BeTrue
        $script:interruptCreation = $false
        Initialize-OverlayBootstrapNetwork | Should -Be '192.0.2.20'
        $script:routes.Count | Should -Be 1
        $script:routes[0].InterfaceIndex | Should -Be 6
        $script:routes[0].RouteMetric | Should -Be 42
        Test-Path $script:checkpoint | Should -BeFalse
    }
    It 'retains the checkpoint when a route write does not restore the observed state' {
        $script:suppressRouteWrite = $true
        { Initialize-OverlayBootstrapNetwork } | Should -Throw '*restoration not verified*'
        Test-Path $script:checkpoint | Should -BeTrue
        $script:suppressRouteWrite = $false
        Initialize-OverlayBootstrapNetwork | Should -Be '192.0.2.20'
        Test-Path $script:checkpoint | Should -BeFalse
    }
    It 'retains a pre-existing route on the interface that now owns its management address' {
        $script:managementIndex = 4
        $script:networks = @()
        $script:routes = @([pscustomobject]@{
            DestinationPrefix='198.51.100.0/24';NextHop='192.0.2.10';
            InterfaceIndex=4;RouteMetric=42;Protocol='NetMgmt'
        })
        Initialize-OverlayBootstrapNetwork | Should -Be '192.0.2.20'
        $script:routes.Count | Should -Be 1
        $script:routes[0].DestinationPrefix | Should -Be '198.51.100.0/24'
        $script:routes[0].NextHop | Should -Be '192.0.2.10'
        $script:routes[0].InterfaceIndex | Should -Be 6
        $script:routes[0].RouteMetric | Should -Be 42
    }
}

Describe 'Reboot cleanup preserves sandbox endpoints' {
    BeforeAll {
        $text = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'node-service parse failed' }
        $blocks = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.IfStatementAst] -and
            $n.Extent.Text -match '^if \(\$prevLastBootTime -NE \$lastBootTime\)'
        }, $true))
        if ($blocks.Count -ne 1) { throw 'expected exact production reboot block' }
        $script:rebootBlock = $blocks[0].Extent.Text
        function Get-HNSNetwork { return $script:networks }
        function Remove-HNSNetwork {
            param([Parameter(ValueFromPipeline=$true)]$Network)
            process {
                $script:deleted++
                $script:networks = @($script:networks | Where-Object Id -ne $Network.Id)
                $script:endpoints = @($script:endpoints | Where-Object VirtualNetwork -ne $Network.Id)
            }
        }
        function Get-NetIPAddress { param($AddressFamily) [pscustomobject]@{ IPAddress = '192.0.2.20' } }
        function Start-Sleep { param($Seconds, $s) }
    }
    BeforeEach {
        $script:networks = @([pscustomobject]@{ Id='existing-network'; Name='Calico'; Type='L2Bridge' })
        $script:endpoints = @([pscustomobject]@{ Id='existing-pod-endpoint'; VirtualNetwork='existing-network' })
        $script:deleted = 0
    }
    It 'keeps a healthy L2Bridge and its endpoints across a changed boot' {
        $prevLastBootTime = 'old'; $lastBootTime = 'new'; $l2bridgeBackend = $true; $timeout = 5
        Invoke-Expression $script:rebootBlock
        $script:deleted | Should -Be 0
        $script:networks[0].Id | Should -Be 'existing-network'
        $script:endpoints[0].Id | Should -Be 'existing-pod-endpoint'
        $script:endpoints[0].VirtualNetwork | Should -Be $script:networks[0].Id
    }
    It 'keeps a healthy Overlay and its endpoint across a changed boot' {
        $script:networks[0].Type = 'Overlay'
        $script:networks += [pscustomobject]@{ Id='external-network'; Name='External'; Type='Overlay' }
        $prevLastBootTime = 'old'; $lastBootTime = 'new'; $l2bridgeBackend = $false; $timeout = 5
        Invoke-Expression $script:rebootBlock
        $script:deleted | Should -Be 0
        $script:networks[0].Id | Should -Be 'existing-network'
        $script:endpoints[0].Id | Should -Be 'existing-pod-endpoint'
        $script:endpoints[0].VirtualNetwork | Should -Be $script:networks[0].Id
        $script:networks.Count | Should -Be 2
    }
    It 'does not clean networks when the boot is unchanged' {
        $prevLastBootTime = 'same'; $lastBootTime = 'same'; $l2bridgeBackend = $true; $timeout = 5
        Invoke-Expression $script:rebootBlock
        $script:deleted | Should -Be 0
    }
}

Describe 'Broken bridge cleanup requires successful switch observation' {
    BeforeAll {
        $text = Get-Content "$PSScriptRoot/../CalicoWindows/libs/calico/calico.psm1" -Raw
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'calico module parse failed' }
        foreach ($name in @('Test-IsBrokenCalicoVMSwitch', 'Remove-CalicoHnsNetworkSafely', 'Remove-BrokenCalicoHnsNetwork', 'Get-CalicoHnsDeletionLogPath', 'Write-CalicoHnsNetworkDeletionRecord')) {
            $functions = @($ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name
            }, $true))
            if ($functions.Count -ne 1) { throw "expected production function $name" }
            Invoke-Expression $functions[0].Extent.Text
        }
        function Get-CalicoHcnNetworkEndpoints { param($NetworkId) @() }
        function Get-HnsNetwork {
            [CmdletBinding()]param()
            [pscustomobject]@{Id='existing-network';Name='Calico';Type='L2Bridge'}
        }
        function Get-VMSwitch {
            [CmdletBinding()]param($Name)
            if ($script:observation -eq 'missing-cmdlet') {
                throw [System.Management.Automation.CommandNotFoundException]::new('Get-VMSwitch unavailable')
            }
            if ($script:observation -eq 'query-error') { Write-Error 'switch provider unavailable'; return }
            if ($script:observation -eq 'absent') { return }
            [pscustomobject]@{Name='Calico';SwitchType=$script:switchType;NetAdapterInterfaceDescription='lab NIC'}
        }
        function Invoke-HNSRequest {
            [CmdletBinding()]param($Method,$Type,$Id)
            if ($Method -ne 'DELETE' -or $Type -ne 'networks' -or $Id -ne 'existing-network') { throw 'wrong deletion target' }
            if ($script:deleteFails) { throw 'injected deletion failure' }
            $script:deleted++
        }
    }
    BeforeEach {
        $script:observation = 'healthy'; $script:switchType = 'External'
        $script:deleted = 0; $script:deleteFails = $false
    }
    It 'preserves the bridge when the Hyper-V cmdlet is unavailable' {
        $script:observation = 'missing-cmdlet'
        Remove-BrokenCalicoHnsNetwork | Should -BeFalse
        $script:deleted | Should -Be 0
    }
    It 'does not mistake a provider error for a missing switch' {
        $script:observation = 'query-error'
        Remove-BrokenCalicoHnsNetwork | Should -BeFalse
        $script:deleted | Should -Be 0
    }
    It 'preserves an observed healthy switch' {
        Remove-BrokenCalicoHnsNetwork | Should -BeFalse
        $script:deleted | Should -Be 0
    }
    It 'still repairs a positively observed private switch' {
        $script:switchType = 'Private'
        Remove-BrokenCalicoHnsNetwork | Should -BeTrue
        $script:deleted | Should -Be 1
    }
    It 'still repairs a switch absent from a successful query' {
        $script:observation = 'absent'
        Remove-BrokenCalicoHnsNetwork | Should -BeTrue
        $script:deleted | Should -Be 1
    }
    It 'does not claim successful repair when deletion failed' {
        $script:switchType = 'Private'; $script:deleteFails = $true
        Remove-BrokenCalicoHnsNetwork | Should -BeFalse
        $script:deleted | Should -Be 0
    }
}

Describe 'Safe HNS network deletion detaches HCN namespace endpoints before deleting networks (0x803b0015 reproducer)' {
    It 'detaches attached pod namespace endpoints before deleting the network and skips unattached host endpoints' {
        $calls = [System.Collections.Generic.List[string]]::new()
        $attachments = @{ 'pod-ep-1' = $true }
        $orphaned = $false

        Remove-CalicoHnsNetworkSafely -NetworkId 'calico-net-1' `
            -ListEndpoints {
                param($id)
                $calls.Add("list:$id")
                @(
                    [pscustomobject]@{ Id = 'pod-ep-1'; NetworkId = 'CALICO-NET-1'; NamespaceId = 'pod-ns-1' },
                    [pscustomobject]@{ Id = 'host-ep-1'; NetworkId = 'calico-net-1'; NamespaceId = '' },
                    [pscustomobject]@{ Id = 'zero-ep-1'; NetworkId = 'calico-net-1'; NamespaceId = '00000000-0000-0000-0000-000000000000' }
                )
            }.GetNewClosure() `
            -DetachEndpoint {
                param($nsId, $epId)
                $calls.Add("detach:${nsId}:${epId}")
                $attachments.Remove($epId) | Out-Null
            }.GetNewClosure() `
            -DeleteNetwork {
                param($id)
                $calls.Add("delete:$id")
                if ($attachments.Count -gt 0) { $orphaned = $true }
            }.GetNewClosure()

        $orphaned | Should -BeFalse
        @($calls) | Should -Be @('list:calico-net-1', 'detach:pod-ns-1:pod-ep-1', 'delete:calico-net-1')
    }

    It 'fails closed without deleting the network when listing, validation, or detaching fails' {
        # Detach failure must abort before DeleteNetwork runs so no endpoint GUID becomes an orphan.
        $deleted = 0
        {
            Remove-CalicoHnsNetworkSafely -NetworkId 'calico-net-1' `
                -ListEndpoints { @([pscustomobject]@{ Id = 'pod-ep-1'; NetworkId = 'calico-net-1'; NamespaceId = 'pod-ns-1' }) } `
                -DetachEndpoint { throw 'HcnModifyNamespace failed' } `
                -DeleteNetwork { $deleted++ }
        } | Should -Throw '*HcnModifyNamespace failed*'
        $deleted | Should -Be 0

        # Foreign network endpoint must fail closed.
        {
            Remove-CalicoHnsNetworkSafely -NetworkId 'calico-net-1' `
                -ListEndpoints { @([pscustomobject]@{ Id = 'pod-ep-1'; NetworkId = 'other-net'; NamespaceId = 'pod-ns-1' }) } `
                -DetachEndpoint { throw 'must not detach foreign endpoint' } `
                -DeleteNetwork { $deleted++ }
        } | Should -Throw '*foreign network*'
        $deleted | Should -Be 0

        # Empty NetworkId must fail before any call.
        $listed = 0
        {
            Remove-CalicoHnsNetworkSafely -NetworkId '' `
                -ListEndpoints { $listed++ } `
                -DetachEndpoint { } `
                -DeleteNetwork { $deleted++ }
        } | Should -Throw '*non-empty NetworkId*'
        $listed | Should -Be 0
        $deleted | Should -Be 0
    }

    It 'records who deleted the network, from where and why, including failed deletions' {
        $log = Join-Path $TestDrive 'deletions.log'
        $env:CALICO_HNS_DELETION_LOG = $log
        try {
            Remove-CalicoHnsNetworkSafely -NetworkId 'calico-net-1' -NetworkName 'Calico' -NetworkType 'L2Bridge' `
                -Reason 'management addresses differ' `
                -ListEndpoints { @() } -DetachEndpoint { } -DeleteNetwork { }
            { Remove-CalicoHnsNetworkSafely -NetworkId 'calico-net-2' -Reason 'second' `
                -ListEndpoints { @() } -DetachEndpoint { } -DeleteNetwork { throw 'HNS refused' } } | Should -Throw '*HNS refused*'
            $records = @(Get-Content $log | ForEach-Object { $_ | ConvertFrom-Json })
            $records.Count | Should -Be 2
            $records[0].network | Should -Be 'Calico'
            $records[0].id | Should -Be 'calico-net-1'
            $records[0].type | Should -Be 'L2Bridge'
            $records[0].reason | Should -Be 'management addresses differ'
            $records[0].pid | Should -Be $PID
            $records[0].process | Should -Not -BeNullOrEmpty
            $records[0].codePath | Should -Match 'Remove-CalicoHnsNetworkSafely'
            $records[0].error | Should -BeNullOrEmpty
            $records[1].id | Should -Be 'calico-net-2'
            $records[1].error | Should -Match 'HNS refused'
            [datetime]::Parse($records[0].time) | Should -BeOfType [datetime]
        } finally {
            $env:CALICO_HNS_DELETION_LOG = $null
        }
    }

    It 'forbids raw Invoke-HNSRequest DELETE networks or hnsdiag delete networks in node-service.ps1 and Remove-BrokenCalicoHnsNetwork' {
        $svcText = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $svcText | Should -Not -Match 'Invoke-HNSRequest\s+-Method\s+DELETE\s+-Type\s+networks'
        $svcText | Should -Not -Match 'hnsdiag\s+delete\s+networks'
        $svcText | Should -Match 'Remove-CalicoHnsNetworkSafely'

        $modText = Get-Content "$PSScriptRoot/../CalicoWindows/libs/calico/calico.psm1" -Raw
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($modText, [ref]$tokens, [ref]$parseErrors)
        $brokenFn = $ast.Find({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-BrokenCalicoHnsNetwork'
        }, $true)
        $brokenFn | Should -Not -BeNullOrEmpty
        $brokenFn.Extent.Text | Should -Not -Match 'Invoke-HNSRequest\s+-Method\s+DELETE\s+-Type\s+networks'
        $brokenFn.Extent.Text | Should -Match 'Remove-CalicoHnsNetworkSafely'
    }

    It 'gives a reason at every production network deletion' {
        foreach ($file in @("$PSScriptRoot/../CalicoWindows/node/node-service.ps1", "$PSScriptRoot/../CalicoWindows/libs/calico/calico.psm1")) {
            $tokens = $null; $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput((Get-Content $file -Raw), [ref]$tokens, [ref]$parseErrors)
            $calls = @($ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Remove-CalicoHnsNetworkSafely', 'Remove-VMSwitch')
            }, $true))
            foreach ($call in $calls) {
                if ($call.GetCommandName() -eq 'Remove-VMSwitch') {
                    $block = $call.Parent
                    while ($block -and $block -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { $block = $block.Parent }
                    $block.Extent.Text | Should -Match 'Write-CalicoHnsNetworkDeletionRecord'
                } else {
                    $call.Extent.Text | Should -Match '-Reason\s'
                }
            }
        }
    }
}

Describe 'Pre-change behavioral reproducer: Initialize-L2BridgeBootstrapNetwork and Remove-BrokenCalicoHnsNetwork must not wedge pod HCN namespaces with 0x803b0015' {
    BeforeAll {
        if (-not ('CalicoTest.SimulatedHcn' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace CalicoTest {
    public static class SimulatedHcn {
        public class Ep { public string Id; public string NetId; public string NsId; }
        public static Dictionary<string, Ep> Endpoints = new Dictionary<string, Ep>(StringComparer.OrdinalIgnoreCase);
        public static Dictionary<string, HashSet<string>> Namespaces = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);

        public static void Reset(string netId, string epId, string nsId) {
            Endpoints.Clear();
            Namespaces.Clear();
            Endpoints[epId] = new Ep { Id = epId, NetId = netId, NsId = nsId };
            Namespaces[nsId] = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { epId };
        }

        // Exact Windows HNS cascade-delete bug: deleting a network removes its
        // HostComputeEndpoint objects WITHOUT clearing attached namespace references.
        public static void CascadeDeleteNetwork(string netId) {
            var toRemove = new List<string>();
            foreach (var kv in Endpoints) {
                if (string.Equals(kv.Value.NetId, netId, StringComparison.OrdinalIgnoreCase)) {
                    toRemove.Add(kv.Key);
                }
            }
            foreach (var k in toRemove) Endpoints.Remove(k);
        }

        // Exact Windows HcnDeleteNamespace behavior: returns 0x803B0015 if any
        // endpoint reference (live or cascade-deleted orphan) remains in Resources.
        public static int DeleteNamespace(string nsId) {
            HashSet<string> refs;
            if (!Namespaces.TryGetValue(nsId, out refs)) return 0;
            if (refs.Count > 0) return unchecked((int)0x803B0015);
            Namespaces.Remove(nsId);
            return 0;
        }

        public static int HcnEnumerateEndpoints(string query, out IntPtr endpoints, out IntPtr errorRecord) {
            errorRecord = IntPtr.Zero;
            var ids = new List<string>();
            foreach (var kv in Endpoints) ids.Add("\"" + kv.Key + "\"");
            endpoints = Marshal.StringToCoTaskMemUni("[" + string.Join(",", ids) + "]");
            return 0;
        }

        public static int HcnOpenEndpoint([In] ref Guid id, out IntPtr endpoint, out IntPtr errorRecord) {
            errorRecord = IntPtr.Zero;
            string key = id.ToString();
            if (!Endpoints.ContainsKey(key)) {
                endpoint = IntPtr.Zero;
                return unchecked((int)0x803B0002);
            }
            endpoint = Marshal.StringToCoTaskMemUni(key);
            return 0;
        }

        public static int HcnQueryEndpointProperties(IntPtr endpoint, string query, out IntPtr properties, out IntPtr errorRecord) {
            errorRecord = IntPtr.Zero;
            string key = Marshal.PtrToStringUni(endpoint);
            Ep ep = Endpoints[key];
            string json = "{\"ID\":\"" + ep.Id + "\",\"HostComputeNetwork\":\"" + ep.NetId + "\",\"HostComputeNamespace\":\"" + (ep.NsId ?? "") + "\"}";
            properties = Marshal.StringToCoTaskMemUni(json);
            return 0;
        }

        public static int HcnCloseEndpoint(IntPtr endpoint) {
            if (endpoint != IntPtr.Zero) Marshal.FreeCoTaskMem(endpoint);
            return 0;
        }

        public static int HcnOpenNamespace([In] ref Guid id, out IntPtr ns, out IntPtr errorRecord) {
            errorRecord = IntPtr.Zero;
            string key = id.ToString();
            if (!Namespaces.ContainsKey(key)) {
                ns = IntPtr.Zero;
                return unchecked((int)0x803B000A);
            }
            ns = Marshal.StringToCoTaskMemUni(key);
            return 0;
        }

        public static int HcnModifyNamespace(IntPtr ns, string settings, out IntPtr errorRecord) {
            errorRecord = IntPtr.Zero;
            string nsKey = Marshal.PtrToStringUni(ns);
            HashSet<string> refs = Namespaces[nsKey];
            // Exact Windows hns.dll behavior proven on node-026: Remove only clears
            // the namespace reference while the endpoint object still exists!
            var liveToDetach = new List<string>();
            foreach (var epId in refs) {
                if (settings.IndexOf(epId, StringComparison.OrdinalIgnoreCase) >= 0 && Endpoints.ContainsKey(epId)) {
                    liveToDetach.Add(epId);
                }
            }
            foreach (var epId in liveToDetach) {
                refs.Remove(epId);
                Endpoints[epId].NsId = "";
            }
            return 0;
        }

        public static int HcnQueryNamespaceProperties(IntPtr ns, string query, out IntPtr properties, out IntPtr errorRecord) {
            errorRecord = IntPtr.Zero;
            string nsKey = Marshal.PtrToStringUni(ns);
            var items = new List<string>();
            foreach (var epId in Namespaces[nsKey]) {
                items.Add("{\"Type\":\"Endpoint\",\"Data\":{\"ID\":\"" + epId + "\"}}");
            }
            properties = Marshal.StringToCoTaskMemUni("{\"ID\":\"" + nsKey + "\",\"Resources\":[" + string.Join(",", items) + "]}");
            return 0;
        }

        public static int HcnCloseNamespace(IntPtr ns) {
            if (ns != IntPtr.Zero) Marshal.FreeCoTaskMem(ns);
            return 0;
        }

        public static string ConsumeCoTaskMemString(IntPtr ptr) {
            if (ptr == IntPtr.Zero) return null;
            try { return Marshal.PtrToStringUni(ptr); }
            finally { Marshal.FreeCoTaskMem(ptr); }
        }
    }
}
'@
        }

        $svcSource = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $tokens = $null; $parseErrors = $null
        $svcAst = [System.Management.Automation.Language.Parser]::ParseInput($svcSource, [ref]$tokens, [ref]$parseErrors)
        $bootstrapAst = $svcAst.Find({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Initialize-L2BridgeBootstrapNetwork'
        }, $true)
        if (-not $bootstrapAst) { throw 'Initialize-L2BridgeBootstrapNetwork not found' }
        Invoke-Expression $bootstrapAst.Extent.Text
    }

    BeforeEach {
        $script:netId = '9d44b44b-ef9c-411f-a3d7-e9a01ae14485'
        $script:epId  = '02dc7983-9e7a-4460-9a24-807c599eccbd'
        $script:nsId  = 'ec0ba401-504e-44a8-a14c-63a776544971'
        [CalicoTest.SimulatedHcn]::Reset($script:netId, $script:epId, $script:nsId)
        $script:simNetworks = @(
            [pscustomobject]@{ Id = $script:netId; Name = 'Calico'; Type = 'L2Bridge'; ManagementIP = '10.251.0.37'; ManagementIPv6 = '2001:db8:4299:d300::37' }
        )
        $script:simSwitches = @()
        function global:Get-HnsNetwork { $script:simNetworks }
        function global:Get-VMSwitch { $script:simSwitches }
        function global:Invoke-HNSRequest {
            param($Method, $Type, $Id)
            if ($Method -eq 'DELETE' -and $Type -eq 'networks') {
                [CalicoTest.SimulatedHcn]::CascadeDeleteNetwork([string]$Id)
                $script:simNetworks = @($script:simNetworks | Where-Object { $_.Id -ne [string]$Id })
            }
        }
        if (Get-Command Get-CalicoHcnNativeMethods -Module calico -ErrorAction SilentlyContinue) {
            Mock Get-CalicoHcnNativeMethods -ModuleName calico { return ([CalicoTest.SimulatedHcn]) }
        }
    }

    AfterEach {
        foreach ($fn in @('Function:\global:Get-HnsNetwork', 'Function:\global:Get-VMSwitch', 'Function:\global:Invoke-HNSRequest')) {
            Remove-Item $fn -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Initialize-L2BridgeBootstrapNetwork leaves pre-reboot pod HCN namespaces deletable (not 0x803b0015) after stale ManagementIPv6 recreate' {
        function Begin-ManagementRouteTransition { }
        function Complete-ManagementRouteTransition { }
        function Resolve-CurrentDesiredManagementPair { @{ V4 = @{ Address = '10.251.0.37' }; V6 = @{ Address = 'fd42:1234:1::37' } } }
        function Inject-HnsMgmtIpHook { }
        function Start-Sleep { }
        function Wait-ForManagementIP { '10.251.0.37' }
        function New-HNSNetwork {
            $script:simNetworks = @([pscustomobject]@{ Id = '11111111-1111-1111-1111-111111111111'; Name = 'External'; Type = 'L2Bridge' })
            return @{ Success = $true }
        }
        $env:FELIX_IPV6SUPPORT = 'true'

        Initialize-L2BridgeBootstrapNetwork | Should -Be '10.251.0.37'
        # Runtime (containerd) subsequently deletes the pre-reboot pod HCN namespace:
        $hr = [CalicoTest.SimulatedHcn]::DeleteNamespace($script:nsId)
        ('0x' + $hr.ToString('x8')) | Should -Be '0x00000000'
    }

    It 'Remove-BrokenCalicoHnsNetwork leaves pod HCN namespaces deletable (not 0x803b0015) when deleting a half-created bridge' {
        $script:simSwitches = @([pscustomobject]@{ Name = 'Calico'; SwitchType = 'Private'; NetAdapterInterfaceDescription = '' })

        Remove-BrokenCalicoHnsNetwork -NetworkName 'Calico' | Should -BeTrue
        $hr = [CalicoTest.SimulatedHcn]::DeleteNamespace($script:nsId)
        ('0x' + $hr.ToString('x8')) | Should -Be '0x00000000'
    }
}

Describe 'L2Bridge startup refreshes RRAS after interface rebinding' {
    BeforeAll {
        $text = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $text += "`n" + (Get-Content "$PSScriptRoot/../../../libcalico-go/lib/winutils/management_routes.ps1" -Raw)
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'node-service parse failed' }
        $functions = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Start-L2BridgeNode'
        }, $true))
        if ($functions.Count -ne 1) { throw 'expected exact production L2Bridge startup function' }
        foreach ($helper in @('Get-ManagementRouteSnapshot', 'Restore-ManagementRoutes', 'Begin-ManagementRouteTransition', 'Complete-ManagementRouteTransition', 'Test-ExternalHostApiPathReady')) {
            $definition = $ast.Find({ param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $helper
            }, $true)
            if ($definition) { Invoke-Expression $definition.Extent.Text }
        }
        Invoke-Expression $functions[0].Extent.Text
        function Get-ManagementRouteCheckpointPath { Join-Path $script:hookDirectory 'management-routes-pending.json' }
        function Get-HnsEndpoint { @() }
        function Get-NetIPAddress { [pscustomobject]@{IPAddress='192.0.2.20';InterfaceIndex=$script:managementIndex} }
        function Get-NetRoute { param($PolicyStore) $script:managementRoutes }
        function New-NetRoute {
            param($DestinationPrefix,$NextHop,$InterfaceIndex,$RouteMetric,$PolicyStore)
            $script:managementRoutes += [pscustomobject]@{DestinationPrefix=$DestinationPrefix;NextHop=$NextHop;InterfaceIndex=$InterfaceIndex;RouteMetric=$RouteMetric;Protocol='NetMgmt'}
        }
        function Inject-HnsMgmtIpHook { return @('192.0.2.20', '') }
        function Resolve-CurrentDesiredManagementPair { return @{ V4 = @{ Address = '192.0.2.20' } } }
        function Get-HnsNetwork {
            if ($script:skipStartup -or $script:bridgeEpoch -gt 0) {
                [pscustomobject]@{ Name='Calico'; Type='L2Bridge'; ManagementIP='192.0.2.20'; Id=('bridge-' + $script:bridgeEpoch) }
            } elseif ($script:externalPlaceholder) {
                [pscustomobject]@{ Name='External'; Type='L2Bridge'; ManagementIP='192.0.2.20'; Id='external' }
            }
        }
        function Initialize-RemoteAccessRouting {
            param($Networks, [switch]$NoStart)
            $script:rrasBootstraps += ('bridges=' + (@($Networks | ForEach-Object Name) -join ',') + ' nostart=' + [bool]$NoStart + ' restarts=' + $script:rrasRestarts)
        }
        function Test-CalicoHostApiPath {
            param($Server, $Port, $SourceAddress, $TimeoutSeconds)
            $script:hostPathProbes++
            [pscustomobject]@{ Ok = $script:hostPathOk; Stage = 'tls'; ElapsedSeconds = 10; Error = 'TLS handshake timeout' }
        }
        function Get-CalicoHnsHookPaths { return @{ InstallDir = $script:hookDirectory } }
        function Get-CimInstance { param($ClassName, $ErrorAction) return @{ LastBootUpTime = $script:bootTime } }
        function Test-CalicoBridgeEpochMarkerFresh { param($MarkerPath, $BootTime) return ($script:skipStartup -or $script:freshBridgeEpoch) }
        function Test-CalicoStartupCanSkip { param($ExistingCalicoNetwork, $ExpectedManagementIP, $BridgeFromCurrentBoot) return $script:skipStartup }
        function Apply-WeakHost { }
        function Get-Service { param($Name, $ErrorAction) [pscustomobject]@{Status=$script:rrasStatus} }
        function Clear-JunkNDP { }
        function Ensure-CompleteStartupManager { $script:readyEpoch = $script:rrasEpoch }
        function Restart-Service {
            param($Name, [switch]$Force, $ErrorAction)
            throw "unsafe RemoteAccess restart via Restart-Service $Name"
        }
        function Restart-CalicoRemoteAccess {
            $script:rrasRestarts++
            if ($script:failRrasRestart) { throw 'injected RRAS restart failure' }
            $script:rrasEpoch = $script:bridgeEpoch
        }
    }
    BeforeEach {
        $script:previousSandbox = $env:CONTAINER_SANDBOX_MOUNT_POINT
        $script:hookDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:CONTAINER_SANDBOX_MOUNT_POINT = $null
        $script:skipStartup = $false
        $script:externalPlaceholder = $false
        $script:rrasBootstraps = @()
        $script:hostPathOk = $true
        $script:hostPathProbes = 0
        $script:previousServiceHost = $env:KUBERNETES_SERVICE_HOST
        $env:KUBERNETES_SERVICE_HOST = '198.51.100.1'
        $script:externalHostPathFailingSince = $null
        $script:externalHostPathAttempts = 0
        $script:freshBridgeEpoch = $false
        $script:reuseBridge = $false
        $script:rebindReusedBridge = $false
        $script:nativeCalls = 0
        $script:nativeCompletion = $null
        $script:bootTime = (Get-Date).AddHours(-1)
        $script:rrasStatus = 'Running'
        $script:bridgeEpoch = 0
        $script:rrasEpoch = 0
        $script:readyEpoch = -1
        $script:rrasRestarts = 0
        $script:failRrasRestart = $false
        $script:nativeExit = 0
        $script:managementIndex = 4
        $script:managementRoutes = @([pscustomobject]@{DestinationPrefix='198.51.100.0/24';NextHop='192.0.2.10';InterfaceIndex=4;RouteMetric=42;Protocol='NetMgmt'})
        Set-Item 'Function:\.\calico-node.exe' {
            $script:nativeCalls++
            # Real -startup replaces the bootstrap bridge and rebinds the NIC.
            if (-not $script:reuseBridge) {
                $script:bridgeEpoch++
                $script:managementIndex = 6
                $script:managementRoutes = @()
            }
            if ($script:rebindReusedBridge) { $script:managementIndex = 6 }
            if ($script:nativeCompletion) { & $script:nativeCompletion }
            $global:LASTEXITCODE = $script:nativeExit
            Write-Output 'native startup output'
        }
    }
    AfterEach {
        Remove-Item 'Function:\.\calico-node.exe'
        $env:CONTAINER_SANDBOX_MOUNT_POINT = $script:previousSandbox
        $env:KUBERNETES_SERVICE_HOST = $script:previousServiceHost
    }
    It 'does not run native startup while the External host path is broken' {
        $script:externalPlaceholder = $true
        $script:hostPathOk = $false
        Start-L2BridgeNode | Should -BeFalse
        Start-L2BridgeNode | Should -BeFalse
        $script:nativeCalls | Should -Be 0
        $script:hostPathProbes | Should -Be 2
        $script:rrasRestarts | Should -Be 0
        $script:readyEpoch | Should -Be -1
        $script:hostPathOk = $true
        Start-L2BridgeNode | Should -BeTrue
        $script:nativeCalls | Should -Be 1
    }
    It 'configures RRAS on the Calico bridge after native startup and before the rebind starts it' {
        $script:externalPlaceholder = $true
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasBootstraps | Should -Be @('bridges=Calico nostart=True restarts=0')
        $script:rrasRestarts | Should -Be 1
    }
    It 'refreshes RRAS against the final bridge before reporting startup ready' {
        Start-L2BridgeNode | Should -BeTrue
        $script:bridgeEpoch | Should -Be 1
        $script:rrasEpoch | Should -Be $script:bridgeEpoch
        $script:readyEpoch | Should -Be $script:bridgeEpoch
    }
    It 'preserves administrator routes when native startup replaces External with Calico' {
        Start-L2BridgeNode | Should -BeTrue
        $script:managementRoutes.Count | Should -Be 1
        $script:managementRoutes[0].DestinationPrefix | Should -Be '198.51.100.0/24'
        $script:managementRoutes[0].NextHop | Should -Be '192.0.2.10'
        $script:managementRoutes[0].InterfaceIndex | Should -Be 6
        $script:managementRoutes[0].RouteMetric | Should -Be 42
    }
    It 'retains original route intent across a failed native startup and retry' {
        $script:nativeExit = 1
        Start-L2BridgeNode | Should -BeFalse
        $script:managementRoutes.Count | Should -Be 0
        Test-Path (Get-ManagementRouteCheckpointPath) | Should -BeTrue
        $script:nativeExit = 0
        Start-L2BridgeNode | Should -BeTrue
        $script:managementRoutes.Count | Should -Be 1
        $script:managementRoutes[0].InterfaceIndex | Should -Be 6
        Test-Path (Get-ManagementRouteCheckpointPath) | Should -BeFalse
    }
    It 'does not restart RRAS when native bridge creation fails' {
        $script:nativeExit = 1
        Start-L2BridgeNode | Should -BeFalse
        $script:rrasRestarts | Should -Be 0
        $script:readyEpoch | Should -Be -1
    }
    It 'does not restart RRAS for an unchanged current-boot bridge' {
        $script:skipStartup = $true
        Start-L2BridgeNode | Should -BeTrue
        $script:bridgeEpoch | Should -Be 0
        $script:rrasRestarts | Should -Be 0
    }
    It 'does not interrupt working RRAS when required native reconciliation reuses the current bridge' {
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasRestarts = 0
        $script:nativeCalls = 0
        $initialIndex = $script:managementIndex
        # Dual-stack deliberately runs native startup even with a fresh epoch.
        # Model the existing HNS reuse path rather than enabling startup skip.
        $script:freshBridgeEpoch = $true
        $script:reuseBridge = $true
        $script:bridgeEpoch = 1
        $script:rrasEpoch = 1
        Start-L2BridgeNode | Should -BeTrue
        $script:nativeCalls | Should -Be 1
        $script:managementIndex | Should -Be $initialIndex
        $script:rrasRestarts | Should -Be 0
    }
    It 'still refreshes RRAS if native startup replaces a current-boot bridge' {
        $script:freshBridgeEpoch = $true
        $script:bridgeEpoch = 1
        Start-L2BridgeNode | Should -BeTrue
        $script:bridgeEpoch | Should -Be 2
        $script:rrasRestarts | Should -Be 1
    }
    It 'refreshes RRAS when CHECK replaced the bridge before native reconciliation' {
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasEpoch | Should -Be 1
        # CHECK/HNS replaced the bridge outside this startup invocation.
        # Native startup sees and reuses the NEW bridge at both observations.
        $script:freshBridgeEpoch = $true
        $script:reuseBridge = $true
        $script:bridgeEpoch = 2
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasEpoch | Should -Be 2
        $script:rrasRestarts | Should -Be 2
    }
    It 'preserves a replacement binding completed while native startup waited for the CNI mutex' {
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasRestarts = 0
        $script:freshBridgeEpoch = $true
        $script:reuseBridge = $true
        $script:bridgeEpoch = 2
        # Initial observation sees the replacement but the old epoch. CNI
        # completes its RRAS rebind before releasing the native mutex; model
        # that boundary, not a delay or a replacement for Start-L2BridgeNode.
        $script:nativeCompletion = {
            $script:rrasEpoch = 2
            @{NetworkID='bridge-2'; ManagementIP='192.0.2.20'; InterfaceIndex=$script:managementIndex;
                BootTimeTicks=$script:bootTime.ToUniversalTime().Ticks.ToString(); CompletedAt=[DateTime]::UtcNow.ToString('o')} |
                ConvertTo-Json -Compress |
                Set-Content (Join-Path $script:hookDirectory 'bridge-epoch.flag')
        }
        Start-L2BridgeNode | Should -BeTrue
        $script:readyEpoch | Should -Be 2
        $script:rrasRestarts | Should -Be 0
    }
    It 'rejects a completed binding with a stale <Field>' -TestCases @(
        @{Field='NetworkID';Value='old-bridge'},
        @{Field='ManagementIP';Value='192.0.2.99'},
        @{Field='InterfaceIndex';Value=999},
        @{Field='BootTimeTicks';Value='1'}
    ) {
        param($Field, $Value)
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasRestarts = 0
        $script:freshBridgeEpoch = $true
        $script:reuseBridge = $true
        $script:bridgeEpoch = 2
        $script:completionRecord = @{
            NetworkID='bridge-2'; ManagementIP='192.0.2.20'; InterfaceIndex=$script:managementIndex;
            BootTimeTicks=$script:bootTime.ToUniversalTime().Ticks.ToString()
        }
        $script:completionRecord[$Field]=$Value
        $script:nativeCompletion = {
            $script:completionRecord | ConvertTo-Json -Compress |
                Set-Content (Join-Path $script:hookDirectory 'bridge-epoch.flag')
        }
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasRestarts | Should -Be 1
    }
    It 'still refreshes RRAS when a reused bridge persisted from an earlier boot' {
        $script:reuseBridge = $true
        $script:bridgeEpoch = 1
        Start-L2BridgeNode | Should -BeTrue
        $script:nativeCalls | Should -Be 1
        $script:rrasRestarts | Should -Be 1
    }
    It 'still recovers a stopped RRAS service on an unchanged current-boot bridge' {
        $script:freshBridgeEpoch = $true
        $script:reuseBridge = $true
        $script:bridgeEpoch = 1
        $script:rrasStatus = 'Stopped'
        Start-L2BridgeNode | Should -BeTrue
        $script:rrasRestarts | Should -Be 1
    }
    It 'refreshes RRAS if the interface changes even when the HNS network ID is reused' {
        $script:freshBridgeEpoch = $true
        $script:reuseBridge = $true
        $script:rebindReusedBridge = $true
        $script:bridgeEpoch = 1
        Start-L2BridgeNode | Should -BeTrue
        $script:managementIndex | Should -Be 6
        $script:rrasRestarts | Should -Be 1
    }
    It 'does not report readiness or stamp a completed epoch when RRAS restart fails' {
        $script:failRrasRestart = $true
        Start-L2BridgeNode | Should -BeFalse
        $script:rrasRestarts | Should -Be 1
        $script:readyEpoch | Should -Be -1
        Test-Path (Join-Path $script:hookDirectory 'bridge-epoch.flag') | Should -BeFalse
    }
}

Describe "Get-DSRSupport" {

    Context "with CALICO_DSR_DISABLE=true" {
        BeforeEach { $env:CALICO_DSR_DISABLE = "true" }
        AfterEach  { $env:CALICO_DSR_DISABLE = $null }

        It "returns false even when the OS supports DSR" {
            InModuleScope $script:moduleName {
                Mock Get-IsDSRSupported { $true }
                Get-DSRSupport | Should -Be "false"
            }
        }
    }

    Context "with CALICO_DSR_DISABLE unset" {
        BeforeEach { $env:CALICO_DSR_DISABLE = $null }

        It "returns false even when Get-IsDSRSupported is true" {
            InModuleScope $script:moduleName {
                Mock Get-IsDSRSupported { $true }
                Get-DSRSupport | Should -Be "false"
            }
        }

        It "returns false when Get-IsDSRSupported is false" {
            InModuleScope $script:moduleName {
                Mock Get-IsDSRSupported { $false }
                Get-DSRSupport | Should -Be "false"
            }
        }
    }

    Context "with CALICO_DSR_DISABLE set to other values" {

        It "returns true (DSR enabled) for CALICO_DSR_DISABLE='false' on a DSR-capable OS" {
            $env:CALICO_DSR_DISABLE = "false"
            InModuleScope $script:moduleName {
                Mock Get-IsDSRSupported { $true }
                Get-DSRSupport | Should -Be "true"
            }
            $env:CALICO_DSR_DISABLE = $null
        }

        It "returns false for CALICO_DSR_DISABLE='false' when the OS does not support DSR" {
            $env:CALICO_DSR_DISABLE = "false"
            InModuleScope $script:moduleName {
                Mock Get-IsDSRSupported { $false }
                Get-DSRSupport | Should -Be "false"
            }
            $env:CALICO_DSR_DISABLE = $null
        }

        It "returns false for any non-false value" {
            $env:CALICO_DSR_DISABLE = "1"
            InModuleScope $script:moduleName {
                Mock Get-IsDSRSupported { $true }
                Get-DSRSupport | Should -Be "false"
            }
            $env:CALICO_DSR_DISABLE = $null
        }
    }
}

Describe "Build-CNIConfigSubstitutions" {

    It "renders ordinary-pod IPv6 allocation as <expected> when support is '<support>'" -TestCases @(
        @{ support = 'true'; expected = 'true' }
        @{ support = 'false'; expected = 'false' }
        @{ support = ''; expected = 'false' }
    ) {
        param($support, $expected)
        $saved = $env:FELIX_IPV6SUPPORT
        try {
            $env:FELIX_IPV6SUPPORT = $support
            $subs = InModuleScope $script:moduleName {
                Mock Get-IsContainerdRunning { $true }
                Mock Get-IsDSRSupported { $false }
                Build-CNIConfigSubstitutions -BaseDir 'C:\CalicoWindows'
            }
            $rendered = Render-CNIConfigTemplate -TemplatePath "$PSScriptRoot/../CalicoWindows/cni.conf.template" -Subs $subs
            $config = ($rendered -join "`n") | ConvertFrom-Json
            # Unannotated pods must request IPv6 from Calico IPAM, not accept
            # an HNS-only address absent from the CNI result and CRI PodIPs.
            $config.ipam.assign_ipv6 | Should -BeExactly $expected
            $config.ipam.assign_ipv6 | Should -BeOfType ([string])
        } finally {
            $env:FELIX_IPV6SUPPORT = $saved
        }
    }

    It "produces a hashtable containing every __PLACEHOLDER__ used in the template" {
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $true }

            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            # All keys that the template references must be present.
            foreach ($key in @(
                'NODENAME_FILE','KUBECONFIG','K8S_SERVICE_CIDR','DNS_NAME_SERVERS',
                'DATASTORE_TYPE','DSR_SUPPORT','ETCD_ENDPOINTS','ETCD_KEY_FILE',
                'ETCD_CERT_FILE','ETCD_CA_CERT_FILE','IPAM_TYPE','MODE','VNI',
                'MAC_PREFIX','ROUTE_TYPE','ASSIGN_IPV6'))
            {
                $subs.ContainsKey($key) | Should -BeTrue -Because "missing key $key"
            }
        }
    }

    It "uses the canonical HCN SDNRoute enum when containerd is running" {
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $false }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.ROUTE_TYPE | Should -Be "SDNRoute"
        }
    }

    It "uses ROUTE when containerd is not running" {
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $false }
            Mock Get-IsDSRSupported { $false }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.ROUTE_TYPE | Should -Be "ROUTE"
        }
    }

    It "uses MODE=vxlan when CALICO_NETWORKING_BACKEND=vxlan" {
        $env:CALICO_NETWORKING_BACKEND = "vxlan"
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $false }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.MODE | Should -Be "vxlan"
        }
        $env:CALICO_NETWORKING_BACKEND = "windows-bgp"
    }

    It "leaves MODE empty for windows-bgp" {
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $false }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.MODE | Should -Be ""
        }
    }

    It "splits multi-DNS-server input into JSON-quoted comma list" {
        $env:DNS_NAME_SERVERS = "10.96.0.10,10.96.0.11"
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $false }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.DNS_NAME_SERVERS | Should -Be '"10.96.0.10","10.96.0.11"'
        }
        $env:DNS_NAME_SERVERS = "10.96.0.10"
    }

    It "keeps DSR_SUPPORT false by default" {
        $env:CALICO_DSR_DISABLE = $null
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $true }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.DSR_SUPPORT | Should -Be "false"
        }
    }

    It "passes through CALICO_DSR_DISABLE=true to the DSR_SUPPORT key" {
        $env:CALICO_DSR_DISABLE = "true"
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $true }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.DSR_SUPPORT | Should -Be "false"
        }
        $env:CALICO_DSR_DISABLE = $null
    }

    It "passes through CALICO_DSR_DISABLE=false to the DSR_SUPPORT key when the OS supports DSR" {
        $env:CALICO_DSR_DISABLE = "false"
        InModuleScope $script:moduleName {
            Mock Get-IsContainerdRunning { $true }
            Mock Get-IsDSRSupported { $true }
            $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
            $subs.DSR_SUPPORT | Should -Be "true"
        }
        $env:CALICO_DSR_DISABLE = $null
    }

    Context "default values when env vars are unset" {

        BeforeEach {
            $script:savedDS = $env:CALICO_DATASTORE_TYPE
            $script:savedIPAM = $env:CNI_IPAM_TYPE
            $script:savedNodenameHost = $env:CALICO_NODENAME_FILE_HOST_PATH
            $env:CALICO_DATASTORE_TYPE = $null
            $env:CNI_IPAM_TYPE = $null
            $env:CALICO_NODENAME_FILE_HOST_PATH = $null
        }
        AfterEach {
            $env:CALICO_DATASTORE_TYPE = $script:savedDS
            $env:CNI_IPAM_TYPE = $script:savedIPAM
            $env:CALICO_NODENAME_FILE_HOST_PATH = $script:savedNodenameHost
        }

        It "DATASTORE_TYPE defaults to 'kubernetes' when unset" {
            InModuleScope $script:moduleName {
                Mock Get-IsContainerdRunning { $true }
                Mock Get-IsDSRSupported { $false }
                $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
                $subs.DATASTORE_TYPE | Should -Be "kubernetes"
            }
        }

        It "IPAM_TYPE defaults to 'calico-ipam' when unset" {
            InModuleScope $script:moduleName {
                Mock Get-IsContainerdRunning { $true }
                Mock Get-IsDSRSupported { $false }
                $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
                $subs.IPAM_TYPE | Should -Be "calico-ipam"
            }
        }

        It "NODENAME_FILE defaults to host-visible C:\CalicoWindows\nodename" {
            InModuleScope $script:moduleName {
                Mock Get-IsContainerdRunning { $true }
                Mock Get-IsDSRSupported { $false }
                # BaseDir is the in-container path; NODENAME_FILE must be
                # the host-visible path because the CNI plugin runs in the
                # host namespace, not the container's.
                $subs = Build-CNIConfigSubstitutions -BaseDir "C:\hpc\sandbox\CalicoWindows"
                $subs.NODENAME_FILE | Should -Be "C:\\CalicoWindows\\nodename"
            }
        }

        It "NODENAME_FILE respects CALICO_NODENAME_FILE_HOST_PATH override" {
            $env:CALICO_NODENAME_FILE_HOST_PATH = "D:\custom\nodename"
            InModuleScope $script:moduleName {
                Mock Get-IsContainerdRunning { $true }
                Mock Get-IsDSRSupported { $false }
                $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
                $subs.NODENAME_FILE | Should -Be "D:\\custom\\nodename"
            }
        }
    }

    Context "explicit env vars override defaults" {

        It "uses CALICO_DATASTORE_TYPE when set" {
            $env:CALICO_DATASTORE_TYPE = "etcdv3"
            InModuleScope $script:moduleName {
                Mock Get-IsContainerdRunning { $true }
                Mock Get-IsDSRSupported { $false }
                $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
                $subs.DATASTORE_TYPE | Should -Be "etcdv3"
            }
            $env:CALICO_DATASTORE_TYPE = "kubernetes"  # restore from BeforeAll
        }

        It "uses CNI_IPAM_TYPE when set" {
            $env:CNI_IPAM_TYPE = "host-local"
            InModuleScope $script:moduleName {
                Mock Get-IsContainerdRunning { $true }
                Mock Get-IsDSRSupported { $false }
                $subs = Build-CNIConfigSubstitutions -BaseDir "C:\CalicoWindows"
                $subs.IPAM_TYPE | Should -Be "host-local"
            }
            $env:CNI_IPAM_TYPE = "calico-ipam"
        }
    }
}

Describe "Resolve-CalicoConfdDirectory" {
    BeforeEach {
        $script:savedSandbox = $env:CONTAINER_SANDBOX_MOUNT_POINT
        $script:savedConfdHostPath = $env:CALICO_CONFD_HOST_PATH
        $env:CONTAINER_SANDBOX_MOUNT_POINT = $null
        $env:CALICO_CONFD_HOST_PATH = $null
    }

    AfterEach {
        $env:CONTAINER_SANDBOX_MOUNT_POINT = $script:savedSandbox
        $env:CALICO_CONFD_HOST_PATH = $script:savedConfdHostPath
    }

    It "uses the script root outside HostProcess mode" {
        Resolve-CalicoConfdDirectory -ScriptRoot 'C:\CalicoWindows\confd' | Should -Be 'C:\CalicoWindows\confd'
    }

    It "uses the host confd directory inside HostProcess mode" {
        $env:CONTAINER_SANDBOX_MOUNT_POINT = 'C:\var\lib\kubelet\pods\poduid\volumes'
        Resolve-CalicoConfdDirectory -ScriptRoot 'C:\var\lib\kubelet\pods\poduid\volume-subpaths\CalicoWindows\confd' | Should -Be 'C:\CalicoWindows\confd'
    }

    It "uses the host confd directory when HostProcess runs from the hpc sandbox without sandbox env" {
        Resolve-CalicoConfdDirectory -ScriptRoot 'C:\hpc\CalicoWindows\confd' | Should -Be 'C:\CalicoWindows\confd'
    }

    It "uses the host confd directory when the hpc sandbox path has mixed separators" {
        Resolve-CalicoConfdDirectory -ScriptRoot 'C:\hpc/CalicoWindows/confd' | Should -Be 'C:\CalicoWindows\confd'
    }

    It "respects CALICO_CONFD_HOST_PATH override" {
        $env:CONTAINER_SANDBOX_MOUNT_POINT = 'C:\sandbox'
        $env:CALICO_CONFD_HOST_PATH = 'D:\calico\confd'
        Resolve-CalicoConfdDirectory -ScriptRoot 'C:\sandbox\CalicoWindows\confd' | Should -Be 'D:\calico\confd'
    }
}

Describe "Render-CNIConfigTemplate" {

    BeforeEach {
        $script:tmpTemplate = New-TemporaryFile
        @'
{
  "type": "calico",
  "mode": "__MODE__",
  "windows_loopback_DSR": __DSR_SUPPORT__,
  "K8S_SERVICE_CIDR": "__K8S_SERVICE_CIDR__"
}
'@ | Set-Content $script:tmpTemplate
    }

    AfterEach { Remove-Item $script:tmpTemplate -Force -ErrorAction SilentlyContinue }

    It "substitutes every key from the hashtable" {
        $subs = @{
            MODE             = "vxlan"
            DSR_SUPPORT      = "false"
            K8S_SERVICE_CIDR = "10.96.0.0/12"
        }
        $rendered = Render-CNIConfigTemplate -TemplatePath $script:tmpTemplate -Subs $subs
        $rendered = $rendered -join "`n"
        $rendered | Should -Match '"mode": "vxlan"'
        $rendered | Should -Match '"windows_loopback_DSR": false'
        $rendered | Should -Match '"K8S_SERVICE_CIDR": "10.96.0.0/12"'
    }

    It "produces valid JSON after substitution of the real cni.conf.template" {
        $realTemplate = "$PSScriptRoot/../CalicoWindows/cni.conf.template"
        $subs = @{
            NODENAME_FILE     = "C:\\CalicoWindows\\nodename"
            KUBECONFIG        = "C:\\CalicoWindows\\calico-kube-config"
            K8S_SERVICE_CIDR  = "10.96.0.0/12"
            DNS_NAME_SERVERS  = '"10.96.0.10"'
            DATASTORE_TYPE    = "kubernetes"
            DSR_SUPPORT       = "false"
            ETCD_ENDPOINTS    = ""
            ETCD_KEY_FILE     = ""
            ETCD_CERT_FILE    = ""
            ETCD_CA_CERT_FILE = ""
            IPAM_TYPE         = "calico-ipam"
            ASSIGN_IPV6       = "false"
            MODE              = "windows-bgp"
            VNI               = "4096"
            MAC_PREFIX        = "0E-2A"
            ROUTE_TYPE        = "SDNRoute"
        }
        $rendered = Render-CNIConfigTemplate -TemplatePath $realTemplate -Subs $subs
        $rendered = $rendered -join "`n"
        # No leftover __PLACEHOLDER__ tokens.
        $rendered | Should -Not -Match '__[A-Z_]+__'
        # Parses as JSON.
        { $rendered | ConvertFrom-Json } | Should -Not -Throw
        $obj = $rendered | ConvertFrom-Json
        $obj.windows_loopback_DSR | Should -Be $false
        # containerd discards the plugin's stderr; only a host file keeps
        # the record of what each ADD did to the HNS network.
        $obj.log_file_path | Should -Be 'C:\var\log\calico\cni\cni.log'
    }

    It "handles a value that itself contains a substring matching another placeholder" {
        # Robustness: replacing __MODE__ with a value containing "__VNI__"
        # must still cause __VNI__ to be substituted afterwards.
        $tmp = New-TemporaryFile
        '__MODE__-x-__VNI__' | Set-Content $tmp
        $rendered = Render-CNIConfigTemplate -TemplatePath $tmp -Subs @{ MODE = "abc"; VNI = "42" }
        ($rendered -join "") | Should -Be "abc-x-42"
        Remove-Item $tmp -Force
    }
}

Describe "Write-CNIConfig" {

    BeforeEach {
        $script:tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("calico-cni-conf-" + [guid]::NewGuid().Guid)
        $script:baseDir = Join-Path $tmpDir "base"
        $script:confDir = Join-Path $tmpDir "net.d"
        New-Item -ItemType Directory -Path $baseDir -Force | Out-Null
        New-Item -ItemType Directory -Path $confDir -Force | Out-Null

        $script:savedCNIConfDir = $env:CNI_CONF_DIR
        $script:savedCNIConfFilename = $env:CNI_CONF_FILENAME
        $env:CNI_CONF_DIR = $confDir
        $env:CNI_CONF_FILENAME = "10-calico.conf"
    }

    AfterEach {
        $env:CNI_CONF_DIR = $script:savedCNIConfDir
        $env:CNI_CONF_FILENAME = $script:savedCNIConfFilename
        Remove-Item -Recurse -Force $script:tmpDir -ErrorAction SilentlyContinue
    }

    It "reports a failed config replacement instead of claiming the old file was written" {
        $template = Join-Path $baseDir "cni.conf.template"
        '{"cniVersion":"0.4.0","name":"Calico","type":"calico"}' | Set-Content -Path $template -Encoding ASCII
        $outFile = Join-Path $confDir "10-calico.conf"
        $old = '{"name":"old-config"}'
        [IO.File]::WriteAllText($outFile, $old)
        InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
            Mock Build-CNIConfigSubstitutions { @{} }
            Mock Move-CalicoFileReplacing { throw 'Cannot create a file when that file already exists' }
            $ErrorActionPreference = 'Continue'
            { Write-CNIConfig -BaseDir $BaseDir } | Should -Throw
        }
        [IO.File]::ReadAllText($outFile) | Should -Be $old
    }

    It "writes a non-empty CNI config atomically" {
        $template = Join-Path $baseDir "cni.conf.template"
        '{"cniVersion":"0.4.0","name":"Calico","type":"calico"}' | Set-Content -Path $template -Encoding ASCII

        InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
            Mock Build-CNIConfigSubstitutions { @{} }
            Write-CNIConfig -BaseDir $BaseDir
        }

        $outFile = Join-Path $confDir "10-calico.conf"
        (Get-Item $outFile).Length | Should -BeGreaterThan 0
        { Get-Content -Raw $outFile | ConvertFrom-Json } | Should -Not -Throw
        Get-ChildItem $confDir -Filter "*.tmp" | Should -BeNullOrEmpty
    }

    It "does not replace an existing CNI config when rendering fails" {
        $outFile = Join-Path $confDir "10-calico.conf"
        '{"cniVersion":"0.4.0","name":"old","type":"calico"}' | Set-Content -Path $outFile -Encoding ASCII
        $old = Get-Content -Raw $outFile

        InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
            Mock Build-CNIConfigSubstitutions { @{} }
            Mock Render-CNIConfigTemplate { throw "render failed" }
            { Write-CNIConfig -BaseDir $BaseDir } | Should -Throw
        }

        Get-Content -Raw $outFile | Should -Be $old
        (Get-Item $outFile).Length | Should -BeGreaterThan 0
    }

    It "replaces the config while a reader holds it open with delete sharing" -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        $template = Join-Path $baseDir "cni.conf.template"
        '{"cniVersion":"0.4.0","name":"Calico","type":"calico"}' | Set-Content -Path $template -Encoding ASCII
        $outFile = Join-Path $confDir "10-calico.conf"
        [IO.File]::WriteAllText($outFile, '{"name":"old-config"}')
        $reader = [IO.File]::Open($outFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite,Delete')
        try {
            InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
                Mock Build-CNIConfigSubstitutions { @{} }
                Write-CNIConfig -BaseDir $BaseDir
            }
        } finally { $reader.Dispose() }
        (Get-Content -Raw $outFile | ConvertFrom-Json).name | Should -Be 'Calico'
        Get-ChildItem $confDir -Filter "*.tmp" | Should -BeNullOrEmpty
    }

    It "waits for a reader without delete sharing to close, then replaces the config" -Skip:([Environment]::OSVersion.Platform -ne 'Win32NT') {
        $template = Join-Path $baseDir "cni.conf.template"
        '{"cniVersion":"0.4.0","name":"Calico","type":"calico"}' | Set-Content -Path $template -Encoding ASCII
        $outFile = Join-Path $confDir "10-calico.conf"
        [IO.File]::WriteAllText($outFile, '{"name":"old-config"}')
        $reader = [IO.File]::Open($outFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $release = [powershell]::Create().AddScript({ param($h) Start-Sleep -Milliseconds 1500; $h.Dispose() }).AddArgument($reader)
        $pending = $release.BeginInvoke()
        try {
            InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
                Mock Build-CNIConfigSubstitutions { @{} }
                Write-CNIConfig -BaseDir $BaseDir
            }
        } finally { $release.EndInvoke($pending); $release.Dispose(); $reader.Dispose() }
        (Get-Content -Raw $outFile | ConvertFrom-Json).name | Should -Be 'Calico'
        Get-ChildItem $confDir -Filter "*.tmp" | Should -BeNullOrEmpty
    }

    It "leaves an identical config untouched" {
        $template = Join-Path $baseDir "cni.conf.template"
        '{"cniVersion":"0.4.0","name":"Calico","type":"calico"}' | Set-Content -Path $template -Encoding ASCII
        $outFile = Join-Path $confDir "10-calico.conf"
        InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
            Mock Build-CNIConfigSubstitutions { @{} }
            Write-CNIConfig -BaseDir $BaseDir
        }
        $stamp = [DateTime]::new(2001, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        (Get-Item $outFile).LastWriteTimeUtc = $stamp
        InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
            Mock Build-CNIConfigSubstitutions { @{} }
            Write-CNIConfig -BaseDir $BaseDir
        }
        (Get-Item $outFile).LastWriteTimeUtc | Should -Be $stamp
        Get-ChildItem $confDir -Filter "*.tmp" | Should -BeNullOrEmpty
    }

    It "fails without retrying when the destination cannot be replaced for another reason" {
        $template = Join-Path $baseDir "cni.conf.template"
        '{"cniVersion":"0.4.0","name":"Calico","type":"calico"}' | Set-Content -Path $template -Encoding ASCII
        # A directory at the config path is not a sharing conflict.
        New-Item -ItemType Directory -Path (Join-Path $confDir "10-calico.conf") | Out-Null
        $watch = [Diagnostics.Stopwatch]::StartNew()
        InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
            Mock Build-CNIConfigSubstitutions { @{} }
            { Write-CNIConfig -BaseDir $BaseDir } | Should -Throw
        }
        # The replace waits up to 30 seconds only for a reader to close.
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
        Get-ChildItem $confDir -Filter "*.tmp" | Should -BeNullOrEmpty
    }

    It "rejects empty rendered CNI config" {
        $template = Join-Path $baseDir "cni.conf.template"
        "" | Set-Content -Path $template -Encoding ASCII

        InModuleScope $script:moduleName -Parameters @{ BaseDir = $baseDir } {
            Mock Build-CNIConfigSubstitutions { @{} }
            { Write-CNIConfig -BaseDir $BaseDir } | Should -Throw
        }
    }
}

# ---------------------------------------------------------------------
# Test-HnsMgmtIpHookMarker — pure decision function for whether the
# hns-ipv6-hook needs to be re-injected. The bug this catches: the
# previous in-line check in node-service.ps1 only looked at file
# mtime > boot time, not at WHICH desired ManagementIPv6 the marker
# was written for. Failure mode in the field: hook configured with
# the temporary RandomizeIdentifiers-era IPv6 at first boot, NIC then
# rotates to the stable EUI-64-derived address before the next
# calico-node container restart. Marker check returns 'skip', hook
# keeps filtering for the temporary address that is no longer bound,
# GetAdaptersAddresses returns empty → HNS dual-stack create fails
# with HCN_E_ADAPTER_NOT_FOUND.
# ---------------------------------------------------------------------
Describe "Test-HnsMgmtIpHookMarker" {

    BeforeEach {
        $script:tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("calico-hook-marker-" + [guid]::NewGuid().Guid)
        New-Item -ItemType Directory -Path $tmpDir | Out-Null
        $script:markerPath = Join-Path $tmpDir 'injected.flag'
    }

    AfterEach {
        Remove-Item -Recurse -Force $script:tmpDir -ErrorAction SilentlyContinue
    }

    It "returns 'inject-fresh' when no marker exists" {
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddMinutes(-10) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be 'inject-fresh'
    }

    It "returns 'reinject-no-bridge' for a legacy marker when no Calico HNS network exists" {
        # Reproduces the field bug: a prior pod injected the hook with
        # stale addresses, container died before the bridge came up.
        # Subsequent pod must re-inject (no working bridge for
        # Restart-Service hns to destroy).
        Set-Content -Path $markerPath -Value "10.251.0.180`tfd42:1234:1::OLD" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddMinutes(-10) -HaveCalicoNetwork $false `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be 'reinject-no-bridge'
    }

    It "returns 'skip' for a current v2 marker even when no Calico HNS network exists" {
        Set-Content -Path $markerPath -Value "v2`t1234`t10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddMinutes(-10) -HaveCalicoNetwork $false `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" `
            -CurrentHnsPid 1234 |
            Should -Be 'skip'
    }

    It "returns 'reinject-mismatch' when marker records a different desired pair" {
        # The field-observed scenario: marker written when desired was
        # the stale randomized address; current desired is the stable
        # EUI-64 address. Hook would otherwise keep filtering for the
        # stale value.
        Set-Content -Path $markerPath -Value "10.251.0.180`tfd42:1234:1:0:200:5eff:fe00:e" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddMinutes(-10) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1:0:200:5eff:fe00:6" |
            Should -Be 'reinject-mismatch'
    }

    It "returns 'reinject-mismatch' when marker IPv4 differs but IPv6 matches" {
        Set-Content -Path $markerPath -Value "10.251.0.99`tfd42:1234:1::1" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddMinutes(-10) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be 'reinject-mismatch'
    }

    It "returns 'reinject-stale' when marker predates last boot" {
        Set-Content -Path $markerPath -Value "10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        # Marker file mtime is "now". Set boot time AFTER that.
        $futureBootTime = (Get-Item $markerPath).LastWriteTime.AddMinutes(5)
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime $futureBootTime -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be 'reinject-stale'
    }

    It "returns 'reinject-stale' when no boot time is supplied" {
        Set-Content -Path $markerPath -Value "10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be 'reinject-stale'
    }

    It "returns 'skip' when marker matches and Calico bridge exists post-boot" {
        # The happy path that the marker check is supposed to protect:
        # don't restart hns because doing so would destroy the working
        # Calico bridge and cause kubelet liveness to oscillate.
        Set-Content -Path $markerPath -Value "10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddHours(-1) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be 'skip'
    }

    It "returns 'skip' for IPv4-only desired pair when the marker records the same" {
        # CALICO_DESIRED_HNS_MGMT_IPV6 unset — marker records IPv4 only.
        Set-Content -Path $markerPath -Value "10.251.0.180`t" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddHours(-1) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "" |
            Should -Be 'skip'
    }

    It "treats trailing CRLF in the marker file as equivalent to no terminator" {
        # Set-Content -Encoding ASCII on Windows produces CRLF. The
        # comparison must tolerate that without re-injecting on every
        # restart (would defeat the whole purpose of the marker).
        Set-Content -Path $markerPath -Value "10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        # Sanity check the file content has trailing newline byte(s).
        (Get-Content $markerPath -Raw) | Should -Match "`n$"
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddHours(-1) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be 'skip'
    }

    It "returns 'skip' for a v2 marker matching the current HNS PID and desired pair" {
        Set-Content -Path $markerPath -Value "v2`t1234`t10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddHours(-1) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" -CurrentHnsPid 1234 |
            Should -Be 'skip'
    }

    It "returns 'reinject-pid' for a v2 marker written for a previous HNS PID" {
        Set-Content -Path $markerPath -Value "v2`t1234`t10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddHours(-1) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" -CurrentHnsPid 5678 |
            Should -Be 'reinject-pid'
    }

    It "treats legacy address-only markers as stale when the caller has the current HNS PID" {
        Set-Content -Path $markerPath -Value "10.251.0.180`tfd42:1234:1::1" -Force -Encoding ASCII
        Test-HnsMgmtIpHookMarker -MarkerPath $markerPath `
            -BootTime (Get-Date).AddHours(-1) -HaveCalicoNetwork $true `
            -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" -CurrentHnsPid 1234 |
            Should -Be 'reinject-stale'
    }
}

Describe "Get-HnsMgmtIpHookMarkerLine" {

    It "uses tab as the separator between v4 and v6" {
        # The reader (Test-HnsMgmtIpHookMarker) expects exactly this
        # format. Both functions need to agree.
        Get-HnsMgmtIpHookMarkerLine -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" |
            Should -Be "10.251.0.180`tfd42:1234:1::1"
    }

    It "handles empty desired-v6 by emitting a trailing tab" {
        Get-HnsMgmtIpHookMarkerLine -DesiredV4 "10.251.0.180" -DesiredV6 "" |
            Should -Be "10.251.0.180`t"
    }

    It "handles empty desired-v4 by emitting a leading tab" {
        # Would happen if IP_AUTODETECTION_METHOD is unset but
        # CALICO_DESIRED_HNS_MGMT_IPV6 is — the v4 lookup returns
        # empty.
        Get-HnsMgmtIpHookMarkerLine -DesiredV4 "" -DesiredV6 "fd42:1234:1::1" |
            Should -Be "`tfd42:1234:1::1"
    }

    It "emits a v2 marker when an HNS PID is supplied" {
        Get-HnsMgmtIpHookMarkerLine -DesiredV4 "10.251.0.180" -DesiredV6 "fd42:1234:1::1" -HnsPid 1234 |
            Should -Be "v2`t1234`t10.251.0.180`tfd42:1234:1::1"
    }
}

Describe "Test-CalicoStartupCanSkip" {
    BeforeEach {
        $env:FELIX_IPV6SUPPORT = $null
        $env:CALICO_ALLOW_DUALSTACK_STARTUP_SKIP = $null
    }

    AfterEach {
        $env:FELIX_IPV6SUPPORT = $null
        $env:CALICO_ALLOW_DUALSTACK_STARTUP_SKIP = $null
    }

    It "returns false for a dual-stack bridge with matching ManagementIP unless explicitly overridden" {
        $net = [pscustomobject]@{
            Name           = 'Calico'
            Type           = 'L2Bridge'
            ManagementIP   = '10.251.0.3'
            ManagementIPv6 = '2001:db8:4295:b600:200:5eff:fe00:1'
            Subnets        = @(
                [pscustomobject]@{ AddressPrefix = '10.3.48.192/26'; GatewayAddress = '10.3.48.193' },
                [pscustomobject]@{ AddressPrefix = '2001:db8:4295:b601:200:5eff:fe00:3/122'; GatewayAddress = '2001:db8:4295:b601:200:5eff:fe00:4' }
            )
        }

        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $net -ExpectedManagementIP '10.251.0.3' -IPv6SupportEnabled $true |
            Should -BeFalse
    }

    It "allows dual-stack startup skip only with the explicit override" {
        $net = [pscustomobject]@{
            Name         = 'Calico'
            Type         = 'L2Bridge'
            ManagementIP = '10.251.0.3'
        }

        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $net -ExpectedManagementIP '10.251.0.3' -IPv6SupportEnabled $true -AllowDualStackStartupSkip $true |
            Should -BeTrue
    }

    It "returns true for an IPv4-only existing Calico L2Bridge with matching ManagementIP" {
        $net = [pscustomobject]@{
            Name         = 'Calico'
            Type         = 'L2Bridge'
            ManagementIP = '10.251.0.3'
        }

        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $net -ExpectedManagementIP '10.251.0.3' -IPv6SupportEnabled $false |
            Should -BeTrue
    }

    It "returns false when the existing bridge has the wrong ManagementIP" {
        $net = [pscustomobject]@{
            Name           = 'Calico'
            Type           = 'L2Bridge'
            ManagementIP   = '10.251.0.99'
            ManagementIPv6 = 'fd42:1234:1:0:200:5eff:fe00:1'
        }

        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $net -ExpectedManagementIP '10.251.0.3' |
            Should -BeFalse
    }

    It "returns false when there is no existing Calico bridge" {
        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $null -ExpectedManagementIP '10.251.0.3' |
            Should -BeFalse
    }

    It "returns false for a non-L2Bridge network with the same name and ManagementIP" {
        $net = [pscustomobject]@{
            Name         = 'Calico'
            Type         = 'Overlay'
            ManagementIP = '10.251.0.3'
        }

        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $net -ExpectedManagementIP '10.251.0.3' |
            Should -BeFalse
    }
}

Describe "Invoke-HnsHookServiceRestart" {

    It "restarts hns successfully without fallback" {
        InModuleScope $script:moduleName {
            Mock Restart-HnsService { }
            Mock Stop-RemoteAccessService { }
            Mock Stop-HnsService { }
            Mock Start-HnsService { }
            Mock Get-HnsService { [pscustomobject]@{ Status = 'Running' } }
            Mock Start-Sleep { }

            { Invoke-HnsHookServiceRestart -Attempts 1 -RunningTimeoutSeconds 1 } | Should -Not -Throw

            Assert-MockCalled Restart-HnsService -Times 1 -Exactly
            Assert-MockCalled Stop-RemoteAccessService -Times 0 -Exactly
            Assert-MockCalled Stop-HnsService -Times 0 -Exactly
            Assert-MockCalled Start-HnsService -Times 0 -Exactly
        }
    }

    It "falls back through RemoteAccess when Restart-Service hns fails" {
        InModuleScope $script:moduleName {
            Mock Restart-HnsService { throw "stop failed" }
            Mock Stop-RemoteAccessService { }
            Mock Stop-HnsService { }
            Mock Start-HnsService { }
            Mock Get-HnsService { [pscustomobject]@{ Status = 'Running' } }
            Mock Start-Sleep { }

            { Invoke-HnsHookServiceRestart -Attempts 1 -RunningTimeoutSeconds 1 } | Should -Not -Throw

            Assert-MockCalled Restart-HnsService -Times 1 -Exactly
            Assert-MockCalled Stop-RemoteAccessService -Times 1 -Exactly
            Assert-MockCalled Stop-HnsService -Times 1 -Exactly
            Assert-MockCalled Start-HnsService -Times 1 -Exactly
        }
    }

    It "retries transient fallback failures instead of crashlooping immediately" {
        InModuleScope $script:moduleName {
            $script:stopHnsCalls = 0
            Mock Restart-HnsService { throw "restart failed" }
            Mock Stop-RemoteAccessService { }
            Mock Stop-HnsService {
                $script:stopHnsCalls++
                if ($script:stopHnsCalls -eq 1) { throw "hns stop still pending" }
            }
            Mock Start-HnsService { }
            Mock Get-HnsService { [pscustomobject]@{ Status = 'Running' } }
            Mock Start-Sleep { }

            { Invoke-HnsHookServiceRestart -Attempts 2 -DelaySeconds 0 -RunningTimeoutSeconds 1 } | Should -Not -Throw

            Assert-MockCalled Restart-HnsService -Times 2 -Exactly
            Assert-MockCalled Start-HnsService -Times 1 -Exactly
        }
    }

    It "throws after bounded attempts when hns cannot be restarted" {
        InModuleScope $script:moduleName {
            Mock Restart-HnsService { throw "restart failed" }
            Mock Stop-RemoteAccessService { }
            Mock Stop-HnsService { throw "stop failed" }
            Mock Start-HnsService { }
            Mock Get-HnsService { [pscustomobject]@{ Status = 'Stopped' } }
            Mock Start-Sleep { }

            { Invoke-HnsHookServiceRestart -Attempts 2 -DelaySeconds 0 -RunningTimeoutSeconds 1 } |
                Should -Throw -ExpectedMessage '*hns did not restart after 2 attempts*'
        }
    }
}

Describe "Test-CalicoHnsNetworkNeedsStartupRecreate" {
    It "returns true for management NIC drift to a secondary adapter" {
        $net = [pscustomobject]@{
            Name           = 'Calico'
            Type           = 'L2Bridge'
            ManagementIP   = '10.251.0.24'
            ManagementIPv6 = 'fd42:1234:1:0:200:5eff:fe00:9'
        }

        Test-CalicoHnsNetworkNeedsStartupRecreate `
            -ExistingCalicoNetwork $net `
            -ExpectedManagementIP '10.251.0.3' `
            -ExpectedManagementIPv6 'fd42:1234:1:0:200:5eff:fe00:1' `
            -IPv6SupportEnabled $true |
            Should -BeTrue
    }

    It "returns false when the existing bridge already has the desired dual-stack management addresses" {
        $net = [pscustomobject]@{
            Name           = 'Calico'
            Type           = 'L2Bridge'
            ManagementIP   = '10.251.0.3'
            ManagementIPv6 = 'fd42:1234:1:0:200:5eff:fe00:1'
        }

        Test-CalicoHnsNetworkNeedsStartupRecreate `
            -ExistingCalicoNetwork $net `
            -ExpectedManagementIP '10.251.0.3' `
            -ExpectedManagementIPv6 'fd42:1234:1:0:200:5eff:fe00:1' `
            -IPv6SupportEnabled $true |
            Should -BeFalse
    }

    It "ignores IPv6 drift when IPv6 support is disabled" {
        $net = [pscustomobject]@{
            Name           = 'Calico'
            Type           = 'L2Bridge'
            ManagementIP   = '10.251.0.3'
            ManagementIPv6 = 'fd42:1234:1:0:200:5eff:fe00:9'
        }

        Test-CalicoHnsNetworkNeedsStartupRecreate `
            -ExistingCalicoNetwork $net `
            -ExpectedManagementIP '10.251.0.3' `
            -ExpectedManagementIPv6 'fd42:1234:1:0:200:5eff:fe00:1' `
            -IPv6SupportEnabled $false |
            Should -BeFalse
    }
}

# ---------------------------------------------------------------------
# Test-HnsManagementInterfaceAlias / Resolve-DesiredHnsManagement{IPv4,IPv6}
# Filter logic isolated from node-service.ps1 so we can validate every
# alias case the lifecycle produces:
#   * pre-vSwitch: bare "Ethernet" / "Ethernet 2" / etc.
#   * post-vSwitch: "vEthernet (Ethernet)" / "vEthernet (Ethernet 3)"
#   * existing or stale Calico vSwitch: "vEthernet (Calico)" /
#     "vEthernet (Calico_ep)" / "vEthernet (Calico-...)"
# vEthernet (anything-else) and other adapters must not match.
# ---------------------------------------------------------------------
Describe "Test-HnsManagementInterfaceAlias" {
    BeforeEach {
        $script:savedAddressPreference = $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = $null
    }

    AfterEach {
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = $script:savedAddressPreference
    }

    It "matches plain 'Ethernet'" {
        Test-HnsManagementInterfaceAlias 'Ethernet' | Should -BeTrue
    }
    It "matches 'Ethernet 2', 'Ethernet 3', etc." {
        Test-HnsManagementInterfaceAlias 'Ethernet 2' | Should -BeTrue
        Test-HnsManagementInterfaceAlias 'Ethernet 27' | Should -BeTrue
    }
    It "matches 'vEthernet (Ethernet)'" {
        Test-HnsManagementInterfaceAlias 'vEthernet (Ethernet)' | Should -BeTrue
    }
    It "matches 'vEthernet (Ethernet 3)'" {
        Test-HnsManagementInterfaceAlias 'vEthernet (Ethernet 3)' | Should -BeTrue
    }
    It "matches 'vEthernet (Calico)' (existing Calico vSwitch)" {
        # Lifecycle case: an existing Calico L2Bridge already has a host
        # vNIC by this name; the management address can sit on it.
        Test-HnsManagementInterfaceAlias 'vEthernet (Calico)' | Should -BeTrue
    }
    It "matches 'vEthernet (Calico_ep)' too" {
        # Bridge endpoint vNIC of an active Calico install; name shape
        # depends on Calico version. Conservative wildcard accepts both.
        Test-HnsManagementInterfaceAlias 'vEthernet (Calico_ep)' | Should -BeTrue
    }
    It "ranks plain Ethernet ahead of Calico and synthetic Ethernet vNICs" {
        Get-HnsManagementInterfaceRank 'Ethernet' | Should -BeLessThan (Get-HnsManagementInterfaceRank 'vEthernet (Calico)')
        Get-HnsManagementInterfaceRank 'Ethernet 3' | Should -BeLessThan (Get-HnsManagementInterfaceRank 'vEthernet (Ethernet 3)')
        Get-HnsManagementInterfaceRank 'vEthernet (Ethernet)' | Should -BeLessThan (Get-HnsManagementInterfaceRank 'vEthernet (Calico)')
        Get-HnsManagementInterfaceRank 'Ethernet' | Should -BeLessThan (Get-HnsManagementInterfaceRank 'vEthernet (Ethernet 2)')
    }
    It "ranks the moved management address on vEthernet (Ethernet) ahead of secondary NICs" {
        Get-HnsManagementAddressRank 'vEthernet (Ethernet)' | Should -BeLessThan (Get-HnsManagementAddressRank 'Ethernet 2')
        Get-HnsManagementAddressRank 'Ethernet' | Should -BeLessThan (Get-HnsManagementAddressRank 'vEthernet (Ethernet 2)')
        Get-HnsManagementAddressRank 'vEthernet (Ethernet 3)' | Should -BeLessThan (Get-HnsManagementAddressRank 'Ethernet 3')
        Get-HnsManagementAddressRank 'vEthernet (Ethernet)' | Should -BeLessThan (Get-HnsManagementAddressRank 'vEthernet (Calico)')
    }
    It "allows the management address preference order to be configured" {
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = 'Ethernet 2,vEthernet (Ethernet),Ethernet*'
        Get-HnsManagementAddressRank 'Ethernet 2' | Should -BeLessThan (Get-HnsManagementAddressRank 'vEthernet (Ethernet)')
    }
    It "rejects 'Loopback Pseudo-Interface 1'" {
        Test-HnsManagementInterfaceAlias 'Loopback Pseudo-Interface 1' | Should -BeFalse
    }
    It "rejects 'vEthernet (External)' (placeholder switch on another NIC)" {
        Test-HnsManagementInterfaceAlias 'vEthernet (External)' | Should -BeFalse
    }
    It "rejects 'Wi-Fi'" {
        Test-HnsManagementInterfaceAlias 'Wi-Fi' | Should -BeFalse
    }
}

Describe "Resolve-DesiredHnsManagementIPv6" {
    BeforeEach {
        $script:savedAddressPreference = $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = $null
    }

    AfterEach {
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = $script:savedAddressPreference
    }

    BeforeAll {
        # Stand-in for Get-NetIPAddress output. Only InterfaceAlias and
        # IPAddress are read by the function under test.
        $script:fakeAddrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 3'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:6' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 3'; IPAddress = '2001:db8:4295:b600:200:5eff:fe00:6' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 3'; IPAddress = 'fe80::200:5eff:fe00:6' },
            [pscustomobject]@{ InterfaceAlias = 'Loopback Pseudo-Interface 1'; IPAddress = '::1' }
        )
    }

    It "picks the prefix-matching ULA when both ULA and GUA are bound" {
        Resolve-DesiredHnsManagementIPv6 -Addresses $fakeAddrs -Prefix 'fd42:1234:1:0:' |
            Should -Be 'fd42:1234:1:0:200:5eff:fe00:6'
    }

    It "picks a GUA when the prefix matches a GUA prefix" {
        Resolve-DesiredHnsManagementIPv6 -Addresses $fakeAddrs -Prefix '2001:db8:4295:b600:' |
            Should -Be '2001:db8:4295:b600:200:5eff:fe00:6'
    }

    It "ignores fe80 link-local even when prefix matches" {
        # Pathological prefix that would match fe80; the function must
        # still skip it because link-local is not a valid Management IP.
        Resolve-DesiredHnsManagementIPv6 -Addresses $fakeAddrs -Prefix 'fe80::' |
            Should -BeNullOrEmpty
    }

    It "returns null when no address matches the requested prefix" {
        Resolve-DesiredHnsManagementIPv6 -Addresses $fakeAddrs -Prefix 'fc00::deadbeef:' |
            Should -BeNullOrEmpty
    }

    It "finds the address on vEthernet (Calico) when the address has migrated to an existing Calico vSwitch" {
        # Reproduces the failure mode: the only IPv6 in the prefix is on
        # vEthernet (Calico), not on any 'Ethernet*' alias. The previous
        # filter missed this and returned null, so no desired pair was
        # derived and the hook was never re-injected.
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico)'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:8' }
        )
        Resolve-DesiredHnsManagementIPv6 -Addresses $addrs -Prefix 'fd42:1234:1:0:' |
            Should -Be 'fd42:1234:1:0:200:5eff:fe00:8'
    }

    It "still prefers the management-NIC address over a vEthernet (Calico) address" {
        # Order in the returned list is the order Get-NetIPAddress
        # produces. Real systems list physical/vEthernet (Ethernet*)
        # before vEthernet (Calico*). 'Select -First 1' on a matching
        # list gives the management-NIC bind first when both are present.
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet)'; IPAddress = 'fd42:1234:1:0:aaaa::1' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico)';   IPAddress = 'fd42:1234:1:0:bbbb::2' }
        )
        Resolve-DesiredHnsManagementIPv6 -Addresses $addrs -Prefix 'fd42:1234:1:0:' |
            Should -Be 'fd42:1234:1:0:aaaa::1'
    }

    It "prefers the physical management NIC when a temporary vEthernet NIC has a matching ULA" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet 2)'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:9' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:1' }
        )
        Resolve-DesiredHnsManagementIPv6 -Addresses $addrs -Prefix 'fd42:1234:1:0:' |
            Should -Be 'fd42:1234:1:0:200:5eff:fe00:1'
    }

    It "models a stale secondary-adapter HNS bridge and keeps selecting the management ULA" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '2001:db8:4298:3b00:200:5eff:fe00:1' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:1' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico_ep)'; IPAddress = '2001:db8:4298:3b01:200:5eff:fe00:5' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet 2)'; IPAddress = '2001:db8:4298:3b00:200:5eff:fe00:9' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet 2)'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:9' }
        )
        Resolve-DesiredHnsManagementIPv6 -Addresses $addrs -Prefix 'fd42:1234:1:0:' |
            Should -Be 'fd42:1234:1:0:200:5eff:fe00:1'
    }

    It "uses the canonical management vNIC after Hyper-V moves the management ULA" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:9' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet)'; IPAddress = 'fd42:1234:1:0:200:5eff:fe00:1' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico_ep)'; IPAddress = '2001:db8:4298:3b01:200:5eff:fe00:5' }
        )
        Resolve-DesiredHnsManagementIPv6 -Addresses $addrs -Prefix 'fd42:1234:1:0:' |
            Should -Be 'fd42:1234:1:0:200:5eff:fe00:1'
    }
}

Describe "Resolve-DesiredHnsManagementIPv4" {
    BeforeEach {
        $script:savedAddressPreference = $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = $null
    }

    AfterEach {
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = $script:savedAddressPreference
    }

    It "picks the IPv4 inside the requested CIDR" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 3'; IPAddress = '10.251.0.180' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = '10.0.2.15' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be '10.251.0.180'
    }

    It "prefers the physical management NIC when a temporary vEthernet NIC is also in the CIDR" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet 2)'; IPAddress = '10.251.0.24' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '10.251.0.3' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be '10.251.0.3'
    }

    It "models a stale secondary-adapter HNS bridge and keeps selecting the management IPv4" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '10.251.0.3' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico_ep)'; IPAddress = '10.3.48.194' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet 2)'; IPAddress = '10.251.0.24' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be '10.251.0.3'
    }

    It "uses the canonical management vNIC after Hyper-V moves the management IPv4" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = '10.251.0.24' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet)'; IPAddress = '10.251.0.3' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico_ep)'; IPAddress = '10.3.48.194' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be '10.251.0.3'
    }

    It "honours a configured management address preference" {
        $env:CALICO_HNS_MGMT_ADDRESS_INTERFACE_PREFERENCE = 'Ethernet 2,vEthernet (Ethernet),Ethernet*'
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = '10.251.0.24' },
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet)'; IPAddress = '10.251.0.3' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be '10.251.0.24'
    }

    It "skips APIPA (169.254.x.y)" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '169.254.1.1' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '169.254.0.0/16' |
            Should -BeNullOrEmpty
    }

    It "skips loopback (127.0.0.1)" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Loopback Pseudo-Interface 1'; IPAddress = '127.0.0.1' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '127.0.0.0/8' |
            Should -BeNullOrEmpty
    }

    It "finds an address on vEthernet (Calico) when management IP has migrated there" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico)'; IPAddress = '10.251.0.11' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be '10.251.0.11'
    }

    It "returns null on a malformed CIDR" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '10.251.0.180' }
        )
        Resolve-DesiredHnsManagementIPv4 -Addresses $addrs -NetworkCIDR 'not-a-cidr' |
            Should -BeNullOrEmpty
    }
}

Describe "Test-HnsManagementIPAddressMatchesAutodetection" {
    It "accepts a persisted IPv4 management address inside the current CIDR" {
        Test-HnsManagementIPAddressMatchesAutodetection `
            -IPAddress '10.251.0.180' `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -AddressFamily IPv4 |
            Should -BeTrue
    }

    It "rejects a persisted IPv4 management address from the old kind bridge CIDR" {
        Test-HnsManagementIPAddressMatchesAutodetection `
            -IPAddress '172.21.0.180' `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -AddressFamily IPv4 |
            Should -BeFalse
    }

    It "accepts a persisted IPv6 management address inside the current prefix" {
        Test-HnsManagementIPAddressMatchesAutodetection `
            -IPAddress '2001:db8:4298:3b00:200:5eff:fe00:6' `
            -AutodetectionMethod 'cidr=2001:db8:4298:3b00::/64' `
            -AddressFamily IPv6 |
            Should -BeTrue
    }

    It "rejects a persisted IPv6 management address outside the current prefix" {
        Test-HnsManagementIPAddressMatchesAutodetection `
            -IPAddress 'fc00:f853:ccd:e793::180' `
            -AutodetectionMethod 'cidr=2001:db8:4298:3b00::/64' `
            -AddressFamily IPv6 |
            Should -BeFalse
    }
}

Describe "Test-HnsManagementIPAddressIsAssigned" {
    It "accepts a persisted IPv6 management address that is currently assigned" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = '2001:db8:4298:3b00:200:5eff:fe00:6' }
        )

        Test-HnsManagementIPAddressIsAssigned `
            -IPAddress '2001:db8:4298:3b00:200:5eff:fe00:6' `
            -Addresses $addrs `
            -AddressFamily IPv6 |
            Should -BeTrue
    }

    It "rejects a same-prefix persisted IPv6 management address that is no longer assigned" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = '2001:db8:4298:3b00:200:5eff:fe00:6' }
        )

        Test-HnsManagementIPAddressIsAssigned `
            -IPAddress '2001:db8:4298:3b00:200:5eff:fe00:2' `
            -Addresses $addrs `
            -AddressFamily IPv6 |
            Should -BeFalse
    }

    It "ignores matching addresses on non-management interfaces" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Loopback Pseudo-Interface 1'; IPAddress = '10.251.0.180' }
        )

        Test-HnsManagementIPAddressIsAssigned `
            -IPAddress '10.251.0.180' `
            -Addresses $addrs `
            -AddressFamily IPv4 |
            Should -BeFalse
    }
}

Describe "Resolve-HnsManagementInterfaceAlias" {

    It "returns the InterfaceAlias of the first matching IPv4 (physical NIC pre-vSwitch)" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 3'; IPAddress = '10.251.0.180' }
        )
        Resolve-HnsManagementInterfaceAlias -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be 'Ethernet 3'
    }

    It "returns the physical management NIC when a temporary vEthernet NIC is also in the CIDR" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Ethernet 2)'; IPAddress = '10.251.0.24' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '10.251.0.3' }
        )
        Resolve-HnsManagementInterfaceAlias -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be 'Ethernet'
    }

    It "returns 'vEthernet (Calico)' when the management IP has migrated there" {
        # Reproduces the case where an existing Calico vSwitch holds
        # the management IPv4. The previous filter (Ethernet*/vEthernet
        # (Ethernet*)) missed this, External create fell through to the
        # no-AdapterName path and HNS auto-pick failed.
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'vEthernet (Calico)'; IPAddress = '10.251.0.11' }
        )
        Resolve-HnsManagementInterfaceAlias -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be 'vEthernet (Calico)'
    }

    It "ignores out-of-band NICs with addresses outside the requested CIDR" {
        # A virtualization host's user-mode-NAT or out-of-band management
        # NIC commonly has a 10.0.x.y address. We must NOT bind External
        # to that one.
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = '10.0.2.15' },
            [pscustomobject]@{ InterfaceAlias = 'Ethernet 3'; IPAddress = '10.251.0.180' }
        )
        Resolve-HnsManagementInterfaceAlias -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -Be 'Ethernet 3'
    }

    It "returns null when nothing matches" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '192.168.1.1' }
        )
        Resolve-HnsManagementInterfaceAlias -Addresses $addrs -NetworkCIDR '10.251.0.0/24' |
            Should -BeNullOrEmpty
    }

    It "returns null on a malformed CIDR" {
        $addrs = @(
            [pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = '10.251.0.180' }
        )
        Resolve-HnsManagementInterfaceAlias -Addresses $addrs -NetworkCIDR 'garbage' |
            Should -BeNullOrEmpty
    }
}

Describe "Test-IsCalicoManagedVMSwitch" {

    It "matches 'External' (Calico's placeholder switch)" {
        Test-IsCalicoManagedVMSwitch -Name 'External' | Should -BeTrue
    }
    It "matches 'Calico' (the main bridge name)" {
        Test-IsCalicoManagedVMSwitch -Name 'Calico' | Should -BeTrue
    }
    It "matches 'Calico_<id>' suffixes (per-pod endpoints during transient states)" {
        Test-IsCalicoManagedVMSwitch -Name 'Calico_aabbccddeeff' | Should -BeTrue
    }
    It "matches 'Calico-<id>' suffixes for upgrade flows" {
        Test-IsCalicoManagedVMSwitch -Name 'Calico-old' | Should -BeTrue
    }
    It "rejects 'CalicoExternal-Hyper-V' (foreign user-created switch)" {
        # Filter is intentionally narrow — anything that doesn't start
        # with 'Calico_' or 'Calico-' (or equal exactly Calico/External)
        # is left alone. A user-created switch named CalicoTest, Default
        # Switch, Hyper-V Switch etc. must NOT be collected by the
        # orphan-vSwitch cleanup.
        Test-IsCalicoManagedVMSwitch -Name 'CalicoTest' | Should -BeFalse
    }
    It "rejects 'Default Switch' (built-in NAT switch)" {
        Test-IsCalicoManagedVMSwitch -Name 'Default Switch' | Should -BeFalse
    }
    It "rejects 'Hyper-V Switch'" {
        Test-IsCalicoManagedVMSwitch -Name 'Hyper-V Switch' | Should -BeFalse
    }
}

# ---------------------------------------------------------------------
# Test-IsBrokenCalicoVMSwitch — predicate that distinguishes a healthy
# External vSwitch bound to a physical NIC from the half-created state
# left behind by an HCN_E_ADAPTER_NOT_FOUND mid-create. networkNeedsRecreate
# alone (subnet match check) is not enough; this fills the gap so a
# Calico HNS network that LOOKS healthy at the HNS layer but has a
# broken underlying vSwitch is actively wiped and rebuilt.
# ---------------------------------------------------------------------
Describe "Test-IsBrokenCalicoVMSwitch" {

    It "returns true when no vSwitch is supplied (HNS network has no Hyper-V switch)" {
        Test-IsBrokenCalicoVMSwitch -Switch $null | Should -BeTrue
    }

    It "returns true when SwitchType is Private (failed bind)" {
        $sw = [pscustomobject]@{
            Name = 'Calico'
            SwitchType = 'Private'
            NetAdapterInterfaceDescription = ''
        }
        Test-IsBrokenCalicoVMSwitch -Switch $sw | Should -BeTrue
    }

    It "returns true when SwitchType is Internal" {
        $sw = [pscustomobject]@{
            Name = 'Calico'
            SwitchType = 'Internal'
            NetAdapterInterfaceDescription = ''
        }
        Test-IsBrokenCalicoVMSwitch -Switch $sw | Should -BeTrue
    }

    It "returns true when SwitchType=External but NetAdapterInterfaceDescription is empty" {
        # The crucial "Calico HNS network reports L2Bridge with right
        # subnets, but its vSwitch is not actually wired to a NIC"
        # case. Get-VMSwitch on the affected host shows External but no
        # adapter binding.
        $sw = [pscustomobject]@{
            Name = 'Calico'
            SwitchType = 'External'
            NetAdapterInterfaceDescription = ''
        }
        Test-IsBrokenCalicoVMSwitch -Switch $sw | Should -BeTrue
    }

    It "returns true when NetAdapterInterfaceDescription is whitespace only" {
        $sw = [pscustomobject]@{
            Name = 'Calico'
            SwitchType = 'External'
            NetAdapterInterfaceDescription = '   '
        }
        Test-IsBrokenCalicoVMSwitch -Switch $sw | Should -BeTrue
    }

    It "returns false when vSwitch is healthy External + bound to a NIC" {
        $sw = [pscustomobject]@{
            Name = 'Calico'
            SwitchType = 'External'
            NetAdapterInterfaceDescription = 'Killer E3100G 2.5 Gigabit Ethernet Controller'
        }
        Test-IsBrokenCalicoVMSwitch -Switch $sw | Should -BeFalse
    }

    It "returns false for an Intel-class NIC binding (any non-empty value passes)" {
        $sw = [pscustomobject]@{
            Name = 'Calico'
            SwitchType = 'External'
            NetAdapterInterfaceDescription = 'Intel(R) 82574L Gigabit Network Connection'
        }
        Test-IsBrokenCalicoVMSwitch -Switch $sw | Should -BeFalse
    }
}

# ---------------------------------------------------------------------
# Get-CalicoHnsHookPaths — single source of truth for every host path
# the hns-ipv6 hook + injector touch. node-service.ps1 calls it once;
# any future debugging tool calls it instead of hardcoding the
# literals.  Each path is overridable via an env var named after the
# field.  These tests guarantee the env-var contract is honoured.
# ---------------------------------------------------------------------
Describe "Get-CalicoHnsHookPaths" {

    BeforeEach {
        # Snapshot env so leakage between cases is explicit.
        $script:savedEnv = @{}
        foreach ($k in @(
            'CALICO_HNS_HOOK_INSTALL_DIR',
            'CALICO_HNS_HOOK_DLL_PATH',
            'CALICO_HNS_HOOK_INJECTOR_PATH',
            'CALICO_HNS_HOOK_MARKER_PATH',
            'CALICO_HNS_HOOK_CFG_PATH',
            'CALICO_HNS_HOOK_LOG_PATH'))
        {
            $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
            [Environment]::SetEnvironmentVariable($k, $null, 'Process')
        }
    }
    AfterEach {
        foreach ($k in $savedEnv.Keys) {
            [Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
        }
    }

    It "defaults match the historical hardcoded values when no env vars set" {
        $p = Get-CalicoHnsHookPaths
        $p.InstallDir   | Should -Be 'C:\opt\calico-hns-ipv6'
        $p.DllPath      | Should -Be 'C:\opt\calico-hns-ipv6\hns-ipv6-hook.dll'
        $p.InjectorPath | Should -Be 'C:\opt\calico-hns-ipv6\hns-ipv6-injector.exe'
        $p.MarkerPath   | Should -Be 'C:\opt\calico-hns-ipv6\injected.flag'
        $p.CfgPath      | Should -Be 'C:\CalicoWindows\hns-ipv6-hook.cfg'
        # The new default — relocated from C:\hns-ipv6-hook.log per
        # the standard /var/log/<component> convention.
        $p.LogPath      | Should -Be 'C:\var\log\calico\hook.log'
    }

    It "InstallDir override propagates to DllPath / InjectorPath / MarkerPath" {
        # The most common operator override: relocate the install dir
        # so the DLL, injector, and marker all live under a custom path.
        # CfgPath and LogPath are independent (separate env vars) so
        # they retain their defaults.
        $env:CALICO_HNS_HOOK_INSTALL_DIR = 'D:\calico\hook'
        $p = Get-CalicoHnsHookPaths
        $p.InstallDir   | Should -Be 'D:\calico\hook'
        $p.DllPath      | Should -Be 'D:\calico\hook\hns-ipv6-hook.dll'
        $p.InjectorPath | Should -Be 'D:\calico\hook\hns-ipv6-injector.exe'
        $p.MarkerPath   | Should -Be 'D:\calico\hook\injected.flag'
        $p.CfgPath      | Should -Be 'C:\CalicoWindows\hns-ipv6-hook.cfg'
        $p.LogPath      | Should -Be 'C:\var\log\calico\hook.log'
    }

    It "individual path overrides win over InstallDir-derived defaults" {
        # An operator who wants the DLL at one path but the injector at
        # another (e.g. WDAC code-integrity rules force the injector
        # somewhere else). The per-path env vars take full precedence.
        $env:CALICO_HNS_HOOK_INSTALL_DIR  = 'D:\calico\hook'
        $env:CALICO_HNS_HOOK_DLL_PATH     = 'D:\sigs\calico-hook.dll'
        $env:CALICO_HNS_HOOK_INJECTOR_PATH = 'D:\bin\calico-injector.exe'
        $env:CALICO_HNS_HOOK_MARKER_PATH  = 'E:\state\calico-hook-marker'
        $p = Get-CalicoHnsHookPaths
        $p.InstallDir   | Should -Be 'D:\calico\hook'
        $p.DllPath      | Should -Be 'D:\sigs\calico-hook.dll'
        $p.InjectorPath | Should -Be 'D:\bin\calico-injector.exe'
        $p.MarkerPath   | Should -Be 'E:\state\calico-hook-marker'
    }

    It "CfgPath override is honoured even though it requires a matching DLL rebuild" {
        # The DLL's cfg file path is a compile-time constant
        # (DEFAULT_CFG_PATH in hook.c) — overriding this env var
        # tells node-service.ps1 + the injector where to *write* the
        # cfg, but a custom-built DLL must read from the same path.
        # We don't enforce that coupling here; we just confirm the
        # env var actually changes the resolved path.
        $env:CALICO_HNS_HOOK_CFG_PATH = 'D:\hook\my.cfg'
        (Get-CalicoHnsHookPaths).CfgPath | Should -Be 'D:\hook\my.cfg'
    }

    It "LogPath override moves the diagnostic log to an operator-chosen path" {
        # The runtime-overridable knob — DLL reads "log=<path>" from
        # the cfg file the injector writes, so changing this env var
        # is sufficient (no rebuild).
        $env:CALICO_HNS_HOOK_LOG_PATH = 'D:\logs\calico-hook-2026-05-06.log'
        (Get-CalicoHnsHookPaths).LogPath | Should -Be 'D:\logs\calico-hook-2026-05-06.log'
    }
}

Describe "Get-CalicoHnsHookPaths log fallthrough" {

    BeforeEach {
        $script:savedHookLog = [Environment]::GetEnvironmentVariable('CALICO_HNS_HOOK_LOG_PATH', 'Process')
        $script:savedLogDir  = [Environment]::GetEnvironmentVariable('CALICO_LOG_DIR', 'Process')
        [Environment]::SetEnvironmentVariable('CALICO_HNS_HOOK_LOG_PATH', $null, 'Process')
        [Environment]::SetEnvironmentVariable('CALICO_LOG_DIR', $null, 'Process')
    }
    AfterEach {
        [Environment]::SetEnvironmentVariable('CALICO_HNS_HOOK_LOG_PATH', $script:savedHookLog, 'Process')
        [Environment]::SetEnvironmentVariable('CALICO_LOG_DIR', $script:savedLogDir, 'Process')
    }

    It "uses CALICO_HNS_HOOK_LOG_PATH when set, ignoring CALICO_LOG_DIR" {
        $env:CALICO_LOG_DIR = 'C:\CalicoWindows\logs'
        $env:CALICO_HNS_HOOK_LOG_PATH = 'D:\custom\hook.log'
        (Get-CalicoHnsHookPaths).LogPath | Should -Be 'D:\custom\hook.log'
    }

    It "honours CALICO_LOG_DIR by writing hook.log under it when CALICO_HNS_HOOK_LOG_PATH is unset" {
        # Respects the existing Calico Windows log-dir convention:
        # in legacy NSSM installs CALICO_LOG_DIR defaults to
        # C:\CalicoWindows\logs and all calico-{node,felix,confd}.log
        # files live there. The hook log joins that root rather than
        # spraying logs across two trees.
        $env:CALICO_LOG_DIR = 'C:\CalicoWindows\logs'
        (Get-CalicoHnsHookPaths).LogPath | Should -Be 'C:\CalicoWindows\logs\hook.log'
    }

    It "falls back to the new /var/log/calico convention when neither var is set" {
        # HPC mode does not set CALICO_LOG_DIR (calico-{node,felix,confd}
        # log to stdout, captured by kubelet at C:\var\log\pods\...).
        # The hook DLL runs in svchost-hns where stdout isn't usable,
        # so it needs an on-disk path. The default mirrors the Linux
        # /var/log/calico convention.
        (Get-CalicoHnsHookPaths).LogPath | Should -Be 'C:\var\log\calico\hook.log'
    }
}

# ---------------------------------------------------------------------
# Test-RRASNeedsBootstrap — predicate that decides whether the calico-node
# pod's startup must run Install-RemoteAccess -VpnType RoutingOnly. The
# bug this catches: the playbook installs the Routing/RemoteAccess
# Windows features but doesn't run Install-RemoteAccess; without that
# step the RemoteAccess service stays Disabled, confd's Add-BgpRouter
# silently fails, and Pod->ClusterIP TCP from Windows pods times out
# silently because no Linux backend has a route back to the Windows
# pod /26.
# ---------------------------------------------------------------------
Describe "Test-RRASNeedsBootstrap" {

    It "returns true when the RemoteAccess service object is null (feature missing)" {
        # Get-Service -Name RemoteAccess on a host without the feature
        # raises an error; the caller catches it and passes $null.
        Test-RRASNeedsBootstrap -Service $null | Should -BeTrue
    }

    It "returns true when StartType=Disabled (Install-RemoteAccess never run)" {
        # The exact state every Windows worker is in immediately after
        # the playbook's win_feature step (RemoteAccess + Routing
        # installed but LAN routing not yet configured).
        $svc = [pscustomobject]@{ Name='RemoteAccess'; StartType='Disabled'; Status='Stopped' }
        Test-RRASNeedsBootstrap -Service $svc | Should -BeTrue
    }

    It "returns true when StartType=Manual but Status=Stopped" {
        # Service was configured at some point but isn't running.
        # Bootstrap re-runs Install-RemoteAccess + Start-Service.
        $svc = [pscustomobject]@{ Name='RemoteAccess'; StartType='Manual'; Status='Stopped' }
        Test-RRASNeedsBootstrap -Service $svc | Should -BeTrue
    }

    It "returns false when StartType=Manual + Status=Running" {
        $svc = [pscustomobject]@{ Name='RemoteAccess'; StartType='Manual'; Status='Running' }
        Test-RRASNeedsBootstrap -Service $svc | Should -BeFalse
    }

    It "returns false when StartType=Automatic + Status=Running (steady state)" {
        $svc = [pscustomobject]@{ Name='RemoteAccess'; StartType='Automatic'; Status='Running' }
        Test-RRASNeedsBootstrap -Service $svc | Should -BeFalse
    }

    It "returns true when service is running but LAN routing is known absent" {
        $svc = [pscustomobject]@{ Name='RemoteAccess'; StartType='Automatic'; Status='Running' }
        Test-RRASNeedsBootstrap -Service $svc -RoutingConfigured $false | Should -BeTrue
    }

    It "returns false when service is running and LAN routing is known present" {
        $svc = [pscustomobject]@{ Name='RemoteAccess'; StartType='Automatic'; Status='Running' }
        Test-RRASNeedsBootstrap -Service $svc -RoutingConfigured $true | Should -BeFalse
    }
}

Describe "Test-RRASRoutingConfigured" {
    It "returns true when Get-RemoteAccess reports RoutingStatus=Installed" {
        InModuleScope $script:moduleName {
            function Get-RemoteAccess { [pscustomobject]@{ RoutingStatus = 'Installed' } }
            Test-RRASRoutingConfigured | Should -BeTrue
            Remove-Item Function:\Get-RemoteAccess
        }
    }

    It "returns true when Get-RemoteAccess reports LanRoutingStatus=Enabled" {
        InModuleScope $script:moduleName {
            function Get-RemoteAccess { [pscustomobject]@{ LanRoutingStatus = 'Enabled' } }
            Test-RRASRoutingConfigured | Should -BeTrue
            Remove-Item Function:\Get-RemoteAccess
        }
    }

    It "returns false when Get-RemoteAccess reports RoutingStatus=Uninstalled" {
        InModuleScope $script:moduleName {
            function Get-RemoteAccess { [pscustomobject]@{ RoutingStatus = 'Uninstalled' } }
            Test-RRASRoutingConfigured | Should -BeFalse
            Remove-Item Function:\Get-RemoteAccess
        }
    }

    It "returns null when Get-RemoteAccess is unavailable" {
        InModuleScope $script:moduleName {
            Test-RRASRoutingConfigured | Should -BeNullOrEmpty
        }
    }
}

Describe "node-service complete-startup manager" {
    BeforeAll {
        $script:nodeService = Get-Content -Raw -Path (Join-Path $PSScriptRoot '../CalicoWindows/node/node-service.ps1')
    }

    It "starts calico-node.exe -complete-startup in the background" {
        $script:nodeService | Should -Match 'function Start-CompleteStartupManager'
        $script:nodeService | Should -Match 'Start-Process -NoNewWindow .*calico-node\.exe -ArgumentList "-complete-startup"'
    }

    It "guards against duplicate complete-startup processes" {
        $script:nodeService | Should -Match 'function Get-CompleteStartupPid'
        $script:nodeService | Should -Match 'function Ensure-CompleteStartupManager'
        $script:nodeService | Should -Match 'if \(-not \$\(Get-CompleteStartupPid\)\)'
    }

    It "marks networking available after both skipped and successful startup paths" {
        ([regex]::Matches($script:nodeService, 'Ensure-CompleteStartupManager')).Count | Should -BeGreaterOrEqual 3
        $script:nodeService | Should -Match 'Calico node initialisation skipped[\s\S]*?Ensure-CompleteStartupManager'
        $script:nodeService | Should -Match 'Calico node initialisation succeeded[\s\S]*?Ensure-CompleteStartupManager'
    }
}

Describe "Read-PersistedManagementPair" {
    It "returns nulls when the file does not exist" {
        $pair = Read-PersistedManagementPair -Path (Join-Path $TestDrive 'missing.env')
        $pair.V4 | Should -BeNullOrEmpty
        $pair.V6 | Should -BeNullOrEmpty
    }

    It "parses a v4+v6 pair" {
        $p = Join-Path $TestDrive 'pair.env'
        Set-Content -Path $p -Value "10.251.0.3`tfd42:1234:1:0:200:5eff:fe00:1" -Encoding ASCII
        $pair = Read-PersistedManagementPair -Path $p
        $pair.V4 | Should -Be '10.251.0.3'
        $pair.V6 | Should -Be 'fd42:1234:1:0:200:5eff:fe00:1'
    }

    It "parses a v4-only pair with empty v6 side" {
        $p = Join-Path $TestDrive 'pair4.env'
        Set-Content -Path $p -Value "10.251.0.3`t" -Encoding ASCII
        $pair = Read-PersistedManagementPair -Path $p
        $pair.V4 | Should -Be '10.251.0.3'
        $pair.V6 | Should -BeNullOrEmpty
    }
}

Describe "Test-IPAddressFamily" {
    It "classifies IPv4" {
        Test-IPAddressFamily -IPAddress '10.251.0.3' -AddressFamily IPv4 | Should -BeTrue
        Test-IPAddressFamily -IPAddress '10.251.0.3' -AddressFamily IPv6 | Should -BeFalse
    }
    It "classifies IPv6" {
        Test-IPAddressFamily -IPAddress 'fd42:1234:1::1' -AddressFamily IPv6 | Should -BeTrue
        Test-IPAddressFamily -IPAddress 'fd42:1234:1::1' -AddressFamily IPv4 | Should -BeFalse
    }
    It "rejects garbage and empty input" {
        Test-IPAddressFamily -IPAddress '' -AddressFamily IPv4 | Should -BeFalse
        Test-IPAddressFamily -IPAddress 'not-an-ip' -AddressFamily IPv4 | Should -BeFalse
    }
}

Describe "Resolve-DesiredHnsManagementAddress" {
    BeforeAll {
        # NetIPAddress-shaped helpers. "Ethernet" is the management NIC,
        # "Ethernet 2" the USB NIC in the same subnet (node-003 layout).
        $script:mgmtAddr = [pscustomobject]@{ InterfaceAlias = 'Ethernet';   IPAddress = '10.251.0.3' }
        $script:usbAddr  = [pscustomobject]@{ InterfaceAlias = 'Ethernet 2'; IPAddress = '10.251.0.24' }
        $script:noSleep  = { param($s) }
    }

    It "returns the explicit desired address immediately without assignment checks" {
        $r = Resolve-DesiredHnsManagementAddress -AddressFamily IPv4 `
            -ExplicitDesired '10.251.0.99' -NodeIP '10.251.0.3' -PersistedDesired '10.251.0.3' `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -SnapshotProvider { @() } -DeadlineSeconds 0 -SleepFunction $script:noSleep
        $r.Address | Should -Be '10.251.0.99'
        $r.Source | Should -Be 'explicit'
    }

    It "prefers the kubelet node IP over the persisted pair" {
        $r = Resolve-DesiredHnsManagementAddress -AddressFamily IPv4 `
            -NodeIP '10.251.0.3' -PersistedDesired '10.251.0.24' `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -SnapshotProvider { @($script:mgmtAddr, $script:usbAddr) } `
            -DeadlineSeconds 0 -SleepFunction $script:noSleep
        $r.Address | Should -Be '10.251.0.3'
        $r.Source | Should -Be 'node-ip'
    }

    It "waits for a temporarily-unassigned persisted address instead of falling back (the node-003 USB-NIC brick)" {
        # First two snapshots only show the USB NIC (management NIC re-binding
        # after boot/HNS restart); the third shows the management NIC again.
        $script:calls = 0
        $provider = {
            $script:calls++
            if ($script:calls -ge 3) { @($script:mgmtAddr, $script:usbAddr) } else { @($script:usbAddr) }
        }
        $r = Resolve-DesiredHnsManagementAddress -AddressFamily IPv4 `
            -PersistedDesired '10.251.0.3' `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -SnapshotProvider $provider `
            -DeadlineSeconds 30 -PollSeconds 3 -SleepFunction $script:noSleep
        $r.Address | Should -Be '10.251.0.3'
        $r.Source | Should -Be 'persisted'
        $r.WaitedSeconds | Should -BeGreaterThan 0
    }

    It "falls back to cidr autodetection only after the deadline expires" {
        $script:sleptTotal = 0
        $sleepCounter = { param($s) $script:sleptTotal += $s }
        $r = Resolve-DesiredHnsManagementAddress -AddressFamily IPv4 `
            -PersistedDesired '10.251.0.3' `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -SnapshotProvider { @($script:usbAddr) } `
            -DeadlineSeconds 12 -PollSeconds 5 -SleepFunction $sleepCounter
        $r.Address | Should -Be '10.251.0.24'
        $r.Source | Should -Be 'cidr'
        $r.WaitedSeconds | Should -Be 12
        $script:sleptTotal | Should -Be 12
    }

    It "skips the wait entirely when there is no waitable candidate (first boot)" {
        $script:slept = $false
        $r = Resolve-DesiredHnsManagementAddress -AddressFamily IPv4 `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -SnapshotProvider { @($script:mgmtAddr) } `
            -DeadlineSeconds 120 -SleepFunction { param($s) $script:slept = $true }
        $r.Address | Should -Be '10.251.0.3'
        $r.Source | Should -Be 'cidr'
        $r.WaitedSeconds | Should -Be 0
        $script:slept | Should -BeFalse
    }

    It "ignores a node IP outside the autodetection cidr" {
        $r = Resolve-DesiredHnsManagementAddress -AddressFamily IPv4 `
            -NodeIP '192.168.1.5' `
            -AutodetectionMethod 'cidr=10.251.0.0/24' `
            -SnapshotProvider { @($script:mgmtAddr) } `
            -DeadlineSeconds 0 -SleepFunction $script:noSleep
        $r.Address | Should -Be '10.251.0.3'
        $r.Source | Should -Be 'cidr'
    }

    It "ignores a node IP of the wrong address family" {
        $r = Resolve-DesiredHnsManagementAddress -AddressFamily IPv6 `
            -NodeIP '10.251.0.3' -PersistedDesired 'fd42:1234:1::5194' `
            -AutodetectionMethod 'cidr=fd42:1234:1::/64' `
            -SnapshotProvider { @([pscustomobject]@{ InterfaceAlias = 'Ethernet'; IPAddress = 'fd42:1234:1::5194' }) } `
            -DeadlineSeconds 0 -SleepFunction $script:noSleep
        $r.Address | Should -Be 'fd42:1234:1::5194'
        $r.Source | Should -Be 'persisted'
    }
}

Describe "node-service management pair resolution call sites" {
    BeforeAll {
        $script:nodeServiceSrc = Get-Content -Raw -Path (Join-Path $PSScriptRoot '../CalicoWindows/node/node-service.ps1')
    }

    It "defines the shared Resolve-CurrentDesiredManagementPair helper" {
        $script:nodeServiceSrc | Should -Match 'function Resolve-CurrentDesiredManagementPair'
        $script:nodeServiceSrc | Should -Match 'CALICO_MGMT_PAIR_WAIT_SECONDS'
        $script:nodeServiceSrc | Should -Match '-NodeIP \$env:NODE_IP'
    }

    It "uses the shared helper at all three decision sites" {
        ([regex]::Matches($script:nodeServiceSrc, 'Resolve-CurrentDesiredManagementPair')).Count | Should -BeGreaterOrEqual 4
        # No site may derive the desired pair from a raw one-shot snapshot anymore.
        $script:nodeServiceSrc | Should -Not -Match 'Resolve-DesiredHnsManagementIPv4 -Addresses \(Get-NetIPAddress'
        $script:nodeServiceSrc | Should -Not -Match 'Resolve-DesiredHnsManagementIPv6 -Addresses \(Get-NetIPAddress'
    }

    It "warns loudly before overwriting the persisted pair" {
        $script:nodeServiceSrc | Should -Match 'OVERWRITING persisted management pair'
    }
}

Describe "Get-RenderedBgpPeerNames" {
    It "returns empty for a missing file" {
        Get-RenderedBgpPeerNames -PeeringsPath (Join-Path $TestDrive 'nope.ps1') | Should -HaveCount 0
    }

    It "parses peer names out of a rendered peerings.ps1" {
        $p = Join-Path $TestDrive 'peerings.ps1'
        @'
$local_ip = "10.251.0.11"
$peerings =
    # IPv4 is enabled on this node.
    @{ Name = "Mesh_10_2_0_3"; IP = "10.251.0.3"; AS = 65414 },
    @{ Name = "Mesh6_fd42_1234_1_0_1"; IP = "fd42:1234:1::1"; LocalIP = "fd42:1234:1::2"; AS = 65414 },
    @{ Name = "Global_10_2_0_1"; IP = "10.251.0.1"; AS = 65000; KeepOriginalNextHop = $true },
    @{}
'@ | Set-Content -Path $p -Encoding ASCII
        $names = Get-RenderedBgpPeerNames -PeeringsPath $p
        $names | Should -Be @('Mesh_10_2_0_3', 'Mesh6_fd42_1234_1_0_1', 'Global_10_2_0_1')
    }

    It "returns empty for a rendered file with no peers (IPv4 disabled)" {
        $p = Join-Path $TestDrive 'peerings-empty.ps1'
        "`$peerings =`n    @{}" | Set-Content -Path $p -Encoding ASCII
        Get-RenderedBgpPeerNames -PeeringsPath $p | Should -HaveCount 0
    }
}

Describe "Get-BgpPeerDrift" {
    It "reports no drift when sets match" {
        $d = Get-BgpPeerDrift -RenderedPeerNames @('Mesh_10_2_0_3', 'Global_10_2_0_1') -ActualPeerNames @('Global_10_2_0_1', 'Mesh_10_2_0_3')
        $d.Missing | Should -HaveCount 0
        $d.Extra | Should -HaveCount 0
    }

    It "reports every rendered peer missing when RRAS has none (the node-005 wipe)" {
        $d = Get-BgpPeerDrift -RenderedPeerNames @('Mesh_10_2_0_3', 'Global_10_2_0_1') -ActualPeerNames @()
        $d.Missing | Should -Be @('Mesh_10_2_0_3', 'Global_10_2_0_1')
        $d.Extra | Should -HaveCount 0
    }

    It "reports stale confd-managed peers as extra but ignores operator peers" {
        $d = Get-BgpPeerDrift -RenderedPeerNames @('Mesh_10_2_0_3') -ActualPeerNames @('Mesh_10_2_0_3', 'Mesh_10_2_0_99', 'OperatorSpecial')
        $d.Missing | Should -HaveCount 0
        $d.Extra | Should -Be @('Mesh_10_2_0_99')
    }
}

Describe "node-service BGP drift repair wiring" {
    BeforeAll {
        $script:nodeServiceDrift = Get-Content -Raw -Path (Join-Path $PSScriptRoot '../CalicoWindows/node/node-service.ps1')
    }

    It "defines a throttled Invoke-BgpDriftRepairIfNeeded" {
        $script:nodeServiceDrift | Should -Match 'function Invoke-BgpDriftRepairIfNeeded'
        $script:nodeServiceDrift | Should -Match 'lastBgpDriftRepair'
        $script:nodeServiceDrift | Should -Match 'Get-BgpPeerDrift'
    }

    It "runs the drift check from the main monitoring loop after startup on the L2Bridge backend" {
        $script:nodeServiceDrift | Should -Match 'Ensure-CompleteStartupManager\s+if \(\$l2bridgeBackend\) \{\s+Invoke-RemoteAccessApiRepairIfNeeded\s+Invoke-BgpDriftRepairIfNeeded'
    }
}

Describe "Get-BgpEmptyRibDecision" {
    # The 2026-07-09 incident signature (node-026 and node-003, both
    # after reboots): every RRAS peer reaches Connected but the BGP RIB stays
    # EMPTY until Restart-Service RemoteAccess. Peer-set drift repair cannot
    # see it (the peer sets match) and re-running config-bgp.ps1 does not fix
    # it. The decision is pure: callers feed observed counts plus the prior
    # consecutive-stuck counter and act on RestartNeeded.
    It "is healthy when peers are connected and the RIB has routes" {
        $d = Get-BgpEmptyRibDecision -ConnectedPeerCount 50 -RibRouteCount 113 -ConsecutiveStuckObservations 0
        $d.Stuck | Should -BeFalse
        $d.NewConsecutive | Should -Be 0
        $d.RestartNeeded | Should -BeFalse
    }

    It "counts a stuck observation without restarting on the first sighting" {
        $d = Get-BgpEmptyRibDecision -ConnectedPeerCount 48 -RibRouteCount 0 -ConsecutiveStuckObservations 0
        $d.Stuck | Should -BeTrue
        $d.NewConsecutive | Should -Be 1
        $d.RestartNeeded | Should -BeFalse
    }

    It "still waits on the second consecutive sighting" {
        $d = Get-BgpEmptyRibDecision -ConnectedPeerCount 48 -RibRouteCount 0 -ConsecutiveStuckObservations 1
        $d.NewConsecutive | Should -Be 2
        $d.RestartNeeded | Should -BeFalse
    }

    It "requests a restart on the third consecutive sighting (the 026/003 signature)" {
        $d = Get-BgpEmptyRibDecision -ConnectedPeerCount 48 -RibRouteCount 0 -ConsecutiveStuckObservations 2
        $d.Stuck | Should -BeTrue
        $d.NewConsecutive | Should -Be 3
        $d.RestartNeeded | Should -BeTrue
    }

    It "does not treat an isolated node as stuck (below the connected-peer quorum)" {
        $d = Get-BgpEmptyRibDecision -ConnectedPeerCount 1 -RibRouteCount 0 -ConsecutiveStuckObservations 5
        $d.Stuck | Should -BeFalse
        $d.NewConsecutive | Should -Be 0
        $d.RestartNeeded | Should -BeFalse
    }

    It "resets the counter as soon as routes appear" {
        $d = Get-BgpEmptyRibDecision -ConnectedPeerCount 50 -RibRouteCount 7 -ConsecutiveStuckObservations 2
        $d.NewConsecutive | Should -Be 0
        $d.RestartNeeded | Should -BeFalse
    }

    It "honors a custom observation threshold" {
        $d = Get-BgpEmptyRibDecision -ConnectedPeerCount 48 -RibRouteCount 0 -ConsecutiveStuckObservations 4 -StuckObservationsBeforeRestart 6
        $d.NewConsecutive | Should -Be 5
        $d.RestartNeeded | Should -BeFalse
    }
}

Describe "node-service BGP empty-RIB repair wiring" {
    BeforeAll {
        $script:nodeServiceRib = Get-Content -Raw -Path (Join-Path $PSScriptRoot '../CalicoWindows/node/node-service.ps1')
    }

    It "defines a throttled Invoke-BgpEmptyRibRepairIfNeeded that restarts RemoteAccess" {
        $script:nodeServiceRib | Should -Match 'function Invoke-BgpEmptyRibRepairIfNeeded'
        $script:nodeServiceRib | Should -Match 'lastBgpEmptyRibRestart'
        $script:nodeServiceRib | Should -Match 'Get-BgpEmptyRibDecision'
        $script:nodeServiceRib | Should -Match 'Restart-CalicoRemoteAccess'
    }

    It "never restarts RemoteAccess with Restart-Service" {
        # Restart-Service can start RRAS while the previous host process is
        # still exiting; that instance never serves the management API.
        $script:nodeServiceRib | Should -Not -Match 'Restart-Service\s+RemoteAccess'
    }

    It "runs the empty-RIB check from the main monitoring loop beside the drift check" {
        $script:nodeServiceRib | Should -Match 'Invoke-BgpDriftRepairIfNeeded\s+Invoke-BgpEmptyRibRepairIfNeeded'
    }
}

Describe 'Completed bridge identity' {
    It 'requires the exact completed network, not just a recent marker' {
        $marker = Join-Path $TestDrive 'binding.json'
        $network = [pscustomobject]@{Id='new-bridge'}
        Test-CalicoBridgeMarkerMatchesNetwork $marker $network | Should -BeFalse
        '2026-10-02T00:00:00Z' | Set-Content $marker
        Test-CalicoBridgeMarkerMatchesNetwork $marker $network | Should -BeFalse
        '{"NetworkID":"old-bridge"}' | Set-Content $marker
        Test-CalicoBridgeMarkerMatchesNetwork $marker $network | Should -BeFalse
        '{"NetworkID":"new-bridge"}' | Set-Content $marker
        Test-CalicoBridgeMarkerMatchesNetwork $marker $network | Should -BeTrue
        Test-CalicoBridgeMarkerMatchesNetwork $marker $null | Should -BeFalse
        '{}' | Set-Content $marker
        Test-CalicoBridgeMarkerMatchesNetwork $marker ([pscustomobject]@{Id=''}) | Should -BeFalse
    }
}

Describe "Test-CalicoBridgeEpochMarkerFresh" {
    It "is false when the marker does not exist" {
        Test-CalicoBridgeEpochMarkerFresh -MarkerPath (Join-Path $TestDrive 'nope.flag') -BootTime (Get-Date).AddHours(-1) | Should -BeFalse
    }

    It "is true when the marker is newer than boot" {
        $m = Join-Path $TestDrive 'epoch.flag'
        Set-Content -Path $m -Value 'x'
        Test-CalicoBridgeEpochMarkerFresh -MarkerPath $m -BootTime (Get-Date).AddHours(-1) | Should -BeTrue
    }

    It "is false when the marker predates boot (bridge persisted across reboot)" {
        $m = Join-Path $TestDrive 'epoch-old.flag'
        Set-Content -Path $m -Value 'x'
        (Get-Item $m).LastWriteTime = (Get-Date).AddHours(-2)
        Test-CalicoBridgeEpochMarkerFresh -MarkerPath $m -BootTime (Get-Date).AddHours(-1) | Should -BeFalse
    }
}

Describe "Test-CalicoStartupCanSkip boot-epoch gating" {
    BeforeAll {
        $script:net = [pscustomobject]@{ Name = 'Calico'; Type = 'L2Bridge'; ManagementIP = '10.251.0.3' }
    }

    It "refuses to skip when the bridge persisted from a previous boot" {
        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $script:net -ExpectedManagementIP '10.251.0.3' `
            -IPv6SupportEnabled $false -BridgeFromCurrentBoot $false | Should -BeFalse
    }

    It "skips for a current-boot bridge with matching ManagementIP" {
        Test-CalicoStartupCanSkip -ExistingCalicoNetwork $script:net -ExpectedManagementIP '10.251.0.3' `
            -IPv6SupportEnabled $false -BridgeFromCurrentBoot $true | Should -BeTrue
    }
}

Describe "Get-CalicoHnsNetworkType" {
    AfterEach { $env:CALICO_NETWORKING_BACKEND = "windows-bgp" }

    It "maps windows-bgp to the L2Bridge calico-node creates" {
        Get-CalicoHnsNetworkType -Backend 'windows-bgp' | Should -Be 'L2Bridge'
    }

    It "maps vxlan to the Overlay calico-node creates" {
        Get-CalicoHnsNetworkType -Backend 'vxlan' | Should -Be 'Overlay'
    }

    It "owns no network for other backends" {
        Get-CalicoHnsNetworkType -Backend 'none' | Should -BeNullOrEmpty
        Get-CalicoHnsNetworkType -Backend '' | Should -BeNullOrEmpty
    }

    It "reads CALICO_NETWORKING_BACKEND by default" {
        $env:CALICO_NETWORKING_BACKEND = 'vxlan'
        Get-CalicoHnsNetworkType | Should -Be 'Overlay'
    }
}

Describe "Test-CalicoBackendUsesL2Bridge" {
    It "is true only for windows-bgp" {
        Test-CalicoBackendUsesL2Bridge -Backend 'windows-bgp' | Should -BeTrue
        Test-CalicoBackendUsesL2Bridge -Backend 'vxlan' | Should -BeFalse
        Test-CalicoBackendUsesL2Bridge -Backend 'none' | Should -BeFalse
    }
}

Describe "Select-CalicoHnsNetwork" {
    BeforeAll {
        $script:l2 = [pscustomobject]@{ Name = 'Calico'; Type = 'L2Bridge'; ManagementIP = '10.251.0.3' }
        $script:overlay = [pscustomobject]@{ Name = 'Calico'; Type = 'Overlay'; ManagementIP = '10.251.0.3' }
        $script:external = [pscustomobject]@{ Name = 'External'; Type = 'Overlay'; ManagementIP = '10.251.0.3' }
        $script:nat = [pscustomobject]@{ Name = 'nat'; Type = 'nat' }
    }

    It "selects the Overlay Calico network under vxlan and ignores a leftover L2Bridge" {
        $picked = Select-CalicoHnsNetwork -Networks @($script:nat, $script:l2, $script:overlay) -Backend 'vxlan'
        $picked.Type | Should -Be 'Overlay'
    }

    It "selects the L2Bridge Calico network under windows-bgp and ignores an Overlay" {
        $picked = Select-CalicoHnsNetwork -Networks @($script:overlay, $script:l2) -Backend 'windows-bgp'
        $picked.Type | Should -Be 'L2Bridge'
    }

    It "never counts the External bootstrap network as the Calico network" {
        Select-CalicoHnsNetwork -Networks @($script:external, $script:nat) -Backend 'vxlan' | Should -BeNullOrEmpty
    }

    It "returns nothing when the backend's network is absent" {
        Select-CalicoHnsNetwork -Networks @($script:l2) -Backend 'vxlan' | Should -BeNullOrEmpty
        Select-CalicoHnsNetwork -Networks @() -Backend 'windows-bgp' | Should -BeNullOrEmpty
        Select-CalicoHnsNetwork -Networks $null -Backend 'windows-bgp' | Should -BeNullOrEmpty
    }

    It "owns nothing for a backend without an HNS network" {
        Select-CalicoHnsNetwork -Networks @($script:l2, $script:overlay) -Backend 'none' | Should -BeNullOrEmpty
    }
}

Describe "node-service backend gating" {
    BeforeAll {
        $script:svc = Get-Content -Raw -Path (Join-Path $PSScriptRoot '../CalicoWindows/node/node-service.ps1')
        # A script-level function runs from its declaration to the first
        # line holding only its closing brace.
        function Get-ScriptFunctionBody([string]$Source, [string]$Name) {
            $m = [regex]::Match($Source, "(?m)^function $([regex]::Escape($Name))\(\)\s*\r?\n\{\r?\n([\s\S]*?)\r?\n\}\r?\n")
            if (-not $m.Success) { throw "function $Name not found" }
            return $m.Groups[1].Value
        }
        $script:overlayBootstrap = Get-ScriptFunctionBody $script:svc 'Initialize-OverlayBootstrapNetwork'
        $script:l2Bootstrap = Get-ScriptFunctionBody $script:svc 'Initialize-L2BridgeBootstrapNetwork'
        $script:overlayStartup = Get-ScriptFunctionBody $script:svc 'Start-OverlayNode'
        $script:l2Startup = Get-ScriptFunctionBody $script:svc 'Start-L2BridgeNode'
    }

    It "resolves the backend once from the shared helpers" {
        $script:svc | Should -Match '\$l2bridgeBackend = Test-CalicoBackendUsesL2Bridge'
        $script:svc | Should -Match '\$calicoNetworkType = Get-CalicoHnsNetworkType'
    }

    It "bootstraps vxlan with upstream's Overlay placeholder and UDP 4789 rule" {
        $script:overlayBootstrap | Should -Match 'New-NetFirewallRule -Name OverlayTraffic4789UDP'
        $script:overlayBootstrap | Should -Match 'New-HNSNetwork -Type Overlay -AddressPrefix "192\.168\.255\.0/30" -Gateway "192\.168\.255\.1" -Name "External" -SubnetPolicies @\(@\{Type = "VSID"; VSID = 9999; \}\) -AdapterName \$vxlanAdapter'
        $script:overlayBootstrap | Should -Match 'Wait-ForManagementIP "External"'
    }

    It "keeps every L2Bridge-only bootstrap step out of the vxlan path" {
        foreach ($l2Only in @('L2Bridge', 'Inject-HnsMgmtIpHook', 'Resolve-CurrentDesiredManagementPair',
                              'Test-CalicoHnsNetworkNeedsStartupRecreate', 'Remove-VMSwitch', 'CALICO_HNS_ADAPTER_NAME')) {
            $script:overlayBootstrap | Should -Not -Match ([regex]::Escape($l2Only))
        }
        $script:l2Bootstrap | Should -Match 'Inject-HnsMgmtIpHook'
        $script:l2Bootstrap | Should -Match 'New-HNSNetwork -Type L2Bridge'
    }

    It "starts a vxlan node with calico-node.exe -startup alone" {
        $script:overlayStartup | Should -Match '\.\\calico-node\.exe -startup'
        foreach ($l2Only in @('L2Bridge', 'Inject-HnsMgmtIpHook', 'Strip-NonClusterIPv6', 'Test-CalicoStartupCanSkip',
                              'bridge-epoch', 'Apply-WeakHost', 'Clear-JunkNDP', 'hnsdiag')) {
            $script:overlayStartup | Should -Not -Match ([regex]::Escape($l2Only))
        }
        $script:l2Startup | Should -Match 'Test-CalicoStartupCanSkip'
        $script:l2Startup | Should -Match 'Calico node initialisation skipped'
    }

    It "returns Boolean false when native startup logs before failing" {
        Invoke-Expression "function Test-OverlayStartup { $script:overlayStartup }"
        Set-Item 'Function:\.\calico-node.exe' {
            Write-Output 'native startup failure diagnostic'
            $global:LASTEXITCODE = 1
        }
        try {
            $result = Test-OverlayStartup
            $result | Should -BeOfType ([bool])
            $result | Should -BeFalse
        } finally {
            Remove-Item 'Function:\.\calico-node.exe'
        }
    }

    It "routes native startup logs to the host in both backends" {
        $script:overlayStartup | Should -Match '\.\\calico-node\.exe -startup \| Out-Host'
        $script:l2Startup | Should -Match '\.\\calico-node\.exe -startup \| Out-Host'
    }

    It "chooses the bootstrap and startup path by backend" {
        $script:svc | Should -Match 'if \(\$l2bridgeBackend\) \{ \$mgmtIP = Initialize-L2BridgeBootstrapNetwork \} else \{ \$mgmtIP = Initialize-OverlayBootstrapNetwork \}'
        $tokens=$null; $parseErrors=$null
        $ast=[System.Management.Automation.Language.Parser]::ParseInput($script:svc,[ref]$tokens,[ref]$parseErrors)
        $dispatch=$ast.Find({param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $n.Left.Extent.Text -eq '$started' -and $n.Right.Extent.Text.Contains('Invoke-CalicoNodeInitialization')
        }, $true)
        $dispatch | Should -Not -BeNullOrEmpty
        function Start-L2BridgeNode { return $true }
        function Start-OverlayNode { return $false }
        Mock Get-CalicoNodeStartupReadinessPath -ModuleName $script:moduleName { Join-Path $TestDrive 'backend-ready.json' }
        foreach ($backend in @($true,$false)) {
            $l2bridgeBackend=$backend
            Invoke-Expression $dispatch.Extent.Text
            $started | Should -Be $backend
            Test-CalicoNodeStartupReady -Path (Join-Path $TestDrive 'backend-ready.json') | Should -Be $backend
        }
    }

    It "gates WeakHost, IPv6 identifier and host routing setup on the L2Bridge backend" {
        $script:svc | Should -Match 'if \(\$l2bridgeBackend\) \{\s*Remove-BrokenCalicoHnsNetwork'
        # Comment lines explain each step before the call; only comments may
        # sit between the gate and Apply-WeakHost.
        $script:svc | Should -Match 'if \(\$l2bridgeBackend\) \{\s*(#[^\r\n]*\r?\n\s*)*Apply-WeakHost[\s\S]*?Set-NetIPv6Protocol -RandomizeIdentifiers Disabled[\s\S]*?IPEnableRouter'
    }

    It "gates the RRAS repairs on the L2Bridge backend" {
        $script:svc | Should -Match 'Ensure-CompleteStartupManager\s+if \(\$l2bridgeBackend\) \{\s+Invoke-RemoteAccessApiRepairIfNeeded\s+Invoke-BgpDriftRepairIfNeeded\s+Invoke-BgpEmptyRibRepairIfNeeded\s+Invoke-BgpPeerReconnectIfNeeded\s+\}'
    }

    It "watches for the backend's own network type instead of a hard-coded L2Bridge" {
        $script:svc | Should -Match 'networks = Get-HnsNetwork -ErrorAction Stop'
        $script:svc | Should -Match 'observedNetwork = Select-CalicoHnsNetwork -Networks \$networks'
        $script:svc | Should -Match 'calicoNetStillUp = \[bool\]\$observedNetwork'
        $script:svc | Should -Match 'if \(\$l2bridgeBackend -and \$calicoNetStillUp\) \{[\s\S]*?Test-CalicoBridgeMarkerMatchesNetwork -MarkerPath \$marker -Network \$observedNetwork'
        $script:svc | Should -Not -Match "calicoNetStillUp = \[bool\]\(Get-HnsNetwork[^\n]*L2Bridge"
        $script:svc | Should -Match 'WARNING: Calico " \+ \$calicoNetworkType \+ " network disappeared'
    }

    It "never treats a failed HNS query as a vanished network or a reason to restart hns" {
        $script:svc | Should -Match 'cannot observe HNS networks: [\s\S]*?calicoNetStillUp = \$true'
        $script:svc | Should -Match "haveCalicoNetwork = \[bool\]\(Get-HnsNetwork -ErrorAction Stop"
        $script:svc | Should -Match 'hnsNames = @\(Get-HnsNetwork -ErrorAction Stop'
        $script:svc | Should -Not -Match 'Get-HnsNetwork -ErrorAction SilentlyContinue'
    }
}

Describe "Get-BgpPeerReconnectDecision" {
    # Live crash recovery (2026-10-08): Linux BIRD is passive toward the
    # higher-addressed Windows mesh peer. After node-service restarted RRAS,
    # BIRD honoured its post-error startup delay ("error wait time 5,30") and
    # rejected RRAS's immediate reconnect. RRAS then left the peer Connecting
    # for ~190s before retrying, so Linux withdrew the Windows pod prefixes.
    # Stop/Start of a Connecting peer sends no Cease and reconnects at once.
    BeforeAll {
        $script:t0 = [DateTime]::new(2026, 10, 8, 20, 10, 46, [DateTimeKind]::Utc)
        function script:Peer($name, $status) { [pscustomobject]@{ PeerName = $name; ConnectivityStatus = $status } }
    }

    It "does nothing for connected peers" {
        $d = Get-BgpPeerReconnectDecision -Peers @((Peer 'Mesh_192_0_2_10' 'Connected')) -State @{} -Now $script:t0
        $d.Reconnect | Should -HaveCount 0
        $d.State.Count | Should -Be 0
    }

    It "waits out BIRD's maximum error delay before reconnecting a Connecting peer" {
        $peers = @((Peer 'Mesh6_fd00_10__10' 'Connecting'))
        $d = Get-BgpPeerReconnectDecision -Peers $peers -State @{} -Now $script:t0
        $d.Reconnect | Should -HaveCount 0
        $d = Get-BgpPeerReconnectDecision -Peers $peers -State $d.State -Now $script:t0.AddSeconds(30)
        $d.Reconnect | Should -HaveCount 0
        $d = Get-BgpPeerReconnectDecision -Peers $peers -State $d.State -Now $script:t0.AddSeconds(35)
        $d.Reconnect | Should -Be @('Mesh6_fd00_10__10')
    }

    It "resets the observation window when the peer connects" {
        $connecting = @((Peer 'Mesh_192_0_2_10' 'Connecting'))
        $d = Get-BgpPeerReconnectDecision -Peers $connecting -State @{} -Now $script:t0
        $d = Get-BgpPeerReconnectDecision -Peers @((Peer 'Mesh_192_0_2_10' 'Connected')) -State $d.State -Now $script:t0.AddSeconds(20)
        $d = Get-BgpPeerReconnectDecision -Peers $connecting -State $d.State -Now $script:t0.AddSeconds(40)
        $d.Reconnect | Should -HaveCount 0
        $d = Get-BgpPeerReconnectDecision -Peers $connecting -State $d.State -Now $script:t0.AddSeconds(75)
        $d.Reconnect | Should -Be @('Mesh_192_0_2_10')
    }

    It "never starts stopped peers (administrative stop, pending transition or unavailable RRAS API)" {
        $peers = @((Peer 'Mesh_192_0_2_10' 'Stopped'), (Peer 'Node6_fd00_10__1' 'Stopped'))
        $state = @{}
        foreach ($s in 0, 60, 600) {
            $d = Get-BgpPeerReconnectDecision -Peers $peers -State $state -Now $script:t0.AddSeconds($s)
            $d.Reconnect | Should -HaveCount 0
            $state = $d.State
        }
    }

    It "ignores peers that confd does not manage" {
        $peers = @((Peer 'OperatorSpecial' 'Connecting'))
        $d = Get-BgpPeerReconnectDecision -Peers $peers -State @{} -Now $script:t0
        $d = Get-BgpPeerReconnectDecision -Peers $peers -State $d.State -Now $script:t0.AddSeconds(600)
        $d.Reconnect | Should -HaveCount 0
    }

    It "selects only the stuck peers among managed sessions" {
        $peers = @((Peer 'Mesh_192_0_2_10' 'Connected'), (Peer 'Mesh6_fd00_10__10' 'Connecting'),
                   (Peer 'Node_192_0_2_1' 'Connected'), (Peer 'Global6_fd00_10__1' 'Connecting'))
        $d = Get-BgpPeerReconnectDecision -Peers $peers -State @{} -Now $script:t0
        $d = Get-BgpPeerReconnectDecision -Peers $peers -State $d.State -Now $script:t0.AddSeconds(40)
        @($d.Reconnect | Sort-Object) | Should -Be @('Global6_fd00_10__1', 'Mesh6_fd00_10__10')
    }

    It "backs off repeated reconnects of a peer that stays unreachable" {
        $peers = @((Peer 'Mesh_192_0_2_10' 'Connecting'))
        $state = @{}
        $kicks = @()
        for ($s = 0; $s -le 1800; $s += 10) {
            $d = Get-BgpPeerReconnectDecision -Peers $peers -State $state -Now $script:t0.AddSeconds($s)
            if ($d.Reconnect.Count) { $kicks += $s }
            $state = $d.State
        }
        # 35s window, then backoff 60/120/240/480/600s (capped) between kicks.
        $kicks | Should -Be @(40, 100, 220, 460, 940, 1540)
    }

    It "forgets peers that were removed from RRAS" {
        $d = Get-BgpPeerReconnectDecision -Peers @((Peer 'Mesh_192_0_2_99' 'Connecting')) -State @{} -Now $script:t0
        $d.State.ContainsKey('Mesh_192_0_2_99') | Should -BeTrue
        $d = Get-BgpPeerReconnectDecision -Peers @() -State $d.State -Now $script:t0.AddSeconds(10)
        $d.State.Count | Should -Be 0
    }
}

Describe "node-service BGP peer reconnect" {
    BeforeAll {
        $text = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $script:nodeServiceReconnect = $text
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'node-service parse failed' }
        $functions = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Invoke-BgpPeerReconnectIfNeeded'
        }, $true))
        if ($functions.Count -ne 1) { throw 'expected production Invoke-BgpPeerReconnectIfNeeded' }
        Invoke-Expression $functions[0].Extent.Text
        function Get-BgpPeer {
            param($Name, $ErrorAction)
            if ($script:queryFails) { throw 'RRAS service is not running.' }
            $all = @($script:peers.GetEnumerator() | ForEach-Object { [pscustomobject]@{ PeerName = $_.Key; ConnectivityStatus = $_.Value } })
            if ($Name) { return @($all | Where-Object PeerName -eq $Name) }
            $all
        }
        function Stop-BgpPeer {
            param($Name, [switch]$Force, $ErrorAction)
            $script:calls += "stop:$Name"
            $script:peers[$Name] = 'Stopped'
        }
        function Start-BgpPeer {
            param($Name, $ErrorAction)
            $script:calls += "start:$Name"
            $script:peers[$Name] = $script:afterStart
        }
    }
    BeforeEach {
        $script:peers = [ordered]@{ Mesh_192_0_2_10 = 'Connected'; Mesh6_fd00_10__10 = 'Connecting'; Node6_fd00_10__1 = 'Connected' }
        $script:calls = @()
        $script:afterStart = 'Connected'
        $script:queryFails = $false
        $script:bgpPeerReconnectState = @{}
        $script:bgpTransitionCheckpoint = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
        $script:start = [DateTime]::new(2026, 10, 8, 20, 10, 46, [DateTimeKind]::Utc)
    }

    It "stops and restarts only a peer left Connecting past the BIRD error delay" {
        Invoke-BgpPeerReconnectIfNeeded -Now $script:start
        $script:calls | Should -HaveCount 0
        Invoke-BgpPeerReconnectIfNeeded -Now $script:start.AddSeconds(40)
        $script:calls | Should -Be @('stop:Mesh6_fd00_10__10', 'start:Mesh6_fd00_10__10')
        $script:peers['Mesh6_fd00_10__10'] | Should -Be 'Connected'
    }

    It "does not stop a peer that connected after the observation" {
        Invoke-BgpPeerReconnectIfNeeded -Now $script:start
        $script:peers['Mesh6_fd00_10__10'] = 'Connected'
        Invoke-BgpPeerReconnectIfNeeded -Now $script:start.AddSeconds(40)
        $script:calls | Should -HaveCount 0
    }

    It "leaves BGP alone while a CNI interface transition owns the peers" {
        Set-Content -Path $script:bgpTransitionCheckpoint -Value '{}'
        Invoke-BgpPeerReconnectIfNeeded -Now $script:start
        Invoke-BgpPeerReconnectIfNeeded -Now $script:start.AddSeconds(40)
        $script:calls | Should -HaveCount 0
    }

    It "does nothing when the RRAS management API is unavailable" {
        $script:queryFails = $true
        { Invoke-BgpPeerReconnectIfNeeded -Now $script:start } | Should -Not -Throw
        { Invoke-BgpPeerReconnectIfNeeded -Now $script:start.AddSeconds(40) } | Should -Not -Throw
        $script:calls | Should -HaveCount 0
    }

    It "runs from the main monitoring loop beside the other BGP repairs" {
        $script:nodeServiceReconnect | Should -Match 'Invoke-BgpDriftRepairIfNeeded\s+Invoke-BgpEmptyRibRepairIfNeeded\s+Invoke-BgpPeerReconnectIfNeeded'
    }

    It "uses the CNI transition checkpoint path written by the CNI plugin" {
        $go = Get-Content -Raw "$PSScriptRoot/../../../libcalico-go/lib/winutils/bgp_transition_windows.go"
        $go | Should -Match ([regex]::Escape('bgpTransitionCheckpoint = `C:\var\lib\calico\bgp-sessions-pending.json`'))
        $script:nodeServiceReconnect | Should -Match ([regex]::Escape("bgpTransitionCheckpoint = 'C:\var\lib\calico\bgp-sessions-pending.json'"))
    }
}

Describe "Get-RemoteAccessApiRepairDecision" {
    # RRAS can run BGP while its management API reports "RRAS service is not
    # running" for the life of the instance (started before the previous host
    # process exited). CNI transitions and every BGP repair are then blind.
    It "is healthy when the API is ready" {
        $d = Get-RemoteAccessApiRepairDecision -ServiceRunning $true -ApiReady $true -ConsecutiveUnavailable 2
        $d.NewConsecutive | Should -Be 0
        $d.RestartNeeded | Should -BeFalse
    }
    It "ignores a stopped service (startup and bootstrap own it)" {
        $d = Get-RemoteAccessApiRepairDecision -ServiceRunning $false -ApiReady $false -ConsecutiveUnavailable 5
        $d.NewConsecutive | Should -Be 0
        $d.RestartNeeded | Should -BeFalse
    }
    It "rides out API initialization right after a start" {
        $d = Get-RemoteAccessApiRepairDecision -ServiceRunning $true -ApiReady $false -ConsecutiveUnavailable 0
        $d.NewConsecutive | Should -Be 1
        $d.RestartNeeded | Should -BeFalse
        $d = Get-RemoteAccessApiRepairDecision -ServiceRunning $true -ApiReady $false -ConsecutiveUnavailable 1
        $d.RestartNeeded | Should -BeFalse
    }
    It "requests a restart after three consecutive unavailable observations" {
        $d = Get-RemoteAccessApiRepairDecision -ServiceRunning $true -ApiReady $false -ConsecutiveUnavailable 2
        $d.NewConsecutive | Should -Be 3
        $d.RestartNeeded | Should -BeTrue
    }
}

Describe "node-service RRAS management API repair" {
    BeforeAll {
        $text = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $script:nodeServiceApi = $text
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'node-service parse failed' }
        $functions = @($ast.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -eq 'Invoke-RemoteAccessApiRepairIfNeeded'
        }, $true))
        if ($functions.Count -ne 1) { throw 'expected production Invoke-RemoteAccessApiRepairIfNeeded' }
        Invoke-Expression $functions[0].Extent.Text
        function Get-Service { param($Name, $ErrorAction) [pscustomobject]@{ Name = 'RemoteAccess'; Status = $script:scm } }
        function Test-RemoteAccessApiReady { $script:api }
        function Restart-CalicoRemoteAccess { $script:restarts++; $script:api = $true }
        function Restart-Service { throw 'unsafe RemoteAccess restart' }
    }
    BeforeEach {
        $script:scm = 'Running'; $script:api = $false; $script:restarts = 0
        $script:lastRemoteAccessApiCheck = [DateTime]::MinValue
        $script:lastRemoteAccessApiRestart = [DateTime]::MinValue
        $script:remoteAccessApiUnavailable = 0
        $script:t = [DateTime]::new(2026, 10, 8, 20, 58, 50, [DateTimeKind]::Utc)
    }
    It "restarts RRAS safely after the API stays unavailable for three checks a minute apart" {
        Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t
        Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t.AddSeconds(30)
        Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t.AddSeconds(60)
        $script:restarts | Should -Be 0
        Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t.AddSeconds(120)
        $script:restarts | Should -Be 1
    }
    It "throttles repeated restarts to one per ten minutes" {
        $script:lastRemoteAccessApiRestart = $script:t
        foreach ($s in 60, 120, 180, 240) { Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t.AddSeconds($s) }
        $script:restarts | Should -Be 0
        Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t.AddSeconds(660)
        $script:restarts | Should -Be 1
    }
    It "leaves a healthy or stopped service alone" {
        $script:api = $true
        foreach ($s in 0, 60, 120, 180) { Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t.AddSeconds($s) }
        $script:scm = 'Stopped'; $script:api = $false
        foreach ($s in 240, 300, 360, 420) { Invoke-RemoteAccessApiRepairIfNeeded -Now $script:t.AddSeconds($s) }
        $script:restarts | Should -Be 0
    }
    It "runs from the main monitoring loop before the BGP repairs that need the API" {
        $script:nodeServiceApi | Should -Match 'if \(\$l2bridgeBackend\) \{\s+Invoke-RemoteAccessApiRepairIfNeeded\s+Invoke-BgpDriftRepairIfNeeded'
    }
}

# ---------------------------------------------------------------------
# Get-CalicoHostMirrorArguments: the node container mirrors the sandbox
# package onto C:\CalicoWindows with robocopy /MIR. confd renders
# peerings.ps1 and blocks.ps1 into C:\CalicoWindows\confd and only
# rewrites them when its input changes, so purging them leaves RRAS
# without peers until confd restarts.
# ---------------------------------------------------------------------
Describe "Get-CalicoHostMirrorArguments" {
    It "mirrors the sandbox package but keeps confd's rendered files" {
        $mirrorArgs = Get-CalicoHostMirrorArguments -SandboxRoot 'C:\hpc\CalicoWindows' -HostRoot 'C:\CalicoWindows'
        $mirrorArgs[0] | Should -Be 'C:\hpc\CalicoWindows'
        $mirrorArgs[1] | Should -Be 'C:\CalicoWindows'
        $mirrorArgs | Should -Contain '/MIR'
        $xf = [array]::IndexOf($mirrorArgs, '/XF')
        $xf | Should -BeGreaterThan 1
        $mirrorArgs[($xf + 1)..($xf + 2)] | Should -Be @('peerings.ps1', 'blocks.ps1')
    }

    It "does not purge rendered peerings.ps1 or blocks.ps1 from the host" -Skip:(-not $IsWindows) {
        $sandbox = Join-Path $TestDrive 'sandbox'
        $hostRoot = Join-Path $TestDrive 'host'
        New-Item -ItemType Directory -Force -Path (Join-Path $sandbox 'confd') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $hostRoot 'confd') | Out-Null
        Set-Content (Join-Path $sandbox 'confd\confd-service.ps1') 'new'
        Set-Content (Join-Path $hostRoot 'confd\peerings.ps1') 'rendered'
        Set-Content (Join-Path $hostRoot 'confd\blocks.ps1') 'rendered'
        Set-Content (Join-Path $hostRoot 'confd\stale.ps1') 'old package file'

        # Same invocation as node-service.ps1: robocopy exits 1..7 on success,
        # which PSNativeCommandUseErrorActionPreference would turn into an error.
        $rc = (Start-Process -FilePath robocopy.exe -ArgumentList (Get-CalicoHostMirrorArguments $sandbox $hostRoot) -NoNewWindow -Wait -PassThru).ExitCode
        $rc | Should -BeLessThan 8

        Get-Content (Join-Path $hostRoot 'confd\peerings.ps1') | Should -Be 'rendered'
        Get-Content (Join-Path $hostRoot 'confd\blocks.ps1') | Should -Be 'rendered'
        Get-Content (Join-Path $hostRoot 'confd\confd-service.ps1') | Should -Be 'new'
        Test-Path (Join-Path $hostRoot 'confd\stale.ps1') | Should -BeFalse
    }
}

# ---------------------------------------------------------------------
# External bootstrap bridge. Until calico-node.exe -startup creates the
# Calico L2Bridge, the management NIC is bound to the External placeholder.
# Install-RemoteAccess or an RRAS start in that window binds RRAS to the
# placeholder's interface. The host path to the API server can also be
# broken in that window (TLS handshakes to the control plane time out in
# both directions); -startup then fails after 90s with an IPAM upgrade
# error that does not name the cause.
# ---------------------------------------------------------------------
Describe "Test-CalicoExternalOnlyBridge" {
    It "is true when the External L2Bridge is the only bridge" {
        Test-CalicoExternalOnlyBridge -Networks @(
            [pscustomobject]@{ Name = 'nat'; Type = 'NAT' },
            [pscustomobject]@{ Name = 'External'; Type = 'L2Bridge' }) | Should -BeTrue
    }
    It "is false once the Calico L2Bridge exists" {
        Test-CalicoExternalOnlyBridge -Networks @(
            [pscustomobject]@{ Name = 'External'; Type = 'L2Bridge' },
            [pscustomobject]@{ Name = 'Calico'; Type = 'L2Bridge' }) | Should -BeFalse
        Test-CalicoExternalOnlyBridge -Networks @([pscustomobject]@{ Name = 'Calico'; Type = 'L2Bridge' }) | Should -BeFalse
    }
    It "is false without an External L2Bridge" {
        Test-CalicoExternalOnlyBridge -Networks @() | Should -BeFalse
        Test-CalicoExternalOnlyBridge -Networks $null | Should -BeFalse
        Test-CalicoExternalOnlyBridge -Networks @([pscustomobject]@{ Name = 'External'; Type = 'Overlay' }) | Should -BeFalse
    }
}

Describe "Test-CalicoHostApiPath" {
    BeforeAll {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=127.0.0.1', $rsa,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $selfSigned = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-5), [DateTimeOffset]::UtcNow.AddHours(1))
        $script:serverCert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
            $selfSigned.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx), [string]$null,
            [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable)

        function Start-TestApiServer([string]$Mode) {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $ps = [powershell]::Create()
            $null = $ps.AddScript({
                param($listener, $cert, $mode)
                try { $client = $listener.AcceptTcpClient() } catch { return }
                try {
                    if ($mode -eq 'tls') {
                        $ssl = [System.Net.Security.SslStream]::new($client.GetStream(), $false)
                        $ssl.AuthenticateAsServer($cert, $false, [System.Security.Authentication.SslProtocols]::Tls12, $false)
                        $ssl.Dispose()
                    } elseif ($mode -eq 'silent') {
                        Start-Sleep -Seconds 5
                    } elseif ($mode -eq 'reset') {
                        $client.Client.LingerState = [System.Net.Sockets.LingerOption]::new($true, 0)
                    }
                } catch {} finally { $client.Close() }
            }).AddArgument($listener).AddArgument($script:serverCert).AddArgument($Mode)
            [pscustomobject]@{ Listener = $listener; PowerShell = $ps; Handle = $ps.BeginInvoke(); Port = $listener.LocalEndpoint.Port }
        }
        function Stop-TestApiServer($Server) {
            $Server.Listener.Stop()
            try { $Server.PowerShell.EndInvoke($Server.Handle) } catch {}
            $Server.PowerShell.Dispose()
        }
    }

    It "completes a TLS handshake from the source address without trusting the certificate" {
        $server = Start-TestApiServer 'tls'
        try {
            $r = Test-CalicoHostApiPath -Server '127.0.0.1' -Port $server.Port -SourceAddress '127.0.0.1' -TimeoutSeconds 5
        } finally { Stop-TestApiServer $server }
        $r.Ok | Should -BeTrue
        $r.Stage | Should -Be 'ok'
    }

    It "fails at the tls stage within the timeout when the server accepts TCP but never answers the handshake" {
        $server = Start-TestApiServer 'silent'
        try {
            $r = Test-CalicoHostApiPath -Server '127.0.0.1' -Port $server.Port -SourceAddress '127.0.0.1' -TimeoutSeconds 1
        } finally { Stop-TestApiServer $server }
        $r.Ok | Should -BeFalse
        $r.Stage | Should -Be 'tls'
        $r.ElapsedSeconds | Should -BeLessThan 4
        $r.Error | Should -Not -BeNullOrEmpty
    }

    It "fails at the tls stage when the server resets the connection" {
        $server = Start-TestApiServer 'reset'
        try {
            $r = Test-CalicoHostApiPath -Server '127.0.0.1' -Port $server.Port -SourceAddress '127.0.0.1' -TimeoutSeconds 5
        } finally { Stop-TestApiServer $server }
        $r.Ok | Should -BeFalse
        $r.Stage | Should -Be 'tls'
    }

    It "fails at the connect stage when nothing listens" {
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
        $r = Test-CalicoHostApiPath -Server '127.0.0.1' -Port $port -SourceAddress '127.0.0.1' -TimeoutSeconds 2
        $r.Ok | Should -BeFalse
        $r.Stage | Should -Be 'connect'
    }

    It "fails at the bind stage when the source address is not on this host" {
        $r = Test-CalicoHostApiPath -Server '127.0.0.1' -Port 443 -SourceAddress '192.0.2.123' -TimeoutSeconds 2
        $r.Ok | Should -BeFalse
        $r.Stage | Should -Be 'bind'
    }
}

Describe "node-service External bootstrap bridge" {
    BeforeAll {
        $text = Get-Content "$PSScriptRoot/../CalicoWindows/node/node-service.ps1" -Raw
        $script:nodeServiceExternal = $text
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'node-service parse failed' }
        $script:externalAst = $ast
        foreach ($name in 'Initialize-RemoteAccessRouting', 'Test-ExternalHostApiPathReady') {
            $functions = @($ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name
            }, $true))
            if ($functions.Count -ne 1) { throw "expected production $name" }
            Invoke-Expression $functions[0].Extent.Text
        }
        function Get-Service { param($Name, $ErrorAction) $script:service }
        function Test-RRASRoutingConfigured { $script:routingConfigured }
        function Install-RemoteAccess { param($VpnType, [switch]$PassThru, $ErrorAction) $script:calls += "install:$VpnType"; $script:service.StartType = 'Manual'; $script:routingConfigured = $true }
        function Set-Service { param($Name, $StartupType, $ErrorAction) $script:calls += "startup:$StartupType"; $script:service.StartType = $StartupType }
        function Start-Service { param($Name, $ErrorAction) $script:calls += 'start'; $script:service.Status = 'Running' }
        function Test-CalicoHostApiPath { param($Server, $Port, $SourceAddress, $TimeoutSeconds) $script:probes += "${SourceAddress}->${Server}:$Port"; $script:probe }
        function Write-Host { param($Object) $script:log += "$Object" }
        $script:externalOnly = @([pscustomobject]@{ Name = 'External'; Type = 'L2Bridge' })
        $script:calicoUp = @([pscustomobject]@{ Name = 'Calico'; Type = 'L2Bridge' })
    }
    BeforeEach {
        $script:service = [pscustomobject]@{ Name = 'RemoteAccess'; StartType = 'Disabled'; Status = 'Stopped' }
        $script:routingConfigured = $false
        $script:calls = @(); $script:probes = @(); $script:log = @()
        $script:probe = [pscustomobject]@{ Ok = $true; Stage = 'ok'; ElapsedSeconds = 0.01; Error = $null }
        $script:externalHostPathFailingSince = $null
        $script:externalHostPathAttempts = 0
        $env:KUBERNETES_SERVICE_HOST = '198.51.100.1'
        $env:KUBERNETES_SERVICE_PORT = '443'
        $script:t = [DateTime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    }
    AfterAll {
        Remove-Item Env:\KUBERNETES_SERVICE_HOST, Env:\KUBERNETES_SERVICE_PORT -ErrorAction SilentlyContinue
    }

    It "neither installs nor starts RRAS while External is the only bridge" {
        Initialize-RemoteAccessRouting -Networks $script:externalOnly
        $script:calls | Should -HaveCount 0
        ($script:log -join "`n") | Should -Match 'External'
    }

    It "does not start a configured but stopped RRAS while External is the only bridge" {
        $script:service.StartType = 'Automatic'; $script:routingConfigured = $true
        Initialize-RemoteAccessRouting -Networks $script:externalOnly
        $script:calls | Should -HaveCount 0
    }

    It "installs LAN routing and starts RRAS once the Calico bridge exists" {
        Initialize-RemoteAccessRouting -Networks $script:calicoUp
        $script:calls | Should -Be @('install:RoutingOnly', 'startup:Automatic', 'start')
    }

    It "installs LAN routing but leaves the start to the RRAS rebind with -NoStart" {
        Initialize-RemoteAccessRouting -Networks $script:calicoUp -NoStart
        $script:calls | Should -Be @('install:RoutingOnly', 'startup:Automatic')
    }

    It "has no Install-RemoteAccess outside Initialize-RemoteAccessRouting" {
        $outside = @($script:externalAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Install-RemoteAccess'
        }, $true) | Where-Object {
            $p = $_.Parent
            while ($p -and -not ($p -is [System.Management.Automation.Language.FunctionDefinitionAst])) { $p = $p.Parent }
            -not $p -or $p.Name -ne 'Initialize-RemoteAccessRouting'
        })
        $outside | Should -HaveCount 0
    }

    It "bootstraps RRAS from the windows-bgp startup block with the current HNS networks" {
        $script:nodeServiceExternal | Should -Match 'Initialize-RemoteAccessRouting -Networks \(Get-HnsNetwork\)'
    }

    It "configures RRAS after -startup removes External and before the RRAS rebind" {
        $start = @($script:externalAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-L2BridgeNode'
        }, $true))[0].Body.Extent.Text
        $startup = $start.IndexOf('.\calico-node.exe -startup')
        $removal = $start.IndexOf('Removing leftover External L2Bridge')
        $bootstrap = $start.IndexOf('Initialize-RemoteAccessRouting -Networks (Get-HnsNetwork) -NoStart')
        $rebind = $start.IndexOf('Restart-CalicoRemoteAccess')
        $bootstrap | Should -BeGreaterThan $removal
        $removal | Should -BeGreaterThan $startup
        $rebind | Should -BeGreaterThan $bootstrap
    }

    It "lets -startup run when the host path answers on External" {
        Test-ExternalHostApiPathReady -Networks $script:externalOnly -ManagementIP '192.0.2.20' -Now $script:t | Should -BeTrue
        $script:probes | Should -Be @('192.0.2.20->198.51.100.1:443')
    }

    It "does not probe once the Calico bridge exists" {
        Test-ExternalHostApiPathReady -Networks $script:calicoUp -ManagementIP '192.0.2.20' -Now $script:t | Should -BeTrue
        $script:probes | Should -HaveCount 0
    }

    It "logs a clear host path failure with attempts and duration instead of running -startup" {
        $script:probe = [pscustomobject]@{ Ok = $false; Stage = 'tls'; ElapsedSeconds = 10.0; Error = 'Unable to read data from the transport connection' }
        Test-ExternalHostApiPathReady -Networks $script:externalOnly -ManagementIP '192.0.2.20' -Now $script:t | Should -BeFalse
        Test-ExternalHostApiPathReady -Networks $script:externalOnly -ManagementIP '192.0.2.20' -Now $script:t.AddSeconds(125) | Should -BeFalse
        $last = $script:log[-1]
        $last | Should -Match '^ERROR: '
        $last | Should -Match 'External'
        $last | Should -Match ([regex]::Escape('192.0.2.20'))
        $last | Should -Match ([regex]::Escape('198.51.100.1:443'))
        $last | Should -Match 'tls'
        $last | Should -Match 'attempt 2'
        $last | Should -Match '125s'
        $last | Should -Match 'Unable to read data from the transport connection'
        $last | Should -Match 'calico-node.exe -startup'
    }

    It "logs the recovery and resets the failure count when the host path answers again" {
        $script:probe = [pscustomobject]@{ Ok = $false; Stage = 'tls'; ElapsedSeconds = 10.0; Error = 'timeout' }
        Test-ExternalHostApiPathReady -Networks $script:externalOnly -ManagementIP '192.0.2.20' -Now $script:t | Should -BeFalse
        $script:probe = [pscustomobject]@{ Ok = $true; Stage = 'ok'; ElapsedSeconds = 0.02; Error = $null }
        Test-ExternalHostApiPathReady -Networks $script:externalOnly -ManagementIP '192.0.2.20' -Now $script:t.AddSeconds(60) | Should -BeTrue
        $script:log[-1] | Should -Match 'recovered after 60s'
        $script:externalHostPathAttempts | Should -Be 0
        $script:externalHostPathFailingSince | Should -BeNullOrEmpty
    }

    It "does not gate without the in-cluster API address" {
        Remove-Item Env:\KUBERNETES_SERVICE_HOST
        Test-ExternalHostApiPathReady -Networks $script:externalOnly -ManagementIP '192.0.2.20' -Now $script:t | Should -BeTrue
        $script:probes | Should -HaveCount 0
    }

    It "checks the host path before -startup in Start-L2BridgeNode and fails the attempt" {
        $start = @($script:externalAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-L2BridgeNode'
        }, $true))[0].Body.Extent.Text
        $gate = $start.IndexOf('if (-not (Test-ExternalHostApiPathReady -Networks (Get-HnsNetwork) -ManagementIP $expectedV4)) { return $false }')
        $gate | Should -BeGreaterThan 0
        $start.IndexOf('.\calico-node.exe -startup') | Should -BeGreaterThan $gate
    }
}
