param(
    [string]$SdkPath = $env:MSFS_SDK
)

if (-not [Environment]::Is64BitProcess -or $env:OS -ne 'Windows_NT') {
    throw 'Run this script in 64-bit PowerShell on Windows.'
}

function disconnect-fsx {
    $global:fsxConnected = $false
    $global:sim = $null
    if ($global:fsxTimer) {
        $global:fsxTimer.Dispose()
        $global:fsxTimer = $null
        Unregister-Event -SourceIdentifier Fsx.SimConnect.Poll -ErrorAction SilentlyContinue
        Get-Job -Name Fsx.SimConnect.Poll -ErrorAction SilentlyContinue | Remove-Job -Force
    }
    if ($global:fsx) {
        $connection = $global:fsx
        $global:fsx = $null
        $connection.Dispose()
    }
}

if ($global:fsxConnected) { return }
disconnect-fsx

if (-not $SdkPath) {
    throw 'Install the MSFS 2020 SDK and set MSFS_SDK or pass -SdkPath to its install directory.'
}

$libraryPath = Join-Path $SdkPath 'SimConnect SDK\lib'
$managedPath = Join-Path $libraryPath 'managed\Microsoft.FlightSimulator.SimConnect.dll'
foreach ($dll in @($managedPath, (Join-Path $libraryPath 'SimConnect.dll'))) {
    if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) {
        throw "Missing $dll. Point -SdkPath or MSFS_SDK to the MSFS 2020 SDK install directory."
    }
}

# The managed wrapper depends on the native DLL in the parent directory.
$originalPath = $env:Path
try {
    $env:Path = "$(Convert-Path -LiteralPath $libraryPath);$originalPath"
    [Reflection.Assembly]::LoadFrom((Convert-Path -LiteralPath $managedPath)) | Out-Null
}
finally {
    $env:Path = $originalPath
}

$config = [xml](Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fsx.xml') -Raw -ErrorAction Stop)
$variables = @($config.SelectNodes('/fsx/var'))
$events = @($config.SelectNodes('/fsx/eventid'))
if ($variables.Count -eq 0) { throw 'fsx.xml must define at least one simulation variable.' }

$dataTypes = @{
    string = [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_DATATYPE]::STRING256
    int = [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_DATATYPE]::INT32
    long = [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_DATATYPE]::INT64
    float = [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_DATATYPE]::FLOAT32
    double = [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_DATATYPE]::FLOAT64
}

$fields = foreach ($variable in $variables) {
    $type = ([string]$variable.type).ToLowerInvariant()
    $field = $variable.name -replace '[\s,:]', '_'
    if (-not $dataTypes.ContainsKey($type)) { throw "Unknown type '$type' for $($variable.name) in fsx.xml." }
    if ($field -notmatch '^[a-zA-Z_][a-zA-Z0-9_]*$') { throw "Invalid variable name '$($variable.name)' in fsx.xml." }
    if ($type -eq 'string') { '[MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]' }
    "public $type @$field;"
}

$eventNames = foreach ($event in $events) {
    $name = ([string]$event.name).ToUpperInvariant()
    if ($name -notmatch '^[A-Z_][A-Z0-9_]*$') { throw "Invalid event name '$name' in fsx.xml." }
    $name
}

$schema = @"
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi, Pack = 1)]
public struct Struct1 {
    $($fields -join [Environment]::NewLine)
}

public enum EventId : uint {
    $($eventNames -join ', ')
}

public enum FsxDataId : uint { Aircraft }
public enum FsxPriority : uint { Highest = 1 }
"@
if ('Struct1' -as [type]) {
    if ($global:fsxSchema -ne $schema) {
        throw 'The SimConnect schema changed. Start a fresh PowerShell session to reload fsx.xml.'
    }
}
else {
    Add-Type -ErrorAction Stop -TypeDefinition $schema
    $global:fsxSchema = $schema
}

function transmit([EventId]$eventId, [int32]$param = 0) {
    if (-not $global:fsxConnected) { throw 'SimConnect is disconnected.' }
    if (-not [Enum]::IsDefined([EventId], $eventId)) { throw "Unknown SimConnect event '$eventId'." }

    # SimConnect accepts a DWORD. Preserve the bit pattern of negative axis values.
    $data = [BitConverter]::ToUInt32([BitConverter]::GetBytes($param), 0)
    $global:fsx.TransmitClientEvent(
        [Microsoft.FlightSimulator.SimConnect.SimConnect]::SIMCONNECT_OBJECT_ID_USER,
        $eventId, $data, [FsxPriority]::Highest,
        [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_EVENT_FLAG]::GROUPID_IS_PRIORITY)
}

$global:fsxError = $false
$global:fsxServer = $null
try {
    $global:fsx = [Microsoft.FlightSimulator.SimConnect.SimConnect]::new('fsx PowerShell API', [IntPtr]::Zero, 0, $null, 0)
    $global:fsx.add_OnRecvOpen({
        param($sender, $message)
        $global:fsxServer = $message
    })
    $global:fsx.add_OnRecvException({
        param($sender, $message)
        $global:fsxError = $true
        $exception = [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_EXCEPTION]$message.dwException
        Write-Warning "SimConnect reported $exception (packet $($message.dwSendID), index $($message.dwIndex))."
    })
    $global:fsx.add_OnRecvQuit({
        $global:fsxConnected = $false
        $global:sim = $null
    })
    $global:fsx.add_OnRecvSimobjectData({
        param($sender, $message)
        if ($message.dwRequestID -eq [FsxDataId]::Aircraft -and $message.dwData.Length) {
            $global:sim = $message.dwData[0]
        }
    })

    foreach ($eventId in [Enum]::GetValues([EventId])) {
        $global:fsx.MapClientEventToSimEvent($eventId, $eventId.ToString())
    }
    foreach ($variable in $variables) {
        $unit = $variable.GetAttribute('unit')
        $global:fsx.AddToDataDefinition([FsxDataId]::Aircraft, $variable.name, $unit,
            $dataTypes[$variable.type], 0, [Microsoft.FlightSimulator.SimConnect.SimConnect]::SIMCONNECT_UNUSED)
    }

    $method = $global:fsx.GetType().GetMethod('RegisterDataDefineStruct').MakeGenericMethod([Struct1])
    $method.Invoke($global:fsx, @([FsxDataId]::Aircraft))
    $global:fsx.RequestDataOnSimObject([FsxDataId]::Aircraft, [FsxDataId]::Aircraft,
        [Microsoft.FlightSimulator.SimConnect.SimConnect]::SIMCONNECT_OBJECT_ID_USER,
        [Microsoft.FlightSimulator.SimConnect.SIMCONNECT_PERIOD]::SECOND, 0, 0, 0, 0)

    $global:fsxTimer = [System.Timers.Timer]::new(100)
    Register-ObjectEvent -InputObject $global:fsxTimer -EventName Elapsed -SourceIdentifier Fsx.SimConnect.Poll -ErrorAction Stop -Action {
        if ($global:fsxConnected) {
            try {
                $global:fsx.ReceiveMessage()
            }
            catch {
                $global:fsxError = $true
                $global:fsxConnected = $false
                $global:sim = $null
                $Sender.Stop()
                Write-Warning "SimConnect receive failed: $_"
            }
            if (-not $global:fsxConnected) { $Sender.Stop() }
        }
    } | Out-Null
    $global:fsxConnected = $true
    $global:fsxTimer.Start()
}
catch {
    disconnect-fsx
    throw "Unable to start SimConnect. Make sure Microsoft Flight Simulator is running. $($_.Exception.Message)"
}
