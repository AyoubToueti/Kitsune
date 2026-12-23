# End-to-end Windows self-update test.
#
# Installs the current build, serves a synthetic newer installer through
# scripts/mock-update.mjs, launches the installed app against that mock
# release, and verifies the whole real handoff:
#
#   old app checks/downloads/verifies -> starts installer in update mode ->
#   old app exits -> installer waits for its PID, installs, and relaunches ->
#   new app starts and reports the new version.
#
# The app's hidden test hook (KITSUNE_UPDATE_E2E_AUTO / _REPORT) drives the
# same backend commands the UI buttons call; everything after that is the
# production updater and installer.

param(
    [Parameter(Mandatory = $true)][string]$OldInstaller,
    [Parameter(Mandatory = $true)][string]$NewInstaller,
    [Parameter(Mandatory = $true)][string]$OldExe,
    [Parameter(Mandatory = $true)][string]$NewExe,
    [Parameter(Mandatory = $true)][string]$OldVersion,
    [Parameter(Mandatory = $true)][string]$NewVersion,
    [string]$MockServer = "scripts\mock-update.mjs"
)

$ErrorActionPreference = "Stop"

function Resolve-FullPath([string]$Path) {
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location) $Path))
}

$oldInstallerPath = Resolve-FullPath $OldInstaller
$newInstallerPath = Resolve-FullPath $NewInstaller
$oldExePath = Resolve-FullPath $OldExe
$newExePath = Resolve-FullPath $NewExe
$mockServerPath = Resolve-FullPath $MockServer

foreach ($required in @($oldInstallerPath, $newInstallerPath, $oldExePath, $newExePath, $mockServerPath)) {
    if (-not (Test-Path -LiteralPath $required)) { throw "required file not found: $required" }
}

$installDir = Join-Path $env:LOCALAPPDATA "Programs\Kitsune"
$installedExe = Join-Path $installDir "kitsune.exe"
$updatesDir = Join-Path $env:TEMP "kitsune-updates"
$installerLog = Join-Path $updatesDir "apply-update.log"
$appDataDir = Join-Path $env:APPDATA "kitsune"
$appLog = Join-Path $appDataDir "logs\kitsune.log"
$reportPath = Join-Path $env:RUNNER_TEMP "kitsune-e2e-report.txt"
$serverOut = Join-Path $env:RUNNER_TEMP "kitsune-e2e-server.out.log"
$serverErr = Join-Path $env:RUNNER_TEMP "kitsune-e2e-server.err.log"

$envKeys = @(
    "KITSUNE_UPDATE_API_BASE",
    "KITSUNE_UPDATE_E2E_AUTO",
    "KITSUNE_UPDATE_E2E_REPORT",
    "KITSUNE_UPDATE_INSTALL_KIND"
)
$savedEnv = @{}
foreach ($key in $envKeys) { $savedEnv[$key] = [Environment]::GetEnvironmentVariable($key, "Process") }

$nodeProcess = $null
$relaunchedPid = $null

function Remove-InstallState {
    Get-Process -Name "kitsune" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
    Remove-Item -Recurse -Force $installDir -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $updatesDir -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $appDataDir -ErrorAction SilentlyContinue
    Remove-Item -Force $reportPath -ErrorAction SilentlyContinue
    Remove-Item -Force $serverOut, $serverErr -ErrorAction SilentlyContinue
    Remove-Item -Path "HKCU:\Software\Kitsune\Qt" -Recurse -ErrorAction SilentlyContinue
    Remove-Item -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" `
        -Recurse -ErrorAction SilentlyContinue
}

function Read-TextFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return "" }
    try { return Get-Content -LiteralPath $Path -Raw -ErrorAction Stop } catch { return "" }
}

