# Copyright (c) 2018-2021 Tigera, Inc. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http:#www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# This script is run from the main Calico folder.
. .\config.ps1

ipmo .\libs\calico\calico.psm1 -Force
try { Set-CalicoNodeStartupReady -Ready $false } catch { throw }
ipmo .\libs\hns\hns.psm1 -Force -DisableNameChecking

function Get-TokenRefresherPid()
{
    return $(Get-WmiObject Win32_Process -Filter "name = 'calico-node.exe'" | Select-Object CommandLine, ProcessId | Where-Object -Property CommandLine -match ".*calico-node.exe.*-monitor-token.*").ProcessId
}

function Get-CompleteStartupPid()
{
    return $(Get-WmiObject Win32_Process -Filter "name = 'calico-node.exe'" | Select-Object CommandLine, ProcessId | Where-Object -Property CommandLine -match ".*calico-node.exe.*-complete-startup.*").ProcessId
}

function Start-TokenRefresher()
{
    Write-Host "Starting Calico token refresher..."
    Start-Process -NoNewWindow .\calico-node.exe -ArgumentList "-monitor-token"
    Write-Host "Calico token refresher running on PID" $(Get-TokenRefresherPid)
}

function Start-CompleteStartupManager()
{
    Write-Host "Starting Calico complete-startup manager..."
    Start-Process -NoNewWindow .\calico-node.exe -ArgumentList "-complete-startup"
    Write-Host "Calico complete-startup manager running on PID" $(Get-CompleteStartupPid)
}

function Ensure-TokenRefresher()
{
    if (-not $(Get-TokenRefresherPid))
    {
        Write-Host "Calico token refresher is not running, restarting it"
        Start-TokenRefresher
    }
}

function Ensure-CompleteStartupManager()
{
    if (-not $(Get-CompleteStartupPid))
    {
        Write-Host "Calico complete-startup manager is not running, restarting it"
        Start-CompleteStartupManager
    }
}

function Restart-TokenRefresher()
{
    $tokenRefresherPid = Get-TokenRefresherPid
    if ($tokenRefresherPid)
    {
        Write-Host "Restarting Calico token refresher"
        Stop-Process -force -Id $tokenRefresherPid
    }
    Start-TokenRefresher
}

function Get-HnsServicePid()
{
    try {
        $svc = Get-CimInstance Win32_Service -Filter "Name = 'hns'" -ErrorAction Stop
        if ($svc -and $svc.ProcessId) { return [int]$svc.ProcessId }
    } catch {
        Write-Host ("WARNING: Get-HnsServicePid failed: " + $_.Exception.Message)
    }
    return 0
}

# Apply-WeakHost: enable Weak Host model on the management interface
# (vEthernet (Ethernet*)) for both IPv4 and IPv6 address families.
#
# Without WeakHost, Windows enforces the strong host model: a packet
# arriving on vEthernet (Ethernet*) destined for a local pod IP (whose
# route points at vEthernet (Calico_ep)) is rejected as "not for this
# interface". With WeakHost, Windows accepts the packet and forwards
# it via the matching route on the other vEthernet adapter. Required
# for cross-node Linux->Windows pod traffic, which arrives on the
# management adapter and must be forwarded to a pod endpoint.
#
# Idempotent. HNS network creation/recreation re-binds vEthernet
# (Ethernet*) and resets these settings to Disabled, so this must be
# called after every calico-node.exe -startup, not just once at
# container start.
function Apply-WeakHost()
{
    # Don't use Get-NetAdapter: it fails with "Provider load failure"
    # in HostProcess containers (StandardCimv2 WMI provider missing).
    # Use Set-NetIPInterface -InterfaceAlias directly, which goes
    # through a different provider and works.
    foreach ($alias in @('vEthernet (Ethernet*)','vEthernet (Calico_ep)')) {
        foreach ($af in @("IPv4","IPv6")) {
            try {
                Set-NetIPInterface -InterfaceAlias $alias -WeakHostReceive Enabled -WeakHostSend Enabled -AddressFamily $af -ErrorAction Stop
            } catch {
                Write-Host ("WARNING: Apply-WeakHost: Set-NetIPInterface " + $alias + " " + $af + " failed: " + $_.Exception.Message)
            }
        }
    }
    try {
        $state = Get-NetIPInterface -InterfaceAlias 'vEthernet (Ethernet*)','vEthernet (Calico_ep)' -ErrorAction Stop | Select-Object InterfaceAlias,AddressFamily,WeakHostReceive,WeakHostSend
        foreach ($s in $state) {
            Write-Host ("WeakHost on " + $s.InterfaceAlias + " " + $s.AddressFamily + ": Receive=" + $s.WeakHostReceive + " Send=" + $s.WeakHostSend)
        }
    } catch {
        Write-Host ("WARNING: Apply-WeakHost: Get-NetIPInterface failed: " + $_.Exception.Message)
    }
}

# Invoke-BgpDriftRepairIfNeeded: compare the BGP peers RRAS actually has with
# the confd-rendered desired set and re-run config-bgp.ps1 when they diverge.
# RRAS state can be wiped out-of-band (upgrades/reinstalls, service resets)
# while the rendered files are unchanged, and confd only fires its reload
# command when the rendered output changes — so without this check a node can
# sit peerless indefinitely (node-005: zero peers for two days, pod block
# withdrawn from BGP cluster-wide). Repairs are throttled to one attempt per
# 5 minutes so a persistently-failing config-bgp.ps1 cannot hot-loop.
$script:lastBgpDriftCheck = [DateTime]::MinValue
$script:lastBgpDriftRepair = [DateTime]::MinValue
function Invoke-BgpDriftRepairIfNeeded()
{
    if (((Get-Date) - $script:lastBgpDriftCheck).TotalSeconds -lt 60) { return }
    $script:lastBgpDriftCheck = Get-Date

    $confdDir = Resolve-CalicoConfdDirectory $PSScriptRoot
    $peeringsPath = Join-Path $confdDir 'peerings.ps1'
    $rendered = Get-RenderedBgpPeerNames -PeeringsPath $peeringsPath
    if ($rendered.Count -eq 0) {
        # Nothing rendered (or file missing) — confd's periodic resync owns
        # recreating the file; there is no desired state to repair toward.
        return
    }
    $actual = @(Get-BgpPeer -ErrorAction SilentlyContinue | ForEach-Object { $_.PeerName })
    $drift = Get-BgpPeerDrift -RenderedPeerNames $rendered -ActualPeerNames $actual
    if ($drift.Missing.Count -eq 0 -and $drift.Extra.Count -eq 0) { return }

    if (((Get-Date) - $script:lastBgpDriftRepair).TotalSeconds -lt 300) {
        Write-Host ("BGP drift detected (missing: " + ($drift.Missing -join ",") + "; extra: " + ($drift.Extra -join ",") + ") but last repair was <5m ago; waiting")
        return
    }
    $script:lastBgpDriftRepair = Get-Date
    Write-Host ("WARNING: RRAS BGP state drifted from rendered config (missing: " + ($drift.Missing -join ",") + "; extra: " + ($drift.Extra -join ",") + "); re-running config-bgp.ps1")
    try {
        Push-Location $confdDir
        & (Join-Path $confdDir 'config-bgp.ps1') | ForEach-Object { Write-Host ("config-bgp: " + $_) }
    } catch {
        Write-Host ("WARNING: BGP drift repair failed: " + $_.Exception.Message)
    } finally {
        Pop-Location
    }
}

# Invoke-BgpEmptyRibRepairIfNeeded: detect the connected-but-route-less RRAS
# state (node-026 and node-003, 2026-07-09: all peers Connected, BGP
# RIB empty, routes never install) and restart RemoteAccess to clear it.
# Peer-set drift repair cannot see this state and config-bgp.ps1 does not
# fix it; a service restart reliably does. The decision logic is pure
# (Get-BgpEmptyRibDecision in calico.psm1): three consecutive 60s stuck
# observations are required so normal post-connect BGP convergence never
# triggers a restart, and restarts are throttled to one per 30 minutes so a
# node that cannot converge for another reason does not flap RemoteAccess.
$script:lastBgpEmptyRibCheck = [DateTime]::MinValue
$script:lastBgpEmptyRibRestart = [DateTime]::MinValue
$script:bgpEmptyRibConsecutive = 0
function Invoke-BgpEmptyRibRepairIfNeeded()
{
    if (((Get-Date) - $script:lastBgpEmptyRibCheck).TotalSeconds -lt 60) { return }
    $script:lastBgpEmptyRibCheck = Get-Date

    $connected = 0
    $ribCount = 0
    try {
        $connected = @(Get-BgpPeer -ErrorAction SilentlyContinue | Where-Object { $_.ConnectivityStatus -eq 'Connected' }).Count
        $ribCount = @(Get-BgpRouteInformation -ErrorAction SilentlyContinue).Count
    } catch {
        Write-Host ("WARNING: Invoke-BgpEmptyRibRepairIfNeeded: BGP query failed: " + $_.Exception.Message)
        return
    }

    $decision = Get-BgpEmptyRibDecision -ConnectedPeerCount $connected -RibRouteCount $ribCount `
        -ConsecutiveStuckObservations $script:bgpEmptyRibConsecutive
    $script:bgpEmptyRibConsecutive = $decision.NewConsecutive
    if (-not $decision.Stuck) { return }
    Write-Host ("BGP empty-RIB check: " + $connected + " peers Connected but RIB has 0 routes (observation " + $decision.NewConsecutive + ")")
    if (-not $decision.RestartNeeded) { return }

    if (((Get-Date) - $script:lastBgpEmptyRibRestart).TotalSeconds -lt 1800) {
        Write-Host "BGP empty-RIB restart needed but last RemoteAccess restart was <30m ago; waiting"
        return
    }
    $script:lastBgpEmptyRibRestart = Get-Date
    $script:bgpEmptyRibConsecutive = 0
    Write-Host ("WARNING: RRAS is connected to " + $connected + " BGP peers but has installed no routes; restarting RemoteAccess to resync")
    try {
        Restart-CalicoRemoteAccess
        Write-Host "RemoteAccess restarted; BGP sessions and routes will re-establish"
    } catch {
        Write-Host ("WARNING: RemoteAccess restart failed: " + $_.Exception.Message)
    }
}

# Invoke-RemoteAccessApiRepairIfNeeded: restart RRAS (safely) when the service
# runs but its management API has stayed unavailable. Such an instance can keep
# BGP sessions up, yet every CNI interface transition fails on it and the BGP
# repairs below are blind (see Restart-CalicoRemoteAccess). The decision is
# pure (Get-RemoteAccessApiRepairDecision); checks are a minute apart and
# restarts are throttled to one per ten minutes.
$script:lastRemoteAccessApiCheck = [DateTime]::MinValue
$script:lastRemoteAccessApiRestart = [DateTime]::MinValue
$script:remoteAccessApiUnavailable = 0
function Invoke-RemoteAccessApiRepairIfNeeded
{
    param([DateTime]$Now = (Get-Date))
    if (($Now - $script:lastRemoteAccessApiCheck).TotalSeconds -lt 60) { return }
    $script:lastRemoteAccessApiCheck = $Now
    try {
        $running = (Get-Service -Name RemoteAccess -ErrorAction Stop).Status -eq 'Running'
        $ready = $running -and (Test-RemoteAccessApiReady)
    } catch {
        Write-Host ("WARNING: Invoke-RemoteAccessApiRepairIfNeeded: RRAS state query failed: " + $_.Exception.Message)
        return
    }
    $decision = Get-RemoteAccessApiRepairDecision -ServiceRunning $running -ApiReady $ready `
        -ConsecutiveUnavailable $script:remoteAccessApiUnavailable
    $script:remoteAccessApiUnavailable = $decision.NewConsecutive
    if (-not $decision.RestartNeeded) { return }
    if (($Now - $script:lastRemoteAccessApiRestart).TotalSeconds -lt 600) {
        Write-Host "RRAS management API still unavailable but last repair restart was <10m ago; waiting"
        return
    }
    $script:lastRemoteAccessApiRestart = $Now
    $script:remoteAccessApiUnavailable = 0
    Write-Host "WARNING: RRAS is running but its management API is unavailable; restarting RemoteAccess"
    try {
        Restart-CalicoRemoteAccess
    } catch {
        Write-Host ("WARNING: RemoteAccess restart failed: " + $_.Exception.Message)
    }
}

