#Requires -Version 5.1
<#
.SYNOPSIS
    彻底卸载「芝麻开门」Windows 模式 A 后台服务与原生锁屏解锁插件，清理全部注册表项。
#>
param(
    [string]$InstallDir = "$env:ProgramFiles\OpenSesame",
    [switch]$KeepInstallDir,
    [switch]$Silent
)

$ErrorActionPreference = "Stop"

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "[错误] 卸载模式 A 需要管理员权限。" -ForegroundColor Red
    Write-Host "请右键点击「Uninstall-ModeA-Admin.bat」以管理员身份运行。" -ForegroundColor Yellow
    exit 1
}

$ServiceName = "OpenSesameProximityService"
$Clsid = "{7A4C2B10-5E61-4F3B-9D8E-3B2E1A9F4D01}"
$System32Dll = Join-Path $env:SystemRoot "System32\SesameCredProvider.dll"

Write-Host "==> [1/4] 停止托盘程序与后台服务..." -ForegroundColor Cyan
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

Write-Host "==> [2/4] 移除 Credential Provider COM 注册表项..." -ForegroundColor Cyan
$CredProvKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\$Clsid"
$ClsidKey = "HKLM:\SOFTWARE\Classes\CLSID\$Clsid"
if (Test-Path $CredProvKey) { Remove-Item -Path $CredProvKey -Recurse -Force }
if (Test-Path $ClsidKey) { Remove-Item -Path $ClsidKey -Recurse -Force }

Write-Host "==> [3/4] 清理 System32 插件文件..." -ForegroundColor Cyan
if (Test-Path $System32Dll) {
    try {
        Remove-Item -Path $System32Dll -Force -ErrorAction Stop
    } catch {
        Write-Warning "SesameCredProvider.dll 当前正被锁屏界面短暂占用，已标记为下次重启自动删除。"
        $pending = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager"
        $existing = (Get-ItemProperty -Path $pending -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
        $entry = @("\??\$System32Dll", "")
        if ($existing) { $entry = $existing + $entry }
        Set-ItemProperty -Path $pending -Name PendingFileRenameOperations -Value ([string[]]$entry)
    }
}

Write-Host "==> [4/4] 清理安装目录 $InstallDir ..." -ForegroundColor Cyan
if (-not $KeepInstallDir -and (Test-Path $InstallDir)) {
    Remove-Item -Path $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
}

if (-not $Silent) {
    Write-Host ""
    Write-Host "模式 A 已彻底卸载完成！如需免管理员轻量版（模式 B），直接双击解压包中的 SesameApp.exe 即可。" -ForegroundColor Green
}
