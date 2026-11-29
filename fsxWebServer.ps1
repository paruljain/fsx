param(
    [string]$SdkPath = $env:MSFS_SDK,
    [string]$ListenPrefix = 'http://localhost:8000/'
)

function Send-Json($response, $value, [int]$statusCode = 200) {
    $response.StatusCode = $statusCode
    $response.ContentType = 'application/json; charset=utf-8'
    $json = ConvertTo-Json -InputObject $value -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $response.ContentLength64 = $bytes.Length
    $response.OutputStream.Write($bytes, 0, $bytes.Length)
}

$webTypes = @{
    '.html' = 'text/html; charset=utf-8'
    '.css' = 'text/css; charset=utf-8'
    '.js' = 'text/javascript; charset=utf-8'
    '.json' = 'application/json'
    '.svg' = 'image/svg+xml'
    '.png' = 'image/png'
    '.jpg' = 'image/jpeg'
    '.jpeg' = 'image/jpeg'
    '.gif' = 'image/gif'
    '.webp' = 'image/webp'
    '.ico' = 'image/x-icon'
}

$startedConnection = $false
$listener = [Net.HttpListener]::new()
try {
    if (-not $global:fsxConnected) {
        . "$PSScriptRoot\fsxSimconnect.ps1" -SdkPath $SdkPath
        $startedConnection = $true
    }
    $listener.Prefixes.Add($ListenPrefix)
    $listener.Start()
    Write-Host "Listening on $ListenPrefix"

    $pending = $listener.GetContextAsync()
    while ($global:fsxConnected) {
        if (-not $pending.IsCompleted) {
            # Allow PowerShell's SimConnect event action to run while HTTP is idle.
            Start-Sleep -Milliseconds 50
            continue
        }

        $context = $pending.GetAwaiter().GetResult()
        $pending = $listener.GetContextAsync()
        $request = $context.Request
        $response = $context.Response
        $response.Headers['X-Content-Type-Options'] = 'nosniff'
        $path = $request.Url.AbsolutePath

        try {
            switch ($path) {
                '/cmd' {
                    if ($request.HttpMethod -ne 'POST') {
                        $response.Headers['Allow'] = 'POST'
                        Send-Json $response @{ error = 'Use POST for /cmd.' } 405
                        continue
                    }
                    if ($request.ContentType -notmatch '^application/json(?:\s*;|$)') {
                        Send-Json $response @{ error = 'Use Content-Type: application/json.' } 415
                        continue
                    }
                    if ($request.ContentLength64 -gt 4096) {
                        Send-Json $response @{ error = 'Command body is too large.' } 413
                        continue
                    }
                    $reader = [IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
                    try {
                        $buffer = [char[]]::new(4097)
                        $count = $reader.ReadBlock($buffer, 0, $buffer.Length)
                        if ($count -eq $buffer.Length) {
                            Send-Json $response @{ error = 'Command body is too large.' } 413
                            continue
                        }
                        $command = ConvertFrom-Json -InputObject ([string]::new($buffer, 0, $count)) -ErrorAction Stop
                        if ($command.cmd -isnot [string] -or $command.cmd -notmatch '^[A-Z_][A-Z0-9_]*$') {
                            throw 'Expected a command name.'
                        }
                        $eventId = [Enum]::Parse([EventId], $command.cmd, $true)
                        $parameter = 0
                        if ($null -ne $command.param -and -not [int]::TryParse([string]$command.param, [ref]$parameter)) {
                            throw 'Expected a signed 32-bit integer parameter.'
                        }
                    }
                    catch {
                        Send-Json $response @{ error = 'Expected a configured event name and an optional signed 32-bit integer param.' } 400
                        continue
                    }
                    finally {
                        $reader.Dispose()
                    }
                    transmit -eventId $eventId -param $parameter
                    $response.ContentLength64 = 0
                }
                '/getall' {
                    if ($request.HttpMethod -ne 'GET') {
                        $response.Headers['Allow'] = 'GET'
                        Send-Json $response @{ error = 'Use GET for /getall.' } 405
                        continue
                    }
                    $response.Headers['Cache-Control'] = 'no-store'
                    $sample = $global:sim
                    if ($null -eq $sample) {
                        Send-Json $response @{ error = 'Waiting for aircraft telemetry.' } 503
                    }
                    else {
                        Send-Json $response $sample
                    }
                }
                '/end' {
                    if ($request.HttpMethod -notin 'GET', 'POST') {
                        $response.Headers['Allow'] = 'GET, POST'
                        Send-Json $response @{ error = 'Use GET or POST for /end.' } 405
                        continue
                    }
                    if ($request.Headers['Sec-Fetch-Site'] -in 'cross-site', 'same-site') {
                        Send-Json $response @{ error = 'Open /end from this server.' } 403
                        continue
                    }
                    return
                }
                default {
                    if ($request.HttpMethod -ne 'GET') {
                        $response.Headers['Allow'] = 'GET'
                        Send-Json $response @{ error = 'Use GET for web assets.' } 405
                        continue
                    }

                    $relative = [Uri]::UnescapeDataString($path.TrimStart('/'))
                    if (-not $relative) { $relative = 'googleMaps.html' }
                    $extension = [IO.Path]::GetExtension($relative)
                    if ($relative -notmatch '^(?:[a-z0-9_-][a-z0-9_.-]*/)*[a-z0-9_-][a-z0-9_.-]*$' -or
                        -not $extension -or
                        -not $webTypes.ContainsKey($extension)) {
                        Send-Json $response @{ error = 'File not found.' } 404
                        continue
                    }
                    $file = Join-Path $PSScriptRoot $relative
                    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
                        Send-Json $response @{ error = 'File not found.' } 404
                        continue
                    }
                    $response.ContentType = $webTypes[$extension]
                    $bytes = [IO.File]::ReadAllBytes($file)
                    $response.ContentLength64 = $bytes.Length
                    $response.OutputStream.Write($bytes, 0, $bytes.Length)
                }
            }
        }
        catch {
            Write-Warning "HTTP request failed: $_"
            try { Send-Json $response @{ error = 'Request could not be completed.' } 500 }
            catch { $response.Abort() }
        }
        finally {
            $response.Close()
        }
    }
}
finally {
    $listener.Close()
    if ($startedConnection) { disconnect-fsx }
}
