# Suo（锁）—— Mac 近场无感自动锁屏与靠近解锁小工具设计方案

## 1. 产品定位与核心痛点

### 1.1 为什么需要这款工具？
Apple 原生生态目前仅提供 **“使用 Apple Watch 解锁应用和 Mac”**，但在实际办公与日常使用中存在三大明显空白：
1. **原生不支持“离开自动锁屏”**：用户起身去接水、开会忘记按 `⌃⌘Q`，Mac 往往要等待数分钟屏保超时才会上锁，存在严重的屏幕隐私与安全敞口。
2. **原生不支持“仅携带 iPhone 自动解锁”**：大量没有佩戴 Apple Watch（或手表正在充电）的 iPhone + Mac 用户无法享受无感解锁。
3. **原生需要手动按键唤醒**：即使佩戴了 Apple Watch，回到工位仍需先敲击键盘或触控板唤醒屏幕；理想体验应为**“人走即锁，人到即亮屏解锁”**。

### 1.2 产品形态
* **形态**：轻量级 macOS 菜单栏常驻工具（Menu Bar Extra App，`LSUIElement = true`，不占用 Dock 栏）。
* **交互原则**：首次 1 分钟校准后零感知运行；菜单栏图标实时反映锁状态与信号距离，下拉面板提供可视化距离雷达条与快捷暂停开关。

> [!NOTE]
> **硬件物理层选型说明（为什么不用 UWB 超宽带？）**
> 虽然 iPhone 11+ 与 Apple Watch Series 6+ 均内置了 U1/U2 超宽带芯片，但**目前所有 Mac 产品线均未搭载 UWB 芯片**，macOS 亦不支持 `NearbyInteraction` 精确测距框架。因此，**BLE（低功耗蓝牙）RSSI 信号强度测距 + 多源状态融合**是 Apple 生态下唯一且最成熟的物理层方案。

---

## 2. 核心架构选型：双模式演进设计

针对开发成本、用户体验与安全等级的权衡，推荐采用 **“单端免装模式（MVP） + 伴侣高安全模式（进阶）”** 双引擎架构：

| 维度 | 模式 A-1：贴近感应纯 BLE 配对（免 iCloud · 0% 手机耗电 · 默认推荐） | 模式 A-2：经典蓝牙配对（Android 兼容） | 模式 B：iOS/watchOS 伴侣协同 |
| :--- | :--- | :--- | :--- |
| **iCloud 账号耦合** | **彻底解耦**（不同 Apple ID / 未登录 iCloud 公司 MacBook 均可用） | 彻底解耦（仅限支持系统面板经典蓝牙配对的 Android 手机） | 不依赖 iCloud |
| **手机端安装与扫码** | **免装 App · 免扫码**（点亮 iPhone 贴近触控板旁 5~8cm 自动弹窗配对） | 免装 App（系统蓝牙面板配对） | 需安装轻量伴侣 App |
| **设备识别与配对原理** | Mac 主动发起临时 BLE 连接访问原厂 iPhone 内置加密 **ANCS/AMS 服务**，触发系统级 **BLE SMP 绑定交换 IRK**；拿完 IRK **立即断连**，后续纯被动扫描永久识别旋转地址 | `IOBluetooth` 读取已配对 Android 手机固定物理地址（`BD_ADDR`） | 伴侣 App 后台广播自定义 Service UUID |
| **功耗控制表现** | **iPhone 0% 额外耗电**（零长连接，纯搭便车系统原生广播）；MacBook CPU < 0.1% | 周期短基带连接，功耗中等 | 低功耗（后台广播 + 瞬时 GATT） |

