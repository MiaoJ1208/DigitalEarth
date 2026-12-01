#requires -Version 5.1

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$frontend = Join-Path $repo 'frontend'
$frontendUrl = 'http://127.0.0.1:5173'
$orbitHealth = 'http://127.0.0.1:8093/api/v1/satellites/health'
$provinceLayer = [Uri]::EscapeDataString('China:中国省级行政区')
$wmsPath = '/geoserver/China/wms?service=WMS&version=1.1.1&request=GetMap' +
    "&layers=$provinceLayer&styles=China:province_outline_dynamic&srs=EPSG:4326" +
    '&bbox=73,14,135,54&width=128&height=128&format=image/png&transparent=true'
$logDirectory = Join-Path $repo ('work/startup/' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
$started = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$windowsPowerShell = $PSVersionTable.PSEdition -eq 'Desktop'
$httpOptions = @{ UseBasicParsing = $true; TimeoutSec = 3 }
if (-not $windowsPowerShell) { $httpOptions.NoProxy = $true }

function Test-Http($Uri, [scriptblock]$Check = { $true }) {
    try {
        $response = Invoke-WebRequest -Uri $Uri @httpOptions
        return ($response.StatusCode -eq 200 -and (& $Check $response))
    } catch {
        return $false
    }
}

function Wait-Http($Name, $Uri, [scriptblock]$Check = { $true }, $Process, [int]$TimeoutSeconds = 120) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        if ($Process -and $Process.HasExited) { break }
        if (Test-Http $Uri $Check) { return }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    if ($Process) { throw "$Name did not become ready at $Uri. Check $logDirectory." }
    throw "$Name did not become ready at $Uri. Check the service and proxy configuration."
}

function Assert-FreePort([int]$Port, $Name) {
    $listeners = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($listeners) {
        $processIds = ($listeners.OwningProcess | Select-Object -Unique) -join ', '
        throw "$Name cannot start while port $Port is occupied (PID $processIds). Stop the existing listener and retry."
    }
}

function Start-LocalProcess($Name, $Executable, $Arguments, $Directory) {
    New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    $options = @{
        FilePath = $Executable
        ArgumentList = $Arguments
        WorkingDirectory = $Directory
        WindowStyle = 'Hidden'
        RedirectStandardOutput = Join-Path $logDirectory "$Name.log"
        RedirectStandardError = Join-Path $logDirectory "$Name.error.log"
        PassThru = $true
    }
    $process = Start-Process @options
    $started.Add($process)
    return $process
}

$checkFrontend = { param($response) $response.Content -match '<title>DigitalEarth' }
$checkVite = { param($response) ($response.Headers['Content-Type'] -join '') -match 'javascript' }
$checkOrbit = {
    param($response)
    $health = $response.Content | ConvertFrom-Json
    $health.status -eq 'ok' -and $health.bucket_ready -eq $true
}
$checkWms = { param($response) ($response.Headers['Content-Type'] -join '') -match '^image/png\b' }
$previousApiTarget = $env:DIGITALEARTH_API_TARGET

