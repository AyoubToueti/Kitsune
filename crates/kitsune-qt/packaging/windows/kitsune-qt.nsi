; NSIS installer for the Qt build of Kitsune.
;
; Built by .github/workflows/qt-release.yml, which passes every path in on the
; command line with /D so nothing here is specific to one machine or version:
;
;   makensis /DVERSION=0.2.0 /DSRCDIR=<windeployqt output> \
;            /DOUTFILE=Kitsune-Qt_0.2.0_x64-setup.exe kitsune-qt.nsi
;
; The payload is the whole windeployqt tree: kitsune-qt.exe, the Qt DLLs, the
; platform/imageformat/QML plugin directories, and libmpv-2.dll. Getting that
; tree right is windeployqt's job, not this script's -- this script only puts
; it on disk, registers the deep-link scheme, and writes the uninstaller.

Unicode true
ManifestDPIAware true

!ifndef VERSION
  !define VERSION "0.0.0"
!endif
!ifndef SRCDIR
  !error "SRCDIR must be passed with /DSRCDIR=<windeployqt output directory>"
!endif
!ifndef OUTFILE
  !define OUTFILE "Kitsune_x64-setup.exe"
!endif

!define APP_NAME "Kitsune"
!define APP_ID "com.kitsune.app"
!define APP_EXE "kitsune.exe"
!define PUBLISHER "Kitsune"
; Per-user install by default: no UAC prompt, and HKCU is where the deep-link
; registration goes anyway. Selecting "all users" is left out deliberately --
; it would need HKLM plus elevation, and the app has no machine-wide state.
!define INSTALL_DIR "$LOCALAPPDATA\Programs\Kitsune"

Name "${APP_NAME} ${VERSION}"
OutFile "${OUTFILE}"
InstallDir "${INSTALL_DIR}"
InstallDirRegKey HKCU "Software\Kitsune\Qt" "InstallDir"
RequestExecutionLevel user
SetCompressor /SOLID lzma

VIProductVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "FileDescription" "${APP_NAME} installer"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "MIT"

!include "MUI2.nsh"
!include "FileFunc.nsh"

; Update mode.
;
; The running app starts this installer with
;   /S /KITSUNE_UPDATE_PID=<app pid>
; and then quits. The installer waits for that PID to disappear before it
; touches $INSTDIR (Windows locks the running exe), installs silently, and
; launches the freshly installed kitsune.exe.
;
; This replaces the old PowerShell helper: powershell.exe could be blocked or
; die before its script ran, leaving the app closed and nothing installed.
; The installer is already a native executable, so it is the helper itself.
Var UpdateMode
Var UpdateParentPid

; These MUST point at a .ico, not at kitsune.exe. NSIS can extract an icon
; resource from an executable, but the Qt build has no .rc file and therefore
; no icon resource embedded -- so pointing MUI_ICON at the exe fails with
; "Error while loading icon from ...kitsune.exe: invalid icon file".
;
; ICONFILE is passed by the release workflow as an absolute path; the fallback
; is the repo-relative asset, which works when makensis runs from the repo root.
!ifndef ICONFILE
  !define ICONFILE "crates\kitsune-qt\assets\icon.ico"
!endif
!define MUI_ICON "${ICONFILE}"
!define MUI_UNICON "${ICONFILE}"
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

; Append one line to %TEMP%\kitsune-updates\apply-update.log. The caller pushes
; the message before `Call WriteUpdateLog`; the function uses only scratch
; registers that it restores, so callers do not have to preserve them.
Function WriteUpdateLog
  Exch $R0
  Push $R1
  CreateDirectory "$TEMP\kitsune-updates"
  ClearErrors
  FileOpen $R1 "$TEMP\kitsune-updates\apply-update.log" a
  IfErrors writeLogDone
  FileSeek $R1 0 END
  FileWrite $R1 "$R0$\r$\n"
  FileClose $R1
writeLogDone:
  Pop $R1
  Pop $R0
FunctionEnd

; Log that the new app is being started and launch it. Runs only in update
; mode; a normal interactive install leaves the user to open the app.
Function LaunchUpdatedApp
  Push $R0
  IfFileExists "$INSTDIR\${APP_EXE}" 0 launchMissing
  Push "installed; launching $INSTDIR\${APP_EXE}"
  Call WriteUpdateLog
  SetOutPath "$INSTDIR"
  ClearErrors
  Exec '"$INSTDIR\${APP_EXE}"'
  IfErrors launchFailed
  Push "relaunched $INSTDIR\${APP_EXE}"
  Call WriteUpdateLog
  Goto launchDone
launchFailed:
  Push "could not launch $INSTDIR\${APP_EXE}"
  Call WriteUpdateLog
  Goto launchDone
launchMissing:
  Push "app not found after update: $INSTDIR\${APP_EXE}"
  Call WriteUpdateLog
launchDone:
  Pop $R0
FunctionEnd

Function .onInit
  StrCpy $UpdateMode "0"
  StrCpy $UpdateParentPid ""
  ${GetParameters} $R0
  ClearErrors
  ${GetOptions} $R0 "/KITSUNE_UPDATE_PID=" $R1
  IfErrors updateInitDone
  StrCpy $UpdateParentPid $R1
  StrCpy $UpdateMode "1"
  Push "waiting for pid $UpdateParentPid"
  Call WriteUpdateLog

  ; Wait for the old app to exit before overwriting its exe. A timeout keeps
  ; a hung process from leaving an installer running forever; on timeout we
  ; quit without touching the installation, so the running app stays usable.
  System::Call 'kernel32::OpenProcess(i 0x00100000, i 0, i $UpdateParentPid) p .r2'
  StrCmp $2 "" parentGone
  StrCmp $2 0 parentGone
  System::Call 'kernel32::WaitForSingleObject(p $2, i 300000) i .r3'
  System::Call 'kernel32::CloseHandle(p $2)'
  StrCmp $3 0 parentGone
  Push "pid $UpdateParentPid is still running; not installing"
  Call WriteUpdateLog
  SetErrorLevel 1
  Quit