```mermaid
flowchart LR
    subgraph AppleDevices["随身信标设备 (iPhone / Apple Watch)"]
        BLEAdv["BLE 广播层 (Continuity / 自定义 UUID)"]
        SE["Secure Enclave 签名 & CoreMotion 步态 (模式 B 可选)"]
    end

    subgraph MacApp["Suo (macOS Menu Bar App)"]
        Scanner["CoreBluetooth 扫描引擎"]
        Filter["中值 + 1D 卡尔曼滤波器"]
        HID["HID 键鼠活跃度检测器"]
        FSM["双阈值回差状态机 (FSM)"]
        Power["IOKit 电源与浅休眠管理器"]
        Executor["锁屏 / 唤醒 / 解锁执行器"]
        KC["macOS Keychain (仅本机加密凭证)"]
    end

    BLEAdv -->|"RSSI 采样流"| Scanner
    SE -.->|"GATT 挑战应答 (模式 B)"| Scanner
    Scanner --> Filter
    Filter --> FSM
    HID -->|"操作中抑制误锁"| FSM
    FSM --> Power
    FSM --> Executor
    KC -->|"安全读取"| Executor
```

---

## 3. 测距算法与防误触状态机设计

2.4GHz 蓝牙信号极易受人体遮挡（如手机放后口袋）、金属支架反射（多径效应）干扰，瞬时 RSSI 抖动可达 ±12 dBm。**严禁使用单次 RSSI 阈值直接触发动作**，需构建以下四层防抖体系：

### 3.1 第一层：中值剔除 + 一维卡尔曼滤波（1D Kalman Filter）
1. **滑动中值滤波（窗口 $W=5$）**：先剔除单次突发多径反射尖峰或丢包毛刺。
2. **一维卡尔曼滤波**：由于人在工位前基本处于准静态或低速移动，状态转移方程为 $\hat{x}_k^- = \hat{x}_{k-1}$，过程噪声协方差取 $Q \approx 0.05$，观测噪声协方差取 $R \approx 4.0$，在平滑抖动的同时保留走近工位时的快速上升沿响应。
3. **直观距离映射（仅供 UI 展示）**：基于对数路径损耗模型校准 1 米基准值 $R_{1\text{m}}$（默认 `-58 dBm`，环境衰减因子 $n \approx 2.2$）：

$$d = 10^{\frac{R_{1\text{m}} - \hat{R}_t}{10 \cdot n}}$$

### 3.2 第二层：非对称双阈值回差（Schmitt Trigger / Hysteresis）
为彻底消除临界距离“锁屏-解锁”反复乒乓震荡，解锁线与锁屏线必须拉开至少 `12 ~ 15 dBm` 的回差死区，并采用**“快解锁、稳锁屏”**的非对称时间窗：
* **靠近解锁条件（Fast Unlock）**：滤波后 $\hat{R}_t \ge T_{\text{unlock}}$（默认 `-62 dBm`，约 1.0~1.5m），连续维持 **1.2 秒** 即刻触发。
* **离开锁屏条件（Safe Lock）**：滤波后 $\hat{R}_t \le T_{\text{lock}}$（默认 `-78 dBm`，约 3.0~4.0m）持续 **6 秒**，**或**连续 **8 秒** 未收到任何广播包（Signal Lost）。
* **回差死区（`-78 dBm < R < -62 dBm`）**：保持当前状态不变。

### 3.3 第三层：Mac 本地键鼠活跃度融合抑制（核心防误锁机制）
* **场景痛点**：用户正坐在电脑前打字，手机被金属保温杯或手臂挡住导致 RSSI 跌破 `-80 dBm`。
* **工程对策**：通过 `CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)` 实时读取全局 HID 空闲秒数：
  * 只要 `hidIdleSeconds < 5.0`（用户近期有键鼠或触控板输入），**强制一票否决自动锁屏**！
  * 状态机进入 `Debounce_Leaving` 观察态，若开启提示可在菜单栏图标做轻微呼吸动画（用户动一下鼠标即重置倒计时）。

### 3.4 第四层：五态有限状态机（含手动锁屏冷却保护）

