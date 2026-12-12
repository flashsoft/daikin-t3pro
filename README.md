# Daikin T3 Pro —— 大金空气传感器刷米家温湿度计 3 Pro + macOS 菜单栏管理

把闲置的大金空气传感器（**BRY88AB151K**）刷成**米家智能温湿度计 3 Pro（MJWSD07MMC / PID `0x9AB9`）**，
同时通过本地低功耗蓝牙（BLE）广播开放全量传感器数据，配套 **macOS 原生菜单栏应用（AirTray）** 实现多设备监控、历史曲线、无线校准与蓝牙 OTA 刷机。

## 功能特性

- **接入米家**：原生米家 App 绑定，上报**温度 / 湿度 / CO₂**，支持蓝牙网关远程查看、小爱同学语音查询与历史曲线。
- **全量传感器读取**：驱动板载 **HDC1080**（温湿度）、**CM1106**（红外 CO₂）、**PM2005 / PM2105**（激光 PM2.5 / PM10）。
- **本地全量广播**：在不干扰米家加密广播的前提下，每 6 秒插播一帧明文数据（含 PM2.5 / PM10、传感器健康状态与固件版本）。
- **macOS 菜单栏管理（AirTray）**：
  - 多设备自动发现与切换、自定义备注名；
  - 实时卡片 + 24 小时 / 3 天 / 7 天历史曲线；
  - 一键进入配对模式、清除米家绑定、CM1106 零点校准。
- **蓝牙 OTA 无线刷机（写不死防变砖）**：除首次刷机外，后续所有固件升级均可直接在 Mac App 中通过蓝牙完成；采用**双分区隔离 + 镜像 SHA256 校验通过才切换启动**，断连、取消或校验失败自动回滚旧固件，**怎么刷都刷不死**。
- **面板指示灯**：驱动前面板系统灯、CO₂ 灯、PM2.5 灯与主板内部状态灯。
- **开发板模拟模式**：支持在普通 **ESP32-S3** 开发板上运行纯软件模拟数据，用于验证协议与 Mac App。

## 效果展示

### 1. 米家 App 接入

设备模拟米家智能温湿度计 3 Pro（`MJWSD07MMC` / PID `0x9AB9`）：

1. 在 Mac App「设置 → 米家绑定」点击 **绑定**（或短按一下板子的 BOOT/SW1 键），设备开启 120 秒配对唤醒窗口；
2. 打开**米家 App → 右上角 + → 添加设备**，在附近设备中选择 **MJWSD07MMC**，按提示完成绑定；
3. 绑定后米家设备页实时显示**温度、湿度、CO₂**（设备页同步显示电量），支持**小爱同学语音查询**、智能家居联动与云端历史曲线；
4. 日常数据通过 **MiBeacon v5 加密广播 → 蓝牙网关 → 云端**上报，无需手机保持连接。

### 2. Mac 蓝牙直连（AirTray）

无需接线、无需手机，Mac 直接通过低功耗蓝牙接收设备每 6 秒广播一次的全量数据（含 PM2.5 / PM10、传感器健康状态与固件版本），同时不影响米家网关上报：

<p align="center">
  <img src="docs/images/mac-popover.png" width="280" alt="Mac 菜单栏实时卡片">
  <img src="docs/images/mac-history.png" width="480" alt="24小时/3天/7天历史走势">
</p>

### 3. 蓝牙 OTA 无线刷机 ·「写不死」防变砖设计

在 Mac App「设置 → 固件升级」中选择编译好的 `t3pro_adv.bin`，即可通过蓝牙直接给板子刷写新固件（约 1~2 分钟，刷机时板载 GPIO26 与面板系统灯快闪）：

<p align="center">
  <img src="docs/images/mac-ota.png" width="480" alt="Mac 蓝牙 OTA 无线刷机">
  <img src="docs/images/mac-settings.png" width="480" alt="设备设置页">
</p>