function Dump-Diagnostics {
    Write-Host "=== updater e2e diagnostics ==="
    Write-Host "install dir: $installDir"
    if (Test-Path -LiteralPath $installDir) {
        Get-ChildItem -LiteralPath $installDir | Select-Object Name, Length, LastWriteTime | Format-Table | Out-String | Write-Host
    } else {
        Write-Host "(install dir missing)"
    }
    Write-Host "updates dir: $updatesDir"
    if (Test-Path -LiteralPath $updatesDir) {
        Get-ChildItem -LiteralPath $updatesDir | Select-Object Name, Length, LastWriteTime | Format-Table | Out-String | Write-Host
    } else {
        Write-Host "(updates dir missing)"
    }
    Write-Host "--- e2e report ($reportPath) ---"
    Write-Host (Read-TextFile $reportPath)
    Write-Host "--- installer log ($installerLog) ---"
    Write-Host (Read-TextFile $installerLog)
    Write-Host "--- app log ($appLog) ---"
    Write-Host (Read-TextFile $appLog)
    Write-Host "--- mock server stdout ---"
    Write-Host (Read-TextFile $serverOut)
    Write-Host "--- mock server stderr ---"
    Write-Host (Read-TextFile $serverErr)
    Write-Host "=== end diagnostics ==="
}