```mermaid
flowchart TD
    UN["Unlocked_Near (已解锁·在场)"]
    DL["Debounce_Leaving (疑似离开·倒计时防抖)"]
    LA["Locked_Away (已锁屏·远离)"]
    CD["Manual_Cooldown (手动锁屏冷却态)"]
    PA["Paused (安全 Wi-Fi / 手动暂停)"]

    UN -->|"RSSI <= T_lock 或丢包"| DL
    DL -->|"RSSI 回升 或 检测到键鼠输入"| UN
    DL -->|"持续超时 且 HID 空闲 >= 5s"| LA
    LA -->|"RSSI >= T_unlock 持续 1.2s"| UN
    UN -->|"用户手动按 Ctrl+Cmd+Q 锁屏"| CD
    CD -->|"检测到用户真正远离后再归来"| LA
    CD -->|"用户手动用 Touch ID 解锁"| UN
    UN -.->|"命中白名单 Wi-Fi / 手动挂起"| PA
    PA -.->|"恢复监控"| UN
```

> [!IMPORTANT]
> **`Manual_Cooldown`（手动锁屏保护）不可或缺**：如果用户在座位上主动按下 `⌃⌘Q` 锁屏（例如旁边有同事过来讨论不想展示屏幕），而人并未离开，系统监听到 `com.apple.screenIsLocked` 时发现 RSSI 仍处于近场，必须进入 `Manual_Cooldown` 状态，**禁止立刻又帮用户自动解锁**，直到检测到用户“先离开一次再回来”或主动解锁为止。

---

## 4. macOS 系统底层实现机制

### 4.1 锁屏、状态监听与唤醒 API

| 功能模块 | 技术实现方案 | 说明与注意事项 |
| :--- | :--- | :--- |
| **立即锁屏** | 动态加载 `/System/Library/PrivateFrameworks/login.framework` 调用 `SACLockScreenImmediate()` | 毫秒级进入原生锁屏，无视系统屏保延迟设置；降级备选为发送 `⌃⌘Q` `CGEvent` |
| **锁屏状态同步** | 监听 `DistributedNotificationCenter` 的 `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked` + `CGSessionCopyCurrentDictionary()` | 双重校验确保内部状态机与 macOS 真实会话锁状态 100% 一致 |
| **靠近点亮屏幕** | `IOKit` `IOPMAssertionDeclareUserActivity("Suo Wake", kIOPMUserActiveLocal, &id)` | 模拟本地用户活跃信号，优雅点亮处于 Display Sleep 的内置/外接显示器 |

### 4.2 自动解锁的双引擎方案（兼顾极致无感与零密码托管）

macOS 出于安全架构限制，未开放第三方直接解除 `loginwindow` 的公开认证 API。本方案设计**两种可选解锁引擎**供用户按安全偏好切换：

#### 引擎 1：零密码托管·原生 Apple Watch 接力模式（最高安全性，免辅助功能权限）
* **适用人群**：已佩戴 Apple Watch 且开启了 macOS 原生“使用 Apple Watch 解锁”的用户。
* **工作流**：
  1. 用户离开时，Suo 负责补齐原生缺失的 **`SACLockScreenImmediate()` 自动锁屏**。
  2. 用户走近时，Suo 仅调用 **`IOPMAssertionDeclareUserActivity` 自动唤醒点亮屏幕**。
  3. 屏幕点亮瞬间，**macOS 系统原生 Auto Unlock 自动触发**，通过 Apple 安全隔区无线握手在 1 秒内完成解锁！
* **优势**：**Suo 完全不需要存储用户开机密码，也不需要申请辅助功能（Accessibility）权限**，实现完美闭环。

