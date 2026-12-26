; B印象 user-level installer (Inno Setup 6).
; Compile through build-installer.ps1: it passes MyAppVersion / StagingDir /
; OutputDir as /D defines and stages the release folder first.

#define MyAppName "B印象"
#define MyAppExeName "B印象.exe"
#ifndef MyAppVersion
  #define MyAppVersion "0.0.0"
#endif
#ifndef StagingDir
  #define StagingDir "..\..\dist\bili-memory-0.0.0"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist-update"
#endif

[Setup]
AppId={{7B2C4A0E-3F51-4C8A-9E2D-6A1B0C5D7E93}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} {#MyAppVersion}
AppPublisher={#MyAppName}
DefaultDirName={localappdata}\B印象
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir={#OutputDir}
OutputBaseFilename=B印象-Setup-{#MyAppVersion}
SetupIconFile=..\..\assets\app.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
DisableWelcomePage=no
CloseApplications=yes
RestartApplications=no
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Shortcuts:"; Flags: unchecked

[Files]
Source: "{#StagingDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "config.json,automation-state.json,status.json,run.lock,data,logs,*.pdb"

[Icons]
Name: "{userprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{userdesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "Launch {#MyAppName} (first-run setup)"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
Type: filesandordirs; Name: "{app}"

[Code]
function InitializeSetup(): Boolean;
begin
  Result := True;
  if not FileExists(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe')) then
  begin
    MsgBox('Windows PowerShell 5.1 was not found.' + #13#10 +
           'B印象 needs the PowerShell that ships with Windows 10/11.' + #13#10 +
           'Install it from "Settings > Apps > Optional features" and run this setup again.',
           mbError, MB_OK);
    Result := False;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    MsgBox('The program files were removed.' + #13#10 +
           'Your archive data (the folder you picked during first-run setup) was NOT deleted.' + #13#10 +
           'Delete it manually if you really want to remove everything.',
           mbInformation, MB_OK);
end;