# Invoke-BgpPeerReconnectIfNeeded: reconnect confd-managed peers that RRAS
# leaves Connecting after a passive BIRD peer rejected its reconnect (see
# Get-BgpPeerReconnectDecision in calico.psm1). Every RemoteAccess restart can
# cause this: the post-startup rebind, CNI interface transitions and the
# empty-RIB repair. Without it the Linux side withdraws this node's pod
# prefixes until RRAS's own ~190s retry. A pending CNI transition owns peer
# state, so the reconciler stays out of its way.
$script:bgpTransitionCheckpoint = 'C:\var\lib\calico\bgp-sessions-pending.json'
$script:bgpPeerReconnectState = @{}
function Invoke-BgpPeerReconnectIfNeeded
{
    param([DateTime]$Now = (Get-Date))
    if (Test-Path -LiteralPath $script:bgpTransitionCheckpoint) {
        $script:bgpPeerReconnectState = @{}
        return
    }
    try {
        $peers = @(Get-BgpPeer -ErrorAction Stop)
    } catch {
        # Invoke-BgpEmptyRibRepairIfNeeded reports query failures.
        return
    }
    $decision = Get-BgpPeerReconnectDecision -Peers $peers -State $script:bgpPeerReconnectState -Now $Now
    $script:bgpPeerReconnectState = $decision.State
    foreach ($name in $decision.Reconnect) {
        try {
            # Re-check: stopping a peer that has just connected would send
            # Cease and re-arm the remote BIRD delay this repair works around.
            $current = @(Get-BgpPeer -Name $name -ErrorAction Stop)
            if ($current.Count -ne 1 -or [string]$current[0].ConnectivityStatus -ne 'Connecting') { continue }
            Write-Host ("WARNING: BGP peer " + $name + " is still Connecting after RRAS (re)start; stopping and starting it to reconnect")
            Stop-BgpPeer -Name $name -Force -ErrorAction Stop | Out-Null
            Start-BgpPeer -Name $name -ErrorAction Stop | Out-Null
        } catch {
            Write-Host ("WARNING: BGP peer " + $name + " reconnect failed: " + $_.Exception.Message)
        }
    }
}

# Resolve-CurrentDesiredManagementPair: shared resolution of the desired
# HNS ManagementIP/ManagementIPv6 pair for every site that needs it (hook
# injection, startup-recreate check, skip-startup check) so they cannot
# disagree. See Resolve-DesiredHnsManagementAddress in calico.psm1 for the
# priority order and the wait-before-fallback rationale (node-003
# USB-NIC brick).
# Returns @{ V4 = <resolved object>; V6 = <resolved object>;
#            Persisted = <pair>; DeadlineSeconds = <int> }.
function Resolve-CurrentDesiredManagementPair()
{
    $hookPaths = Get-CalicoHnsHookPaths
    $desiredPairPath = Join-Path $hookPaths.InstallDir 'desired-management-pair.env'
    $persistedPair = Read-PersistedManagementPair -Path $desiredPairPath
    $deadline = 120
    if (-not [string]::IsNullOrWhiteSpace($env:CALICO_MGMT_PAIR_WAIT_SECONDS)) {
        try { $deadline = [int]$env:CALICO_MGMT_PAIR_WAIT_SECONDS } catch {}
    }
    $v6 = Resolve-DesiredHnsManagementAddress -AddressFamily IPv6 `
        -ExplicitDesired $env:CALICO_DESIRED_HNS_MGMT_IPV6 `
        -NodeIP $env:NODE_IP `
        -PersistedDesired $persistedPair.V6 `
        -AutodetectionMethod $env:IP6_AUTODETECTION_METHOD `
        -SnapshotProvider { Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue } `
        -DeadlineSeconds $deadline
    $v4 = Resolve-DesiredHnsManagementAddress -AddressFamily IPv4 `
        -ExplicitDesired $env:CALICO_DESIRED_HNS_MGMT_IPV4 `
        -NodeIP $env:NODE_IP `
        -PersistedDesired $persistedPair.V4 `
        -AutodetectionMethod $env:IP_AUTODETECTION_METHOD `
        -SnapshotProvider { Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue } `
        -DeadlineSeconds $deadline
    return @{ V4 = $v4; V6 = $v6; Persisted = $persistedPair; DeadlineSeconds = $deadline }
}

