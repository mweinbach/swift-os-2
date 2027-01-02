# Collects bring-up data and SoC firmware from Windows onto this drive.
# Reads only. Works in Windows PowerShell 5.1 and later.
param(
    [string]$OutRoot = $PSScriptRoot,
    [string]$DriverStore = '',
    [switch]$NoFirmware
)
$ErrorActionPreference = 'Continue'
if (-not $DriverStore) { $DriverStore = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository' }
if (Test-Path (Join-Path $PSScriptRoot 'NOFW')) { $NoFirmware = $true }

$n = 1
while (Test-Path (Join-Path $OutRoot ('WIN{0:D3}' -f $n))) { $n++ }
$Out = Join-Path $OutRoot ('WIN{0:D3}' -f $n)
New-Item -ItemType Directory -Path $Out | Out-Null
$Log = Join-Path $Out 'collect.txt'

function Write-Text($name, $lines) {
    $path = Join-Path $Out $name
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllLines($path, [string[]]@($lines))
}
function Write-Bytes($name, [byte[]]$bytes) {
    $path = Join-Path $Out $name
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllBytes($path, $bytes)
}
function Step($name, [scriptblock]$body) {
    Write-Host "== $name"
    try { & $body } catch { Add-Content -Path $Log -Value "$name failed: $_"; Write-Warning "$name failed: $_" }
}

Step 'system' {
    $cs = Get-CimInstance Win32_ComputerSystem
    $csp = Get-CimInstance Win32_ComputerSystemProduct
    $bios = Get-CimInstance Win32_BIOS
    $board = Get-CimInstance Win32_BaseBoard
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $os = Get-CimInstance Win32_OperatingSystem
    Write-Text 'REPORT.TXT' @(
        "os: $($os.Caption) $($os.Version)",
        "system.manufacturer: $($cs.Manufacturer)",
        "system.product: $($cs.Model)",
        "system.version: $($csp.Version)",
        "system.sku: $($cs.SystemSKUNumber)",
        "system.family: $($cs.SystemFamily)",
        "system.board: $($board.Product)",
        "bios.vendor: $($bios.Manufacturer)",
        "bios.version: $($bios.SMBIOSBIOSVersion)",
        "bios.ec: $($bios.EmbeddedControllerMajorVersion).$($bios.EmbeddedControllerMinorVersion)",
        "cpu.manufacturer: $($cpu.Manufacturer)",
        "cpu.version: $($cpu.Name)",
        "cpu.cores: $($cpu.NumberOfCores)",
        "memory.bytes: $($cs.TotalPhysicalMemory)"
    )
}

Step 'ACPI tables' {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SwiftOSAcpiReader {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint EnumSystemFirmwareTables(uint provider, byte[] buffer, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint GetSystemFirmwareTable(uint provider, uint id, byte[] buffer, uint size);
    const uint Acpi = 0x41435049;
    public static uint[] List() {
        uint size = EnumSystemFirmwareTables(Acpi, null, 0);
        byte[] b = new byte[size];
        EnumSystemFirmwareTables(Acpi, b, size);
        uint[] ids = new uint[size / 4];
        Buffer.BlockCopy(b, 0, ids, 0, ids.Length * 4);
        return ids;
    }
    public static byte[] Get(uint id) {
        uint size = GetSystemFirmwareTable(Acpi, id, null, 0);
        byte[] b = new byte[size];
        GetSystemFirmwareTable(Acpi, id, b, size);
        return b;
    }
}
'@
    $seen = @{}
    foreach ($id in [SwiftOSAcpiReader]::List()) {
        $sig = [Text.Encoding]::ASCII.GetString([BitConverter]::GetBytes($id))
        # MSDM and SLIC hold product keys. Windows returns one table per signature.
        if ($sig -in @('MSDM', 'SLIC', 'FACS') -or $seen.ContainsKey($sig)) { continue }
        $seen[$sig] = $true
        $bytes = [SwiftOSAcpiReader]::Get($id)
        if ($bytes.Length -ge 36) { Write-Bytes ('acpi\' + ($sig -replace '[^A-Za-z0-9_]', '_') + '.aml') $bytes }
    }
}

# Instance suffixes of USB, Bluetooth, storage, and software devices can be
# serial numbers or addresses, so only platform buses keep them.
function Hide-Instance([string]$id) {
    if (-not $id) { return '' }
    $parts = $id -split '\\'
    if ($parts.Count -lt 3 -or $parts[0] -in @('ACPI', 'PCI', 'ACPI_HAL', 'ROOT', 'UEFI')) { return $id }
    return ($parts[0..($parts.Count - 2)] -join '\') + '\*'
}

Step 'devices' {
    $keys = 'DEVPKEY_Device_HardwareIds', 'DEVPKEY_Device_CompatibleIds', 'DEVPKEY_Device_BiosDeviceName',
            'DEVPKEY_Device_LocationPaths', 'DEVPKEY_Device_LocationInfo', 'DEVPKEY_Device_Parent',
            'DEVPKEY_Device_Address', 'DEVPKEY_Device_BusReportedDeviceDesc', 'DEVPKEY_Device_Service',
            'DEVPKEY_Device_DriverInfPath', 'DEVPKEY_Device_DriverVersion', 'DEVPKEY_Device_DriverProvider'
    $skip = 'SWD', 'BTHENUM', 'BTHLE', 'BTHLEDEVICE', 'BTH', 'STORAGE', 'SW', 'PRINTENUM', 'USBSTOR', 'WPDBUSENUMROOT'
    $rows = foreach ($d in Get-PnpDevice -PresentOnly) {
        if (($d.InstanceId -split '\\')[0] -in $skip) { continue }
        $row = [ordered]@{ Id = Hide-Instance $d.InstanceId; Class = $d.Class; Name = $d.FriendlyName; Status = "$($d.Status)" }
        foreach ($p in Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName $keys -ErrorAction SilentlyContinue) {
            if ($null -eq $p.Data) { continue }
            $k = $p.KeyName -replace '^DEVPKEY_Device_', ''
            $row[$k] = if ($k -eq 'Parent') { Hide-Instance $p.Data } else { $p.Data }
        }
        [pscustomobject]$row
    }
    Write-Text 'devices.json' (ConvertTo-Json -InputObject @($rows) -Depth 4)
}

Step 'memory and interrupt assignments' {
    $lines = foreach ($r in Get-CimInstance Win32_PnPAllocatedResource) {
        $dev = Hide-Instance $r.Dependent.DeviceID
        $a = $r.Antecedent
        $kind = $a.CimClass.CimClassName
        if ($kind -eq 'Win32_IRQResource') { "$dev`tirq`t$($a.IRQNumber)" }
        elseif ($kind -eq 'Win32_DeviceMemoryAddress') { "$dev`tmem`t$($a.StartingAddress)" }
        elseif ($kind -eq 'Win32_PortResource') { "$dev`tio`t$($a.StartingAddress)" }
        elseif ($kind -eq 'Win32_DMAChannel') { "$dev`tdma`t$($a.DMAChannel)" }
    }
    $ranges = foreach ($m in Get-CimInstance Win32_DeviceMemoryAddress) { "range`t{0:x}`t{1:x}" -f $m.StartingAddress, $m.EndingAddress }
    Write-Text 'resources.tsv' (@($lines) + @($ranges))
}

Step 'displays' {
    $i = 0
    foreach ($m in Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum\DISPLAY' -ErrorAction Stop) {
        foreach ($inst in Get-ChildItem $m.PSPath) {
            $edid = (Get-ItemProperty -Path (Join-Path $inst.PSPath 'Device Parameters') -Name EDID -ErrorAction SilentlyContinue).EDID
            if ($edid) { Write-Bytes ('display\{0}-{1}.edid' -f $m.PSChildName, $i) $edid; $i++ }
        }
    }
}

Step 'drivers' {
    $rows = Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DriverProviderName -ne 'Microsoft' } |
        Select-Object DeviceName, DeviceClass, DriverProviderName, DriverVersion, InfName, HardWareID
    Write-Text 'drivers.json' (ConvertTo-Json -InputObject @($rows))
}

Step 'USB-C and boot environment' {
    $usbKeys = 'DEVPKEY_Device_LocationPaths', 'DEVPKEY_Device_BiosDeviceName', 'DEVPKEY_Device_Parent',
               'DEVPKEY_Device_Children', 'DEVPKEY_Device_Service', 'DEVPKEY_Device_DriverInfPath',
               'DEVPKEY_Device_HardwareIds', 'DEVPKEY_Device_CompatibleIds', 'DEVPKEY_Device_Address',
               'DEVPKEY_Device_PowerData', 'DEVPKEY_PciDevice_CurrentLinkSpeed', 'DEVPKEY_PciDevice_CurrentLinkWidth'
    $rows = foreach ($d in Get-PnpDevice -ErrorAction SilentlyContinue) {
        $bus = ($d.InstanceId -split '\\')[0]
        $platform = $bus -in @('ACPI', 'PCI', 'USB4', 'URS', 'UCM')
        $isUsb = $d.Class -in @('USB', 'UCM', 'USBFunctionController', 'USBDevice') -or
                 $d.FriendlyName -match 'USB|UCSI|Type-C|xHCI|USB4|Thunderbolt|Dual.?Role|Connector|Glink|PMIC'
        if (-not $isUsb -or -not ($platform -or $d.InstanceId -match '^USB\\ROOT_HUB')) { continue }
        $row = [ordered]@{ Id = Hide-Instance $d.InstanceId; Class = $d.Class; Name = $d.FriendlyName
                           Status = "$($d.Status)"; Present = [bool]$d.Present }
        foreach ($p in Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName $usbKeys -ErrorAction SilentlyContinue) {
            if ($null -eq $p.Data) { continue }
            $k = $p.KeyName -replace '^DEVPKEY_(Pci)?Device_', ''
            $row[$k] = switch ($k) {
                'Parent' { Hide-Instance $p.Data }
                'Children' { @($p.Data | ForEach-Object { Hide-Instance $_ }) }
                'PowerData' { ($p.Data | ForEach-Object { $_.ToString('x2') }) -join '' }
                default { $p.Data }
            }
        }
        [pscustomobject]$row
    }
    Write-Text 'usb-link\windows-usb.json' (ConvertTo-Json -InputObject @($rows) -Depth 4)

    $secure = try { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction Stop).UEFISecureBootEnabled } catch { 'unknown' }
    $lines = @("secure_boot=$secure", "firmware_type=$env:firmware_type")
    $dg = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction SilentlyContinue
    if ($dg) { $lines += "vbs_status=$($dg.VirtualizationBasedSecurityStatus)"; $lines += "vbs_running=$($dg.SecurityServicesRunning -join ',')" }
    $lines += "hypervisor_present=$((Get-CimInstance Win32_ComputerSystem).HypervisorPresent)"
    # Keep only descriptions and loader paths from the boot configuration.
    $bcd = & bcdedit /enum firmware 2>$null
    if ($LASTEXITCODE -eq 0) { $lines += @($bcd | Where-Object { $_ -match '^(description|path)\s' }) }
    Write-Text 'boot\windows-boot.txt' $lines

    # Driver setup files describe how Windows binds the USB controllers.
    foreach ($pkg in Get-ChildItem -Path $DriverStore -Directory -ErrorAction SilentlyContinue) {
        if ($pkg.Name -notmatch '^(qc|urs|ucm).*(usb|ucsi|ucm|urs|xhci|glink|pmic|typec|dwc|fn|smmu|pep)') { continue }
        foreach ($f in Get-ChildItem -Path $pkg.FullName -Filter '*.inf' -File -ErrorAction SilentlyContinue) {
            $dest = Join-Path $Out ('usb-link\inf\' + $pkg.Name)
            New-Item -ItemType Directory -Force -Path $dest | Out-Null
            Copy-Item -LiteralPath $f.FullName -Destination $dest -ErrorAction SilentlyContinue
        }
    }
}

if (-not $NoFirmware) {
    Step 'firmware files' {
        $always = '\.(mbn|mdt|elf|jsn|dtb|dtbo|b\d\d)$'
        $maybe = '\.(bin|fw|tlv|img|dat|acdb|qwsp|xml|inf)$'
        $budget = 2GB
        $manifest = New-Object System.Collections.Generic.List[string]
        foreach ($pkg in Get-ChildItem -Path $DriverStore -Directory) {
            $files = @(Get-ChildItem -Path $pkg.FullName -Recurse -File -ErrorAction SilentlyContinue)
            $hasImage = @($files | Where-Object { $_.Name -match $always }).Count -gt 0
            $soc = $pkg.Name -match '^(qc|qcwlan|athw|qca|nv|surface)'
            if (-not ($hasImage -or $soc)) { continue }
            $pick = @($files | Where-Object { $_.Name -match $always -or $_.Name -match $maybe })
            if (-not @($pick | Where-Object { $_.Extension -notin '.inf', '.xml' }).Count) { continue }
            foreach ($f in $pick) {
                $rel = $f.FullName.Substring($pkg.FullName.Length).TrimStart('\', '/')
                $dest = Join-Path (Join-Path (Join-Path $Out 'firmware') $pkg.Name) $rel
                if ($f.Length -gt $budget) { Add-Content -Path $Log -Value "skipped (size limit) $($pkg.Name)\$rel"; continue }
                try {
                    New-Item -ItemType Directory -Force -Path (Split-Path $dest) | Out-Null
                    Copy-Item -LiteralPath $f.FullName -Destination $dest -ErrorAction Stop
                    $budget -= $f.Length
                    $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLower()
                    $manifest.Add("$hash  $($pkg.Name)/$($rel -replace '\\', '/')")
                } catch { Add-Content -Path $Log -Value "could not copy $($pkg.Name)\$rel : $_" }
            }
        }
        Write-Text 'firmware.sha256' $manifest
        Write-Host "   copied $($manifest.Count) firmware files"
    }
}

Write-Host "Saved to $Out"