try {
    Remove-InstallState

    # 1. Install the old build silently, like an existing user.
    $oldInstall = Start-Process -FilePath $oldInstallerPath -ArgumentList "/S" -Wait -PassThru
    if ($oldInstall.ExitCode -ne 0) {
        throw "old installer exited $($oldInstall.ExitCode)"
    }
    if (-not (Test-Path -LiteralPath $installedExe)) {
        throw "old installer did not create $installedExe"
    }
    $oldHash = (Get-FileHash -LiteralPath $oldExePath -Algorithm SHA256).Hash
    $installedOldHash = (Get-FileHash -LiteralPath $installedExe -Algorithm SHA256).Hash
    if ($installedOldHash -ne $oldHash) {
        throw "installed exe is not the old build (expected $oldHash, got $installedOldHash)"
    }
    Write-Host "installed old build $OldVersion ($oldHash)"

    # 2. Start the mock GitHub release server with the real new installer.
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    $baseUrl = "http://127.0.0.1:$port"
    $nodeArgs = "`"$mockServerPath`" --version `"$NewVersion`" --windows-installer `"$newInstallerPath`" --port $port"
    $nodeProcess = Start-Process -FilePath "node" -ArgumentList $nodeArgs `
        -PassThru -RedirectStandardOutput $serverOut -RedirectStandardError $serverErr

    $releaseUrl = "$baseUrl/repos/AyoubToueti/Kitsune/releases/latest"
    $deadline = (Get-Date).AddSeconds(20)
    $serverReady = $false
    while ((Get-Date) -lt $deadline) {
        try {
            $response = Invoke-WebRequest -Uri $releaseUrl -TimeoutSec 2 -UseBasicParsing
            if ($response.StatusCode -eq 200) { $serverReady = $true; break }
        } catch {
        }
        Start-Sleep -Milliseconds 250
    }
    if (-not $serverReady) { throw "mock update server did not become ready at $releaseUrl" }

    # 3. Launch the old app; it finds v$NewVersion, downloads, verifies,
    #    starts the installer, and quits.
    $env:KITSUNE_UPDATE_API_BASE = $baseUrl
    $env:KITSUNE_UPDATE_E2E_AUTO = "1"
    $env:KITSUNE_UPDATE_E2E_REPORT = $reportPath
    [Environment]::SetEnvironmentVariable("KITSUNE_UPDATE_INSTALL_KIND", $null, "Process")

    $oldApp = Start-Process -FilePath $installedExe -PassThru
    if (-not $oldApp.WaitForExit(90000)) {
        $oldApp.Kill()
        throw "old app did not exit after starting the updater"
    }
    $oldApp.Refresh()
    if ($oldApp.ExitCode -ne 0) {
        throw "old app exited with code $($oldApp.ExitCode)"
    }
    Write-Host "old app pid $($oldApp.Id) exited after starting the installer"

    # 4. The installer must finish and the new app must start and append its
    #    version to the report.
    $deadline = (Get-Date).AddMinutes(3)
    $reportLines = @()
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $reportPath) {
            $reportLines = @(Get-Content -LiteralPath $reportPath | Where-Object { $_.Trim() -ne "" })
            if ($reportLines.Count -ge 2) {
                $parts = $reportLines[-1].Trim() -split '\s+'
                if ($parts.Count -ge 2 -and $parts[1] -eq $NewVersion) {
                    $relaunchedPid = [int]$parts[0]
                    break
                }
            }
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $relaunchedPid) {
        throw "relaunched app did not report version $NewVersion within the timeout"
    }

    if ($reportLines.Count -ne 2) {
        throw "expected exactly two launches in report, got $($reportLines.Count): $($reportLines -join '; ')"
    }
    if ($reportLines[0].Trim() -notmatch "^(\d+)\s+$([regex]::Escape($OldVersion))\z") {
        throw "first launch report is wrong: $($reportLines[0])"
    }
    if ([int]$Matches[1] -ne $oldApp.Id) {
        throw "first report pid $($Matches[1]) does not match old app pid $($oldApp.Id)"
    }
    Write-Host "relaunched app pid $relaunchedPid reported version $NewVersion"

    # The log is written by the new NSIS update mode. Wait briefly for its
    # final line, since the app process can start just before the installer
    # finishes writing it.
    $deadline = (Get-Date).AddSeconds(10)
    $logText = ""
    while ((Get-Date) -lt $deadline) {
        $logText = Read-TextFile $installerLog
        if ($logText -match "relaunched") { break }
        Start-Sleep -Milliseconds 200
    }
    if (-not $logText) { throw "installer did not write $installerLog" }
    if ($logText -notmatch "waiting for pid") { throw "installer log missing wait: $logText" }
    if ($logText -notmatch "parent pid .* exited; installing") { throw "installer log missing parent exit: $logText" }
    if ($logText -notmatch "relaunched") { throw "installer log missing relaunch success: $logText" }
    if (Test-Path -LiteralPath (Join-Path $updatesDir "apply-update.ps1")) {
        throw "apply-update.ps1 was written; the PowerShell helper should be gone"
    }

    # 5. Verify the new binary and version actually landed.
    $newHash = (Get-FileHash -LiteralPath $newExePath -Algorithm SHA256).Hash
    $installedNewHash = (Get-FileHash -LiteralPath $installedExe -Algorithm SHA256).Hash
    if ($installedNewHash -ne $newHash) {
        throw "installed exe is not the new build (expected $newHash, got $installedNewHash)"
    }
    $uninstallKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt"
    $uninstall = Get-ItemProperty -LiteralPath $uninstallKey -ErrorAction Stop
    if ($uninstall.DisplayVersion -ne $NewVersion) {
        throw "uninstall DisplayVersion is '$($uninstall.DisplayVersion)', expected '$NewVersion'"
    }

    # 6. The relaunched app must still be running (it disabled the auto hook
    #    on its second launch and reports its version, then stays up).
    Start-Sleep -Seconds 3
    $relaunched = Get-Process -Id $relaunchedPid -ErrorAction SilentlyContinue
    if (-not $relaunched) {
        throw "relaunched app pid $relaunchedPid exited immediately after reporting"
    }
    Write-Host "relaunched app is running (pid $relaunchedPid)"
    Stop-Process -Id $relaunchedPid -Force -ErrorAction SilentlyContinue
    $relaunchedPid = $null

    Write-Host "Windows updater end-to-end test passed: $OldVersion -> $NewVersion"
} catch {
    Write-Host "Windows updater end-to-end test FAILED: $($_.Exception.Message)"
    Dump-Diagnostics
    throw
} finally {
    if ($relaunchedPid) {
        Stop-Process -Id $relaunchedPid -Force -ErrorAction SilentlyContinue
    }
    if ($nodeProcess -and -not $nodeProcess.HasExited) {
        Stop-Process -Id $nodeProcess.Id -Force -ErrorAction SilentlyContinue
    }
    if ($oldApp -and -not $oldApp.HasExited) {
        Stop-Process -Id $oldApp.Id -Force -ErrorAction SilentlyContinue
    }
    foreach ($key in $envKeys) {
        [Environment]::SetEnvironmentVariable($key, $savedEnv[$key], "Process")
    }
}