#### 引擎 2：Keychain + HID 安全事件注入模式（支持 iPhone / 任意 Apple 设备全自动解锁）
* **适用人群**：仅携带 iPhone 或未佩戴 Apple Watch 的用户。
* **工作流**：
  1. 密码仅在首次配置时写入 macOS 本机 Keychain（设置属性 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`，禁止同步 iCloud，绑定应用签名）。
  2. 走近触发解锁时，先调用 `IOPMAssertionDeclareUserActivity` 唤醒显示器，等待锁屏输入框就绪（约 200~400ms）。
  3. **竞态安全校验**：调用 `CGSessionCopyCurrentDictionary()` 确认 `CGSSessionScreenIsLocked == true`。
  4. 通过 `CoreGraphics` `CGEvent(keyboardEventSource:virtualKey:keyDown:)` 向登录会话注入密码按键序列与 `Return` 键（注入期间每步检查锁屏状态，一旦屏幕已解锁立即中止，杜绝密码误输入到前台应用）。
* **所需权限**：蓝牙权限（`NSBluetoothAlwaysUsageDescription`）+ 辅助功能权限（`AXIsProcessTrusted()`）。

```mermaid
sequenceDiagram
    participant Phone as iPhone / Watch
    participant Suo as Suo 守护进程
    participant IOKit as IOKit / CGSession
    participant Login as macOS loginwindow

    Phone->>Suo: BLE 广播 RSSI >= -62 dBm (持续 1.2s)
    Suo->>IOKit: 查询 CGSSessionScreenIsLocked
    IOKit-->>Suo: true (确认处于锁屏态)
    Suo->>IOKit: IOPMAssertionDeclareUserActivity (唤醒屏幕)
    alt 引擎 1：原生 Apple Watch 接力模式
        IOKit->>Login: 屏幕点亮触发系统原生 Watch 握手解锁
    else 引擎 2：iPhone 全自动解锁模式
        Suo->>Suo: 从本机 Keychain 读取凭证 (内存用完即焚)
        Suo->>IOKit: 二次校验 CGSSessionScreenIsLocked == true
        Suo->>Login: CGEvent 注入登录按键 + Return
        Login-->>Suo: 发出 com.apple.screenIsUnlocked 通知
    end
