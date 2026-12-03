#ifndef AppVersion
  #define AppVersion "0.14.2"
#endif
#ifndef AppVerName
  #define AppVerName "Augura 0.14.2"
#endif
#ifndef OutputBaseFilename
  #define OutputBaseFilename "Augura-Setup-v0.14.2"
#endif
#ifndef SourceRoot
  #define SourceRoot "..\.."
#endif
#ifndef OutputDir
  #define OutputDir "output"
#endif

[Setup]
AppName=Augura
AppVerName={#AppVerName}
AppId={{E84241B4-1A1D-4A5F-882A-790C6F40A710}
AppVersion={#AppVersion}
AppPublisher=Augura
AppPublisherURL=https://github.com/augura-os/augura
DefaultDirName={localappdata}\Programs\Augura
DefaultGroupName=Augura
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBaseFilename}
Compression=lzma2
SolidCompression=yes
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
PrivilegesRequired=lowest
DisableDirPage=auto
DisableProgramGroupPage=yes
ChangesAssociations=no
WizardStyle=modern

[Files]
Source: "{#SourceRoot}\install.bat"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceRoot}\install.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceRoot}\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceRoot}\PRIVACY.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceRoot}\PRIVACY.zh-CN.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#SourceRoot}\docs\launcher.md"; DestDir: "{app}\docs"; Flags: ignoreversion
Source: "{#SourceRoot}\docs\local-backup-restore.md"; DestDir: "{app}\docs"; Flags: ignoreversion
Source: "{#SourceRoot}\docs\local-security.md"; DestDir: "{app}\docs"; Flags: ignoreversion
Source: "{#SourceRoot}\docs\release-and-upgrade.md"; DestDir: "{app}\docs"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\launcher\AuguraLauncher.cmd"; DestDir: "{app}\scripts\launcher"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\launcher\AuguraLauncher.ps1"; DestDir: "{app}\scripts\launcher"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\launcher\LauncherCommon.psm1"; DestDir: "{app}\scripts\launcher"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\setup\Dependencies.psm1"; DestDir: "{app}\scripts\setup"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\setup\Invoke-Setup.ps1"; DestDir: "{app}\scripts\setup"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\setup\SetupCommon.psm1"; DestDir: "{app}\scripts\setup"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\local-backup\Backup.ps1"; DestDir: "{app}\scripts\local-backup"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\local-backup\Common.psm1"; DestDir: "{app}\scripts\local-backup"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\local-backup\Inspect.ps1"; DestDir: "{app}\scripts\local-backup"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\local-backup\Restore.ps1"; DestDir: "{app}\scripts\local-backup"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\installer\Install-Augura.cmd"; DestDir: "{app}\scripts\installer"; Flags: ignoreversion
Source: "{#SourceRoot}\scripts\upgrade-local.ps1"; DestDir: "{app}\scripts"; Flags: ignoreversion

[Run]
Filename: "{app}\scripts\launcher\AuguraLauncher.cmd"; WorkingDir: "{app}"; Description: "启动 Augura Launcher"; Flags: postinstall skipifsilent runasoriginaluser nowait

[Icons]
Name: "{autoprograms}\Augura"; Filename: "{app}\scripts\launcher\AuguraLauncher.cmd"; WorkingDir: "{app}"
Name: "{autodesktop}\Augura"; Filename: "{app}\scripts\launcher\AuguraLauncher.cmd"; WorkingDir: "{app}"; Tasks: desktopicon

[Tasks]
Name: "mirror_auto"; Description: "自动选择（中国时区/中文系统默认优先腾讯云加速）"; GroupDescription: "镜像下载源："; Flags: exclusive
Name: "mirror_tcr"; Description: "强制优先腾讯云加速（适合国内网络或挂代理拉取仍慢）"; GroupDescription: "镜像下载源："; Flags: exclusive unchecked
Name: "mirror_ghcr"; Description: "强制优先官方源 GitHub GHCR（适合海外高速网络）"; GroupDescription: "镜像下载源："; Flags: exclusive unchecked
Name: "desktopicon"; Description: "在桌面创建快捷方式"; GroupDescription: "快捷方式："; Flags: unchecked

[INI]
Filename: "{app}\.augura-mirror.ini"; Section: "mirror"; Key: "mode"; String: "auto"; Tasks: mirror_auto
Filename: "{app}\.augura-mirror.ini"; Section: "mirror"; Key: "mode"; String: "tcr"; Tasks: mirror_tcr
Filename: "{app}\.augura-mirror.ini"; Section: "mirror"; Key: "mode"; String: "ghcr"; Tasks: mirror_ghcr

[UninstallDelete]
Type: files; Name: "{app}\.augura-mirror.ini"

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
