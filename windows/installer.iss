; Inno Setup Script for Reelva
; SEE THE DOCUMENTATION FOR DETAILS ON CREATING INNO SETUP SCRIPT FILES!

#define MyAppName "Reelva"
#define MyAppPublisher "Reelva"
#define MyAppURL "https://github.com/miludeshiji/Reelva"
#define MyAppExeName "reelva.exe"
#define MyAppOpenWithKey "Software\Classes\Applications\" + MyAppExeName

[Setup]
AppId={{050637BE-54C6-4A08-8CD6-E1409F0545EC}
AppName={#MyAppName}
AppVersion={#AppVersion}
VersionInfoVersion={#NumericVersion}
UninstallDisplayName={#MyAppName}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}
DefaultDirName={autopf}\{#MyAppName}
DisableProgramGroupPage=yes
ChangesAssociations=yes
PrivilegesRequired=admin
; The packaging step sets the loader manifest to requireAdministrator so UAC
; runs before temporary extraction. Keep the installation mode administrative.
MinVersion=10.0
OutputDir={#OutputDir}
OutputBaseFilename=Reelva-{#AppVersion}-windows-x64-installer
SetupIconFile=runner\resources\app_icon.ico
Compression=lzma
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
ArchitecturesAllowed=x64compatible

[Languages]
Name: "chinesesimplified"; MessagesFile: "languages\ChineseSimplified.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Registry]
Root: HKA; Subkey: "{#MyAppOpenWithKey}"; ValueType: string; ValueName: "FriendlyAppName"; ValueData: "{#MyAppName}"; Flags: uninsdeletekey
Root: HKA; Subkey: "{#MyAppOpenWithKey}\shell\open"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Single"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\shell\open\command"; ValueType: string; ValueData: """{app}\{#MyAppExeName}"" ""%1"""
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".mp4"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".mkv"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".avi"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".mov"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".webm"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".flv"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".wmv"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".m4v"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".ts"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".m2ts"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".mpg"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".mpeg"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".3gp"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".rmvb"
Root: HKA; Subkey: "{#MyAppOpenWithKey}\SupportedTypes"; ValueType: string; ValueName: ".strm"

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent
