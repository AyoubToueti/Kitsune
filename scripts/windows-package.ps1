# Shared Windows packaging steps, used by both ci.yml and qt-release.yml.
#
# Keeping the staging and makensis invocations in one script means the CI
# updater end-to-end test packages the exact same payload through the exact
# same code path as a published release.
#
# Usage (from the repository root):
#   pwsh scripts/windows-package.ps1 -Action Stage `
#     -Stage stage -Exe target\release\kitsune.exe `
#     -QmlDir crates\kitsune-qt\qml
#
#   pwsh scripts/windows-package.ps1 -Action Installer `
#     -Stage stage -Version 1.5.2 `
#     -OutFile Kitsune_1.5.2_x64-setup.exe `
#     -IconFile crates\kitsune-qt\assets\icon.ico

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("Stage", "Installer")]
    [string]$Action,

    [string]$Stage = "stage",
    [string]$Exe = "target\release\kitsune.exe",
    [string]$QmlDir = "crates\kitsune-qt\qml",
    [string]$Version = "",
    [string]$OutFile = "",
    [string]$IconFile = "crates\kitsune-qt\assets\icon.ico"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$repoRoot = Split-Path -Parent $PSScriptRoot

function Resolve-RepoPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return "" }
    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $repoRoot $Path))
}

function Invoke-Stage {
    $stage = Resolve-RepoPath $Stage
    $exe = Resolve-RepoPath $Exe
    $qmlDir = Resolve-RepoPath $QmlDir
    $mpvDev = Resolve-RepoPath "mpv-dev"

    if (-not (Test-Path -LiteralPath $exe)) { throw "release binary not found: $exe" }
    if (-not (Test-Path -LiteralPath $qmlDir)) { throw "QML directory not found: $qmlDir" }
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    Copy-Item -LiteralPath $exe -Destination (Join-Path $stage "kitsune.exe") -Force

    # windeployqt copies the Qt DLLs, plugins, and QML modules used by the app.
    # --no-compiler-runtime: ship the licensed redistributable CRT DLLs copied
    # from VCToolsRedistDir below instead of whatever happens to be on the
    # build machine.
    $windeployqt = Get-Command windeployqt -ErrorAction SilentlyContinue
    if (-not $windeployqt) { throw "windeployqt is not on PATH" }
    & $windeployqt.Source --release --no-translations --no-compiler-runtime `
        --qmldir $qmlDir (Join-Path $stage "kitsune.exe")
    if ($LASTEXITCODE -ne 0) { throw "windeployqt failed with exit code $LASTEXITCODE" }

    # The SVG image-format plugin decodes assets/logo.svg and the inline SVG
    # data URIs in NavBar.qml. windeployqt can miss it because it is loaded at
    # runtime rather than linked.
    $svgPlugin = Join-Path $stage "imageformats\qsvg.dll"
    if (-not (Test-Path -LiteralPath $svgPlugin)) {
        $qtRoot = $env:QT_ROOT_DIR
        if (-not $qtRoot) { throw "QT_ROOT_DIR is not set and windeployqt missed qsvg.dll" }
        $src = Join-Path $qtRoot "plugins\imageformats\qsvg.dll"
        if (-not (Test-Path -LiteralPath $src)) {
            throw "qsvg.dll not found in the deployed tree or in $qtRoot\plugins\imageformats"
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $svgPlugin) | Out-Null
        Copy-Item -LiteralPath $src -Destination $svgPlugin -Force
        Write-Host "copied qsvg.dll from the Qt kit (windeployqt missed it)"
    }

    # libmpv and its ffmpeg dependencies come from the runtime archive; the
    # dev archive carries the import library and headers and may also contain
    # libmpv-2.dll. Search both trees so either layout works.
    $headers = @{
        "User-Agent" = "kitsune-ci"
        "Accept"     = "application/vnd.github+json"
    }
    if ($env:GITHUB_TOKEN) {
        $headers["Authorization"] = "Bearer $env:GITHUB_TOKEN"
    }
    $runtime = Invoke-RestMethod `
        -Uri "https://api.github.com/repos/shinchiro/mpv-winbuild-cmake/releases/latest" `
        -Headers $headers
    $rtAsset = $runtime.assets |
        Where-Object { $_.name -match '^mpv-x86_64-\d+-git-[0-9a-f]+\.7z$' } |
        Select-Object -First 1
    if (-not $rtAsset) { throw "no mpv-x86_64 asset found in $($runtime.tag_name)" }
    $mpvArchive = Join-Path $repoRoot "mpv.7z"
    $mpvRuntimeDir = Join-Path $repoRoot "mpv-rt"
    Invoke-WebRequest -Uri $rtAsset.browser_download_url -OutFile $mpvArchive
    Remove-Item -Recurse -Force $mpvRuntimeDir -ErrorAction SilentlyContinue
    & 7z x $mpvArchive "-o$mpvRuntimeDir" -y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "7z failed to extract $($rtAsset.name)" }

    $mpvTrees = @($mpvRuntimeDir)
    if (Test-Path -LiteralPath $mpvDev) { $mpvTrees += $mpvDev }
    $mpvDlls = @(
        foreach ($tree in $mpvTrees) {
            Get-ChildItem -Path $tree -Recurse -Filter *.dll -File
        }
    )
    if ($mpvDlls.Count -eq 0) {
        throw "neither the mpv runtime archive nor the dev archive contained any DLLs"
    }
    $mpvDlls | Copy-Item -Destination $stage -Force
    Write-Host "copied $($mpvDlls.Count) DLLs from the mpv archives:"
    $mpvDlls | ForEach-Object { Write-Host "  $($_.Name)" }

    # App-local MSVC runtime DLLs. ucrtbase.dll is deliberately not copied: the
    # Universal CRT is an OS component on Windows 10 and later.
    if (-not $env:VCToolsRedistDir) { throw "VCToolsRedistDir is not set" }
    $crtDir = Get-ChildItem -Path $env:VCToolsRedistDir -Recurse -Directory `
        -Filter "Microsoft.VC*.CRT" |
        Where-Object { $_.FullName -match '\\x64\\' } |
        Select-Object -First 1
    if (-not $crtDir) {
        throw "could not find the x64 Microsoft.VC*.CRT redist directory under $env:VCToolsRedistDir"
    }
    Write-Host "CRT source: $($crtDir.FullName)"
    Copy-Item (Join-Path $crtDir.FullName "*.dll") $stage -Force

    Write-Host "staged installer payload at $stage"
}

