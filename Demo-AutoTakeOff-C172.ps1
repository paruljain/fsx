
[CmdletBinding()]
param(
    [string]$SdkPath = $env:MSFS_SDK
)

$ErrorActionPreference = 'Stop'

function Set-TelemetryPeriod($period) {
    $global:fsx.RequestDataOnSimObject([FsxDataId]::Aircraft, [FsxDataId]::Aircraft,
        [Microsoft.FlightSimulator.SimConnect.SimConnect]::SIMCONNECT_OBJECT_ID_USER,
        $period, 0, 0, 0, 0)
}

function Get-NextSample($previous, [int]$timeoutMs = 1500) {
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($global:fsxConnected -and $wait.ElapsedMilliseconds -lt $timeoutMs) {
        $global:fsx.ReceiveMessage()
        if ($global:fsxError) { throw 'SimConnect reported an error during the takeoff demo.' }
        $current = $global:sim
        if ($null -ne $current -and -not [object]::ReferenceEquals($previous, $current)) {
            return $current
        }
        Start-Sleep -Milliseconds 15
    }
    throw 'Timed out waiting for current aircraft telemetry. Check that the flight is running.'
}

function Limit([double]$value, [double]$min, [double]$max) {
    [Math]::Max($min, [Math]::Min($max, $value))
}

function Get-AngleDifference([double]$target, [double]$actual) {
    (($target - $actual + 540) % 360) - 180
}

