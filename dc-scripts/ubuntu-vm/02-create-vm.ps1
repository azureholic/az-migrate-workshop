# Create Ubuntu VM in Hyper-V with Fully Unattended Setup
# This script runs on the DC VM
# Uses Gen 1 VM (BIOS boot) with a pre-built autoinstall ISO.

param(
    [string]$VMName = "ubuntu-vm",
    [string]$IsoPath = "C:\dc-files\ubuntu-24.04.3-autoinstall.iso",
    [string]$VMPath = "C:\VMs",
    [string]$VHDPath = "C:\VMs\ubuntu-vm\ubuntu-vm.vhdx",
    [int64]$VHDSize = 50GB,
    [int64]$MemoryStartupBytes = 4GB,
    [int]$ProcessorCount = 2,
    [string]$SwitchName = "NAT-Switch",
    [string]$StaticIP = "192.168.100.40"
)

$ErrorActionPreference = 'Stop'

Write-Host "=== Create Ubuntu VM in Hyper-V ===" -ForegroundColor Yellow
Write-Host "VM Name: $VMName" -ForegroundColor Cyan
Write-Host "ISO: $IsoPath" -ForegroundColor Cyan
Write-Host "VM Path: $VMPath`n" -ForegroundColor Cyan

# ============================================
# 1. Verify Prerequisites
# ============================================
Write-Host "[1/7] Verifying prerequisites..." -ForegroundColor Yellow

# Check if Hyper-V is enabled
try {
    $hyperv = Get-WindowsFeature -Name Hyper-V
    if (-not $hyperv.Installed) {
        Write-Host "ERROR: Hyper-V is not installed!" -ForegroundColor Red
        Write-Host "Please run 03-enable-hyperv.ps1 first" -ForegroundColor Cyan
        exit 1
    }
    Write-Host "Hyper-V is installed" -ForegroundColor Green
} catch {
    Write-Host "ERROR: Cannot check Hyper-V status: $_" -ForegroundColor Red
    exit 1
}

# Check if Ubuntu ISO exists
if (-not (Test-Path $IsoPath)) {
    Write-Host "ERROR: Ubuntu ISO not found: $IsoPath" -ForegroundColor Red
    Write-Host "Please run 01-download-iso.ps1 first" -ForegroundColor Cyan
    exit 1
}
Write-Host "Ubuntu ISO found: $IsoPath" -ForegroundColor Green

# ============================================
# 2. Create VM Directory
# ============================================
Write-Host "`n[2/7] Creating VM directory..." -ForegroundColor Yellow

$vmDir = Split-Path $VHDPath -Parent
if (Test-Path $vmDir) {
    Write-Host "Removing existing directory: $vmDir" -ForegroundColor Yellow
    Remove-Item -Path $vmDir -Recurse -Force
}
New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
Write-Host "Created directory: $vmDir" -ForegroundColor Green

# ============================================
# 3. Verify NAT Virtual Switch
# ============================================
Write-Host "`n[3/7] Verifying NAT virtual switch..." -ForegroundColor Yellow

# NAT switch should be created by 02-prep-dc.ps1
$existingSwitch = Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue

if ($existingSwitch) {
    Write-Host "NAT switch found: $SwitchName" -ForegroundColor Green
    Write-Host "  Type: $($existingSwitch.SwitchType)" -ForegroundColor Gray
} else {
    Write-Host "ERROR: NAT switch not found: $SwitchName" -ForegroundColor Red
    Write-Host "Please ensure 02-prep-dc.ps1 was run successfully" -ForegroundColor Yellow
    exit 1
}

# ============================================
# 4. Create VM
# ============================================
Write-Host "`n[4/7] Creating virtual machine..." -ForegroundColor Yellow

# Check if VM already exists
$existingVM = Get-VM -Name $VMName -ErrorAction SilentlyContinue

if ($existingVM) {
    Write-Host "ERROR: VM already exists: $VMName" -ForegroundColor Red
    Write-Host "Current state: $($existingVM.State)" -ForegroundColor Yellow
    Write-Host "Please remove the existing VM first or use a different name" -ForegroundColor Cyan
    exit 1
}

# Create the VM (Gen 1 for BIOS boot)
Write-Host "Creating VM: $VMName (Generation 1)" -ForegroundColor Cyan

New-VM -Name $VMName `
    -MemoryStartupBytes $MemoryStartupBytes `
    -Generation 1 `
    -NewVHDPath $VHDPath `
    -NewVHDSizeBytes $VHDSize `
    -SwitchName $SwitchName `
    -Path $VMPath

Write-Host "VM created successfully" -ForegroundColor Green

# ============================================
# 5. Configure VM Settings
# ============================================
Write-Host "`n[5/7] Configuring VM settings..." -ForegroundColor Yellow

