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
ChangesAssociations=yes
UninstallDisplayName={#AppName}
UninstallDisplayIcon={app}\{#AppExeName}

[Languages]
; Official Simplified Chinese messages ship with Inno Setup 6.5 and newer.
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[Registry]
Root: HKCU; Subkey: "Software\Classes\tuomeng"; ValueType: string; ValueData: "URL:托梦邀请"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\tuomeng"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\tuomeng\DefaultIcon"; ValueType: string; ValueData: """{app}\{#AppExeName}"",0"
Root: HKCU; Subkey: "Software\Classes\tuomeng\shell\open\command"; ValueType: string; ValueData: """{app}\{#AppExeName}"" ""%1"""
; Uninstall cleans the optional startup preference. Installation never enables it.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "TuoMeng"; Flags: uninsdeletevalue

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
function OpenProcess(Access: Cardinal; Inherit: Integer; ProcessId: Cardinal): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function WaitForSingleObject(Handle: THandle; Milliseconds: Cardinal): Cardinal;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(Handle: THandle): Integer;
  external 'CloseHandle@kernel32.dll stdcall';

function IsAppUpdate: Boolean;
begin
  Result := WizardSilent and (ExpandConstant('{param:TUOMENGUPDATE|0}') = '1');
end;

function InitializeSetup: Boolean;
var
  Client: THandle;
  ProcessId: Integer;
begin
  Result := True;
  if not IsAppUpdate then Exit;
  ProcessId := StrToIntDef(ExpandConstant('{param:TUOMENGPID|0}'), 0);
  if ProcessId <= 0 then Exit;
  { Wait for orderly shutdown. Never terminate a process or take its handles. }
  Client := OpenProcess($00100000, 0, ProcessId);
  if Client = 0 then Exit;
  try
    Result := WaitForSingleObject(Client, 12000) = 0;
    if not Result then
      MsgBox('托梦尚未完全退出，请稍后再次点击更新。', mbError, MB_OK);
  finally
    CloseHandle(Client);
  end;
end;