function Invoke-Installer {
    if ([string]::IsNullOrWhiteSpace($Version)) { throw "Version is required" }
    if ([string]::IsNullOrWhiteSpace($OutFile)) { throw "OutFile is required" }

    $stage = Resolve-RepoPath $Stage
    $outFile = Resolve-RepoPath $OutFile
    $icon = Resolve-RepoPath $IconFile
    $nsi = Resolve-RepoPath "crates\kitsune-qt\packaging\windows\kitsune-qt.nsi"

    if (-not (Test-Path -LiteralPath $stage)) { throw "stage directory not found: $stage" }
    if (-not (Test-Path -LiteralPath $icon)) { throw "installer icon not found: $icon" }
    if (-not (Test-Path -LiteralPath $nsi)) { throw "NSIS script not found: $nsi" }

    $makensis = "C:\Program Files (x86)\NSIS\makensis.exe"
    if (-not (Test-Path -LiteralPath $makensis)) {
        $cmd = Get-Command makensis.exe -ErrorAction SilentlyContinue
        if (-not $cmd) { throw "makensis.exe not found" }
        $makensis = $cmd.Source
    }

    & $makensis `
        "/DVERSION=$Version" `
        "/DSRCDIR=$stage" `
        "/DOUTFILE=$outFile" `
        "/DICONFILE=$icon" `
        $nsi
    if ($LASTEXITCODE -ne 0) { throw "makensis failed with exit code $LASTEXITCODE" }
    if (-not (Test-Path -LiteralPath $outFile)) { throw "installer was not produced: $outFile" }
    Write-Host "built installer $outFile"
}

switch ($Action) {
    "Stage" { Invoke-Stage }
    "Installer" { Invoke-Installer }
}
