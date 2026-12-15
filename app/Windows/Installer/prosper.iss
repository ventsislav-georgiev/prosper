; Prosper for Windows: per-user installer (#2580, W11; docs/windows-app-design.md section 5, "Installer" and
; "What ships"). Inno Setup 6. Installs into %LOCALAPPDATA%\Programs\Prosper with no admin prompt, adds a Start-menu
; entry and an uninstaller (Settings > Apps, and unins000.exe in the install folder). User data lives in
; %LOCALAPPDATA%\Prosper (DataFolder.swift), outside the install folder, so uninstalling never deletes clipboard
; history, snippets or the device key.
;
; Everything that varies comes from the command line, so the script carries no version and no build path:
;   ISCC.exe /DAppVersion=<version> /DAppVersionNumeric=<X.Y.Z.0> /DStageDir=<staged folder> [/DOutputDir=<folder>] prosper.iss
; AppVersion is the version without the leading "v" (the v* tag is the version's one source, scripts/release.sh).
; AppVersionNumeric is its X.Y.Z with a fourth part 0 and any suffix (-ci.N, ...) dropped, for VersionInfoVersion,
; which Windows reads as four numbers of at most 65535 each (#2591; windows-core.yml derives it from the same version).
; StageDir is the staged folder: Prosper.exe and the runtime DLLs it needs (windows-core.yml derives that set with
; dumpbin /dependents). The output is Prosper-Setup-<version>.exe in OutputDir (default: next to this script).

#ifndef AppVersion
  #error AppVersion is not defined: run ISCC with /DAppVersion=<version>
#endif
#ifndef AppVersionNumeric
  #error AppVersionNumeric is not defined: run ISCC with /DAppVersionNumeric=<X.Y.Z.0>
#endif
#ifndef StageDir
  #error StageDir is not defined: run ISCC with /DStageDir=<staged folder holding Prosper.exe>
#endif
#ifndef OutputDir
  #define OutputDir "."
#endif
; #2595 (W12b): the updater. WinSparkle.dll (fetched and sha256-checked by windows-core.yml) and version.txt (the
; package version, which the shell reports to WinSparkle) are staged next to Prosper.exe; an installer without either
; would run with updates off, so it is not built.
#if !FileExists(AddBackslash(StageDir) + "WinSparkle.dll")
  #error WinSparkle.dll is not in StageDir: windows-core.yml stages it next to Prosper.exe
#endif
#if !FileExists(AddBackslash(StageDir) + "version.txt")
  #error version.txt is not in StageDir: windows-core.yml writes it next to Prosper.exe
#endif

[Setup]
; AppId names the install in the Uninstall registry key; it never changes, or an update installs a second copy.
AppId={{8E343018-698C-4A74-A74D-1AE1CDC887B8}
AppName=Prosper
AppVersion={#AppVersion}
AppVerName=Prosper {#AppVersion}
; Setup.exe's file version (#2591): the numeric one in its properties, the full version as text. Unset, ISCC
; stamped 0.0.0.0.
VersionInfoVersion={#AppVersionNumeric}
VersionInfoTextVersion={#AppVersion}
VersionInfoProductTextVersion={#AppVersion}
AppPublisher=Prosper
AppPublisherURL=https://github.com/ventsislav-georgiev/prosper
; Per user: no UAC prompt, the install mode is always "current user". PrivilegesRequiredOverridesAllowed is left
; unset so /ALLUSERS cannot turn it into a machine-wide install with a per-user folder.
PrivilegesRequired=lowest
DefaultDirName={localappdata}\Programs\Prosper
DisableProgramGroupPage=yes
UninstallDisplayIcon={app}\Prosper.exe
UninstallDisplayName=Prosper
; Prosper.exe is x64 only (the runner builds x86_64-unknown-windows-msvc).
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Close a running Prosper.exe before replacing it (Restart Manager), and do not restart it afterwards.
CloseApplications=yes
RestartApplications=no
OutputDir={#OutputDir}
OutputBaseFilename=Prosper-Setup-{#AppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
; {autoprograms} is the user's Start-menu Programs folder in a per-user install.
Name: "{autoprograms}\Prosper"; Filename: "{app}\Prosper.exe"; WorkingDir: "{app}"

[Registry]
; #2608 (QA q1608 n2): the tray's "Start at login" writes the HKCU Run value "Prosper" (LoginItem.swift). ValueType none
; writes nothing at install; uninsdeletevalue deletes the value at uninstall, so Windows does not try to start a
; removed Prosper.exe at the next sign-in. Only the value goes, never the Run key.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueName: "Prosper"; ValueType: none; Flags: uninsdeletevalue
; #2595: WinSparkle's settings key (UpdaterConfig.registryPath: last check time, a skipped version), written by the
; updater, never at install (dontcreatekey). The uninstaller deletes it, then Software\Prosper when nothing else is in it
; (uninstall runs the entries in reverse order, so the parent comes first here).
Root: HKCU; Subkey: "Software\Prosper"; Flags: dontcreatekey uninsdeletekeyifempty
Root: HKCU; Subkey: "Software\Prosper\WinSparkle"; Flags: dontcreatekey uninsdeletekey

[Run]
; Offered on the last page of an interactive install; a silent install (CI, /VERYSILENT) never starts the app.
Filename: "{app}\Prosper.exe"; Description: "Start Prosper"; Flags: nowait postinstall skipifsilent
