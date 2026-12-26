; Inno Setup 6 script for OpenSesame (芝麻开门) Windows x64 Graphical Installer
; Builds OpenSesame-Setup-x64.exe supporting both Mode A (Full-Auto Unlock) & Mode B (Lightweight)
; Uses stock compiler:Default.isl + full Chinese UI overrides so GitHub Actions builds reliably with zero extra .isl downloads.

#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif

#ifndef StageDir
  #define StageDir "..\dist\OpenSesame-Windows-x64"
#endif

[Setup]
AppId={{8C7E2F4A-5B31-4D9C-A61E-9F2C4D8E1B05}
AppName=芝麻开门 (OpenSesame)
AppVerName=芝麻开门 v{#AppVersion}
AppVersion={#AppVersion}
AppPublisher=OpenSesame
AppPublisherURL=https://github.com/kuailexiaopanxie/Suo
AppSupportURL=https://github.com/kuailexiaopanxie/Suo/releases
AppUpdatesURL=https://github.com/kuailexiaopanxie/Suo/releases
DefaultDirName={autopf}\OpenSesame
DefaultGroupName=芝麻开门
DisableProgramGroupPage=yes
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
PrivilegesRequired=admin
OutputDir=..\dist
OutputBaseFilename=OpenSesame-Setup-x64
SetupIconFile=..\src\SesameApp\Assets\AppIcon.ico
UninstallDisplayIcon={app}\SesameApp.exe
UninstallDisplayName=芝麻开门 (OpenSesame)
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
UsePreviousSetupType=yes
UsePreviousTasks=yes
CloseApplications=yes
RestartApplications=no
VersionInfoVersion={#AppVersion}
VersionInfoProductName=芝麻开门 (OpenSesame)
VersionInfoDescription=芝麻开门跨平台近场自动锁屏与加密解锁工具

[Languages]
Name: "zh_cn"; MessagesFile: "compiler:Default.isl"

[Messages]
SetupAppTitle=芝麻开门 安装程序
SetupWindowTitle=安装 — 芝麻开门 v{#AppVersion}
UninstallAppTitle=卸载 芝麻开门
UninstallAppFullTitle=卸载 芝麻开门
ButtonNext=下一步(&N) >
ButtonBack=< 上一步(&B)
ButtonInstall=立即安装(&I)
ButtonFinish=完成(&F)
ButtonCancel=取消
ButtonBrowse=浏览(&R)...
WelcomeLabel1=欢迎安装「芝麻开门」
WelcomeLabel2=即将安装 芝麻开门 v{#AppVersion}。%n%n支持通过 iPhone 或 Android「芝麻」近场蓝牙加密连接，实现离开自动锁屏、靠近自动亮屏或全自动无感解锁（无需云账号）。%n%n点击「下一步」选择守护模式并完成安装。
WizardSelectDir=选择安装目录
SelectDirDesc=「芝麻开门」将安装到以下位置
SelectDirLabel3=安装程序将把「芝麻开门」安装到下列文件夹中。
WizardSelectComponents=选择守护模式
SelectComponentsDesc=请选择需要安装的模式
SelectComponentsLabel2=推荐选择「模式 A · 全自动无感解锁」；如仅需锁屏和亮屏可切换为「模式 B」。
WizardSelectTasks=快捷方式与开机自启
SelectTasksDesc=请选择附加选项
SelectTasksLabel2=选择安装完成后需要自动配置的选项：
WizardReady=准备就绪
ReadyLabel1=安装程序已准备好将「芝麻开门」安装到您的电脑中。
ReadyLabel2a=点击「立即安装」开始安装；如需修改模式或路径，请点击「上一步」。
WizardInstalling=正在安装
InstallingLabel=正在部署程序文件并配置后台服务，请稍候...
FinishedHeadingLabel=「芝麻开门」安装完成
FinishedLabel=安装程序已成功部署「芝麻开门」。后续可在 Windows「设置 → 应用 → 已安装的应用」中一键干净卸载。
ConfirmUninstall=确定要彻底卸载「芝麻开门」及其全部后台服务和锁屏插件吗？
UninstalledAll=「芝麻开门」已彻底从您的电脑中移除。

[Types]
Name: "mode_a"; Description: "模式 A · 全自动无感解锁（推荐：离开自动锁屏，靠近全自动解锁）"
Name: "mode_b"; Description: "模式 B · 轻量守护模式（离开自动锁屏，靠近自动亮屏）"

[Components]
Name: "core"; Description: "芝麻开门 主程序与系统托盘（必选）"; Types: mode_a mode_b; Flags: fixed
Name: "mode_a"; Description: "模式 A 后台守护服务与原生锁屏解锁插件（Session-0 服务 + Credential Provider）"; Types: mode_a

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "快捷方式与自启："
Name: "autostart"; Description: "开机自动启动「芝麻开门」"; GroupDescription: "快捷方式与自启："

[Files]
Source: "{#StageDir}\SesameApp.exe"; DestDir: "{app}"; Components: core; Flags: ignoreversion
Source: "{#StageDir}\README.md"; DestDir: "{app}"; Components: core; Flags: ignoreversion
Source: "{#StageDir}\scripts\install_mode_a.ps1"; DestDir: "{app}\scripts"; Components: core; Flags: ignoreversion
Source: "{#StageDir}\scripts\uninstall_mode_a.ps1"; DestDir: "{app}\scripts"; Components: core; Flags: ignoreversion
Source: "{#StageDir}\ModeA_Components\SesameService.exe"; DestDir: "{app}\ModeA_Components"; Components: mode_a; Flags: ignoreversion
Source: "{#StageDir}\ModeA_Components\SesameCredProvider.dll"; DestDir: "{app}\ModeA_Components"; Components: mode_a; Flags: ignoreversion

[Icons]
Name: "{group}\芝麻开门"; Filename: "{app}\SesameApp.exe"; WorkingDir: "{app}"
Name: "{group}\卸载 芝麻开门"; Filename: "{uninstallexe}"
Name: "{autodesktop}\芝麻开门"; Filename: "{app}\SesameApp.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Registry]
Root: HKLM; Subkey: "Software\OpenSesame"; ValueType: dword; ValueName: "InstalledViaSetup"; ValueData: "1"; Flags: uninsdeletekey
Root: HKLM; Subkey: "Software\OpenSesame"; ValueType: string; ValueName: "InstallDir"; ValueData: "{app}"
Root: HKLM; Subkey: "Software\OpenSesame"; ValueType: string; ValueName: "InstalledMode"; ValueData: "ModeA"; Components: mode_a
Root: HKLM; Subkey: "Software\OpenSesame"; ValueType: string; ValueName: "InstalledMode"; ValueData: "ModeB"; Components: not mode_a
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "OpenSesameWindows"; ValueData: """{app}\SesameApp.exe"""; Tasks: autostart; Flags: uninsdeletevalue

[Run]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{app}\scripts\install_mode_a.ps1"" -InstallDir ""{app}"" -Silent -NoLaunch"; Components: mode_a; Flags: runhidden waituntilterminated; StatusMsg: "正在部署模式 A 后台守护服务与原生锁屏解锁插件..."
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{app}\scripts\uninstall_mode_a.ps1"" -InstallDir ""{app}"" -KeepInstallDir -Silent"; Components: not mode_a; Flags: runhidden waituntilterminated; StatusMsg: "正在清理模式 A 后台服务并切换为模式 B..."
Filename: "{app}\SesameApp.exe"; Description: "立即启动「芝麻开门」"; WorkingDir: "{app}"; Flags: nowait postinstall skipifsilent runasoriginaluser
Filename: "{app}\SesameApp.exe"; WorkingDir: "{app}"; Flags: nowait skipifnotsilent runasoriginaluser

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""{app}\scripts\uninstall_mode_a.ps1"" -InstallDir ""{app}"" -KeepInstallDir -Silent"; Flags: runhidden waituntilterminated; RunOnceId: "OpenSesameRemoveModeA"

[UninstallDelete]
Type: files; Name: "{app}\SesameService.exe"
Type: files; Name: "{app}\SesameCredProvider.dll"

[Code]
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ResultCode: Integer;
begin
  // Stop any running SesameApp tray UI and Mode A service before copying files so upgrades never fail on locked binaries.
  Exec('taskkill.exe', '/F /IM SesameApp.exe', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('net.exe', 'stop OpenSesameProximityService', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Sleep(600);
  Result := '';
end;
