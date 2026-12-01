param(
    [string]$DeviceName = "AURAMAN-ESP32S3",
    [string]$Command = ""
)

Add-Type -AssemblyName System.Runtime.WindowsRuntime
[Windows.Devices.Bluetooth.BluetoothLEDevice, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.BluetoothCacheMode, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Enumeration.DeviceInformation, Windows.Devices.Enumeration, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Enumeration.DeviceInformationCollection, Windows.Devices.Enumeration, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Enumeration.DevicePairingResult, Windows.Devices.Enumeration, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.GenericAttributeProfile.GattDeviceServicesResult, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.GenericAttributeProfile.GattCharacteristicsResult, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.GenericAttributeProfile.GattCharacteristic, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.GenericAttributeProfile.GattReadResult, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.GenericAttributeProfile.GattWriteResult, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Bluetooth.GenericAttributeProfile.GattCommunicationStatus, Windows.Devices.Bluetooth, ContentType=WindowsRuntime] | Out-Null
[Windows.Storage.Streams.IBuffer, Windows.Storage.Streams, ContentType=WindowsRuntime] | Out-Null
[Windows.Storage.Streams.DataWriter, Windows.Storage.Streams, ContentType=WindowsRuntime] | Out-Null
[Windows.Storage.Streams.DataReader, Windows.Storage.Streams, ContentType=WindowsRuntime] | Out-Null

$asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]

function Await-WinRT($WinRtTask, $ResultType) {
    $netTask = $asTaskGeneric.MakeGenericMethod($ResultType).Invoke($null, @($WinRtTask))
    $netTask.Wait(-1) | Out-Null
    return $netTask.Result
}

$serviceUuid = [Guid]"6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
$rxUuid      = [Guid]"6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
$txUuid      = [Guid]"6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

Write-Host "Looking for '$DeviceName' via Windows Bluetooth..."
$targetInfo = $null
foreach ($paired in @($true, $false)) {
    $sel = [Windows.Devices.Bluetooth.BluetoothLEDevice]::GetDeviceSelectorFromPairingState($paired)
    $list = Await-WinRT ([Windows.Devices.Enumeration.DeviceInformation]::FindAllAsync($sel)) ([Windows.Devices.Enumeration.DeviceInformationCollection])
    $match = $list | Where-Object { $_.Name -eq $DeviceName } | Select-Object -First 1
    if ($null -ne $match) {
        $targetInfo = $match
        break
    }
}

if ($null -eq $targetInfo) {
    Write-Error "Could not find '$DeviceName'. Ensure ESP32-S3 is powered on and Bluetooth is On."
    exit 1
}

$bleDevice = Await-WinRT ([Windows.Devices.Bluetooth.BluetoothLEDevice]::FromIdAsync($targetInfo.Id)) ([Windows.Devices.Bluetooth.BluetoothLEDevice])
if (-not $bleDevice.DeviceInformation.Pairing.IsPaired) {
    Write-Host "Pairing with '$DeviceName'..."
    $pairRes = Await-WinRT ($bleDevice.DeviceInformation.Pairing.PairAsync()) ([Windows.Devices.Enumeration.DevicePairingResult])
    Write-Host "Pair status: $($pairRes.Status)"
}

$service = $null
$rxChar  = $null
$txChar  = $null
$lastSvcStatus  = ""
$lastCharStatus = ""

for ($attempt = 1; $attempt -le 3; $attempt++) {
    $svcResult = Await-WinRT ($bleDevice.GetGattServicesAsync([Windows.Devices.Bluetooth.BluetoothCacheMode]::Uncached)) ([Windows.Devices.Bluetooth.GenericAttributeProfile.GattDeviceServicesResult])
    $lastSvcStatus = "$($svcResult.Status)"
    foreach ($s in $svcResult.Services) {
        if ($s.Uuid -eq $serviceUuid -and $null -eq $service) {
            $service = $s
        } else {
            $s.Dispose()
        }
    }
    if ($null -ne $service) {
        $charsResult = Await-WinRT ($service.GetCharacteristicsAsync([Windows.Devices.Bluetooth.BluetoothCacheMode]::Uncached)) ([Windows.Devices.Bluetooth.GenericAttributeProfile.GattCharacteristicsResult])
        $lastCharStatus = "$($charsResult.Status)"
        $rxChar = $charsResult.Characteristics | Where-Object { $_.Uuid -eq $rxUuid } | Select-Object -First 1
        $txChar = $charsResult.Characteristics | Where-Object { $_.Uuid -eq $txUuid } | Select-Object -First 1
        if ($null -ne $rxChar -and $null -ne $txChar) { break }
        $service.Dispose()
        $service = $null
    }
    Start-Sleep -Milliseconds 400
}