# Inject-HnsMgmtIpHook: pre-inject the hns-ipv6-hook DLL into svchost-hns
# BEFORE the first L2Bridge is created. This is the only correct point —
# if we wait until after kubelet is detected (the kubelet-restart loop
# below), the External placeholder L2Bridge has already been created and
# HNS has already picked the wrong ManagementIP/ManagementIPv6, which
# silently locks ARP/NS at the vSwitch and bricks the host.
#
# Idempotent: the DLL's DllMain detects an existing FF 25 trampoline at
# iphlpapi!GetAdaptersAddresses and refuses to re-patch, so calling this
# function multiple times (once pre-create, again in the kubelet-restart
# loop) is safe.
#
# Returns the (possibly-empty) desired pair as a 2-tuple
# @($desiredV6, $desiredV4) so callers can log the values.
function Inject-HnsMgmtIpHook()
{
    $hookPaths = Get-CalicoHnsHookPaths
    $injector  = $hookPaths.InjectorPath
    $dll       = $hookPaths.DllPath
    $desiredPairPath = Join-Path $hookPaths.InstallDir 'desired-management-pair.env'
    if (-not ((Test-Path $injector) -and (Test-Path $dll))) {
        Write-Host ("Inject-HnsMgmtIpHook: artifacts not staged at " + $hookPaths.InstallDir + "; skipping")
        return @($null, $null)
    }
    if ($env:CALICO_HNS_IPV6_HOOK -eq 'false') {
        Write-Host "Inject-HnsMgmtIpHook: disabled by CALICO_HNS_IPV6_HOOK=false"
        return @($null, $null)
    }

    # Derive the desired IPv6 + IPv4 via Resolve-DesiredHnsManagementAddress
    # (calico.psm1). Resolution priority per family: explicit env -> NODE_IP
    # (kubelet-registered node IP) -> persisted pair -> cidr autodetect.
    # NODE_IP/persisted candidates that are momentarily unassigned are
    # waited on (default 120s, CALICO_MGMT_PAIR_WAIT_SECONDS to override)
    # before cidr fallback may run: addresses on the management NIC vanish
    # briefly right after boot / HNS restart, and instant fallback latches
    # another NIC in the same subnet, persisting the wrong pair and
    # bricking pod networking via the injected hook (0x803b0006).
    # The brick mechanism for IPv4 mirrors IPv6: HNS L2Bridge installs
    # EnableOverrideReceiveRoutingForLocalAddressesIpv4, which delivers
    # ARP only for the registered ManagementIP. If HNS picks the wrong
    # IPv4 (transient DHCP renewal, APIPA, or one mid-transition
    # between the physical NIC and vEthernet (Calico)), ARP for the
    # host's actual management IPv4 is silently dropped at the vSwitch.
    $resolution = Resolve-CurrentDesiredManagementPair
    $persistedPair = $resolution.Persisted
    $resolvedV4 = $resolution.V4
    $resolvedV6 = $resolution.V6
    $desiredV4 = $resolvedV4.Address
    $desiredV6 = $resolvedV6.Address
    Write-Host ("Inject-HnsMgmtIpHook: resolved ManagementIP=" + $desiredV4 + " (source=" + $resolvedV4.Source + ", waited " + $resolvedV4.WaitedSeconds + "s) ManagementIPv6=" + $desiredV6 + " (source=" + $resolvedV6.Source + ", waited " + $resolvedV6.WaitedSeconds + "s)")

    if ([string]::IsNullOrEmpty($desiredV6) -and [string]::IsNullOrEmpty($desiredV4)) {
        Write-Host "Inject-HnsMgmtIpHook: no desired ManagementIP/ManagementIPv6 derived; skipping"
        return @($null, $null)
    }

    if (($persistedPair.V4 -and $desiredV4 -ne $persistedPair.V4) -or
        ($persistedPair.V6 -and $desiredV6 -ne $persistedPair.V6)) {
        Write-Host ("Inject-HnsMgmtIpHook: WARNING: OVERWRITING persisted management pair '" + $persistedPair.V4 + "/" + $persistedPair.V6 + "' with '" + $desiredV4 + "/" + $desiredV6 + "' (sources " + $resolvedV4.Source + "/" + $resolvedV6.Source + " after " + $resolution.DeadlineSeconds + "s deadline)")
    }
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path $desiredPairPath -Parent) | Out-Null
        Set-Content -Path $desiredPairPath -Value (($desiredV4 + "`t" + $desiredV6)) -Force -Encoding ASCII
    } catch {
        Write-Host ("Inject-HnsMgmtIpHook: WARNING: could not persist desired management pair: " + $_.Exception.Message)
    }

    # SKIP Restart-Service hns if the hook is already installed in the
    # CURRENT svchost-hns process. Each Restart-Service hns destroys all
    # HNS networks (including a working Calico L2Bridge), forcing
    # calico-node.exe -startup to recreate it. The bridge recreation
    # involves an HNS NIC rebind that briefly drops ARP/WinRM, and
    # kubelet's liveness probe interprets this as a container failure,
    # killing calico-node and triggering another full container restart.
    # On restart, this function runs again, restarts hns again, the cycle
    # repeats, and the cluster oscillates indefinitely.
    #
    # The hook persists for the lifetime of svchost-hns. We use a marker
    # file in C:\opt\calico-hns-ipv6\injected.flag to indicate "already
    # injected for the current boot." If the file exists and is newer than
    # the system's last boot time, skip Restart-Service hns (which would
    # destroy the working Calico bridge and trigger a brick→pod-restart
    # oscillation).
    #
    # The file MUST be written BEFORE Restart-Service hns, because the
    # restart kills this calico-node container (it shares HNS state with
    # the host) and we never reach any post-Restart-Service code.
    # Decide whether to re-inject. Test-HnsMgmtIpHookMarker is a pure
    # function in calico.psm1 — see its comment for the rationale. The
    # only outcome that skips Restart-Service is 'skip'.
    $markerPath = $hookPaths.MarkerPath
    $bootTime = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime
    # Restarting hns destroys every HNS network. Only a successful query
    # showing no Calico bridge permits it; a failed query is not absence.
    try {
        $haveCalicoNetwork = [bool](Get-HnsNetwork -ErrorAction Stop | Where-Object { $_.Name -eq 'Calico' -and $_.Type -eq 'L2Bridge' })
    } catch {
        throw ("Inject-HnsMgmtIpHook: cannot observe HNS networks; refusing to decide on an hns restart: " + $_.Exception.Message)
    }
    $currentHnsPid = Get-HnsServicePid
    $markerLine = Get-HnsMgmtIpHookMarkerLine -DesiredV4 $desiredV4 -DesiredV6 $desiredV6 -HnsPid $currentHnsPid
    $decision = Test-HnsMgmtIpHookMarker -MarkerPath $markerPath -BootTime $bootTime -HaveCalicoNetwork $haveCalicoNetwork -DesiredV4 $desiredV4 -DesiredV6 $desiredV6 -CurrentHnsPid $currentHnsPid
    Write-Host ("Inject-HnsMgmtIpHook: marker decision=" + $decision + " desiredPair='" + $markerLine + "' haveCalicoNetwork=" + $haveCalicoNetwork + " hnsPid=" + $currentHnsPid)
    if ($decision -eq 'skip') {
        return @($desiredV6, $desiredV4)
    }

    if (-not $haveCalicoNetwork) {
        # Restart hns to evict any stale hook from a previous boot before
        # the first L2Bridge is created. When a Calico bridge already
        # exists, do not restart hns here: that destroys the bridge. In
        # that case inject into the current HNS process below.
        try {
            Write-Host "Inject-HnsMgmtIpHook: restarting hns service to evict any stale hook before first L2Bridge"
            $remaining = @(Get-HnsNetwork -ErrorAction Stop)
            foreach ($network in $remaining) {
                Write-CalicoHnsNetworkDeletionRecord -Network $network.Name -Id $network.Id -Type $network.Type `
                    -Reason 'node-service: hns restart to evict a stale management address hook before the first Calico L2Bridge'
            }
            Invoke-HnsHookServiceRestart
            $currentHnsPid = Get-HnsServicePid
            $markerLine = Get-HnsMgmtIpHookMarkerLine -DesiredV4 $desiredV4 -DesiredV6 $desiredV6 -HnsPid $currentHnsPid
        } catch {
            throw ("Inject-HnsMgmtIpHook: could not restart hns service before first L2Bridge; refusing to create a bridge with a stale hook: " + $_.Exception.Message)
        }
    } else {
        Write-Host "Inject-HnsMgmtIpHook: Calico bridge exists; injecting into current hns process without Restart-Service"
    }

    Write-Host ("Injecting hns-ipv6-hook for desired ManagementIPv6=" + $desiredV6 + " ManagementIP=" + $desiredV4)
    $injArgs = @('-dll', $dll)
    if (-not [string]::IsNullOrEmpty($desiredV6)) { $injArgs += @('-desired-mgmt-ipv6', $desiredV6) }
    if (-not [string]::IsNullOrEmpty($desiredV4)) { $injArgs += @('-desired-mgmt-ipv4', $desiredV4) }
    & $injector @injArgs
    if ($LastExitCode -eq 0) {
        New-Item -ItemType Directory -Force -Path (Split-Path $markerPath -Parent) | Out-Null
        Set-Content -Path $markerPath -Value $markerLine -Force -Encoding ASCII
        Write-Host ("Inject-HnsMgmtIpHook: wrote installed marker " + $markerPath + " (" + $markerLine + ")")
    } else {
        Write-Host ("Inject-HnsMgmtIpHook: WARNING: injector exited " + $LastExitCode + "; not writing installed marker")
    }

    return @($desiredV6, $desiredV4)
}

# Strip-NonClusterIPv6: temporarily remove host IPv6 addresses that
# don't match the desired management IPv6, so HNS picks the desired
# address when it scans the NIC at L2Bridge create/refresh time.
#
# Selection precedence:
#   1. CALICO_DESIRED_HNS_MGMT_IPV6 (exact IPv6, no /prefix) — keep
#      ONLY this address (and link-local). Removes everything else,
#      including same-prefix neighbours. Most explicit; supports any
#      operator choice (ULA, GUA, manual).
#   2. IP6_AUTODETECTION_METHOD = "cidr=<prefix>" — keep RA-derived
#      IPv6s inside that prefix, remove RA-derived IPv6s outside.
#      Works for both ULA-as-mgmt and GUA-as-mgmt setups; the choice
#      is the operator's via the configmap.
#   3. Anything else — no-op + warning.
#
# Removed addresses are RA-derived; SLAAC re-adds them shortly after
# from the next RA. The window between strip and SLAAC re-add is the
# only time HNS can observe the filtered NIC state, which is exactly
# the time we WANT it to observe (it scans then). This is the simpler
# alternative to the hns-ipv6-hook DLL injection — no kernel-mode
# trampolines, no svchost LoadLibrary, no per-Windows-build prologue
# verification. The trade-off is a brief (RA-period) window where the
# stripped addresses are missing from the host NIC.
#
# === Why this exists ===
#
# HNS L2Bridge installs a VFP rule (internally named
# EnableOverrideReceiveRoutingForLocalAddressesIpv4 / Ipv6 in
# HostNetSvc.dll) that delivers Neighbor Solicitations to the
# management OS only for the network's registered ManagementIP and
# ManagementIPv6. NS for any other host IPv6 is silently dropped by
# the vSwitch. Confirmed by HostNetSvc.dll PDB symbols:
#   HNS::Service::Network::SDNLayer::UpdateManagementIp
#   HNS::Service::Core::NetworkEntityManager::EnableOverrideReceiveRoutingForLocalAddressesIpv6
#
# HNS picks ManagementIPv6 by scanning the underlying NIC at network
# create/refresh time. There is no input field for it: hcsshim's
# typed HNSNetwork struct (v0.11.x, v0.14.x, current main) declares
# only ManagementIP, and HNS's POST /networks silently drops any
# ManagementIPv6 in the input JSON. The HCN schema in microsoft/hnslib
# doesn't have it either. AKS's Azure/AgentBaker/.../windowsnodereset
# .ps1 confirms there is no setter — they Restart-Service hns to
# retrigger the auto-pick.
#
# So the only lever is what's on the NIC at scan time. When the BGP
# source is a stable ULA but a SLAAC-derived GUA is also present, HNS
# picks the GUA and Linux peers can never resolve the ULA via NDP.
# Stripping the GUA forces HNS to pin the ULA.
#
# === Behaviour by configuration ===
#
# Triggered by IP6_AUTODETECTION_METHOD = "cidr=<prefix>":
#   - Prefix in fc00::/7 (ULA): strip RA-derived IPv6 addresses outside
#     the prefix. Pods are unaffected (they get GUAs from Calico IPAM
#     blocks, not host SLAAC).
#   - Prefix in 2000::/3 (GUA): no-op + warning. Operator has chosen
#     a rotating-prefix BGP source; we don't second-guess it.
#
# Any other IP6_AUTODETECTION_METHOD value (first-found, interface=,
# can-reach=, kubernetes-internal-ip): no-op + warning. We can't
# determine the chosen prefix without running the autodetect, and the
# operator can switch to "cidr=" form to opt in.
#
# === Idempotent / safe ===
#
# Touches only RA-derived addresses; manual / DHCP-assigned ones are
# left alone. Skips fe80:: link-local. Logs every kept and every
# removed address. Safe to call on every loop iteration. Failures
# anywhere are warnings, never fatal — this hook must never block
# calico-node startup.
function Strip-NonClusterIPv6()
{
    # Mode 1: explicit desired address. Keep ONLY that exact IPv6 (and
    # link-local); remove every other RA-derived host IPv6.
    $desired = $env:CALICO_DESIRED_HNS_MGMT_IPV6
    if (-not [string]::IsNullOrEmpty($desired)) {
        $desiredIP = $null
        if (-not [System.Net.IPAddress]::TryParse($desired, [ref]$desiredIP)) {
            Write-Host ("Strip-NonClusterIPv6: WARNING: cannot parse CALICO_DESIRED_HNS_MGMT_IPV6='" + $desired + "'; skipping")
            return
        }
        Strip-IPv6 -mode 'exact' -targetIP $desiredIP -label $desired
        return
    }

    # Mode 2: cidr= autodetect. Keep IPv6s inside the configured /prefix;
    # remove RA-derived IPv6s outside it. Works for any prefix (ULA or
    # GUA) — the operator picks via IP6_AUTODETECTION_METHOD.
    $method = $env:IP6_AUTODETECTION_METHOD
    if ([string]::IsNullOrEmpty($method)) {
        Write-Host "Strip-NonClusterIPv6: IP6_AUTODETECTION_METHOD is empty; IPv6 is disabled, skipping"
        return
    }
    if ($method -notlike 'cidr=*') {
        Write-Host ("Strip-NonClusterIPv6: WARNING: IP6_AUTODETECTION_METHOD='" + $method + "' is not 'cidr=...'; skipping.")
        Write-Host "Strip-NonClusterIPv6: WARNING: set IP6_AUTODETECTION_METHOD=cidr=<prefix>/64 OR set CALICO_DESIRED_HNS_MGMT_IPV6=<exact-ipv6> to enable strip."
        return
    }
    $cidr = $method.Substring(5).Split(',')[0].Trim()
    $parts = $cidr -split '/'
    if ($parts.Count -ne 2) {
        Write-Host ("Strip-NonClusterIPv6: WARNING: malformed cidr '" + $cidr + "'; skipping")
        return
    }
    $prefixIP = $null
    if (-not [System.Net.IPAddress]::TryParse($parts[0], [ref]$prefixIP)) {
        Write-Host ("Strip-NonClusterIPv6: WARNING: cannot parse '" + $parts[0] + "' as IPv6; skipping")
        return
    }
    $prefixLen = 0
    if (-not [int]::TryParse($parts[1], [ref]$prefixLen)) {
        Write-Host ("Strip-NonClusterIPv6: WARNING: cannot parse prefix length '" + $parts[1] + "'; skipping")
        return
    }
    Strip-IPv6 -mode 'prefix' -prefixIP $prefixIP -prefixLen $prefixLen -label $cidr
}

# Internal worker: walks vEthernet (Ethernet*) and unlinks IPv6
# addresses that don't match the configured filter.
#
#   mode='exact'   targetIP must be set; only $targetIP and link-local
#                  survive.
#   mode='prefix'  prefixIP+prefixLen must be set; addresses inside
#                  that /N and link-local survive.
#
# Touches only RA-derived (PrefixOrigin=RouterAdvertisement) addresses
# in 'prefix' mode and same in 'exact' mode (manual / DHCP addresses
# stay put). Failures are warnings.
function Strip-IPv6([string]$mode, $targetIP = $null, $prefixIP = $null, [int]$prefixLen = 0, [string]$label = '')
{
    $inPrefix = {
        param($addr, $base, $bits)
        $ab = $addr.GetAddressBytes()
        $bb = $base.GetAddressBytes()
        if ($ab.Length -ne 16 -or $bb.Length -ne 16) { return $false }
        $whole = [int][Math]::Floor($bits / 8)
        $partial = $bits - ($whole * 8)
        for ($i = 0; $i -lt $whole; $i++) {
            if ($ab[$i] -ne $bb[$i]) { return $false }
        }
        if ($partial -gt 0) {
            $mask = [byte](0xFF -shl (8 - $partial) -band 0xFF)
            if (($ab[$whole] -band $mask) -ne ($bb[$whole] -band $mask)) {
                return $false
            }
        }
        return $true
    }

    # Use InterfaceAlias filtering directly. Get-NetAdapter relies on
    # the StandardCimv2 WMI provider which fails with "Provider load
    # failure" inside HostProcess containers (verified on Server 2022
    # build 20348). Get-NetIPAddress / Get-NetIPInterface use a
    # different provider and DO work, so go through them.
    $candidates = Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue |
                    Where-Object { ($_.InterfaceAlias -like 'vEthernet (Ethernet*' -or
                                    $_.InterfaceAlias -like 'Ethernet*') -and
                                   $_.IPAddress -notlike 'fe80*' -and
                                   $_.PrefixOrigin -eq 'RouterAdvertisement' }
    if (-not $candidates) {
        Write-Host "Strip-IPv6: no RA-derived IPv6 addresses on management vNIC; nothing to do"
        return
    }
    foreach ($c in $candidates) {
        $ipObj = $null
        if (-not [System.Net.IPAddress]::TryParse($c.IPAddress, [ref]$ipObj)) { continue }
        $keep = $false
        if ($mode -eq 'exact') {
            $keep = $ipObj.Equals($targetIP)
        } else {
            $keep = (& $inPrefix $ipObj $prefixIP $prefixLen)
        }
        if ($keep) {
            Write-Host ("Strip-IPv6: keeping " + $c.IPAddress + " (matches " + $label + ")")
            continue
        }
        try {
            Remove-NetIPAddress -InterfaceIndex $c.InterfaceIndex -IPAddress $c.IPAddress -Confirm:$false -ErrorAction Stop
            Write-Host ("Strip-IPv6: removed " + $c.IPAddress + " (does not match " + $label + ")")
        } catch {
            Write-Host ("Strip-IPv6: WARNING: failed to remove " + $c.IPAddress + ": " + $_.Exception.Message)
        }
    }
}

# Clean up junk IPv6 NDP cache entries. Specifically: a self-referential
# entry for one of the host's own IPv6 addresses with all-zero MAC, which
# is junk Windows leaves behind from failed self-NDP-resolution attempts
# and which keeps the address in "Unreachable" state. Clearing it lets
# subsequent NDP exchanges populate the cache cleanly.
#
# Idempotent. Logs every removal.
function Clear-JunkNDP()
{
    $ownAddrs = (Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue |
                  Where-Object { $_.IPAddress -notlike 'fe80*' -and $_.IPAddress -ne '::1' } |
                  Select-Object -ExpandProperty IPAddress)
    $junk = Get-NetNeighbor -AddressFamily IPv6 -ErrorAction SilentlyContinue |
              Where-Object { $_.LinkLayerAddress -eq '00-00-00-00-00-00' -and $_.State -eq 'Unreachable' }
    foreach ($n in $junk) {
        if ($ownAddrs -contains $n.IPAddress) {
            try {
                Remove-NetNeighbor -InterfaceIndex $n.InterfaceIndex -IPAddress $n.IPAddress -Confirm:$false -ErrorAction Stop
                Write-Host ("Cleared junk self-NDP entry " + $n.IPAddress + " on ifIndex " + $n.InterfaceIndex)
            } catch {
                Write-Host ("WARNING: Clear-JunkNDP: failed to remove " + $n.IPAddress + ": " + $_.Exception.Message)
            }
        }
    }
}

$lastBootTime = Get-LastBootTime
$Stored = Get-StoredLastBootTime
Write-Host "StoredLastBootTime $Stored, CurrentLastBootTime $lastBootTime"

$timeout = $env:STARTUP_VALID_IP_TIMEOUT
$vxlanAdapter = $env:VXLAN_ADAPTER

# Which HNS network calico-node.exe -startup owns decides every network
# check below. windows-bgp owns the Calico L2Bridge and needs the hook,
# WeakHost, RRAS and bridge-recreate repairs; vxlan owns a Calico Overlay
# and follows upstream's bootstrap, where none of those apply.
$l2bridgeBackend = Test-CalicoBackendUsesL2Bridge
$calicoNetworkType = Get-CalicoHnsNetworkType

# Autoconfigure the IPAM block mode.
if ($env:CNI_IPAM_TYPE -EQ "host-local") {
    $env:USE_POD_CIDR = "true"
} else {
    $env:USE_POD_CIDR = "false"
}

$platform = Get-PlatformType

# Install CNI binaries to the host. Containerd calls calico.exe from
# C:\opt\cni\bin, which is outside the container sandbox.
$cniDst = "C:\opt\cni\bin"
$cniSrc = Join-Path $PSScriptRoot "..\opt\cni\bin"
if (-not (Test-Path $cniSrc)) {
    # HostProcess container: resolve from sandbox mount point.
    $sb = [Environment]::GetEnvironmentVariable('CONTAINER_SANDBOX_MOUNT_POINT','Process')
    if ($sb) { $cniSrc = Join-Path $sb "opt\cni\bin" }
}
if ((Test-Path $cniSrc) -and ($cniSrc -ne $cniDst)) {
    # The container runtime runs calico.exe from here for every pod network
    # operation, including retries for pods still bound after a reboot, so a
    # binary may be running at any moment. Windows refuses to overwrite a
    # running image but allows renaming it: identical binaries are left
    # alone, and a changed one is renamed aside before the new one takes its
    # name. Aside copies are deleted once nothing runs them. Any other error
    # fails startup; never proceed with configuration after a failed upgrade.
    $removeAsideCopy = {
        param([string]$Path)
        try {
            [System.IO.File]::Delete($Path)
            return $true
        } catch [System.UnauthorizedAccessException] {
            # A running image cannot be deleted.
        } catch [System.IO.IOException] {
            if ($_.Exception.HResult -ne -2147024864) { throw }  # ERROR_SHARING_VIOLATION
        }
        Write-Host "Keeping $Path until the process running it exits"
        return $false
    }
    try {
        New-Item -ItemType Directory -Force -Path $cniDst -ErrorAction Stop | Out-Null
        foreach ($aside in @(Get-ChildItem -LiteralPath $cniDst -Filter '*.exe.old-*' -File -ErrorAction Stop)) {
            $null = & $removeAsideCopy $aside.FullName
        }
        $installedCni = @()
        foreach ($name in @('calico.exe', 'calico-ipam.exe')) {
            $src = Join-Path $cniSrc $name
            $dst = Join-Path $cniDst $name
            $srcHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256 -ErrorAction Stop).Hash
            if ([System.IO.File]::Exists($dst) -and
                (Get-FileHash -LiteralPath $dst -Algorithm SHA256 -ErrorAction Stop).Hash -eq $srcHash) {
                continue
            }
            $suffix = [guid]::NewGuid().ToString('N')
            $staged = "$dst.new-$suffix"
            Copy-Item -LiteralPath $src -Destination $staged -Force -ErrorAction Stop
            if ((Get-FileHash -LiteralPath $staged -Algorithm SHA256 -ErrorAction Stop).Hash -ne $srcHash) {
                Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
                throw "Staged copy of $name does not match its source"
            }
            $asidePath = $null
            if ([System.IO.File]::Exists($dst)) {
                $asidePath = "$dst.old-$suffix"
                try {
                    [System.IO.File]::Move($dst, $asidePath)
                } catch {
                    Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
                    throw
                }
            }
            try {
                [System.IO.File]::Move($staged, $dst)
            } catch {
                if ($asidePath) { [System.IO.File]::Move($asidePath, $dst) }
                Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
                throw
            }
            if ($asidePath) { $null = & $removeAsideCopy $asidePath }
            $installedCni += $name
        }
    } catch {
        # Windows PowerShell can resume after a statement-terminating cmdlet
        # error at the script entrypoint. Throw makes the whole script fail.
        throw "CNI binary installation failed: $_"
    }
    if ($installedCni.Count -gt 0) {
        Write-Host "Installed CNI binaries to ${cniDst}: $($installedCni -join ', ')"
    } else {
        Write-Host "CNI binaries in $cniDst are already current"
    }
}

# Install hns-ipv6 hook artifacts on the host filesystem so svchost-hns
# (running outside our HostProcess sandbox) can LoadLibrary the DLL.
# CalicoWindows under the sandbox mount is invisible to other host
# processes — only paths in C:\opt\cni\bin (or anywhere on the real
# host filesystem) are readable from outside.
$hookSrcDir = Split-Path $cniSrc -Parent | Join-Path -ChildPath "..\CalicoWindows"
$_hookPaths = Get-CalicoHnsHookPaths
$hookDstDir = $_hookPaths.InstallDir
$hookSrc = $null
foreach ($p in @(
    (Join-Path $PSScriptRoot "..\hns-ipv6-hook.dll"),
    (Join-Path $PSScriptRoot "..\hns-ipv6-injector.exe")
)) { if (Test-Path $p) { } }
$sb = [Environment]::GetEnvironmentVariable('CONTAINER_SANDBOX_MOUNT_POINT','Process')
if ($sb) {
    $dllSrc = Join-Path $sb "CalicoWindows\hns-ipv6-hook.dll"
    $injSrc = Join-Path $sb "CalicoWindows\hns-ipv6-injector.exe"
} else {
    $dllSrc = Join-Path $PSScriptRoot "..\hns-ipv6-hook.dll"
    $injSrc = Join-Path $PSScriptRoot "..\hns-ipv6-injector.exe"
}
if ((Test-Path $dllSrc) -and (Test-Path $injSrc)) {
    $hookInstall = Install-CalicoHnsHookArtifacts -DllSource $dllSrc -InjectorSource $injSrc -Paths $_hookPaths
    if ($hookInstall.Status -eq 'Installed') {
        Write-Host "Installed hns-ipv6 hook artifacts to $hookDstDir"
    } else {
        Write-Warning "HNS hook update is pending a coordinated host restart; staged verified artifacts at $($hookInstall.Directory). The loaded hook has not been upgraded."
    }
}
# Pre-create the log directory so the DLL's first hlog() inside
# svchost-hns doesn't fail silently if the parent dir is missing.
# The DLL also tries to create it on first write, but doing it here
# means the directory is owned by SYSTEM and visible to debugging
# tools immediately after node-service.ps1 returns.
try {
    New-Item -ItemType Directory -Force -Path (Split-Path $_hookPaths.LogPath -Parent) -ErrorAction Stop | Out-Null
} catch {
    Write-Host ("WARNING: could not pre-create hook log dir " + (Split-Path $_hookPaths.LogPath -Parent) + ": " + $_.Exception.Message)
}

# Mirror the Tigera operator's host-process-install.ps1 install step:
# unpack the CalicoWindows package from the HostProcess sandbox onto the
# host filesystem at C:\CalicoWindows so anything that reads host-relative
# paths (calico-kube-config, libs/calico/calico.psm1, libs/hns/hns.psm1,
# config.ps1, the .template files, calico-node.exe for the upgrade flow)
# finds them where it expects. Also render calico-kube-config from the
# projected ServiceAccount token + ca.crt that Kubernetes mounts into
# the pod, matching install-calico-windows.ps1's GetCalicoKubeConfig.
if ($sb) {
    # CALICO_HOST_INSTALL_DIR (configmap key) overrides the historical
    # legacy install location. Anything that runs on the host and
    # expects the legacy non-HPC layout (e.g. start-calico.ps1,
    # uninstall-calico.ps1, debugging tools) reads from $hostRoot.
    $hostRoot = $env:CALICO_HOST_INSTALL_DIR
    if ([string]::IsNullOrEmpty($hostRoot)) { $hostRoot = "C:\CalicoWindows" }
    $sandboxRoot = Join-Path $sb "CalicoWindows"
    if (Test-Path $sandboxRoot) {
        New-Item -ItemType Directory -Force -Path $hostRoot | Out-Null
        # Robocopy is robust against in-use files and skips files that
        # haven't changed.  /XJ avoids reparse-point loops, /NFL/NDL/NJH/NJS
        # silence the per-file output but keep the summary.  Exit codes
        # 0..7 are success in robocopy semantics.
        $rc = (Start-Process -FilePath robocopy.exe -ArgumentList (Get-CalicoHostMirrorArguments $sandboxRoot $hostRoot) -NoNewWindow -Wait -PassThru).ExitCode
        if ($rc -lt 8) {
            Write-Host "Mirrored sandbox CalicoWindows -> $hostRoot (robocopy exit $rc)"
        } else {
            Write-Host "WARNING: robocopy CalicoWindows mirror failed with exit $rc"
        }
    } else {
        Write-Host "WARNING: sandbox $sandboxRoot does not exist; cannot mirror to host"
    }

    # Render calico-kube-config from the projected SA token + ca.crt.
    # Mirrors install-calico-windows.ps1::GetCalicoKubeConfig HPC branch.
    $caPath = Join-Path $sb "var\run\secrets\kubernetes.io\serviceaccount\ca.crt"
    $tokenPath = Join-Path $sb "var\run\secrets\kubernetes.io\serviceaccount\token"
    $tplPath = Join-Path $hostRoot "calico-kube-config.template"
    $kubeCfgPath = Join-Path $hostRoot "calico-kube-config"
    if ((Test-Path $caPath) -and (Test-Path $tokenPath) -and (Test-Path $tplPath)) {
        $caRaw = Get-Content -Raw -Path $caPath
        $caB64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($caRaw))
        $token = (Get-Content -Path $tokenPath -Raw).TrimEnd("`r","`n")
        $k8sHost = $env:KUBERNETES_SERVICE_HOST
        $k8sPort = $env:KUBERNETES_SERVICE_PORT
        if ($k8sHost -and $k8sPort) {
            $serverLine = "server: https://{0}:{1}" -f $k8sHost, $k8sPort
            (Get-Content $tplPath) `
                -replace '<ca>', $caB64 `
                -replace '<server>', $serverLine `
                -replace '<token>', $token | Set-Content $kubeCfgPath -Force -Encoding ASCII
            Write-Host "Rendered $kubeCfgPath from projected SA token (server=$serverLine)"
        } else {
            Write-Host "WARNING: KUBERNETES_SERVICE_HOST/PORT not set; calico-kube-config not rendered"
        }
    } else {
        Write-Host "WARNING: missing token / ca.crt / template; skipping calico-kube-config render"
    }
}

