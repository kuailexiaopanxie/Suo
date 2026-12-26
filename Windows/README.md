# 芝麻开门 · Windows 10/11 笔记本版

与 macOS 版「芝麻开门」保持 100% 通信协议兼容与原生轻量视觉风格，直接搭配 **Android 或 iPhone「芝麻」App** 使用，支持一台手机同时守护你的 **MacBook + Windows 笔记本**，彻底解耦云账号。

## 安装方式与两种模式

- **推荐方式：标准图形化安装向导（`OpenSesame-Setup-x64.exe`）**
  - 双击安装包后在向导中直接选择 **模式 A（全自动无感解锁）** 或 **模式 B（轻量守护）**，自动创建快捷方式与开机自启；
  - 卸载直接进入 Windows **「设置 → 应用 → 已安装的应用」** 点击卸载即可自动停服务、清插件与注册表，无需寻找脚本；
  - 应用内检测到新版本后可一键静默原地升级。
- **便携压缩包（`OpenSesame-Windows-x64.zip`）**
  - 免安装解压即用，适合无管理员权限的电脑直接双击 `SesameApp.exe` 运行模式 B。

| 模式 | 需要管理员权限？ | 能力说明 | 启用方式 |
| :--- | :--- | :--- | :--- |
| **模式 A · 全自动无感解锁** | 安装时需 UAC 一次 | 包含模式 B 全部能力 + **Session 0 后台守护服务** + **原生 C++ `ICredentialProviderV2` 锁屏插件**，走近后像 macOS 一样全自动通过 Winlogon 解锁进桌面（非模拟键盘） | 在 **`OpenSesame-Setup-x64.exe`** 向导中选择「模式 A」（或解压包中运行 `Install-ModeA-Admin.bat`） |
| **模式 B · 轻量守护模式** | 便携版无需管理员 | 离开自动锁屏并熄屏；靠近自动点亮屏幕（可直接触发 Windows Hello 人脸/指纹或输入 PIN）；支持笔记本合盖防发热、会议/全屏保护 | 在安装向导中选择「模式 B」，或直接双击便携包中的 **`SesameApp.exe`** |

---

## 获取成品安装包（GitHub Actions 云端自动构建）

本仓库已配置 [.github/workflows/build-windows.yml](../.github/workflows/build-windows.yml)，无需在本地安装 Visual Studio：

1. 将本仓库推送到你的 GitHub 仓库（`main` / `master` 分支）；
2. 打开 GitHub 仓库页面的 **Actions → Build Windows OpenSesame (Mode A & Mode B)**（也可手动点击 **Run workflow** 随时触发）；
3. 构建完成（约 2–3 分钟）后，在页面底部 **Artifacts** 下载 **`OpenSesame-Windows-x64`** 压缩包并解压即可；
4. 若推送 `v*` 标签（例如 `git tag v1.0.0 && git push --tags`），云端还会自动创建 GitHub Release 并挂载 `OpenSesame-Windows-x64.zip` 与 `SHA256SUMS.txt`。

---

## 使用步骤

### 1. 更新 iPhone「芝麻」App（支持 Mac + Windows 多电脑同时守护）
- 在 Mac 上用 Xcode 打开 `iOSCompanion/SuoCompanion.xcodeproj`，按 `⌘R` 覆盖安装到 iPhone（已配对的 Mac 密钥会自动无损迁移保留）。

### 2. 配对认主
1. 在 Windows 笔记本上运行 **`SesameApp.exe`**（或先运行 **`Install-ModeA-Admin.bat`** 安装模式 A 服务）；
2. 在托盘点击「拱门」图标 → **「扫码配对与设置」→「生成配对二维码」**；
3. 打开 iPhone 上的 **「芝麻」**，点击右上角 **「添加电脑」** 扫描二维码，约 2 秒完成 32 字节本地加密绑定。

### 3. 如需开启模式 A 全自动解锁
1. 确保已通过 `Install-ModeA-Admin.bat` 完成服务与插件安装；
2. 打开「芝麻开门」设置 → **「安全防护与自检」** → 切换为 **「模式 A 全自动」**；
3. 输入你的 Windows 登录用户名与密码（本地账户直接填用户名；微软账户可填账户名或 `MicrosoftAccount\邮箱`）并点击 **「保存」**（经 Windows DPAPI 加密仅存本机，永不离开电脑、永不发往 iPhone）；
4. 点击 **「一键自检开关门」** 验证锁屏与全自动解锁是否畅通。

---

## 笔记本专属优化与安全机制

- **合盖防放包发热**：监听 `GUID_LIDSWITCH_STATE_CHANGE`；未接外接显示器合盖时立即释放 `PowerRequestSystemRequired` 电源锁，让笔记本正常进入休眠；插电接外屏合盖桌面模式则照常工作。
- **电池分级守候**：外接电源时锁屏常驻浅休眠守候；使用电池时默认仅守候 20 分钟（可在设置调整为 0/10/20/30/60 分钟）。
- **会议 / 全屏播放保护**：通过 `SHQueryUserNotificationState` 检测全屏视频、PPT 演示或全屏游戏，期间自动暂缓关门。
- **手动锁屏保护**：默认开启「仅对自动离开关门会话自动开门」，主动按 `Win + L` 锁屏后即使不离开也不会被误解锁。
- **连续失败自毁保护**：若修改 Windows 密码忘记更新导致连续 2 次解锁失败，自动清空本机 DPAPI 中保存的登录密码并熔断，防止触发账户锁定。
- **低功耗架构**：托盘弹窗与设置窗口关闭时自动门控 WPF 界面渲染，后台空闲 CPU 占用极低。

## 前置硬件要求

- Windows 10（2004 / Build 19041+）或 Windows 11 **64 位（x64）**；
- 内置或外接蓝牙 4.0+ 适配器需支持 **BLE 外设角色（Peripheral Role）**（近年 Intel AX200/AX201/AX210/AX211、Qualcomm、MediaTek 笔记本无线网卡均默认支持；若不支持，程序会在状态栏和「技术诊断信息」中明确提示）。

## 本地自行编译（可选）

如果希望在 Windows 本机直接编译打包，只需安装 **.NET 8 SDK** 与 **Visual Studio 2022（勾选“使用 C++ 的桌面开发”）**，然后执行：

```powershell
powershell -ExecutionPolicy Bypass -File Windows\scripts\build_windows.ps1
```

成品将输出至 `Windows\dist\OpenSesame-Windows-x64.zip`。
