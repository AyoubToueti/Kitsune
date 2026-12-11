# Apply a downloaded Kitsune update after the running app exits.
#
# The updater writes this script to %TEMP%\kitsune-updates and launches it
# hidden, then quits. The script waits for that PID to disappear so the NSIS
# installer can replace kitsune.exe, runs the installer silently, and finally
# opens the freshly installed app.
#
# Parameters are passed by value; every string is a path, so no command line is
# re-parsed or shell-evaluated.
param(
    [Parameter(Mandatory = $true)][int]$ParentPid,
    [Parameter(Mandatory = $true)][string]$Installer,
    [Parameter(Mandatory = $true)][string]$AppExe
)

$ErrorActionPreference = 'SilentlyContinue'

# Give the app up to five minutes to close. If it hangs, leave the installer
# alone rather than replacing files under a live process.
$deadline = (Get-Date).AddMinutes(5)
while ((Get-Process -Id $ParentPid -ErrorAction SilentlyContinue) -and
       ((Get-Date) -lt $deadline)) {
    Start-Sleep -Milliseconds 500
}

if (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue) {
    # Still running: do not touch the installation. The next launch will
    # simply offer the update again.
    exit 1
}

# `/S` is NSIS's silent switch. The per-user installer needs no elevation.
Start-Process -FilePath $Installer -ArgumentList '/S' -Wait

if (Test-Path $AppExe) {
    Start-Process -FilePath $AppExe
}
