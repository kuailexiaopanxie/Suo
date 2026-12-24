# 芝麻开门（Suo）—— MacBook & Windows 笔记本近场自动锁屏与「芝麻」加密解锁

面向 **macOS 14+ MacBook**、**Windows 10/11 笔记本** 与 **iOS 17+ iPhone** 设计的纯双端加密近场锁屏 / 解锁工具。电脑端以**拱门**为徽标（`芝麻开门`），iPhone 伴侣端以**黑芝麻**为徽标（`芝麻`），支持一台 iPhone 同时守护多台电脑（Mac + Windows），仅此芝麻可开此门。

## 核心架构（纯双端加密 · 彻底解耦 iCloud）

- **双端加密 Challenge-Response（Mac GATT Server + iPhone「芝麻」GATT Client）**：
  - 首次通过 180 秒限时光学二维码交换 **32 字节共享密钥**（仅存双方本机 Keychain，绝不经过未加密蓝牙传输，彻底解耦 iCloud 且免疫 15 分钟 MAC 地址轮换）；
  - **动态调频真实射频心跳**：正常在工位每 `2.2 秒` 一次加密心跳（极低功耗）；一旦检测到信号衰减、离开倒计时、标定或锁屏守候状态，自动提频至 **`0.75 秒`** 一次真实往返，每次由 iPhone 对刚到达的射频包调用 `readRSSI()` 并附带 **HMAC-SHA256 防重放签名**，彻底消除空连硬件旧值缓存导致的延迟；
  - **面容 ID · 芝麻开门 & 远程关门锁屏**：Mac 登录密码永远仅存在 Mac 本机钥匙串中，绝不发往 iPhone。
- **三档距离预设 + 两步实景直采标定**：
  - 提供 **近 · 1m / 中 · 3m（推荐）/ 远 · 5m** 三档预设（基于工位基准相对 dB 衰减，内置 `8~10 dB` 返回回差），以及两步实景直采标定，彻底告别公式估算米数的漂移误差。
- **并行 HID 检测 & 完整安全防护**：
  - 离开倒计时与键鼠空闲检测**并行执行**，告别串联叠加延迟；
  - **视频会议 / 全屏播放保护**：通过 `IOPMCopyAssertionsByProcess` 自动检测 Zoom、腾讯会议、全屏视频等阻止息屏应用，会议期间绝不误锁；
  - **蓝牙 `UNKNOWN` 保护**：区分蓝牙关闭/异常与真实离开；
  - **仅对“自动离开锁屏”允许自动解锁** + **连续 2 次解锁失败自动清除本机钥匙串密码**。

## 构建与安装

### 1. Mac 端「芝麻开门」（`dist/Suo.app`）
```bash
# 运行跨平台加密协议、滤波与状态机全量单元测试
./scripts/run_tests.sh

# 编译、合成双端品牌图标并签名打包 dist/Suo.app
./scripts/build_app.sh release

# 重启 Mac 端菜单栏应用
killall Suo 2>/dev/null; open dist/Suo.app
```

### 2. iPhone 伴侣端「芝麻」（`iOSCompanion/` · 支持 Mac + Windows 多电脑同时守护）
1. 在安装有 **Xcode 15/16+** 的 Mac 上直接双击打开 `iOSCompanion/SuoCompanion.xcodeproj`；
2. 在 `Signing & Capabilities` 中选择你的个人 Apple ID（Personal Team），修改 Bundle Identifier（如 `com.yourname.suo.companion`）；
3. 用数据线连接 iPhone，选择真机目标后按 `⌘R` 安装到手机；
4. 在 Mac 或 Windows 端「芝麻开门」点击 **「扫码配对与设置」→「生成配对二维码」**，用手机上的 **「芝麻」** 扫码即可完成双向 32 字节加密绑定（已有电脑时点右上角「添加电脑」即可同时守护多台设备）。

### 3. Windows 10/11 笔记本端「芝麻开门」（`Windows/` · 模式 A 全自动 + 模式 B 免管理员）
- **云端自动打包（推荐）**：推送代码到 GitHub 后，打开 **Actions → Build Windows OpenSesame (Mode A & Mode B)** 直接下载成品 **`OpenSesame-Windows-x64.zip`**（推 `v*` 标签还会自动生成 GitHub Release）。
- **模式 B（免管理员开箱即用）**：解压后直接双击 `SesameApp.exe`（自动锁屏、熄屏、靠近点亮屏幕配合 Windows Hello / PIN）。
- **模式 A（全自动无感解锁）**：解压后双击 `Install-ModeA-Admin.bat` 一键部署 Session 0 后台服务与原生 C++ `ICredentialProviderV2` 锁屏插件（卸载运行 `Uninstall-ModeA-Admin.bat`）。
- 完整说明与本地编译步骤详见 [Windows/README.md](Windows/README.md)。

### 4. Android 10+ 伴侣端「芝麻」（`AndroidCompanion/` · 直接下载 `.apk` 安装）
- 直接在 GitHub Releases 页面下载 **`OpenSesame-Android.apk`** 点击安装（零谷歌框架依赖，内置离线扫码、Android Keystore AES-256-GCM 密钥存储、前台守护服务与应用内检查更新）；
- 支持一台安卓手机同时扫码认主多台 MacBook 与 Windows 笔记本，建议安装后在 App 内开启 **「后台防杀保活」**。
- 如需后续应用内覆盖更新 `.apk` 始终沿用同一正式签名，可在仓库 **Settings → Secrets → Actions** 配置 `ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD`。