# Regenerate the CNI config from the template every container start.
# The legacy host-installer Install-CNIPlugin only runs once at install
# time; without this, ConfigMap changes (CALICO_DSR_DISABLE,
# K8S_SERVICE_CIDR, DNS_NAME_SERVERS, etc.) never reach the live CNI
# config until someone reinstalls the host. Idempotent.
try {
    if ($env:CNI_CONF_DIR) {
        if (-not $env:CNI_CONF_FILENAME) {
            $env:CNI_CONF_FILENAME = "10-calico.conf"
        }
        New-Item -ItemType Directory -Force -Path $env:CNI_CONF_DIR | Out-Null
        Write-CNIConfig
    } else {
        Write-Host "CNI_CONF_DIR not set; skipping CNI config regeneration"
    }
} catch {
    Write-Host "WARNING: Write-CNIConfig failed: $($_.Exception.Message)"
    throw
}

# Initialize-OverlayBootstrapNetwork is upstream's vxlan bootstrap: an
# Overlay placeholder named External triggers the vSwitch, and
# calico-node.exe -startup later creates the Calico Overlay itself
# (SetupVxlanNetwork). No management-address pinning applies: VXLAN
# traffic leaves through the physical NIC's own address.
# Returns the management IP HNS reports on the placeholder.
try {
    . .\libs\calico\management_routes.ps1
} catch {
    throw "Required management route helper import failed: $_"
}