Push-Location -LiteralPath $repo
try {
    $engine = docker info --format '{{.OSType}}'
    if ($LASTEXITCODE -ne 0 -or $engine -ne 'linux') {
        throw 'Start the Docker Desktop Linux engine before running this script.'
    }
    foreach ($file in @('infra/db-password.local', 'infra/api-password.local', 'infra/workspace.local/password')) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw "Missing $file. Follow the first-time database setup in README.md."
        }
    }
    $geoServerRunning = docker inspect --type container --format '{{.State.Running}}' geoserver-local
    if ($LASTEXITCODE -ne 0) { throw 'Prepare the geoserver-local container and province layer as described in README.md.' }

    if ($geoServerRunning -ne 'true') {
        docker start geoserver-local
        if ($LASTEXITCODE -ne 0) { throw 'GeoServer container failed to start.' }
    }
    docker compose up -d --wait --wait-timeout 120 db api
    if ($LASTEXITCODE -ne 0) { throw 'GeoNames services failed to start. Check docker compose logs db api.' }
    $apiBinding = docker compose port api 8080
    if ($LASTEXITCODE -ne 0 -or $apiBinding -notmatch '^127\.0\.0\.1:\d+$') {
        throw 'Could not determine the local GeoNames API port.'
    }
    $env:DIGITALEARTH_API_TARGET = "http://$apiBinding"
    if (-not (Test-Http "$env:DIGITALEARTH_API_TARGET/api/v1/map-workspace/annotations")) {
        throw 'The map workspace API is unavailable. Check workspace-setup in README.md and docker compose logs api.'
    }
    Wait-Http 'GeoServer' "http://127.0.0.1:8081$wmsPath" $checkWms

    if (Test-Http $orbitHealth $checkOrbit) {
        Write-Host 'Using the running satellite API.'
    } else {
        Assert-FreePort 8093 'Satellite API'
        $shellExecutable = if ($windowsPowerShell) { 'powershell.exe' } else { 'pwsh.exe' }
        $shell = Join-Path $PSHOME $shellExecutable
        $orbitScript = Join-Path $PSScriptRoot 'Start-Satellites.ps1'
        $orbitProcess = Start-LocalProcess 'satellites' $shell @('-NoProfile', '-File', ('"{0}"' -f $orbitScript)) $repo
        Wait-Http 'Satellite API' $orbitHealth $checkOrbit -Process $orbitProcess -TimeoutSeconds 300
    }

    $lock = Get-Item -LiteralPath (Join-Path $frontend 'package-lock.json')
    $installedLock = Get-Item -LiteralPath (Join-Path $frontend 'node_modules/.package-lock.json') -ErrorAction SilentlyContinue
    $needsInstall = -not $installedLock -or $installedLock.LastWriteTimeUtc -lt $lock.LastWriteTimeUtc
    $manifest = Get-Content -LiteralPath (Join-Path $frontend 'package.json') -Raw | ConvertFrom-Json
    foreach ($name in @($manifest.dependencies.PSObject.Properties.Name) + @($manifest.devDependencies.PSObject.Properties.Name)) {
        if (-not (Test-Path -LiteralPath (Join-Path $frontend "node_modules/$name/package.json") -PathType Leaf)) {
            $needsInstall = $true
            break
        }
    }

    if (-not $needsInstall -and (Test-Http "$frontendUrl/" $checkFrontend) -and (Test-Http "$frontendUrl/@vite/client" $checkVite)) {
        Write-Host 'Using the running DigitalEarth frontend.'
    } else {
        Assert-FreePort 5173 'Frontend'
        if ($needsInstall) {
            Push-Location -LiteralPath $frontend
            try {
                $modules = Get-Item -LiteralPath 'node_modules' -ErrorAction SilentlyContinue
                if ($modules.LinkType) { throw 'Frontend node_modules must be a directory inside this checkout.' }
                & npm.cmd ci --ignore-scripts --no-fund --no-audit --prefer-offline
                if ($LASTEXITCODE -ne 0) { throw 'Frontend dependency installation failed.' }
            } finally {
                Pop-Location
            }
        }
        $node = (Get-Command node -CommandType Application | Select-Object -First 1).Source
        $vite = Start-LocalProcess 'frontend' $node @('node_modules/vite/bin/vite.js', '--host', '127.0.0.1', '--strictPort') $frontend
        Wait-Http 'Frontend' "$frontendUrl/" $checkFrontend -Process $vite -TimeoutSeconds 60
    }

    Wait-Http 'Satellite proxy' "$frontendUrl/api/v1/satellites/health" $checkOrbit -TimeoutSeconds 15
    Wait-Http 'Map workspace proxy' "$frontendUrl/api/v1/map-workspace/annotations" -TimeoutSeconds 15
    Wait-Http 'GeoServer proxy' "$frontendUrl$wmsPath" $checkWms -TimeoutSeconds 15
    Write-Host "DigitalEarth is ready: $frontendUrl/"
    if ($started.Count) {
        Write-Host "Logs: $logDirectory"
        Write-Host 'Keep this terminal open. Press Ctrl+C to stop the local processes started here.'
        while (-not ($started | Where-Object HasExited)) { Start-Sleep -Seconds 1 }
        throw "A local service exited. Check $logDirectory."
    }
} finally {
    foreach ($process in $started) {
        try {
            if ($process.HasExited) { continue }
            if ($windowsPowerShell) {
                & taskkill.exe /PID $process.Id /T /F | Out-Null
                if ($LASTEXITCODE -ne 0 -and -not $process.HasExited) {
                    Write-Warning "Could not stop process $($process.Id)."
                }
            } else {
                $process.Kill($true)
            }
        } catch {
            Write-Warning "Could not stop process $($process.Id): $_"
        }
    }
    $env:DIGITALEARTH_API_TARGET = $previousApiTarget
    Pop-Location
}
