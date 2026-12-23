#Requires -Version 5.1
<#
.SYNOPSIS
    本地一键编译、测试并打包 OpenSesame-Windows-x64.zip（同时包含模式 B 便携版与模式 A 服务/插件）。
#>
param(
    [string]$Configuration = "Release",
    [switch]$SkipTests
)

$ErrorActionPreference = "Stop"
$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..")
$WinRoot = Join-Path $RepoRoot "Windows"
$DistRoot = Join-Path $WinRoot "dist"
$StageDir = Join-Path $DistRoot "OpenSesame-Windows-x64"
$ZipPath = Join-Path $DistRoot "OpenSesame-Windows-x64.zip"

Write-Host "==> [1/5] 检查并生成 Windows 应用图标..." -ForegroundColor Cyan
$icoPath = Join-Path $WinRoot "src\SesameApp\Assets\AppIcon.ico"
if (-not (Test-Path $icoPath)) {
    & (Join-Path $PSScriptRoot "generate_ico.ps1")
}

if (-not $SkipTests) {
    Write-Host "==> [2/5] 运行 SesameCore 单元测试..." -ForegroundColor Cyan
    & dotnet test (Join-Path $WinRoot "Sesame.sln") -c $Configuration --verbosity normal
    if ($LASTEXITCODE -ne 0) { throw "dotnet test failed" }
}

Write-Host "==> [3/5] 编译原生 C++ 锁屏解锁插件 (SesameCredProvider.dll, x64)..." -ForegroundColor Cyan
$msbuild = (Get-Command msbuild -ErrorAction SilentlyContinue).Source
if (-not $msbuild) {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vswhere) {
        $msbuild = & $vswhere -latest -requires Microsoft.Component.MSBuild -find "MSBuild\**\Bin\MSBuild.exe" | Select-Object -First 1
    }
}
if (-not $msbuild) {
    throw "未找到 MSBuild.exe，请安装 Visual Studio 2022（勾选“使用 C++ 的桌面开发”）或通过 GitHub Actions 云端构建。"
}
& $msbuild (Join-Path $WinRoot "src\SesameCredProvider\SesameCredProvider.vcxproj") "/p:Configuration=$Configuration" "/p:Platform=x64" "/m"
if ($LASTEXITCODE -ne 0) { throw "MSBuild SesameCredProvider failed" }

Write-Host "==> [4/5] 发布自包含单文件 SesameApp.exe 与 SesameService.exe (win-x64)..." -ForegroundColor Cyan
$pubApp = Join-Path $DistRoot "publish_app"
$pubSvc = Join-Path $DistRoot "publish_service"
if (Test-Path $DistRoot) { Remove-Item -Path $DistRoot -Recurse -Force }
New-Item -ItemType Directory -Path $StageDir -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $StageDir "ModeA_Components") -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $StageDir "scripts") -Force | Out-Null

& dotnet publish (Join-Path $WinRoot "src\SesameApp\SesameApp.csproj") `
    -c $Configuration -r win-x64 --self-contained true `
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:DebugType=None `
    -o $pubApp
if ($LASTEXITCODE -ne 0) { throw "dotnet publish SesameApp failed" }

& dotnet publish (Join-Path $WinRoot "src\SesameService\SesameService.csproj") `
    -c $Configuration -r win-x64 --self-contained true `
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:DebugType=None `
    -o $pubSvc
if ($LASTEXITCODE -ne 0) { throw "dotnet publish SesameService failed" }

Write-Host "==> [5/5] 组装 OpenSesame-Windows-x64.zip 成品发布包..." -ForegroundColor Cyan
Copy-Item (Join-Path $pubApp "SesameApp.exe") (Join-Path $StageDir "SesameApp.exe") -Force
Copy-Item (Join-Path $pubSvc "SesameService.exe") (Join-Path $StageDir "ModeA_Components\SesameService.exe") -Force
Copy-Item (Join-Path $WinRoot "src\SesameCredProvider\bin\x64\$Configuration\SesameCredProvider.dll") (Join-Path $StageDir "ModeA_Components\SesameCredProvider.dll") -Force
Copy-Item (Join-Path $PSScriptRoot "install_mode_a.ps1") (Join-Path $StageDir "scripts\install_mode_a.ps1") -Force
Copy-Item (Join-Path $PSScriptRoot "uninstall_mode_a.ps1") (Join-Path $StageDir "scripts\uninstall_mode_a.ps1") -Force
Copy-Item (Join-Path $PSScriptRoot "Install-ModeA-Admin.bat") (Join-Path $StageDir "Install-ModeA-Admin.bat") -Force
Copy-Item (Join-Path $PSScriptRoot "Uninstall-ModeA-Admin.bat") (Join-Path $StageDir "Uninstall-ModeA-Admin.bat") -Force
Copy-Item (Join-Path $WinRoot "README.md") (Join-Path $StageDir "README.md") -Force

Compress-Archive -Path "$StageDir\*" -DestinationPath $ZipPath -Force
$hash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash
Set-Content -Path (Join-Path $DistRoot "SHA256SUMS.txt") -Value "$hash  OpenSesame-Windows-x64.zip"

Write-Host ""
Write-Host "打包完成：$ZipPath" -ForegroundColor Green
Write-Host "SHA-256：$hash"