**为什么刷不死？**
- **双分区物理隔离（`ota_0` / `ota_1` 各 1.5MB）**：刷机时新固件只写入**未在运行的备用分区**，当前正在运行的固件分毫不动；
- **校验通过才切换启动**：传输完成后，设备先核对总字节数，再由 ESP-IDF 底层执行**镜像 SHA256 完整性校验**，全部通过才改写 `otadata` 启动分区并重启；
- **异常自动回滚**：刷机中途点击取消、蓝牙意外断开、文件损坏或校验失败，设备都会自动中止本次 OTA，继续运行原固件，**绝不会刷成砖**。

## 目录结构

```text
├── src/ + include/miot_ble/ + port/esp32/   # 米家 BLE 协议栈 SDK（MiBeacon v5 / Spec v2 / 认证加密）
├── esp32/t3pro_adv/                         # ESP-IDF 固件工程
│   ├── main/                                # 主程序、GATT、OTA、传感器驱动、版本定义
│   ├── partitions.csv                       # 双 OTA 分区表（ota_0 / ota_1 各 1.5MB）
│   ├── sdkconfig.defaults                   # 大金经典 ESP32（WROOM-32）默认配置
│   └── sdkconfig.sim                        # ESP32-S3 模拟板配置
├── macos/AirTray/                           # macOS 原生菜单栏应用（SwiftUI，零第三方依赖）
└── docs/protocol.md                         # 本地广播 / 无线校准 / 蓝牙 OTA 协议说明
```

## 快速开始

### 1. 编译固件（ESP-IDF v5.5 / v6.0）

```bash
cd esp32/t3pro_adv
idf.py set-target esp32
idf.py build
```

> 在 ESP32-S3 开发板上运行模拟数据：
> ```bash
> idf.py -DSDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.sim" set-target esp32s3
> idf.py -DSDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.sim" build
> ```

### 2. 首次刷机（仅第一次需要串口）

1. 用 USB 转串口模块连接板子 **UART0（RXD / TXD / GND）**；
2. **短接 IO0 到 GND → 重新上电（或点触 EN/RST）→ 松开 IO0**，进入 ROM 下载模式；
3. 执行全量刷写（包含双 OTA 分区表；NVS 位于 `0x9000`，不会清除已有米家绑定）：

```bash
idf.py -p PORT -b 115200 flash
```

> 使用 WCH-Link 等无自动复位线的串口工具时，若高波特率丢包，请固定使用 `-b 115200`。

### 3. 安装 macOS 菜单栏应用

需要 macOS 14+ 与 Xcode / Swift 工具链：

```bash
cd macos/AirTray
./build_app.sh --install
```

脚本会自动编译、使用本机固定证书签名（避免重复弹蓝牙权限）、安装到 `/Applications/AirTray.app` 并启动。

### 4. 日常使用与蓝牙 OTA 升级

- 点击菜单栏 CO₂ 数值展开实时卡片；点击任意指标卡片打开**历史走势大窗口**；点击右上角**齿轮**进入**设置**。
- 修改固件代码后，只需 `idf.py build`，然后在 Mac App「设置 → 固件升级」中选择 `esp32/t3pro_adv/build/t3pro_adv.bin`，即可通过**蓝牙无线刷机**，板子校验通过后自动重启。

## 与上游项目的关系

- 底层米家 BLE 协议栈来自 `miot-ble-sdk`（上游工程 [MYHealer/daikin-t3pro](https://github.com/MYHealer/daikin-t3pro)）。
- 硬件引脚与 PM2005 / PM2105 驱动协议参考了 [louliangsheng/daikin-air-sensor](https://github.com/louliangsheng/daikin-air-sensor)（ESPHome 方案）。
- 本仓库在此基础上新增了：**PM2.5 读取、面板指示灯、本地全量 BLE 广播、无线校准与配对、双分区蓝牙 OTA，以及原生 macOS 菜单栏管理端**。

## 免责声明

本项目仅用于个人学习、研究与闲置硬件再利用。设备身份模拟仅用于兼容米家生态，请勿用于冒充商品设备或违反平台规则的用途。刷机有风险，操作前建议备份原机固件。