$startedConnection = $false
$fastTelemetry = $false
$takeoffStarted = $false
$handoffStarted = $false
$completed = $false
$sample = $null
try {
    if (-not $global:fsxConnected) {
        . "$PSScriptRoot\fsxSimconnect.ps1" -SdkPath $SdkPath
        $startedConnection = $true
    }

    # Drive dispatch directly during the demo so flight controls use fresh samples.
    $global:fsxTimer.Stop()
    $fastTelemetry = $true
    Set-TelemetryPeriod ([Microsoft.FlightSimulator.SimConnect.SIMCONNECT_PERIOD]::VISUAL_FRAME)
    $sample = Get-NextSample $global:sim -timeoutMs 5000
    if ($sample.Title -notmatch '^Cessna Skyhawk G1000 Asobo(?:\s|$)') {
        throw "Select the stock wheeled Cessna 172 Skyhawk (G1000). SimConnect reports '$($sample.Title)'."
    }
    if (-not $sample.Sim_On_Ground -or -not $sample.On_Any_Runway -or $sample.Ground_Velocity -gt 1) {
        throw 'Start stationary and aligned on a runway in a loaded flight.'
    }
    if (-not $sample.General_Eng_Combustion_1 -or $sample.Autopilot_Master -or $sample.Flaps_Handle_Percent -gt 0.01) {
        throw 'Start with the engine running, flaps up and autopilot off.'
    }
    if ($sample.Ambient_Wind_Velocity -gt 8) {
        throw 'Choose calm weather before starting the takeoff demo.'
    }

    Write-Host 'Releasing the parking brake.'
    transmit PARKING_BRAKE_SET 0
    transmit AXIS_LEFT_BRAKE_SET -16383
    transmit AXIS_RIGHT_BRAKE_SET -16383
    $brakeCheck = [Diagnostics.Stopwatch]::StartNew()
    do {
        $sample = Get-NextSample $sample
        $brakesReleased = $sample.Brake_Left_Position -lt 0.05 -and $sample.Brake_Right_Position -lt 0.05
    } until ($brakesReleased -or $brakeCheck.Elapsed.TotalSeconds -ge 2)
    if (-not $brakesReleased) { throw 'The brakes are still applied. Check your brake controls.' }

    $runwayHeading = $sample.Plane_Heading_Degrees_True
    $runwayHeadingRad = $runwayHeading * [Math]::PI / 180
    $feetPerLongitudeDegree = 364600 * [Math]::Cos($sample.Plane_Latitude * [Math]::PI / 180)
    $origin = $sample
    $climbAltitude = [int](100 * [Math]::Ceiling(($sample.Plane_Altitude + 1500) / 100))
    $rotateSpeed = 55
    $climbSpeed = 75
    $liftoff = $false
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $lastLog = -5
    $lastTime = 0
    $lastHeadingError = 0
    $lastPitch = -$sample.Plane_Pitch_Degrees
    $lastBank = $sample.Plane_Bank_Degrees

    Write-Host ("Takeoff roll. Runway heading {0:F0} true." -f $runwayHeading)
    $takeoffStarted = $true
    transmit THROTTLE_SET 16383

    while ($true) {
        Start-Sleep -Milliseconds 40
        $sample = Get-NextSample $sample
        $elapsed = $clock.Elapsed.TotalSeconds
        $dt = $elapsed - $lastTime
        $airspeed = $sample.Airspeed_Indicated
        $height = $sample.Plane_Alt_Above_Ground
        # The SimConnect pitch value is negative for nose-up; bank is positive right.
        $pitch = -$sample.Plane_Pitch_Degrees
        $bank = $sample.Plane_Bank_Degrees
        $headingError = Get-AngleDifference $runwayHeading $sample.Plane_Heading_Degrees_True
        $pitchRate = ($pitch - $lastPitch) / $dt
        $bankRate = ($bank - $lastBank) / $dt
        $headingRate = -(Get-AngleDifference $headingError $lastHeadingError) / $dt
        $lastTime = $elapsed
        $lastPitch = $pitch
        $lastBank = $bank
        $lastHeadingError = $headingError

        if ($elapsed - $lastLog -ge 5) {
            Write-Verbose ('{0:F0}s  {1:F0} KIAS  {2:F0} kt ground speed  {3:F0} ft AGL  pitch {4:F1}  bank {5:F1}  heading error {6:F1}' -f
                $elapsed, $airspeed, $sample.Ground_Velocity, $height, $pitch, $bank, $headingError)
            $lastLog = $elapsed
        }

        if ($sample.Sim_On_Ground) {
            if ($liftoff) { throw 'The aircraft touched down again during the climb.' }
            if (-not $sample.On_Any_Runway -or [Math]::Abs($headingError) -gt 20 -or $elapsed -gt 35) {
                throw 'Takeoff rejected because the aircraft left the runway, turned off heading, or did not lift off in time.'
            }

            # Measure lateral displacement from the initial runway line.
            $east = (Get-AngleDifference $sample.Plane_Longitude $origin.Plane_Longitude) * $feetPerLongitudeDegree
            $north = ($sample.Plane_Latitude - $origin.Plane_Latitude) * 364600
            $crossTrack = $east * [Math]::Cos($runwayHeadingRad) - $north * [Math]::Sin($runwayHeadingRad)
            $correction = Limit ($crossTrack * 0.22) -10 10
            $rudder = Limit (390 * ($headingError - $correction) - 85 * $headingRate) -5500 5500
            transmit AXIS_RUDDER_SET (-[int]$rudder)

            $rotation = Limit (($airspeed - $rotateSpeed) / 4) 0 1
            $elevator = Limit ($rotation * (1700 + 390 * (9 - $pitch) - 130 * $pitchRate)) -3500 5200
            transmit AXIS_ELEVATOR_SET ([int]$elevator)
            continue
        }

        if (-not $liftoff) {
            $liftoff = $true
            Write-Host ("Liftoff at {0:F0} KIAS." -f $airspeed)
            transmit AXIS_RUDDER_SET 0
        }
        if ($elapsed -gt 170 -or [Math]::Abs($bank) -gt 30 -or $pitch -gt 24 -or $pitch -lt -10 -or
            ($height -gt 30 -and $airspeed -lt 50)) {
            throw 'The climb left the demo limits. Resume manual control in the simulator.'
        }

        if ($height -ge 800 -and $airspeed -ge 65 -and $sample.Vertical_Speed -gt 0) { break }

        $targetPitch = Limit (8 + 0.25 * ($airspeed - $climbSpeed)) 4 11
        $elevator = Limit (1000 + 470 * ($targetPitch - $pitch) - 150 * $pitchRate) -4800 4800
        $targetBank = Limit ($headingError * 0.5) -12 12
        $aileron = Limit (260 * ($targetBank - $bank) - 80 * $bankRate) -3800 3800
        transmit AXIS_ELEVATOR_SET ([int]$elevator)
        transmit AXIS_AILERONS_SET ([int]$aileron)
    }

    Write-Host ("Handing off to the G1000 autopilot at {0:F0} ft AGL." -f $height)
    $magneticHeading = [int]([Math]::Round($sample.Plane_Heading_Degrees_Magnetic)) % 360
    transmit AXIS_ELEVATOR_SET 0
    transmit AXIS_AILERONS_SET 0
    transmit HEADING_BUG_SET $magneticHeading
    transmit AP_ALT_VAR_SET_ENGLISH $climbAltitude
    $handoffStarted = $true
    transmit AUTOPILOT_ON
    transmit AP_HDG_HOLD_ON
    transmit FLIGHT_LEVEL_CHANGE_ON
    transmit AP_SPD_VAR_SET $climbSpeed

    $handoff = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 100
        $sample = Get-NextSample $sample
        $completed = $sample.Autopilot_Master -and $sample.Autopilot_Heading_Lock -and
            $sample.Autopilot_Flight_Level_Change -and
            [Math]::Abs($sample.Autopilot_Altitude_Lock_Var - $climbAltitude) -lt 10 -and
            [Math]::Abs($sample.Autopilot_Airspeed_Hold_Var - $climbSpeed) -lt 2
    } until ($completed -or $handoff.Elapsed.TotalSeconds -ge 5)

    if (-not $completed) {
        throw 'The G1000 did not confirm the requested climb modes. Resume manual control in the simulator.'
    }
    Write-Host "Autopilot confirmed. Climbing at $climbSpeed KIAS toward $climbAltitude ft MSL."
}
finally {
    try {
        if ($takeoffStarted -and -not $completed -and $global:fsxConnected) {
            if ($handoffStarted) { transmit AUTOPILOT_OFF }
            transmit AXIS_RUDDER_SET 0
            transmit AXIS_ELEVATOR_SET 0
            transmit AXIS_AILERONS_SET 0
            if ($sample.Sim_On_Ground) {
                transmit THROTTLE_SET 0
                transmit AXIS_LEFT_BRAKE_SET 16383
                transmit AXIS_RIGHT_BRAKE_SET 16383
            }
        }
    }
    finally {
        if ($startedConnection) {
            disconnect-fsx
        }
        elseif ($fastTelemetry -and $global:fsxConnected) {
            try { Set-TelemetryPeriod ([Microsoft.FlightSimulator.SimConnect.SIMCONNECT_PERIOD]::SECOND) }
            finally { $global:fsxTimer.Start() }
        }
    }
}
