#Requires -Version 5.1
<#
.SYNOPSIS
    安装「芝麻开门」Windows 模式 A（Session-0 后台守护服务 + 原生 C++ 锁屏解锁插件）。
    卸载后可完全恢复纯净状态，亦可随时切回免管理员模式 B。
#>
param(
    [string]$InstallDir = "$env:ProgramFiles\OpenSesame",
    [switch]$Silent,
    [switch]$NoLaunch
)

$ErrorActionPreference = "Stop"

# 1. Verify Administrator privileges
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "[错误] 安装模式 A 需要管理员权限。" -ForegroundColor Red
    Write-Host "请右键点击「Install-ModeA-Admin.bat」选择以管理员身份运行，或在管理员 PowerShell 中重新执行本脚本。" -ForegroundColor Yellow
    exit 1
}

$ServiceName = "OpenSesameProximityService"
$Clsid = "{7A4C2B10-5E61-4F3B-9D8E-3B2E1A9F4D01}"
$System32Dll = Join-Path $env:SystemRoot "System32\SesameCredProvider.dll"

# 2. Locate packaged binaries (works both inside released zip and local build output)
$PackageRoot = Split-Path $PSScriptRoot -Parent
$AppExeSrc = @(
    (Join-Path $PackageRoot "SesameApp.exe"),
    (Join-Path $PSScriptRoot "SesameApp.exe")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

$ServiceExeSrc = @(
    (Join-Path $PackageRoot "ModeA_Components\SesameService.exe"),
    (Join-Path $PackageRoot "SesameService.exe"),
    (Join-Path $PSScriptRoot "SesameService.exe")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

$CredDllSrc = @(
    (Join-Path $PackageRoot "ModeA_Components\SesameCredProvider.dll"),
    (Join-Path $PackageRoot "SesameCredProvider.dll"),
    (Join-Path $PSScriptRoot "SesameCredProvider.dll")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $ServiceExeSrc -or -not $CredDllSrc) {
    Write-Host "[错误] 未找到 SesameService.exe 或 SesameCredProvider.dll，请确认已完整解压 OpenSesame-Windows-x64.zip。" -ForegroundColor Red
    exit 1
}

Write-Host "==> [1/5] 停止旧版进程与服务..." -ForegroundColor Cyan
Get-Process -Name "SesameApp" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
$existingSvc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($existingSvc) {
    if ($existingSvc.Status -ne "Stopped") {
        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }
    & sc.exe delete $ServiceName | Out-Null
    Start-Sleep -Seconds 1
}

Write-Host "==> [2/5] 复制程序文件至 $InstallDir ..." -ForegroundColor Cyan
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

function Copy-IfDifferentPath([string]$Src, [string]$Dst) {
    $srcFull = [System.IO.Path]::GetFullPath($Src)
    $dstFull = [System.IO.Path]::GetFullPath($Dst)
    if (-not [string]::Equals($srcFull, $dstFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -Path $srcFull -Destination $dstFull -Force
    }
}

Copy-IfDifferentPath $ServiceExeSrc (Join-Path $InstallDir "SesameService.exe")
Copy-IfDifferentPath $CredDllSrc (Join-Path $InstallDir "SesameCredProvider.dll")
if ($AppExeSrc) {
    Copy-IfDifferentPath $AppExeSrc (Join-Path $InstallDir "SesameApp.exe")
}

Write-Host "==> [3/5] 部署并注册原生锁屏解锁插件 (ICredentialProviderV2)..." -ForegroundColor Cyan
try {
    Copy-Item -Path $CredDllSrc -Destination $System32Dll -Force -ErrorAction Stop
} catch {
    # Windows allows renaming a DLL even while LogonUI.exe holds a handle -> zero-reboot hot swap!
    $stamp = Get-Date -Format "yyyyMMddHHmmss"
    $oldDll = "$System32Dll.old.$stamp"
    Move-Item -Path $System32Dll -Destination $oldDll -Force
    Copy-Item -Path $CredDllSrc -Destination $System32Dll -Force
    $pendingKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager"
    $existingPending = (Get-ItemProperty -Path $pendingKey -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    $entry = @("\??\$oldDll", "")
    if ($existingPending) { $entry = $existingPending + $entry }
    Set-ItemProperty -Path $pendingKey -Name PendingFileRenameOperations -Value ([string[]]$entry)
    Write-Host "    已热替换锁屏插件（旧版本将在下次重启时自动清理）" -ForegroundColor Yellow
}

$CredProvKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\$Clsid"
$ClsidKey = "HKLM:\SOFTWARE\Classes\CLSID\$Clsid"
$InprocKey = "$ClsidKey\InprocServer32"

New-Item -Path $CredProvKey -Force | Out-Null
Set-ItemProperty -Path $CredProvKey -Name "(Default)" -Value "OpenSesame Proximity Credential Provider"

New-Item -Path $InprocKey -Force | Out-Null
Set-ItemProperty -Path $ClsidKey -Name "(Default)" -Value "OpenSesame Proximity Credential Provider"
Set-ItemProperty -Path $InprocKey -Name "(Default)" -Value $System32Dll
Set-ItemProperty -Path $InprocKey -Name "ThreadingModel" -Value "Apartment"

Write-Host "==> [4/5] 注册并启动 Windows 后台守护服务 ($ServiceName)..." -ForegroundColor Cyan
$svcBinPath = "`"$(Join-Path $InstallDir 'SesameService.exe')`""
& sc.exe create $ServiceName binPath= $svcBinPath start= auto obj= LocalSystem DisplayName= "OpenSesame Proximity Auto-Lock Service" | Out-Null
& sc.exe description $ServiceName "芝麻开门近场自动锁屏与加密解锁后台守护服务" | Out-Null
& sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/10000/restart/30000 | Out-Null
Start-Service -Name $ServiceName

Write-Host "==> [5/5] 启动系统托盘程序..." -ForegroundColor Cyan
$installedApp = Join-Path $InstallDir "SesameApp.exe"
if (-not $NoLaunch -and (Test-Path $installedApp)) {
    Start-Process -FilePath $installedApp
}

if (-not $Silent) {
    Write-Host ""
    Write-Host "模式 A 安装成功！" -ForegroundColor Green
    Write-Host "  1. 请在托盘打开「芝麻开门」->「设备认主」用手机「芝麻」扫码配对。"
    Write-Host "  2. 前往「安全防护与自检」-> 确认已选择「模式 A 全自动」，并填入 Windows 登录用户名与密码（仅经 DPAPI 加密存本机）。"
    Write-Host "  3. 点击「一键自检开关门」验证全自动锁屏与无感解锁。"
}
