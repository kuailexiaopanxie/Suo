# 芝麻开门（OpenSesame / Suo）

[![Release](https://img.shields.io/github/v/release/kuailexiaopanxie/Suo?label=Release)](https://github.com/kuailexiaopanxie/Suo/releases/latest)
[![Build](https://github.com/kuailexiaopanxie/Suo/actions/workflows/build-and-release.yml/badge.svg)](https://github.com/kuailexiaopanxie/Suo/actions/workflows/build-and-release.yml)

跨平台纯本地加密近场自动锁屏 / 解锁工具，支持 **macOS 14+（Apple Silicon）**、**Windows 10/11 笔记本（x64）** 与 **Android 10+ / iOS 17+** 手机伴侣端。

电脑端以**拱门**为徽标（`芝麻开门`），手机伴侣端以**黑芝麻**为徽标（`芝麻`）：**人走自动关门锁屏，回来自动芝麻开门**。彻底解耦 iCloud 与一切云账号，支持一台手机同时守护多台 MacBook 与 Windows 笔记本。

---

## 立即下载

前往 **[GitHub Releases 最新版本](https://github.com/kuailexiaopanxie/Suo/releases/latest)** 直接下载成品安装包：

| 平台 | 下载文件 | 说明 |
| :--- | :--- | :--- |
| **macOS 14+（Apple Silicon M 芯片）** | `OpenSesame-macOS-arm64.dmg` / `.zip` | 原生极简菜单栏应用，内置 SHA-256 一键自动更新 |
| **Windows 10/11 笔记本（x64）** | `OpenSesame-Windows-x64.zip` | 一包同时内置 **模式 B（免管理员便携版）** 与 **模式 A（全自动无感解锁服务+锁屏插件）** |
| **Android 10+ 伴侣端「芝麻」** | `OpenSesame-Android.apk` | 直接安装，免谷歌服务框架，支持离线扫码、后台防杀保活与一键更新 |
| **iPhone 伴侣端「芝麻」（iOS 17+）** | 源码目录 `iOSCompanion/` | 使用 Xcode 连接 iPhone 按 `⌘R` 安装 |

---

## 核心特性

- **纯双端加密通信 · 彻底解耦云账号**
  - 电脑端作为标准 BLE GATT Server（`53554F4B-0001~0004`），首次通过 **180 秒限时光学二维码**交换 **32 字节共享密钥**（仅存双方本机钥匙串 / Windows DPAPI / Android Keystore，绝不经过明文蓝牙与任何云端）；
  - **动态调频真实射频心跳**：日常在工位每 `2.2 秒` 一次加密心跳（极低功耗）；检测到信号衰减、离开倒计时、标定或锁屏守候时自动提频至 **`0.75 秒`**，每次由手机实时 `readRSSI()` 并附带 **HMAC-SHA256 防重放签名**，消除延迟并免疫 15 分钟蓝牙 MAC 轮换；
  - **多电脑并发守护**：一台 Android 或 iPhone「芝麻」可同时绑定并守护 MacBook + Windows 笔记本，支持**指纹 / 面容一键开门**与**远程一键锁屏**。
- **三档距离预设 + 两步实景标定**
  - 内置 **近 · 1m / 中 · 3m（推荐）/ 远 · 5m** 三档预设（含 `8~10 dB` 返回回差防临界抖动）与两步实景直采标定；
  - 3 点时间窗中值 + 自适应 1D 卡尔曼滤波，抗单点丢包毛刺，真实走开瞬间跟手。
- **笔记本专属安全与电源防护**
  - **并行 HID 键鼠防误锁**：正在打字或操作鼠标期间绝不误锁，停手后无串联叠加延迟；
  - **视频会议 / 全屏播放保护**：自动识别会议、演示或全屏视频播放期间暂缓关门；
  - **合盖防放包发热 & 电池限时守候**：未接外屏合盖立即释放电源锁正常休眠；电池供电下默认限时浅休眠守候 20 分钟；
  - **手动锁屏保护 + 连续失败熔断**：主动手动锁屏后不会误解锁；连续 2 次自动解锁失败自动清空本机安全存储中的登录密码，防止锁死账户。
- **应用内一键检查更新（SHA-256 校验）**
  - macOS、Windows（模式 B 零 UAC 原地替换 / 模式 A 一键 UAC 免重启热替换 DLL）、Android 均已接入同一份 GitHub Releases `update-manifest.json`，校验 HTTPS 来源与 SHA-256 后一键升级。

---

## 快速上手

### 1. macOS 端（Apple Silicon）
1. 下载 **`OpenSesame-macOS-arm64.dmg`**，将 `Suo.app` 拖入「应用程序」；
2. 本开源项目采用免费本地签名，若首次打开提示「无法验证开发者」或「已损坏」，在终端执行一次：
   ```bash
   xattr -cr /Applications/Suo.app
   ```
3. 打开后进入 **「安全防护与自检」**：
   - 按需开启「全自动解锁」并授予辅助功能权限、保存开机密码（开机密码严格由 macOS 系统登录钥匙串保护，永不发往手机；32 字节蓝牙配对密钥存于本机硬件绑定 AES-256-GCM 加密库，日常退出重启与更新均不弹蓝牙密钥确认框）；
   - 若升级新版本后开启了「全自动解锁」，升级完顺手点一次「自检开关门」对新版点一次钥匙串「始终允许」即可。
4. 在 **「设备认主」** 点击 **「生成配对二维码」**，用手机「芝麻」扫码即可完成认主。

### 2. Windows 10/11 笔记本端（x64）
下载并解压 **`OpenSesame-Windows-x64.zip`**，两种模式按需任选、随时切换：
- **模式 B（免管理员开箱即用）**：直接双击 **`SesameApp.exe`**，离开自动锁屏并熄屏，走近自动点亮屏幕（可直接配合 Windows Hello 人脸/指纹或 PIN）。
- **模式 A（全自动无感解锁）**：双击 **`Install-ModeA-Admin.bat`**（确认管理员授权）一键安装 Session 0 后台服务与原生 C++ `ICredentialProviderV2` 锁屏插件；在设置「安全防护与自检」切到「模式 A 全自动」并保存本机 Windows 登录密码（经 DPAPI 加密仅存本机）即可走近全自动进桌面。卸载只需双击 **`Uninstall-ModeA-Admin.bat`**。
- 详细说明与硬件要求见 [Windows/README.md](Windows/README.md)。

### 3. Android 10+ 伴侣端「芝麻」
1. 在安卓手机下载 **`OpenSesame-Android.apk`** 并安装；
2. 打开后授予蓝牙权限（Android 12+ 声明了 `neverForLocation`，无需位置权限），点击 **「扫码认主电脑」** 扫描 Mac 或 Windows 端二维码即可；
3. 国产机型（小米 / 华为 / OPPO / vivo 等）强烈建议在 App 内点击 **「后台防杀保活 → 去开启」**（忽略电池优化），确保锁屏揣兜不断连；
4. 顶部随时可点 **「+ 添加电脑」** 同时守护多台 Mac 与 Windows 设备。

### 4. iPhone 伴侣端「芝麻」（iOS 17+）
1. 在安装有 **Xcode 15/16+** 的 Mac 上打开 `iOSCompanion/SuoCompanion.xcodeproj`；
2. 在 `Signing & Capabilities` 选择你的个人 Apple ID（Personal Team），按需修改 Bundle Identifier；
3. 数据线连接 iPhone，选择真机目标按 `⌘R` 安装，打开扫码认主即可（已有电脑时点右上角「添加电脑」可同时守护多台电脑）。

---

## 目录结构

```text
.
├── Sources/
│   ├── SuoCore/              # macOS/iOS 共享协议、HMAC 验签、滤波、状态机与更新模型
│   └── SuoApp/               # macOS 原生菜单栏应用、硬件加密蓝牙密钥库与自动更新器
├── Tests/SuoCoreTests/       # Swift 单元测试
├── iOSCompanion/             # iPhone 伴侣端「芝麻」（多电脑并发 BLE + Face ID）
├── AndroidCompanion/         # Android 10+ 伴侣端「芝麻」（Kotlin + Compose + CameraX/ZXing）
├── Windows/
│   ├── src/SesameCore/       # Windows 核心协议、滤波、状态机与更新模型 (.NET 8)
│   ├── src/SesameEngine/     # WinRT GATT Server、笔记本电源/合盖监控、DPAPI 与命名管道
│   ├── src/SesameService/    # 模式 A Session 0 Windows 后台守护服务
│   ├── src/SesameCredProvider/ # 模式 A 原生 C++ ICredentialProviderV2 锁屏解锁插件
│   ├── src/SesameApp/        # Windows 原生轻量 WPF 托盘与设置界面（支持模式 A/B 自动切换）
│   ├── tests/SesameCore.Tests/ # xUnit 单元测试
│   └── scripts/              # 模式 A 一键安装/卸载脚本与本地构建脚本
├── scripts/                  # macOS 本地测试、图标合成与打包脚本
└── .github/workflows/        # 三端（macOS + Windows + Android）并行构建与自动发版 CI
```

---

## 本地构建与云端自动发版

### macOS 本地开发与测试
```bash
# 运行全部 Swift 单元测试
./scripts/run_tests.sh

# 编译、合成图标并签名打包 dist/Suo.app（加 universal 可编译双架构）
./scripts/build_app.sh release

# 重启本地菜单栏应用
killall Suo 2>/dev/null; open dist/Suo.app
```

### Windows 本地构建（需 .NET 8 SDK + VS 2022 C++ 工具集）
```powershell
powershell -ExecutionPolicy Bypass -File Windows\scripts\build_windows.ps1
```

### 一键发布三端新版本（GitHub Actions）
[.github/workflows/build-and-release.yml](.github/workflows/build-and-release.yml) 会在推送 `v*` 标签时自动并行构建 macOS、Windows 与 Android 三端成品，注入版本号并生成 `SHA256SUMS.txt` 与 `update-manifest.json` 挂载到 GitHub Release：

```bash
git tag -a v1.0.5 -m "这里填写展示在应用内更新弹窗中的更新说明"
git push origin v1.0.5
```

> **Android 正式签名可选配置**：如需让安卓端在每次云端发版后都能直接在应用内原地覆盖升级（避免临时签名变化冲突），可在仓库 **Settings → Secrets and variables → Actions** 中添加 `ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD`，CI 会自动启用固定密钥签名。