function Initialize-OverlayBootstrapNetwork()
{
    Write-Host "`nStart creating vSwitch. Note: Connection may get lost for RDP, please reconnect...`n"
    if (!(Get-HnsNetwork | ? Name -EQ "External")) { Begin-ManagementRouteTransition }
    while (!(Get-HnsNetwork | ? Name -EQ "External"))
    {
        New-NetFirewallRule -Name OverlayTraffic4789UDP -Description "Overlay network traffic UDP" -Action Allow -LocalPort 4789 -Enabled True -DisplayName "Overlay Traffic 4789 UDP" -Protocol UDP -ErrorAction SilentlyContinue
        $result = New-HNSNetwork -Type Overlay -AddressPrefix "192.168.255.0/30" -Gateway "192.168.255.1" -Name "External" -SubnetPolicies @(@{Type = "VSID"; VSID = 9999; }) -AdapterName $vxlanAdapter -Verbose
        if ($result.Error -OR (!$result.Success)) {
            Write-Host "Failed to create network, retrying..."
            Start-Sleep 1
        } else {
            break
        }
    }
    $managementIP = Wait-ForManagementIP "External"
    Complete-ManagementRouteTransition
    return $managementIP
}

# Initialize-L2BridgeBootstrapNetwork is the windows-bgp bootstrap: the
# hook pins the HNS management pair, a stale Calico bridge is rebuilt,
# and an L2Bridge placeholder named External enables the vms_pp binding
# calico-node.exe -startup needs to create the real Calico L2Bridge.
# Returns the management IP HNS reports on whichever bridge exists.
function Initialize-L2BridgeBootstrapNetwork()
{
    # Both bootstrap creation and stale-bridge removal may rebind the NIC.
    Begin-ManagementRouteTransition
    # Create a placeholder L2Bridge to trigger vSwitch creation, but ONLY if no
    # L2Bridge network exists yet. If the "Calico" network already exists (from a
    # previous calico-node run), skip External creation to avoid the dual-L2Bridge
    # conflict that breaks pod networking.
    $existingCalico = Get-HnsNetwork | Where-Object { $_.Name -eq "Calico" -and $_.Type -eq "L2Bridge" }
    $existingExternal = Get-HnsNetwork | Where-Object { $_.Name -eq "External" -and $_.Type -eq "L2Bridge" }

    # This decision DELETES an existing Calico bridge on mismatch, so it must
    # use the same protected pair resolution as Inject-HnsMgmtIpHook — a
    # transient cidr autodetection here (wrong NIC visible while the
    # management NIC re-binds) would tear down a healthy bridge.
    $recreateResolution = Resolve-CurrentDesiredManagementPair
    $expectedMgmtV4 = $recreateResolution.V4.Address
    $expectedMgmtV6 = $recreateResolution.V6.Address

    if (Test-CalicoHnsNetworkNeedsStartupRecreate -ExistingCalicoNetwork $existingCalico -ExpectedManagementIP $expectedMgmtV4 -ExpectedManagementIPv6 $expectedMgmtV6) {
        Write-Host ("Calico L2Bridge has stale HNS management addresses (current ManagementIP=" + $existingCalico.ManagementIP + ", ManagementIPv6=" + $existingCalico.ManagementIPv6 + "; desired ManagementIP=" + $expectedMgmtV4 + ", ManagementIPv6=" + $expectedMgmtV6 + "); detaching endpoints and deleting so calico-node can rebuild")
        $staleDeleted = $false
        try {
            Remove-CalicoHnsNetworkSafely -NetworkId $existingCalico.Id -NetworkName $existingCalico.Name -NetworkType $existingCalico.Type -ErrorAction Stop `
                -Reason ("node-service startup: HNS ManagementIP " + $existingCalico.ManagementIP + "/" + $existingCalico.ManagementIPv6 + " differs from desired " + $expectedMgmtV4 + "/" + $expectedMgmtV6)
            $staleDeleted = $true
        } catch {
            Write-Host ("WARNING: failed to safely delete stale Calico HNS network before startup: " + $_.Exception.Message)
        }
        if ($staleDeleted) {
            do {
                Start-Sleep 1
                $existingCalico = Get-HnsNetwork | Where-Object { $_.Name -eq "Calico" -and $_.Type -eq "L2Bridge" }
            } while ($existingCalico)
        } else {
            $existingCalico = Get-HnsNetwork | Where-Object { $_.Name -eq "Calico" -and $_.Type -eq "L2Bridge" }
        }
        $existingExternal = Get-HnsNetwork | Where-Object { $_.Name -eq "External" -and $_.Type -eq "L2Bridge" }
    }

    if ($existingCalico) {
        Write-Host "Calico L2Bridge network already exists, skipping External creation."
        $managementIP = Wait-ForManagementIP "Calico"
        Complete-ManagementRouteTransition
        return $managementIP
    }
    if ($existingExternal) {
        Write-Host "External L2Bridge network already exists."
        $managementIP = Wait-ForManagementIP "External"
        Complete-ManagementRouteTransition
        return $managementIP
    }

    # CRITICAL: pre-inject the hns-ipv6-hook BEFORE any L2Bridge is
    # created. HNS picks ManagementIP/ManagementIPv6 by scanning the
    # NIC at network create time; without the hook in place, HNS picks
    # whatever it sees first — which in practice is whichever the OS
    # reports during the rebind transition. The wrong pick installs a
    # VFP rule that silently drops ARP/NS for the host's actual
    # management addresses, bricking the host. The hook makes HNS see
    # only the operator-chosen addresses, so the pick is deterministic.
    Inject-HnsMgmtIpHook | Out-Null

    # Create a placeholder "External" L2Bridge to trigger vSwitch
    # creation on the management NIC. This is critical on FRESH
    # nodes: HNS L2Bridge create with ManagementIP fails with
    # "An adapter was not found (0x803b0006)" when the vms_pp
    # binding is disabled on the target NIC, and Windows leaves
    # vms_pp disabled until SOME vSwitch is bound to the NIC.
    # The placeholder New-HNSNetwork call (no ManagementIP, no
    # AdapterName specified) lets HNS auto-pick an external NIC
    # and create the vSwitch as a side effect — which enables
    # vms_pp persistently while ANY HNS network exists on the NIC.
    # calico-node.exe -startup then sees existingExternal, deletes
    # it ("Removing L2Bridge network 'External' to free the physical
    # adapter"), and creates the real "Calico" L2Bridge with the
    # correct ManagementIP — by which point vms_pp stays enabled
    # because Calico will hold it once created.
    # The hook is in place so HNS picks the operator-chosen
    # ManagementIP/ManagementIPv6 during the Calico create.
    Write-Host "Creating External placeholder L2Bridge to trigger vSwitch creation"

    # Clean up any orphan Calico-managed Hyper-V vSwitches before
    # bootstrapping External. An older flannel-era install (HNS
    # Transparent network) can leave a Hyper-V vSwitch with the
    # name 'Calico' in place after its HNS network is deleted; the
    # host's IPv4 then lives on the 'vEthernet (Calico)' vNIC of
    # that orphan, NOT on the bare physical NIC. New-HNSNetwork
    # -AdapterName cannot bind to a vNIC and rejects with "The
    # parameter is incorrect". Remove only switches we ourselves
    # would have named (External / Calico / Calico_* / Calico-*)
    # so an unrelated user-created Hyper-V external switch on the
    # same host is never collected. Test-IsCalicoManagedVMSwitch
    # in calico.psm1 holds the predicate.
    try {
        # A failed HNS query is not proof that no network uses the switch.
        $hnsNames = @(Get-HnsNetwork -ErrorAction Stop | ForEach-Object { $_.Name })
        Get-VMSwitch -ErrorAction SilentlyContinue |
            Where-Object { $_.SwitchType -eq 'External' -and
                           (Test-IsCalicoManagedVMSwitch -Name $_.Name) -and
                           ($hnsNames -notcontains $_.Name) } |
            ForEach-Object {
                Write-Host ("Removing orphan Hyper-V vSwitch '" + $_.Name + "' (Calico-managed name, no matching HNS network)")
                $switchName = $_.Name
                try {
                    Remove-VMSwitch -Name $switchName -Force -ErrorAction Stop
                } catch {
                    Write-CalicoHnsNetworkDeletionRecord -Network $switchName -Type 'Hyper-V vSwitch' -ErrorMessage $_.Exception.Message `
                        -Reason 'node-service bootstrap: orphan Calico-named external vSwitch without an HNS network'
                    throw
                }
                Write-CalicoHnsNetworkDeletionRecord -Network $switchName -Type 'Hyper-V vSwitch' `
                    -Reason 'node-service bootstrap: orphan Calico-named external vSwitch without an HNS network'
            }
    } catch {
        Write-Host ("WARNING: orphan vSwitch cleanup failed: " + $_.Exception.Message)
    }

    # Resolve the management interface alias from IP_AUTODETECTION_METHOD
    # so the External placeholder binds to the same NIC calico-node.exe
    # -startup will subsequently use. Without -AdapterName, HNS auto-picks
    # any external NIC, which on multi-NIC hosts (e.g. an out-of-band NIC
    # on a virtualization host, or a dual-port LOM) may bind the wrong
    # one — calico's later Calico create then needs to bind a different
    # NIC where vms_pp is still disabled and fails with
    # "adapter not found (0x803b0006)".
    $extAdapter = $null
    if ($env:IP_AUTODETECTION_METHOD -like 'cidr=*') {
        $cidr4 = $env:IP_AUTODETECTION_METHOD.Substring(5).Split(',')[0].Trim()
        try {
            $addrs4 = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue
            $extAdapter = Resolve-HnsManagementInterfaceAlias -Addresses $addrs4 -NetworkCIDR $cidr4
        } catch {
            Write-Host "WARNING: cannot derive External AdapterName from IP_AUTODETECTION_METHOD: $($_.Exception.Message)"
        }
    }
    if ($extAdapter) {
        Write-Host "External will bind to AdapterName='$extAdapter'"
        # Export to calico-node.exe -startup so its own HNS Calico create
        # request includes NetworkAdapterName, bypassing the binding-aware
        # ManagementIP-based adapter search that fails on fresh nodes after
        # External is deleted (see hns_types.go ensureNetworkExistsWithAPI).
        $env:CALICO_HNS_ADAPTER_NAME = $extAdapter
    }
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Get-HnsNetwork | Where-Object { $_.Name -eq "External" -and $_.Type -eq "L2Bridge" }) -and (Get-Date) -lt $deadline) {
        try {
            if ($extAdapter) {
                New-HNSNetwork -Type L2Bridge -AddressPrefix "192.168.255.0/30" -Gateway "192.168.255.1" -Name "External" -AdapterName $extAdapter -Verbose -ErrorAction Stop | Out-Null
            } else {
                New-HNSNetwork -Type L2Bridge -AddressPrefix "192.168.255.0/30" -Gateway "192.168.255.1" -Name "External" -Verbose -ErrorAction Stop | Out-Null
            }
        } catch {
            Write-Host "External L2Bridge create attempt failed: $($_.Exception.Message)"
            Start-Sleep 5
        }
    }
    if (Get-HnsNetwork | Where-Object { $_.Name -eq "External" -and $_.Type -eq "L2Bridge" }) {
        Write-Host "External placeholder created; vSwitch bootstrap complete"
        $managementIP = Wait-ForManagementIP "External"
        Complete-ManagementRouteTransition
        return $managementIP
    }
    Write-Host "WARNING: External placeholder L2Bridge create timed out; calico-node.exe -startup may fail with 'adapter not found'"
    $mgmtIP = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.InterfaceAlias -like 'Ethernet*' -or
                               $_.InterfaceAlias -like 'vEthernet (Ethernet*' } |
                Select-Object -First 1).IPAddress
    if ([string]::IsNullOrEmpty($mgmtIP)) { $mgmtIP = "0.0.0.0" }
    Complete-ManagementRouteTransition
    return $mgmtIP
}

# Initialize-RemoteAccessRouting bootstraps RRAS LAN routing if it is not
# configured yet. The Windows feature install (Routing + RemoteAccess + RSAT)
# gives us the bits, but Install-RemoteAccess -VpnType RoutingOnly is the
# step that flips the RemoteAccess service from Disabled -> Manual and
# enables LAN routing. Without it, confd's Add-BgpRouter / Add-BgpPeer fail
# silently with 'LAN Routing not configured' and the node never advertises
# its pod /26 over BGP; Linux backends can't return SYN-ACK to Windows pods.
# Idempotent: returns instantly if already configured.
#
# While the External bootstrap placeholder is the only bridge, RRAS would
# bind to the placeholder's interface, so nothing is installed or started;
# Start-L2BridgeNode calls this again once -startup has created the Calico
# bridge and removed External. -NoStart leaves the start to the RRAS rebind
# that follows there.
function Initialize-RemoteAccessRouting()
{
    param($Networks, [switch]$NoStart)
    if (Test-CalicoExternalOnlyBridge -Networks $Networks) {
        Write-Host "Deferring RRAS bootstrap: the External bootstrap placeholder is the only bridge; RRAS is configured and started on the Calico bridge after calico-node.exe -startup"
        return
    }
    try {
        $svc = Get-Service -Name RemoteAccess -ErrorAction Stop
        $routingConfigured = Test-RRASRoutingConfigured
        if (Test-RRASNeedsBootstrap -Service $svc -RoutingConfigured $routingConfigured) {
            Write-Host "RRAS LAN routing not configured; running Install-RemoteAccess -VpnType RoutingOnly"
            Install-RemoteAccess -VpnType RoutingOnly -PassThru -ErrorAction Stop | Out-Null
        }
        if ((Get-Service -Name RemoteAccess).StartType -ne 'Automatic') {
            Set-Service -Name RemoteAccess -StartupType Automatic -ErrorAction SilentlyContinue
        }
        if (-not $NoStart -and (Get-Service -Name RemoteAccess).Status -ne 'Running') {
            Start-Service RemoteAccess -ErrorAction Stop
        }
    } catch {
        Write-Host ("WARNING: RRAS bootstrap failed: " + $_.Exception.Message + ". confd's Add-BgpRouter will fail; pod->ClusterIP TCP from this node's pods will time out.")
    }
}

# Test-ExternalHostApiPathReady checks, while the External bootstrap
# placeholder is the only bridge, that the host reaches the API server
# calico-node.exe -startup will use (TLS from the management IP). When the
# host path is broken there, -startup fails after 90s with an IPAM upgrade
# error that does not name the cause; this logs the cause instead and
# returns $false so the attempt is not made until the host path answers.
$script:externalHostPathFailingSince = $null
$script:externalHostPathAttempts = 0
function Test-ExternalHostApiPathReady()
{
    param($Networks, [string]$ManagementIP, [datetime]$Now = [DateTime]::UtcNow)
    if (-not (Test-CalicoExternalOnlyBridge -Networks $Networks)) { return $true }
    if ([string]::IsNullOrEmpty($env:KUBERNETES_SERVICE_HOST) -or [string]::IsNullOrEmpty($ManagementIP)) { return $true }
    $port = 443
    if (-not [string]::IsNullOrEmpty($env:KUBERNETES_SERVICE_PORT)) { $port = [int]$env:KUBERNETES_SERVICE_PORT }
    $target = $env:KUBERNETES_SERVICE_HOST + ':' + $port
    $result = Test-CalicoHostApiPath -Server $env:KUBERNETES_SERVICE_HOST -Port $port -SourceAddress $ManagementIP -TimeoutSeconds 10
    if ($result.Ok) {
        if ($null -ne $script:externalHostPathFailingSince) {
            $down = [int]($Now - $script:externalHostPathFailingSince).TotalSeconds
            Write-Host ("Host path to the Kubernetes API recovered after " + $down + "s (" + $script:externalHostPathAttempts + " failed checks): TLS to " + $target + " from " + $ManagementIP + " completed on the External bootstrap bridge")
        }
        $script:externalHostPathFailingSince = $null
        $script:externalHostPathAttempts = 0
        return $true
    }
    if ($null -eq $script:externalHostPathFailingSince) { $script:externalHostPathFailingSince = $Now }
    $script:externalHostPathAttempts++
    $failing = [int]($Now - $script:externalHostPathFailingSince).TotalSeconds
    Write-Host ("ERROR: host path to the Kubernetes API is broken while the External bootstrap placeholder is the only bridge: TLS to " + $target +
        " from " + $ManagementIP + " failed at the " + $result.Stage + " stage after " + [math]::Round($result.ElapsedSeconds, 1) + "s (attempt " +
        $script:externalHostPathAttempts + ", failing for " + $failing + "s): " + $result.Error +
        ". Not running calico-node.exe -startup until the host path answers.")
    return $false
}

# Start-OverlayNode runs upstream's per-kubelet initialisation for vxlan:
# calico-node.exe -startup creates the Calico Overlay and writes the node
# configuration. Returns $true once it succeeds.
function Start-OverlayNode()
{
    # Native stdout must not become part of this function's Boolean return.
    # A log string plus $false is a truthy array in the caller.
    .\calico-node.exe -startup | Out-Host
    if ($LastExitCode -NE 0) {
        return $false
    }
    Write-Host "Calico node initialisation succeeded; monitoring kubelet for restarts..."
    Ensure-CompleteStartupManager
    # Token refresher only needs to run in hostprocess containers
    if ($env:CONTAINER_SANDBOX_MOUNT_POINT -AND ("$env:CNI_PLUGIN_TYPE" -eq "Calico")) {
        Restart-TokenRefresher
    }
    return $true
}

# Start-L2BridgeNode runs the windows-bgp per-kubelet initialisation: pin
# the management pair, skip -startup when the current boot's bridge is
# already right, otherwise create it and repair what the bridge rebind
# resets. Returns $true once the bridge is up.
function Start-L2BridgeNode()
{
    # Pin HNS ManagementIPv6 via the iphlpapi!GetAdaptersAddresses
    # hook. The DLL filters HNS's view of the NIC so HNS pins
    # the operator-chosen ManagementIPv6 even when SLAAC re-
    # adds the GUA milliseconds after we strip it. This is
    # the ONLY reliable solution — every PowerShell-only
    # alternative (Strip + retry, RouterDiscovery toggle,
    # post-create poll, Restart-Service hns) loses the
    # SLAAC race in HostProcess containers because:
    #   1. HNS scans the NIC asynchronously over a multi-
    #      second window after Create returns.
    #   2. Set-NetIPInterface for IPv6 is intermittently
    #      unavailable inside HostProcess (StandardCimv2
    #      WMI provider load failure during HNS create).
    #   3. SLAAC re-adds RA-derived addresses in <1s.
    # The hook is invariant to all three: HNS only sees what
    # the hook lets it see, regardless of NIC state.
    #
    # Lifecycle (the bit that bit us before):
    # The DLL stays loaded in svchost-hns forever once
    # injected. Earlier deploys stacked stale hook code
    # across pod restarts, which is what caused the HCS/HNS
    # failures the user observed. Fixed here by:
    #   1. Restart-Service hns at startup -> kills the old
    #      svchost-hns process (and the loaded DLL with it).
    #   2. Wait for hns to come back with a fresh PID.
    #   3. Inject the current-build DLL into the fresh PID.
    # Result: the hook is always the current-build version,
    # no stale code from previous releases.
    #
    # Disable via CALICO_HNS_IPV6_HOOK=false (only useful
    # for debugging — the strip-only fallback loses the
    # race).
    # Ensure the hook is installed in the current svchost-hns
    # before calico-node.exe -startup. Startup may delete and
    # recreate the Calico L2Bridge (subnet rotation, stale HNS
    # state, image upgrade), even when a Calico bridge existed at
    # container start. A historical log file is not enough proof:
    # it does not identify the current HNS PID.
    $hookPair = Inject-HnsMgmtIpHook
    if (-not $hookPair -or ([string]::IsNullOrEmpty($hookPair[0]) -and [string]::IsNullOrEmpty($hookPair[1]))) {
        Strip-NonClusterIPv6
    }

    # Skip calico-node.exe -startup if a Calico L2Bridge with our
    # desired ManagementIP already exists. The startup binary
    # (re)creates the bridge each time it runs, and the bridge
    # create triggers an HNS NIC rebind that bricks the host on
    # qemu (cumulative state corruption). On real hardware the
    # rebind is brief and recovers; on qemu it eventually fails.
    # Once the bridge is in the right state, there is no work to
    # do — skip and let the kubelet-restart loop continue
    # monitoring without re-creating the bridge.
    # Same protected resolution as Inject-HnsMgmtIpHook: a
    # transient wrong autodetection here would run -startup and
    # recreate a healthy bridge.
    $expectedV4 = (Resolve-CurrentDesiredManagementPair).V4.Address
    $existingCalicoNet = Get-HnsNetwork | Where-Object { $_.Name -eq 'Calico' -and $_.Type -eq 'L2Bridge' } | Select-Object -First 1
    # The epoch marker proves startup and RRAS initialization completed in
    # THIS boot. Persisted bridges still require native reconciliation, which
    # reuses a matching network and restores forwarding without deleting it.
    $bridgeEpochMarker = Join-Path (Get-CalicoHnsHookPaths).InstallDir 'bridge-epoch.flag'
    $bootTimeForEpoch = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime
    $bridgeFromCurrentBoot = Test-CalicoBridgeEpochMarkerFresh -MarkerPath $bridgeEpochMarker -BootTime $bootTimeForEpoch
    # CHECK can replace HNS before this invocation begins. Equal before/after
    # IDs only prove that native startup reused that replacement, not that
    # RRAS ever bound to it. A legacy timestamp is insufficient evidence.
    $bridgeFromCurrentBoot = $bridgeFromCurrentBoot -and
        (Test-CalicoBridgeMarkerMatchesNetwork -MarkerPath $bridgeEpochMarker -Network $existingCalicoNet)
    if (Test-CalicoStartupCanSkip -ExistingCalicoNetwork $existingCalicoNet -ExpectedManagementIP $expectedV4 -BridgeFromCurrentBoot $bridgeFromCurrentBoot) {
        Write-Host ("Calico L2Bridge already configured with correct ManagementIP=" + $expectedV4 + "; skipping calico-node.exe -startup to avoid bridge recreate")
        Write-Host "Calico node initialisation skipped (idempotent); monitoring kubelet for restarts..."
        Apply-WeakHost
        Clear-JunkNDP
        Complete-ManagementRouteTransition
        Ensure-CompleteStartupManager
        if ($env:CONTAINER_SANDBOX_MOUNT_POINT) {
            Restart-TokenRefresher
        }
        return $true
    }
    if ($existingCalicoNet -and -not $bridgeFromCurrentBoot) {
        Write-Host "Calico L2Bridge persisted from a previous boot; running calico-node.exe -startup to reconcile it"
    }

    # Native dual-stack reconciliation remains mandatory, but it can reuse
    # the existing network. Remember the management binding so a no-op does
    # not disconnect otherwise working BGP sessions by restarting RRAS.
    $managementIndicesBeforeStartup = @()
    try {
        $managementIndicesBeforeStartup = @(Get-NetIPAddress -IPAddress $expectedV4 -ErrorAction Stop |
            Select-Object -ExpandProperty InterfaceIndex -Unique)
    } catch {}
    if (-not (Test-ExternalHostApiPathReady -Networks (Get-HnsNetwork) -ManagementIP $expectedV4)) { return $false }
    Begin-ManagementRouteTransition
    .\calico-node.exe -startup | Out-Host
    if ($LastExitCode -NE 0) {
        return $false
    }
    Write-Host "Calico node initialisation succeeded; monitoring kubelet for restarts..."
    # Clean up the bootstrap External L2Bridge if it's still
    # around. The Go code (ensureNetworkExistsWithAPI) no longer
    # deletes it pre-create — keeping External alive until
    # Calico is up keeps the Hyper-V vSwitch (and therefore
    # vms_pp on the management NIC) enabled across the create
    # window, which avoids the HCN_E_ADAPTER_NOT_FOUND failure
    # mode on fresh nodes. Now that Calico is bound, External
    # is unneeded — and on multi-bridge hosts having both can
    # confuse pod IPv4 routing (see Issue 3 in
    # docs/calico-windows-issues.md).
    Get-HnsNetwork |
        Where-Object { $_.Name -eq "External" -and $_.Type -eq "L2Bridge" } |
        ForEach-Object {
            Write-Host ("Removing leftover External L2Bridge " + $_.Id + " (Calico is up)")
            try {
                Remove-CalicoHnsNetworkSafely -NetworkId $_.Id -NetworkName $_.Name -NetworkType $_.Type -ErrorAction Stop `
                    -Reason 'node-service startup: External bootstrap placeholder is no longer needed once Calico is up'
            } catch {
                Write-Host ("WARNING: could not remove leftover External L2Bridge: " + $_.Exception.Message)
            }
        }
    # HNS network (re)creation by calico-node -startup re-binds the
    # management vEthernet adapter and resets WeakHost to Disabled.
    # Re-apply now that the network is up.
    Apply-WeakHost
    Clear-JunkNDP
    Complete-ManagementRouteTransition
    # LAN routing deferred while External was the only bridge is configured
    # now; the rebind below starts RRAS on the Calico bridge.
    Initialize-RemoteAccessRouting -Networks (Get-HnsNetwork) -NoStart
    # RRAS must observe the FINAL bridge, not the External bootstrap NIC.
    # Restarting before -startup leaves connected BGP peers with an empty
    # learned-route table after HNS rebinds the management adapter. Do this
    # only after a real rebind, an uninitialized boot, or uncertain state.
    # Running native startup is not itself proof that the bridge changed.
    $rrasRebindRequired = $true
    try {
        $finalCalicoNetworks = @(Get-HnsNetwork -ErrorAction Stop |
            Where-Object { $_.Name -eq 'Calico' -and $_.Type -eq 'L2Bridge' })
        $managementIndicesAfterStartup = @(Get-NetIPAddress -IPAddress $expectedV4 -ErrorAction Stop |
            Select-Object -ExpandProperty InterfaceIndex -Unique)
        # CNI may have completed replacement while native startup waited for
        # its mutex. Re-read its completed binding instead of restarting RRAS
        # based on the stale observation taken before entering native startup.
        $completedCniBinding = $false
        if ($finalCalicoNetworks.Count -eq 1 -and $managementIndicesAfterStartup.Count -eq 1 -and
            (Test-CalicoBridgeEpochMarkerFresh -MarkerPath $bridgeEpochMarker -BootTime $bootTimeForEpoch)) {
            try {
                $binding = Get-Content -LiteralPath $bridgeEpochMarker -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                $completedCniBinding = ($binding.NetworkID -eq $finalCalicoNetworks[0].Id -and
                    $binding.ManagementIP -eq $expectedV4 -and
                    $binding.InterfaceIndex -eq $managementIndicesAfterStartup[0] -and
                    $binding.BootTimeTicks -eq $bootTimeForEpoch.ToUniversalTime().Ticks.ToString())
            } catch {}
        }
        if ($completedCniBinding -and (Get-Service -Name RemoteAccess -ErrorAction Stop).Status -eq 'Running') {
            $rrasRebindRequired = $false
        } elseif ($bridgeFromCurrentBoot -and $existingCalicoNet -and
            -not [string]::IsNullOrEmpty($existingCalicoNet.Id) -and
            $finalCalicoNetworks.Count -eq 1 -and
            $finalCalicoNetworks[0].Id -eq $existingCalicoNet.Id -and
            $managementIndicesBeforeStartup.Count -eq 1 -and
            $managementIndicesAfterStartup.Count -eq 1 -and
            $managementIndicesBeforeStartup[0] -eq $managementIndicesAfterStartup[0] -and
            (Get-Service -Name RemoteAccess -ErrorAction Stop).Status -eq 'Running') {
            $rrasRebindRequired = $false
        }
    } catch {
        Write-Host ("Cannot prove unchanged RRAS binding; refreshing it: " + $_.Exception.Message)
    }
    if ($rrasRebindRequired) {
        try {
            Restart-CalicoRemoteAccess
        } catch {
            Write-Host ("RRAS rebind after Calico startup failed: " + $_.Exception.Message)
            return $false
        }
    } else {
        Write-Host "Native reconciliation reused the current-boot management binding; preserving running RRAS sessions"
    }
    # Only completed bridge AND RRAS initialization may be skipped later.
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path $bridgeEpochMarker -Parent) | Out-Null
        $completedNetworks = @(Get-HnsNetwork -ErrorAction Stop | Where-Object { $_.Name -eq 'Calico' -and $_.Type -eq 'L2Bridge' })
        if ($completedNetworks.Count -ne 1 -or [string]::IsNullOrEmpty($completedNetworks[0].Id)) {
            throw 'cannot record completed RRAS binding without one Calico network identity'
        }
        # Preserve the stronger native completion record on a no-op. Do not
        # replace it with a timestamp after releasing the native CNI mutex.
        if ($rrasRebindRequired) {
            @{NetworkID=$completedNetworks[0].Id; CompletedAt=[DateTime]::UtcNow.ToString('o')} |
                ConvertTo-Json -Compress | Set-Content -Path $bridgeEpochMarker -Force -Encoding ASCII
        }
    } catch {
        Write-Host ("WARNING: could not write bridge-epoch marker: " + $_.Exception.Message)
    }
    Ensure-CompleteStartupManager
    # Token refresher only needs to run in hostprocess containers
    if ($env:CONTAINER_SANDBOX_MOUNT_POINT -AND ("$env:CNI_PLUGIN_TYPE" -eq "Calico")) {
        Restart-TokenRefresher
    }
    return $true
}