# Set processor count
Set-VMProcessor -VMName $VMName -Count $ProcessorCount
Write-Host "Processors: $ProcessorCount" -ForegroundColor Gray

# Enable dynamic memory
Set-VMMemory -VMName $VMName -DynamicMemoryEnabled $true -MinimumBytes 2GB -MaximumBytes $MemoryStartupBytes
Write-Host "Memory: Dynamic (2GB - $([math]::Round($MemoryStartupBytes/1GB))GB)" -ForegroundColor Gray

# Attach the autoinstall ISO to the built-in IDE DVD drive
Set-VMDvdDrive -VMName $VMName -Path $IsoPath
Write-Host "Autoinstall ISO attached to DVD" -ForegroundColor Gray

# Set boot order: CD first (Gen 1 uses BIOS boot order)
Set-VMBios -VMName $VMName -StartupOrder @('CD', 'IDE', 'LegacyNetworkAdapter', 'Floppy')
Write-Host "Boot order: CD first" -ForegroundColor Gray

# Enable guest services (for integration)
Enable-VMIntegrationService -VMName $VMName -Name "Guest Service Interface"
Write-Host "Guest services enabled" -ForegroundColor Gray

# ============================================
# 6. Start VM
# ============================================
Write-Host "`n[6/7] Starting VM..." -ForegroundColor Yellow

Start-VM -Name $VMName
Write-Host "VM started successfully!" -ForegroundColor Green

# Wait a moment and check status
Start-Sleep -Seconds 3
$vm = Get-VM -Name $VMName
Write-Host "`nVM Status: $($vm.State)" -ForegroundColor Cyan
Write-Host "Uptime: $($vm.Uptime)" -ForegroundColor Gray

# ============================================
# 7. Configure DHCP Reservation
# ============================================
Write-Host "`n[7/7] Configuring DHCP reservation for static IP..." -ForegroundColor Yellow
try {
    $vmNetAdapter = Get-VMNetworkAdapter -VMName $VMName
    $macAddress = $vmNetAdapter.MacAddress -replace '(..)(..)(..)(..)(..)(..)','$1-$2-$3-$4-$5-$6'

    # Remove existing reservation if present (by IP or MAC)
    Get-DhcpServerv4Reservation -ScopeId 192.168.100.0 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq $StaticIP -or $_.ClientId -eq $macAddress } |
        Remove-DhcpServerv4Reservation -ErrorAction SilentlyContinue

    # Remove any stale lease held by this MAC (from a previous VM)
    Get-DhcpServerv4Lease -ScopeId 192.168.100.0 -ErrorAction SilentlyContinue |
        Where-Object { $_.ClientId -eq $macAddress } |
        Remove-DhcpServerv4Lease -ErrorAction SilentlyContinue

    Add-DhcpServerv4Reservation -ScopeId 192.168.100.0 -IPAddress $StaticIP -ClientId $macAddress -Name $VMName -Description "Ubuntu VM"
    Write-Host "DHCP reservation added: $VMName -> $StaticIP (MAC: $macAddress)" -ForegroundColor Green
} catch {
    Write-Host "WARNING: Could not add DHCP reservation: $_" -ForegroundColor Yellow
    Write-Host "VM will use dynamic IP from DHCP" -ForegroundColor Yellow
}

# ============================================
# Summary
# ============================================
Write-Host "`n=== VM Creation Complete ===" -ForegroundColor Yellow
Write-Host "VM Details:" -ForegroundColor Cyan
Write-Host "  Name: $VMName" -ForegroundColor Gray
Write-Host "  Generation: 1 (BIOS)" -ForegroundColor Gray
Write-Host "  State: $($vm.State)" -ForegroundColor Gray
Write-Host "  CPUs: $ProcessorCount" -ForegroundColor Gray
Write-Host "  Memory: $([math]::Round($MemoryStartupBytes/1GB))GB" -ForegroundColor Gray
Write-Host "  VHD: $VHDPath ($([math]::Round($VHDSize/1GB))GB)" -ForegroundColor Gray
Write-Host "  Switch: $SwitchName" -ForegroundColor Gray
Write-Host "  ISO: $IsoPath" -ForegroundColor Gray

Write-Host "`nNext Steps:" -ForegroundColor Yellow
Write-Host "1. The VM boots from the autoinstall ISO" -ForegroundColor Cyan
Write-Host "2. Fully unattended installation runs automatically" -ForegroundColor Cyan
Write-Host "3. Installation typically takes 10-15 minutes" -ForegroundColor Cyan
Write-Host "4. After installation, the VM will reboot automatically" -ForegroundColor Cyan
Write-Host "5. Remove the ISO from DVD drive after the first reboot" -ForegroundColor Cyan
Write-Host ""
