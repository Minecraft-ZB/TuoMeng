; TuoMeng (托梦) Windows Inno Setup Installer Script
;
; Driven by command-line defines from packaging/windows/package-windows.ps1:
;   iscc /DAppVersion=0.1.0 /DSourceDir=<release-dir> /DOutputDir=<out-dir> [/DAppExeName=tuomeng.exe] packaging/windows/tuomeng.iss
;
; Security & upgrade guarantees (per docs/protocol-v1.md):
; - Fixed AppId for seamless in-place overwrite upgrades across versions
; - Non-admin per-user installation ({localappdata}\TuoMeng, PrivilegesRequired=lowest, no UAC prompt)
; - Supports /SILENT smooth overwrite upgrade while preserving user settings/profiles

#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif

#ifndef SourceDir
  #error "SourceDir must be passed via /DSourceDir=<path-to-flutter-windows-release>"
#endif

#ifndef OutputDir
  #define OutputDir "..\..\updates-staging\windows-dist"
#endif

#ifndef AppExeName
  #define AppExeName "tuomeng.exe"
#endif

#define AppName "托梦"
#define AppNameEn "TuoMeng"
#define AppPublisher "TuoMeng Contributors"
#define AppURL "https://github.com/Minecraft-ZB/TuoMeng"

[Setup]
; Fixed GUID — MUST NEVER change so future versions overwrite cleanly in-place
AppId={{B7A3F91C-4E6D-4A28-9C51-7F2E8D1B6A04}}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppURL}
AppSupportURL={#AppURL}/issues
AppUpdatesURL={#AppURL}/releases
DefaultDirName={localappdata}\{#AppNameEn}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
; Always use the current user's existing installation. An all-users choice
; would register a second copy under a different uninstall root.
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Smooth /SILENT overwrite upgrade behavior
UsePreviousAppDir=yes
UsePreviousGroup=yes
DirExistsWarning=no
CloseApplications=yes
CloseApplicationsFilter=*.exe
RestartApplications=yes
DisableDirPage=auto
OutputDir={#OutputDir}
OutputBaseFilename={#AppNameEn}-{#AppVersion}-windows-x64-setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName={#AppName}
UninstallDisplayIcon={app}\{#AppExeName}

[Languages]
; Built-in Default.isl guarantees portability across clean CI runners (windows-latest)
; while Inno Setup 6 Unicode natively renders Chinese AppName ("托梦").
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
; Copy Flutter Windows Release bundle; user config lives outside {app} (AppData) and is never overwritten
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(AppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent
; Only the in-app installer requests a restart. Regular silent installs remain silent.
Filename: "{app}\{#AppExeName}"; Flags: nowait; Check: IsAppUpdate

[Code]
function IsAppUpdate: Boolean;
begin
  Result := WizardSilent and (ExpandConstant('{param:TUOMENGUPDATE|0}') = '1');
end;
