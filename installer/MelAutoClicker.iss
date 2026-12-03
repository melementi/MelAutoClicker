#define AppName "MelAutoClicker"
#define AppVer "1.2.1"
#define ConhostArgs "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File """"{app}\MelAutoClicker.ps1"""""

[Setup]
AppId={{B7D3C1A4-5E2F-4C8B-9A61-3F0E7D2A9C15}
AppName={#AppName}
AppVersion={#AppVer}
AppPublisher=melementi
AppPublisherURL=https://github.com/melementi/MelAutoClicker
DefaultDirName={localappdata}\Programs\MelAutoClicker
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
AppMutex=Local\MelAutoClicker
OutputDir=..\dist
OutputBaseFilename=MelAutoClicker-Setup-{#AppVer}
SetupIconFile=..\MelAutoClicker.ico
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName={#AppName}
UninstallDisplayIcon={app}\MelAutoClicker.ico

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "..\MelAutoClicker.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\MelAutoClicker.ico"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\README.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\LICENSE"; DestDir: "{app}"; Flags: ignoreversion skipifsourcedoesntexist

[InstallDelete]
; Left over from a script install (install.ps1); it refuses to run on a Setup install.
Type: files; Name: "{app}\uninstall.ps1"

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{sys}\conhost.exe"; Parameters: "{#ConhostArgs}"; WorkingDir: "{app}"; IconFilename: "{app}\MelAutoClicker.ico"
Name: "{autodesktop}\{#AppName}"; Filename: "{sys}\conhost.exe"; Parameters: "{#ConhostArgs}"; WorkingDir: "{app}"; IconFilename: "{app}\MelAutoClicker.ico"; Tasks: desktopicon

[Run]
Filename: "{sys}\conhost.exe"; Parameters: "{#ConhostArgs}"; WorkingDir: "{app}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent

[Code]
{ A desktop shortcut made by install.ps1 -Desktop for this folder. Only delete it when it starts this install. }
procedure DeleteScriptDesktopLink;
var
  Link, Target: String;
  Shell, Shortcut: Variant;
begin
  Link := ExpandConstant('{autodesktop}\{#AppName}.lnk');
  if not FileExists(Link) then exit;
  Target := '"' + ExpandConstant('{app}') + '\MelAutoClicker.ps1"';
  try
    Shell := CreateOleObject('WScript.Shell');
    Shortcut := Shell.CreateShortcut(Link);
    if Pos(Lowercase(Target), Lowercase(String(Shortcut.Arguments))) > 0 then
      DeleteFile(Link);
  except
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Profiles: String;
begin
  if CurUninstallStep = usPostUninstall then
    DeleteScriptDesktopLink;
  if (CurUninstallStep = usPostUninstall) and (not UninstallSilent) then
  begin
    Profiles := ExpandConstant('{userappdata}\MelAutoClicker');
    if DirExists(Profiles) then
      if MsgBox('Delete your saved MelAutoClicker profiles in' + #13#10 + Profiles + ' ?',
                mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES then
        DelTree(Profiles, True, True, True);
  end;
end;
