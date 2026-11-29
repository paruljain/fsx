# Microsoft Flight Simulator REST API

Read aircraft telemetry and send aircraft controls through SimConnect using PowerShell or HTTP. The same client targets Microsoft Flight Simulator 2020 and Microsoft Flight Simulator 2024 through the MSFS 2020 SimConnect SDK. Microsoft documents this compatibility in the [MSFS 2024 SimConnect SDK](https://docs.flightsimulator.com/msfs2024/retail/programming-apis/simconnect/simconnect-sdk/).

- **MSFS 2020** was verified live with telemetry, a heading bug command, and the aircraft map using Windows PowerShell 5.1 and PowerShell 7.
- **MSFS 2024** uses Microsoft's documented compatibility mode for 2020 SimConnect clients. Live verification is pending.

## Setup

1. Install the [MSFS 2020 SDK](https://docs.flightsimulator.com/html/Introduction/SDK_Overview.htm) on the PC running the simulator. The scripts use both the managed and native x64 SimConnect DLLs from that SDK. Set the SDK installer's **MSFS_SDK** environment variable to the SDK root if it is missing, or pass **-SdkPath** when starting a script.
2. Open 64-bit Windows PowerShell 5.1 or PowerShell 7 and change to the repository folder.
3. Start MSFS 2020 or MSFS 2024 and load an aircraft.

Use the MSFS 2020 SDK for either simulator. The default local server requires no inbound firewall rule.

## PowerShell

Dot-source the connection script to make **transmit** and **disconnect-fsx** available in your session.

~~~powershell
. .\fsxSimconnect.ps1
Start-Sleep -Seconds 2
$global:sim
transmit -eventId HEADING_BUG_SET -param 270
disconnect-fsx
~~~

To choose an SDK explicitly, run **. .\fsxSimconnect.ps1 -SdkPath 'C:\MSFS SDK'**. Telemetry refreshes about once per second. SimConnect warnings can be read with **Get-Job -Name Fsx.SimConnect.Poll | Receive-Job** while the connection is active.

## Cessna 172 takeoff demo

Select the stock wheeled **Cessna 172 Skyhawk (G1000)** included in MSFS 2020 Standard. Start an unpaused flight from the departure runway in calm weather, with the aircraft lined up and stationary, engine running, flaps up, and autopilot off.

~~~powershell
.\Demo-AutoTakeOff-C172.ps1 -Verbose
~~~

The demo releases the parking brake, confirms both brakes are off, and applies takeoff power. It steers along the runway, rotates, and climbs before handing off to the G1000 at 800 ft AGL or higher. After handoff, the G1000 climbs in heading and flight-level-change modes toward about 1,500 ft above the departure runway. Take over the throttle after the handoff. Press Ctrl+C to stop the script and resume manual control if needed.

## HTTP API

Start the server from the repository folder.

~~~powershell
.\fsxWebServer.ps1
~~~

- **GET /getall** returns the configured telemetry as JSON. The server returns HTTP 503 while it waits for the first sample.
- **POST /cmd** submits an event listed in **fsx.xml**. Send a JSON object with **cmd** and an optional signed 32-bit **param** that defaults to zero. HTTP 200 means SimConnect accepted the call locally. Aircraft support determines which events take effect.
- **GET /end** or **POST /end** stops the web server.
- **GET /** or **GET /googleMaps.html** displays the live aircraft map. The map uses Leaflet and OpenStreetMap and needs internet access for map tiles.

~~~powershell
Invoke-RestMethod 'http://localhost:8000/getall'
Invoke-RestMethod 'http://localhost:8000/cmd' -Method Post -ContentType 'application/json' -Body '{"cmd":"HEADING_BUG_SET","param":270}'
~~~

The default listener is **http://localhost:8000/**. To use another device, bind to a LAN address with **-ListenPrefix 'http://192.168.1.10:8000/'**, substituting the simulator PC's address. Windows may require a matching HTTP URL reservation and an inbound firewall rule. The API has no authentication. Use a trusted network and limit access to the intended devices.

Edit **fsx.xml** to choose simulation variables and events. Start a fresh PowerShell session after editing the configuration so the generated telemetry structure and event IDs match the file. See the [MSFS simulation variables](https://docs.flightsimulator.com/html/Programming_Tools/SimVars/Simulation_Variables.htm) and [event IDs](https://docs.flightsimulator.com/html/Programming_Tools/Event_IDs/Event_IDs.htm) for names and units.
