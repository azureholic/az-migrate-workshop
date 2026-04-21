# Azure Migration Workshop - Post-Deploy IP Fix
#
# Fixes the fixed-IP assignment for the nested VMs on an already-deployed
# environment, without reinstalling them from rebuilt ISOs.
#
# Target fixed IPs:
#   az-migrate  -> 192.168.100.10
#   DC01 (ADDS) -> 192.168.100.20
#   webapp-vm   -> 192.168.100.30
#   ubuntu-vm   -> 192.168.100.40
#
# Strategy (runs on vm-dc via "az vm run-command invoke"):
#   1. Clean stale DHCP reservations/leases for the four target IPs.
#   2. For each nested VM that exists:
#        a. Read its MAC from Hyper-V.
#        b. Try to find its current active lease (by HostName or by MAC
#           matched against the ClientId, which for Ubuntu may be a DUID).
#        c. Create a reservation using whatever ClientId the VM is
#           actually sending (MAC for Windows, DUID or MAC for Ubuntu).
#           This avoids having to edit netplan on already-installed
#           Ubuntu VMs.
#   3. Reboot each nested VM so it requests a fresh lease and picks up
#      the reserved IP.
#   4. Refresh the netsh port-proxy rules (:33389 -> .10, :5432 -> .30)
#      so they match the new IPs.

param(
    [string]$ResourceGroupName,
    [string]$VMName = "vm-dc"
)

$ErrorActionPreference = "Stop"

# Read config from dc-infra\main.bicepparam (single source of truth)
$bicepParamFile = Join-Path $PSScriptRoot "dc-infra\main.bicepparam"
$bicepContent = Get-Content $bicepParamFile -Raw
if (-not $ResourceGroupName) {
    $ResourceGroupName = [regex]::Match($bicepContent, "param resourceGroupName = '([^']+)'").Groups[1].Value
}

Write-Host "`n=== Azure Migration Workshop - Post-Deploy IP Fix ===" -ForegroundColor Yellow
Write-Host "Resource Group: $ResourceGroupName" -ForegroundColor Cyan
Write-Host "DC VM Name:     $VMName`n" -ForegroundColor Cyan

# ============================================================
# Remote script: runs inside vm-dc
# ============================================================
$remoteScript = @'
$ErrorActionPreference = 'Continue'

$ScopeId = '192.168.100.0'

# VM name -> target static IP
$targets = [ordered]@{
    'az-migrate' = '192.168.100.10'
    'DC01'       = '192.168.100.20'
    'webapp-vm'  = '192.168.100.30'
    'ubuntu-vm'  = '192.168.100.40'
}

Write-Host '--- Step 1: clean stale reservations/leases for target IPs ---'
foreach ($ip in $targets.Values) {
    Get-DhcpServerv4Reservation -ScopeId $ScopeId -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq $ip } |
        ForEach-Object {
            Write-Host ("  Removing stale reservation {0} ({1})" -f $_.IPAddress, $_.Name)
            Remove-DhcpServerv4Reservation -ScopeId $ScopeId -IPAddress $_.IPAddress -ErrorAction SilentlyContinue
        }
    Get-DhcpServerv4Lease -ScopeId $ScopeId -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq $ip } |
        ForEach-Object {
            Write-Host ("  Removing stale lease       {0} ({1})" -f $_.IPAddress, $_.HostName)
            Remove-DhcpServerv4Lease -ScopeId $ScopeId -IPAddress $_.IPAddress -ErrorAction SilentlyContinue
        }
}

Write-Host ''
Write-Host '--- Step 2: create reservation for each running nested VM ---'

# Normalise a MAC (any separator or no separator) to "aa-bb-cc-dd-ee-ff"
function Format-Mac {
    param([string]$Mac)
    $clean = ($Mac -replace '[^0-9A-Fa-f]', '').ToLower()
    if ($clean.Length -ne 12) { return $null }
    ($clean -replace '(..)(..)(..)(..)(..)(..)', '$1-$2-$3-$4-$5-$6')
}