```

---

## 5. 笔记本休眠（Sleep）与功耗平衡策略

这是 Mac 近场工具最容易踩坑的工程细节：**当 MacBook 进入深度系统休眠（System Sleep）或合盖（Clamshell Closed）时，用户态 `CoreBluetooth` 扫描会被内核挂起。** 若盲目阻止系统休眠，会导致笔记本放进背包后发热耗电；若完全不管，则离开 5 分钟回来屏幕黑死无法自动感应。

**推荐采用“分段式智能守候电源策略”：**
1. **外接电源（AC Power）或台式 Mac（Mac mini / Studio / iMac）**：
   * 锁屏后仅让**显示器休眠（Display Sleep）**，创建 `kIOPMAssertPreventUserIdleSystemSleep` 保持系统低功耗后台运行，`CoreBluetooth` 全天候毫秒级响应靠近唤醒。
2. **MacBook 电池供电模式（Battery Power）**：
   * **短暂离席守候期（默认锁屏后前 20 分钟，可配置）**：维持 `PreventUserIdleSystemSleep`（仅黑屏不深睡，Apple Silicon 待机功耗极低，20 分钟耗电 < 0.5%），满足接咖啡、去洗手间回来**免按键秒亮屏解锁**。
   * **长时离席深睡期（超过 20 分钟或检测到合盖 `AppleClamshellState == true`）**：立即释放所有电源断言，让 MacBook 进入原生超低功耗深度休眠；用户回来开盖或按任意键唤醒系统的瞬间（< 1s），`CoreBluetooth` 恢复扫描并自动完成密码填充解锁。

---

## 6. 安全威胁模型与防护措施

| 潜在风险 | 防护设计 |
| :--- | :--- |
| **密码存储泄露** | 使用 `ThisDeviceOnly` 本机钥匙串项，不写任何配置文件或日志；内存中使用 `Data` 读取后立即清零字节；支持“零密码托管”的 Watch 接力模式。 |
| **前台窗口误输入密码** | 每次发送键盘事件前及发送中严格校验 `CGSessionCopyCurrentDictionary()` 的锁屏标志位；若用户在解锁瞬间同时按了 Touch ID 导致提前进入桌面，立即截断后续按键。 |
| **改密码后无限重试锁死账号** | 记录连续自动解锁尝试次数：若注入后 3 秒内未收到 `screenIsUnlocked` 通知，最多重试 1 次；连续 2 次失败立即熔断自动解锁，待用户手动登录后弹窗提示更新钥匙串密码。 |
| **隔墙/隔壁工位意外解锁** | 首次启动提供**两步实景校准向导**（采集“坐姿距离”与“门外/3米距离”实测 RSSI 自动计算阈值）；模式 B 可进一步要求“仅当 iPhone 近期解锁过且未处于静止桌面充电外的异常态”才响应。 |
| **多设备冲突** | 支持同时绑定 iPhone + Apple Watch（**或逻辑**）：任一设备在近场即保持不锁屏（防止忘带手机但戴着手表被误锁），任一设备靠近即可触发解锁。 |

---

## 7. 分发渠道与系统权限说明

> [!WARNING]
> **关于 Mac App Store 沙盒限制的重要说明**
> Apple 的 Mac App Store 强制要求启用 **App Sandbox（应用沙盒）**，而沙盒严格禁止第三方应用调用 `SACLockScreenImmediate` 私有锁屏接口以及通过 `CGEvent` 向 `loginwindow` 注入辅助功能按键。因此，具备完整无感锁屏与自动解锁能力的版本**无法上架 Mac App Store**（仅“提醒版/伴侣端”可上架 iOS App Store）。

* **标准分发路径**：采用与 Raycast、AlDente、Rectangle 相同的 **Apple Developer ID 独立签名 + Apple Notarization（官方公证）** 方式，打包为 `.dmg` / Homebrew Cask 分发，并集成 `Sparkle 2` 实现安全自动更新。
* **首次引导权限清单（Onboarding）**：
  1. **蓝牙权限**：扫描并测量绑定 Apple 设备的 RSSI。
  2. **辅助功能权限（Accessibility）**：仅在启用“引擎 2（iPhone 自动输入解锁）”时按需引导授权。
  3. **开机自启动**：通过 macOS 13+ 原生 `SMAppService.mainApp.register()` 注册登录项，无需额外 Helper 脚本。

---

## 8. 技术栈与分阶段研发路线图

### 8.1 推荐技术栈
* **语言与 UI**：Swift 6 + SwiftUI (`MenuBarExtra` 现代菜单栏窗口 + `Charts` 绘制实时 RSSI 波动曲线)
* **核心系统框架**：`CoreBluetooth`、`IOKit.pwr_mgt`、`Security` (Keychain)、`CoreGraphics` (`CGEvent` / `CGSession`)、`ServiceManagement` (`SMAppService`)

### 8.2 实施阶段规划

| 阶段 | 目标里程碑 | 核心交付物 |
| :--- | :--- | :--- |
| **Phase 1：MVP 核心闭环** | 单 Mac 端免手机装 App 跑通锁屏与解锁 | 1. 菜单栏骨架与附近 Apple BLE 设备扫描器（含 IRK 稳定识别与信号强度排序）<br>2. 中值 + 卡尔曼滤波器、双阈值状态机、HID 键鼠活跃度防误锁、手动锁屏冷却保护<br>3. `SACLockScreenImmediate` 锁屏 + 双解锁引擎（Watch 零密码唤醒模式 & Keychain/`CGEvent` 模式） |
| **Phase 2：场景化体验打磨** | 解决日常办公边界场景与功耗 | 1. 两步实景距离校准向导与实时 RSSI 雷达可视化<br>2. 笔记本电池/电源分段式浅休眠守候策略与合盖检测<br>3. 家庭安全 Wi-Fi / 外接显示器白名单自动暂停、离开自动暂停音乐播放、多设备（Watch+iPhone）协同 |
| **Phase 3：伴侣高安全生态** | 金融/高敏环境防伪造与远程控制 | 1. iOS / watchOS 轻量伴侣 App（后台 BLE Peripheral + 状态恢复）<br>2. Secure Enclave P-256 挑战应答防重放认证 + `CoreMotion` 步态融合<br>3. Apple Watch / iPhone 锁屏状态推送与抬腕一键远程锁屏 |
