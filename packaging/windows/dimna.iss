; The installer for Windows (Inno Setup 6): dimna-windows-x86_64-setup.exe, made by
; packaging/ci-windows.sh from the same folder the zip is made from. What it does:
; copies that folder, adds Start menu entries (and a desktop one if asked) and an
; uninstaller. It installs for the person running it without asking for administrator
; rights, or for everyone if they choose so. It installs no driver: the board's comes
; with the Open Ephys GUI (docs/install.md). It is not signed.
;
; The config (%APPDATA%\dimna), the notes and the log (%LOCALAPPDATA%\dimna) and the
; recordings are not the installer's: uninstalling leaves them.
;
; From the environment: DIMNA_VERSION, DIMNA_STAGE (the folder to install) and
; DIMNA_OUT (where the installer is written).

#define AppVersion GetEnv("DIMNA_VERSION")
#define Stage GetEnv("DIMNA_STAGE")
#define Out GetEnv("DIMNA_OUT")
#if AppVersion == "" || Stage == "" || Out == ""
  #error DIMNA_VERSION, DIMNA_STAGE and DIMNA_OUT must be set
#endif

[Setup]
; Never change this: it is how a later version finds the one installed.
AppId={{E21018B0-145C-4616-B98B-CC84F2A60454}
AppName=dimna
AppVersion={#AppVersion}
AppVerName=dimna {#AppVersion}
AppPublisher=dimna
AppPublisherURL=https://github.com/matthewperkins/dimna
AppSupportURL=https://github.com/matthewperkins/dimna/issues
DefaultDirName={autopf}\dimna
DefaultGroupName=dimna
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir={#Out}
OutputBaseFilename=dimna-windows-x86_64-setup
SetupIconFile=..\icon\dimna.ico
UninstallDisplayIcon={app}\dimna.exe
UninstallDisplayName=dimna {#AppVersion}
VersionInfoVersion={#AppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
; A running dimna holds its files: Setup then asks to close it, and never does so itself.
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#Stage}\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{group}\dimna"; Filename: "{app}\dimna.exe"; WorkingDir: "{%USERPROFILE}"
Name: "{group}\dimna (simulator, no board)"; Filename: "{app}\dimna.exe"; Parameters: "--sim 32,16"; WorkingDir: "{%USERPROFILE}"
Name: "{group}\About this folder (WINDOWS.txt)"; Filename: "{app}\WINDOWS.txt"
Name: "{autodesktop}\dimna"; Filename: "{app}\dimna.exe"; WorkingDir: "{%USERPROFILE}"; Tasks: desktopicon

[Run]
Filename: "{app}\dimna.exe"; Parameters: "--sim 32,16"; Description: "Start dimna on simulated headstages (no board needed)"; Flags: nowait postinstall skipifsilent unchecked