if ($env:CALICO_NETWORKING_BACKEND -EQ "windows-bgp" -OR $env:CALICO_NETWORKING_BACKEND -EQ "vxlan")
{
    Write-Host "Calico $env:CALICO_NETWORKING_BACKEND networking enabled."

    # Start the CNI kubeconfig token refresher up-front, BEFORE any
    # HNS network bootstrap. The refresher (calico-node.exe -monitor-token)
    # writes c:\etc\cni\net.d\calico-kubeconfig from the projected SA
    # token; the calico CNI plugin reads that file to authenticate to
    # the apiserver during pod-sandbox setup. The refresher is
    # independent of HNS state — it only needs the in-cluster token —
    # and gating it on calico-node initialisation success means a node
    # whose dual-stack create is stuck in retry never gets a valid
    # kubeconfig, so every pod CNI add fails with "Unauthorized" even
    # when the underlying L2Bridge eventually comes up.
    if ($env:CONTAINER_SANDBOX_MOUNT_POINT) {
        Ensure-TokenRefresher
    }

    # Wipe any half-created Calico HNS network whose underlying
    # Hyper-V vSwitch is in the broken Private/no-NIC-binding state
    # described by Test-IsBrokenCalicoVMSwitch. networkNeedsRecreate
    # only inspects HNS-level fields (Subnets, ManagementIP, etc.)
    # and would otherwise see this network as healthy and refuse to
    # rebuild it, leaving the node permanently unable to attach pod
    # endpoints.
    if ($l2bridgeBackend) {
        Remove-BrokenCalicoHnsNetwork -NetworkName 'Calico' | Out-Null
    }

    # A changed boot does not prove a persisted network is broken. Deleting it
    # destroys endpoints while containerd restores namespaces referring to them.
    # Preserve both Overlay and L2Bridge for targeted startup reconciliation;
    # native startup still validates the desired network and restores routing.
    $prevLastBootTime = Get-StoredLastBootTime
    if ($prevLastBootTime -NE $lastBootTime)
    {
        Write-Host "First startup after reboot: preserving HNS networks for targeted startup reconciliation."
        # Wait for a usable management address before network reconciliation.
        $isValidIP = $false
        $IPRegEx1='(^127\.0\.0\.)'
        $IPRegEx2='(^169\.254\.)'
        while(!($isValidIP) -AND ($timeout -gt 0))
        {
            $IPAddress = (Get-NetIPAddress -AddressFamily IPv4).IPAddress
            Write-Host "`nTimeout Remaining: $timeout sec"
            Write-Host "List of IP Address before initialising Calico: $IPAddress"
            Foreach ($ip in $IPAddress)
            {
                if (($ip -NotMatch $IPRegEx1) -AND ($ip -NotMatch $IPRegEx2))
                {
                    $isValidIP = $true
                    Write-Host "`nFound valid IP: $ip"
                    break
                }
            }
            if (!($isValidIP))
            {
                Start-Sleep -s 5
                $timeout = $timeout - 5
            }
        }
    }

    if ($l2bridgeBackend) { $mgmtIP = Initialize-L2BridgeBootstrapNetwork } else { $mgmtIP = Initialize-OverlayBootstrapNetwork }
    Write-Host "Management IP detected on vSwitch: $mgmtIP."

    if ($l2bridgeBackend) {
        # Enable WeakHost on the management interface — see Apply-WeakHost
        # for the rationale. This early call covers the External
        # placeholder period; the function is called again after every
        # calico-node.exe -startup, since HNS network (re)creation re-binds
        # vEthernet and resets WeakHost to default (Disabled).
        Apply-WeakHost

        # Disable randomized IPv6 interface identifiers so that the SLAAC address
        # is stable (EUI-64 derived from MAC). Without this, RRAS advertises a
        # stale BGP next-hop after each vSwitch recreation.
        Set-NetIPv6Protocol -RandomizeIdentifiers Disabled -ErrorAction SilentlyContinue

        # Enable IPv4 + IPv6 routing in the TCP/IP stack. Without these, the
        # host won't forward packets between the management interface and pod
        # endpoints despite per-interface Forwarding=Enabled. Both keys require
        # a reboot to take effect; we set them on every startup so new nodes
        # get them on their first reboot after Calico is installed.
        foreach ($af in @("Tcpip","Tcpip6")) {
            $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$af\Parameters"
            $current = (Get-ItemProperty -Path $regPath -Name IPEnableRouter -ErrorAction SilentlyContinue).IPEnableRouter
            if ($current -ne 1) {
                New-ItemProperty -Path $regPath -Name IPEnableRouter -Value 1 -PropertyType DWord -Force | Out-Null
                Write-Host "Set $af IPEnableRouter=1 (takes effect after reboot)"
            }
        }
    }

    Start-Sleep 10

    if (($platform -EQ "ec2") -or ($platform -EQ "gce")) {
        Set-MetaDataServerRoute -mgmtIP $mgmtIP
    }

    if ($env:CALICO_NETWORKING_BACKEND -EQ "windows-bgp") {
        # Deferred while the External bootstrap placeholder is the only
        # bridge; see Initialize-RemoteAccessRouting.
        Initialize-RemoteAccessRouting -Networks (Get-HnsNetwork)

        # Start-L2BridgeNode refreshes RRAS after the final HNS interface
        # rebind. Restarting here would only bind the bootstrap interface.
    }
}