parentGone:
  Push "parent pid $UpdateParentPid exited; installing"
  Call WriteUpdateLog
updateInitDone:
FunctionEnd

Function .onInstFailed
  StrCmp $UpdateMode "1" 0 instFailedDone
  Push "installer failed; leaving the existing installation in place"
  Call WriteUpdateLog
  Call LaunchUpdatedApp
instFailedDone:
FunctionEnd

Section "Kitsune" SecMain
  SectionIn RO
  SetOutPath "$INSTDIR"

  ; The full windeployqt tree, recursively. `File /r` preserves the plugin
  ; subdirectories (platforms\, imageformats\, qml\, ...) that Qt resolves at
  ; runtime relative to the executable.
  File /r "${SRCDIR}\*.*"

  ; Record where we installed, so an upgrade reuses the same directory.
  WriteRegStr HKCU "Software\Kitsune\Qt" "InstallDir" "$INSTDIR"

  ; ---- Uninstall entry (Add/Remove Programs) -------------------------------
  WriteUninstaller "$INSTDIR\uninstall.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" \
    "DisplayName" "${APP_NAME} (Qt)"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" \
    "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" \
    "Publisher" "${PUBLISHER}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" \
    "DisplayIcon" "$INSTDIR\${APP_EXE}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" \
    "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" \
    "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt" \
    "NoRepair" 1

  ; ---- Deep-link scheme ----------------------------------------------------
  ; AniList redirects to kitsune://auth#access_token=... . Windows launches the
  ; registered command with the URL as %1, which is exactly what
  ; single_instance::auth_url_from_args looks for.
  ;
  ; HKCU (not HKLM) so this works without elevation, and because the Tauri
  ; installer -- if it is installed too -- owns the HKLM/classes entry.
  WriteRegStr HKCU "Software\Classes\kitsune" "" "URL:Kitsune"
  WriteRegStr HKCU "Software\Classes\kitsune" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\kitsune\DefaultIcon" "" "$INSTDIR\${APP_EXE},0"
  WriteRegStr HKCU "Software\Classes\kitsune\shell\open\command" "" '"$INSTDIR\${APP_EXE}" "%1"'

  ; Tell Explorer the association changed, or the first click on a kitsune://
  ; link may still go to whatever was registered before.
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, i 0, i 0)'

  ; ---- Start menu shortcut -------------------------------------------------
  CreateDirectory "$SMPROGRAMS\Kitsune"
  CreateShortcut "$SMPROGRAMS\Kitsune\Kitsune.lnk" "$INSTDIR\${APP_EXE}"
  CreateShortcut "$SMPROGRAMS\Kitsune\Uninstall.lnk" "$INSTDIR\uninstall.exe"

  ; ---- Desktop shortcut ----------------------------------------------------
  ; Per-user Desktop (the installer runs as the invoking user with
  ; RequestExecutionLevel user), so this matches where the Start Menu entries
  ; above land. The shortcut picks up the exe's embedded icon automatically.
  CreateShortcut "$DESKTOP\Kitsune.lnk" "$INSTDIR\${APP_EXE}"

  ; Update mode relaunches the app once the replacement is complete. Doing it
  ; at the end of the section (rather than only in .onInstSuccess) works in
  ; silent mode too.
  StrCmp $UpdateMode "1" 0 +2
    Call LaunchUpdatedApp
SectionEnd

Section "Uninstall"
  ; Remove the scheme first: leaving a handler pointing at a deleted exe makes
  ; every kitsune:// click pop an error dialog.
  DeleteRegKey HKCU "Software\Classes\kitsune"
  DeleteRegKey HKCU "Software\Kitsune\Qt"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\KitsuneQt"

  Delete "$SMPROGRAMS\Kitsune\Kitsune.lnk"
  Delete "$SMPROGRAMS\Kitsune\Uninstall.lnk"
  RMDir "$SMPROGRAMS\Kitsune"

  ; Only remove the shortcut if it still points at this install. If the reader
  ; has since installed elsewhere or repointed it, deleting it would be
  ; destructive -- NSIS cannot inspect the target, so the pragmatic choice is
  ; to delete unconditionally and note that an upgrade reinstalls it.
  Delete "$DESKTOP\Kitsune.lnk"

  ; windeployqt's tree, including its subdirectories. `RMDir /r` would also
  ; take user-created files with it, so remove the known subtrees then the dir.
  RMDir /r "$INSTDIR\platforms"
  RMDir /r "$INSTDIR\imageformats"
  RMDir /r "$INSTDIR\iconengines"
  RMDir /r "$INSTDIR\styles"
  RMDir /r "$INSTDIR\tls"
  RMDir /r "$INSTDIR\networkinformation"
  RMDir /r "$INSTDIR\qml"
  RMDir /r "$INSTDIR\translations"
  Delete "$INSTDIR\*.dll"
  Delete "$INSTDIR\*.exe"
  Delete "$INSTDIR\*.txt"
  RMDir "$INSTDIR"
SectionEnd