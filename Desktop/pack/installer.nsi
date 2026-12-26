Unicode True
!include "MUI2.nsh"
Name "Liny"
OutFile "${OUTPUT}"
RequestExecutionLevel user
InstallDir "$LOCALAPPDATA\Programs\Liny"
SetCompressor zlib
ShowInstDetails nevershow
BrandingText "Liny ${VERSION} · ${ARCH}"
VIProductVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "Liny"
VIAddVersionKey "FileDescription" "Liny Setup (${ARCH})"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "Copyright (c) 2026 Liny contributors"
!define MUI_ICON "Liny.ico"
!define MUI_UNICON "Liny.ico"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\Liny.exe"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"
!insertmacro MUI_LANGUAGE "English"
!define UNKEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\Liny"

Section "Install"
    SetShellVarContext current
    SetOutPath "$INSTDIR"
    File /r "${PAYLOAD}/*"
    WriteUninstaller "$INSTDIR\Uninstall.exe"
    CreateShortCut "$SMPROGRAMS\Liny.lnk" "$INSTDIR\Liny.exe"
    CreateShortCut "$DESKTOP\Liny.lnk" "$INSTDIR\Liny.exe"
    WriteRegStr HKCU "${UNKEY}" "DisplayName" "Liny"
    WriteRegStr HKCU "${UNKEY}" "DisplayVersion" "${VERSION}"
    WriteRegStr HKCU "${UNKEY}" "Publisher" "Liny contributors"
    WriteRegStr HKCU "${UNKEY}" "DisplayIcon" "$INSTDIR\Liny.exe"
    WriteRegStr HKCU "${UNKEY}" "InstallLocation" "$INSTDIR"
    WriteRegStr HKCU "${UNKEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
    WriteRegDWORD HKCU "${UNKEY}" "NoModify" 1
    WriteRegDWORD HKCU "${UNKEY}" "NoRepair" 1
    WriteRegDWORD HKCU "${UNKEY}" "EstimatedSize" ${SIZE}
SectionEnd

Section "Uninstall"
    SetShellVarContext current
    Delete "$SMPROGRAMS\Liny.lnk"
    Delete "$DESKTOP\Liny.lnk"
    !include "${CLEANUP}"
    Delete "$INSTDIR\Uninstall.exe"
    RMDir "$INSTDIR"
    DeleteRegKey HKCU "${UNKEY}"
SectionEnd