# nodename file path. The CNI plugin (calico.exe) runs OUTSIDE the
# HostProcess sandbox — containerd invokes it in the host namespace —
# so it reads this file at the host's literal C:\CalicoWindows\nodename
# (see Build-CNIConfigSubstitutions in libs/calico/calico.psm1, which
# defaults nodename_file to that path when CALICO_NODENAME_FILE_HOST_PATH
# is unset). Setting CALICO_NODENAME_FILE to a relative ".\nodename"
# would make calico-node.exe -startup write the file inside the sandbox
# at $CONTAINER_SANDBOX_MOUNT_POINT\CalicoWindows\nodename, which is
# invisible to the host-side CNI plugin → every pod sandbox-create
# fails with "CreateFile C:\CalicoWindows\nodename: file not found".
# Use the absolute host path so the writer (calico-node.exe -startup
# inside the pod) and the reader (calico.exe outside the pod) agree.
# The legacy installer didn't need this because it ran on the host
# directly with $RootDir = C:\CalicoWindows.
if ($env:CONTAINER_SANDBOX_MOUNT_POINT) {
    New-Item -ItemType Directory -Force -Path "C:\CalicoWindows" | Out-Null
    $env:CALICO_NODENAME_FILE = "C:\CalicoWindows\nodename"
} else {
    $env:CALICO_NODENAME_FILE = ".\nodename"
}