foreach ($vmEntry in $targets.GetEnumerator()) {
    $vmName = $vmEntry.Key
    $targetIp = $vmEntry.Value

    $vm = Get-VM -Name $vmName -ErrorAction SilentlyContinue
    if (-not $vm) {
        Write-Host ("  [skip] VM not found: {0}" -f $vmName) -ForegroundColor DarkGray
        continue
    }

    $adapter = Get-VMNetworkAdapter -VMName $vmName | Select-Object -First 1
    if (-not $adapter -or -not $adapter.MacAddress) {
        Write-Host ("  [skip] No MAC for VM: {0}" -f $vmName) -ForegroundColor Yellow
        continue
    }
    $mac = Format-Mac -Mac $adapter.MacAddress
    Write-Host ("  {0}: MAC={1} target={2}" -f $vmName, $mac, $targetIp)

    # Prefer the ClientId the VM is currently using (handles Ubuntu DUID).
    # Fall back to the MAC if no lease can be found.
    $clientId = $null
    $leases = Get-DhcpServerv4Lease -ScopeId $ScopeId -ErrorAction SilentlyContinue

    # Try HostName match first (webapp-vm reports hostname "ubuntu-webapp" etc.)
    $hostCandidates = @($vmName, ($vmName -replace '-vm$',''), "ubuntu-$($vmName -replace '-vm$','')")
    $lease = $leases | Where-Object {
        $hn = $_.HostName
        $hostCandidates | Where-Object { $hn -and $hn -like "*$_*" }
    } | Select-Object -First 1

    if (-not $lease) {
        # Try to match by MAC substring inside ClientId
        $macNoSep = ($mac -replace '-','')
        $lease = $leases | Where-Object {
            $cid = ($_.ClientId -replace '[^0-9A-Fa-f]','').ToLower()
            $cid -and ($cid -eq $macNoSep -or $cid.EndsWith($macNoSep))
        } | Select-Object -First 1
    }

    if ($lease) {
        $clientId = $lease.ClientId
        Write-Host ("    found lease {0} ClientId={1} HostName={2}" -f $lease.IPAddress, $clientId, $lease.HostName)
        # Remove that old lease (different IP) so the VM takes the reserved one
        if ($lease.IPAddress -ne $targetIp) {
            Remove-DhcpServerv4Lease -ScopeId $ScopeId -IPAddress $lease.IPAddress -ErrorAction SilentlyContinue
        }
    } else {
        $clientId = $mac
        Write-Host "    no lease found - reserving by MAC"
    }

    # Remove any other reservation using the same ClientId
    Get-DhcpServerv4Reservation -ScopeId $ScopeId -ErrorAction SilentlyContinue |
        Where-Object { ($_.ClientId -replace '[^0-9A-Fa-f]','').ToLower() -eq (($clientId -replace '[^0-9A-Fa-f]','').ToLower()) } |
        ForEach-Object {
            Remove-DhcpServerv4Reservation -ScopeId $ScopeId -IPAddress $_.IPAddress -ErrorAction SilentlyContinue
        }

    try {
        Add-DhcpServerv4Reservation -ScopeId $ScopeId -IPAddress $targetIp -ClientId $clientId `
            -Name $vmName -Description "$vmName fixed IP (post-deploy-ipfix)" -ErrorAction Stop
        Write-Host ("    reservation added: {0} -> {1}" -f $clientId, $targetIp) -ForegroundColor Green
    } catch {
        Write-Host ("    ERROR adding reservation: {0}" -f $_.Exception.Message) -ForegroundColor Red
    }
}

Write-Host ''
Write-Host '--- Step 3: reboot nested VMs so they request the reserved IP ---'
foreach ($vmEntry in $targets.GetEnumerator()) {
    $vmName = $vmEntry.Key
    $vm = Get-VM -Name $vmName -ErrorAction SilentlyContinue
    if (-not $vm) { continue }

    if ($vm.State -eq 'Running') {
        Write-Host ("  Restarting {0}..." -f $vmName)
        try {
            # Graceful shutdown via integration services, then start
            Stop-VM -Name $vmName -Force -ErrorAction Stop
        } catch {
            Write-Host ("    graceful stop failed, turning off: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            Stop-VM -Name $vmName -TurnOff -Force -ErrorAction SilentlyContinue
        }
        # Wait for Off
        $deadline = (Get-Date).AddMinutes(3)
        while ((Get-VM -Name $vmName).State -ne 'Off' -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
        }
        Start-VM -Name $vmName -ErrorAction SilentlyContinue
        Write-Host ("    {0} started" -f $vmName) -ForegroundColor Green
    } else {
        Write-Host ("  {0} is {1}, starting..." -f $vmName, $vm.State)
        Start-VM -Name $vmName -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host '--- Step 4: refresh netsh portproxy rules ---'
# Clean existing rules on :33389 and :5432
netsh interface portproxy delete v4tov4 listenport=33389 listenaddress=0.0.0.0 2>$null | Out-Null
netsh interface portproxy delete v4tov4 listenport=5432  listenaddress=0.0.0.0 2>$null | Out-Null
# Recreate
netsh interface portproxy add v4tov4 listenport=33389 listenaddress=0.0.0.0 connectport=3389 connectaddress=192.168.100.10 | Out-Null
netsh interface portproxy add v4tov4 listenport=5432  listenaddress=0.0.0.0 connectport=5432 connectaddress=192.168.100.30 | Out-Null
Write-Host '  :33389 -> 192.168.100.10:3389'
Write-Host '  :5432  -> 192.168.100.30:5432'

Write-Host ''
Write-Host '--- Final DHCP reservation state ---'
Get-DhcpServerv4Reservation -ScopeId $ScopeId | Sort-Object IPAddress |
    Format-Table IPAddress, ClientId, Name, Description -AutoSize | Out-String | Write-Host

Write-Host 'IP fix complete. Wait ~60-120s for nested VMs to boot and request DHCP.'
'@

# ============================================================
# Invoke remote script on vm-dc
# ============================================================
Write-Host "Running IP fix script on $VMName..." -ForegroundColor Yellow
Write-Host "(this reboots each nested VM - expect 2-3 minutes)`n" -ForegroundColor Cyan

$tempFile = [System.IO.Path]::GetTempFileName() + ".ps1"
$remoteScript | Out-File -FilePath $tempFile -Encoding ASCII

try {
    $output = & az vm run-command invoke `
        --resource-group $ResourceGroupName `
        --name $VMName `
        --command-id RunPowerShellScript `
        --scripts "@$tempFile" `
        --output json 2>$null

    $result = ($output | ConvertFrom-Json).value
    $stdOut = ($result | Where-Object { $_.code -like '*StdOut*' }).message
    $stdErr = ($result | Where-Object { $_.code -like '*StdErr*' }).message

    if ($stdOut) { Write-Host $stdOut -ForegroundColor Gray }
    if ($stdErr -and $stdErr.Trim()) { Write-Host "Warnings/Errors: $stdErr" -ForegroundColor Yellow }

    Write-Host "`n=== Post-Deploy IP Fix Complete ===" -ForegroundColor Green
    Write-Host "Target IPs:" -ForegroundColor Cyan
    Write-Host "  az-migrate  -> 192.168.100.10" -ForegroundColor Gray
    Write-Host "  DC01 (ADDS) -> 192.168.100.20" -ForegroundColor Gray
    Write-Host "  webapp-vm   -> 192.168.100.30" -ForegroundColor Gray
    Write-Host "  ubuntu-vm   -> 192.168.100.40" -ForegroundColor Gray
    Write-Host "`nAllow 1-2 minutes for nested VMs to finish booting." -ForegroundColor Cyan
} catch {
    Write-Host "ERROR: IP fix failed: $_" -ForegroundColor Red
    exit 1
} finally {
    Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
}