if ($null -eq $service -or $null -eq $rxChar -or $null -eq $txChar) {
    Write-Error "Cannot reach '$DeviceName' (ServiceStatus=$lastSvcStatus, CharStatus=$lastCharStatus). If Unreachable, check ESP32-S3 power/3V3 rail."
    if ($null -ne $service) { $service.Dispose() }
    $bleDevice.Dispose()
    exit 1
}

$writeMethod = [Windows.Devices.Bluetooth.GenericAttributeProfile.GattCharacteristic].GetMethod(
    'WriteValueWithResultAsync',
    [type[]]@([Windows.Storage.Streams.IBuffer])
)
$readMethod = [Windows.Devices.Bluetooth.GenericAttributeProfile.GattCharacteristic].GetMethod(
    'ReadValueAsync',
    [type[]]@([Windows.Devices.Bluetooth.BluetoothCacheMode])
)

$toArrayMethod = [System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions].GetMethod(
    'ToArray',
    [type[]]@([Windows.Storage.Streams.IBuffer])
)

function Send-BleCmd([string]$cmdText) {
    $writer = New-Object Windows.Storage.Streams.DataWriter
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($cmdText)
    $writer.WriteBytes($bytes)
    $buf = $writer.DetachBuffer()
    $writeOp = $writeMethod.Invoke($rxChar, @($buf))
    $writeRes = Await-WinRT $writeOp ([Windows.Devices.Bluetooth.GenericAttributeProfile.GattWriteResult])
    Start-Sleep -Milliseconds 250
    $readOp = $readMethod.Invoke($txChar, @([Windows.Devices.Bluetooth.BluetoothCacheMode]::Uncached))
    $readRes = Await-WinRT $readOp ([Windows.Devices.Bluetooth.GenericAttributeProfile.GattReadResult])
    if ($readRes.Status -eq [Windows.Devices.Bluetooth.GenericAttributeProfile.GattCommunicationStatus]::Success) {
        $rBytes = $toArrayMethod.Invoke($null, @($readRes.Value))
        $reply = [System.Text.Encoding]::UTF8.GetString($rBytes).TrimEnd("`r", "`n")
        Write-Host "[ESP32 BLE] $reply"
    } else {
        Write-Host "[BLE Write=$($writeRes.Status) Read=$($readRes.Status)]"
    }
}

function Watch-Distance {
    Write-Host "Streaming ultrasonic distance over Bluetooth (press any key to stop)..."
    $count = 0
    while ($true) {
        Send-BleCmd "DIST"
        $count++
        if (-not [Console]::IsInputRedirected) {
            if ([Console]::KeyAvailable) {
                $null = [Console]::ReadKey($true)
                break
            }
        } elseif ($count -ge 10) {
            break
        }
        Start-Sleep -Milliseconds 150
    }
}

Write-Host "Connected to '$DeviceName' over Bluetooth LE! (Connection: $($bleDevice.ConnectionStatus))"

try {
    if ($Command -ne "") {
        if ($Command.Trim().ToUpper() -eq "WATCH") {
            Watch-Distance
        } else {
            Send-BleCmd $Command
        }
    } else {
        Write-Host "Commands: FWD | REV | LEFT | RIGHT | STOP | AUTO | DIST | WATCH | EXIT"
        while ($true) {
            $line = Read-Host "BLE>"
            if ($null -eq $line -or $line.Trim().ToUpper() -eq "EXIT") { break }
            $trimmed = $line.Trim()
            if ($trimmed.ToUpper() -eq "WATCH") {
                Watch-Distance
            } elseif ($trimmed -ne "") {
                Send-BleCmd $trimmed
            }
        }
    }
} finally {
    if ($null -ne $service) { $service.Dispose() }
    if ($null -ne $bleDevice) { $bleDevice.Dispose() }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
}