# We use this setting as a trigger for the other scripts to proceed.
Set-StoredLastBootTime $lastBootTime
$Stored = Get-StoredLastBootTime
Write-Host "Stored new lastBootTime $Stored"

# The old version of Calico upgrade service may still be running
# so try to remove it while it exists.
#
# Upgrade service is not needed if node is running in a hostprocess container.
if (-not $env:CONTAINER_SANDBOX_MOUNT_POINT) {
    while (Get-UpgradeService)
    {

        Remove-UpgradeService
        if ($LastExitCode -EQ 0) {
            Write-Host "CalicoUpgrade service removed"
            break
        }
        Start-Sleep 5
        Write-Host "Failed to clean up old CalicoUpgrade service, retrying..."
    }
}

# Every HNS network deletion by calico.exe, calico-node.exe or this service is
# recorded on the host, as is a refused host endpoint replacement. Relay new
# records to this log and, as Kubernetes Events, to the Node; records whose
# Event cannot be posted yet are retried.
$script:reportedHnsTrigger = $null
function Invoke-HnsDeletionReport()
{
    $trigger = Get-CalicoHnsReportTrigger
    if ($trigger -eq $script:reportedHnsTrigger) { return }
    & .\calico-node.exe component node report-hns-deletions 2>&1 | Out-Host
    if ($LASTEXITCODE -eq 0) { $script:reportedHnsTrigger = $trigger }
}

# Run the startup script whenever kubelet (re)starts. This makes sure that we refresh our Node annotations if
# kubelet recreates the Node resource.
$kubeletPid = -1
$calicoStartupCompleted = $false
while ($True)
{
    try
    {
        # Run calico-node.exe if kubelet starts/restarts
        $currentKubeletPid = (Get-Process -Name kubelet -ErrorAction Stop).id
        if ($currentKubeletPid -NE $kubeletPid)
        {
            Write-Host "Kubelet has (re)started, (re)initialising the node..."
            $kubeletPid = $currentKubeletPid
            while ($true)
            {
                $calicoStartupCompleted = $false
                $started = Invoke-CalicoNodeInitialization {
                    if ($l2bridgeBackend) { Start-L2BridgeNode } else { Start-OverlayNode }
                }
                if ($started) {
                    $calicoStartupCompleted = $true
                    break
                }

                Write-Host "Calico node initialisation failed, will retry..."
                # A refused host endpoint replacement fails startup on every
                # attempt; relay it while retrying rather than only after.
                Invoke-HnsDeletionReport
                Start-Sleep 1
            }
        }
    }
    catch
    {
        Write-Host "Kubelet not running, waiting for Kubelet to start..."
        Set-CalicoNodeStartupReady -Ready $false
        $calicoStartupCompleted = $false
        $kubeletPid = -1
    }

    # Token refresher only needs to run in hostprocess containers
    if ($env:CONTAINER_SANDBOX_MOUNT_POINT -AND ("$env:CNI_PLUGIN_TYPE" -eq "Calico")) {
        Ensure-TokenRefresher
    }

    # Revive the complete-startup manager if it died. Previously it was only
    # (re)started in the kubelet-restart branches, so a crashed manager left
    # the node condition unmanaged until kubelet itself restarted.
    if ($calicoStartupCompleted) {
        Ensure-CompleteStartupManager
        if ($l2bridgeBackend) {
            Invoke-RemoteAccessApiRepairIfNeeded
            Invoke-BgpDriftRepairIfNeeded
            Invoke-BgpEmptyRibRepairIfNeeded
            Invoke-BgpPeerReconnectIfNeeded
        }

        # If the Calico network vanished out-of-band (HNS reset, manual
        # deletion), force the kubelet-restart branch to re-run startup on
        # the next iteration. Without this, this loop considered the node
        # initialised forever while no pod network existed at all. The
        # check looks for the backend's own network type: under vxlan the
        # Calico network is an Overlay, and looking for an L2Bridge there
        # re-ran initialisation every pass against a healthy node.
        $calicoNetStillUp = $false
        $networks = $null
        try {
            $networks = Get-HnsNetwork -ErrorAction Stop
        } catch {
            # A failed query says nothing about the network; keep the node's state.
            Write-Host ("WARNING: cannot observe HNS networks: " + $_.Exception.Message)
            $calicoNetStillUp = $true
        }
        if ($null -ne $networks) { try {
            $observedNetwork = Select-CalicoHnsNetwork -Networks $networks
            $calicoNetStillUp = [bool]$observedNetwork
            if ($l2bridgeBackend -and $calicoNetStillUp) {
                # A CHECK replacement can finish entirely between polls.
                # Existence alone must not hide a changed RRAS binding.
                $marker = Join-Path (Get-CalicoHnsHookPaths).InstallDir 'bridge-epoch.flag'
                $calicoNetStillUp = Test-CalicoBridgeMarkerMatchesNetwork -MarkerPath $marker -Network $observedNetwork
            }
        } catch {} }
        if (-not $calicoNetStillUp) {
            Write-Host ("WARNING: Calico " + $calicoNetworkType + " network disappeared or binding changed; re-running node initialisation")
            $calicoStartupCompleted = $false
            Set-CalicoNodeStartupReady -Ready $false
            $kubeletPid = -1
        }
    }

    Invoke-HnsDeletionReport

    Start-Sleep 10
}
