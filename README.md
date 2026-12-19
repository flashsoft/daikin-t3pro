# Daikin T3 Pro

把闲置的大金空气传感器（**BRY88AB151K**）刷成**米家智能温湿度计 3 Pro**，并配套 **macOS 原生菜单栏应用（AirTray）**，实现全量数据监控与蓝牙无线刷机。

## 核心特性

- **米家原生接入**：温湿度 + CO₂ 接入米家 App，支持小爱同学、蓝牙网关远程查看与自动化联动。
- **Mac 蓝牙直连**：补齐米家没有的 **PM2.5 / PM10**；支持多设备管理、备注名、24h / 3d / 7d 历史曲线，与米家互不干扰。
- **蓝牙 OTA · 写不死**：首次接线后彻底告别串口。双分区隔离写入 + 镜像 SHA256 校验通过才切换启动，断连/取消自动回滚，**怎么刷都刷不死**。
- **硬件全驱动 + 风扇休眠**：HDC1080 温湿度、CM1106 红外 CO₂（无线零点校准）、PM2005/PM2105 颗粒物（**每 10 分钟唤醒测 40s，其余时间风扇停转休眠**，测量结束同步写入一条 Flash 历史，Mac 实时显示状态与倒计时）、面板污染/状态指示灯；支持 **ESP32-S3** 纯软件模拟模式。

## 效果展示

**Mac 蓝牙直连**（每 6 秒广播全量明文数据，含 PM2.5/PM10、健康状态与固件版本）：

<p align="center">
  <img src="docs/images/mac-popover.png" width="280" alt="Mac 菜单栏实时卡片">
  <img src="docs/images/mac-history.png" width="480" alt="24h / 3d / 7d 历史走势">
</p>

**蓝牙 OTA 无线刷机**（在 Mac App「设置 → 固件升级」选择 `t3pro_adv.bin` 一键刷写，约 1~2 分钟）：

<p align="center">
  <img src="docs/images/mac-ota.png" width="480" alt="蓝牙 OTA 无线刷机">
  <img src="docs/images/mac-settings.png" width="480" alt="设备设置与配对管理">
</p>

> **如何接入米家**：Mac App 点「绑定」（或短按板子 BOOT 键）开启 120s 配对窗口 → 米家 App 添加 **MJWSD07MMC** 即可。

## 快速上手

```bash
# 1. 编译固件（ESP-IDF v5.5 / v6.0）
cd esp32/t3pro_adv
idf.py set-target esp32 && idf.py build

# 2. 首次刷机（均免拆机）
# 方式 A-Windows（一键刷机包）：连接 daikin! 热点后双击运行 tools/windows_ota/一键刷机.bat（仅需 Python 3，详见 tools/windows_ota/README.md）
# 方式 A-macOS/Linux：用取卡针按背面 RESET「按住 3 秒 → 松 0.5 秒，连续 3 次」开启 daikin! 热点并连接（密码 12345678），执行：
python3 ../../tools/daikin_stock_ota.py --probe-versions SV.02.00.01.10 SV.02.00.01.35   # 无损探测可接受标签
python3 ../../tools/daikin_stock_ota.py build/t3pro_adv.bin --sha256 <镜像SHA256> --version <探测到的标签>

# 方式 B（串口刷机）：接 UART0，短接 IO0 上电进入下载模式
idf.py -p PORT -b 115200 flash

# 3. 安装 Mac 菜单栏应用（macOS 14+，自动签名并装入 /Applications）
cd ../macos/AirTray
./build_app.sh --install
```

此后修改固件只需 `idf.py build`，在 Mac App 里选择 `build/t3pro_adv.bin` 即可**蓝牙无线升级**（设置页会实时显示 `蓝牙 OTA 可用 · ota_0/ota_1` 状态）。
在 ESP32-S3 开发板上跑模拟数据：编译时叠加 `-DSDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.sim"` 并 `set-target esp32s3`。

## 目录与文档

```text
├── src/ + include/ + port/    # 米家 BLE 协议栈（MiBeacon v5 / Spec v2）
├── esp32/t3pro_adv/           # ESP-IDF 固件（含双 OTA 分区表与 S3 模拟配置）
├── macos/AirTray/             # macOS 原生菜单栏应用（SwiftUI，零三方依赖）
└── docs/                      # 协议规范与桥接限制文档
```

- **本地扩展协议**（广播 `0xDA1C` / 校准 / 配对 / OTA）：[docs/protocol.md](docs/protocol.md)
- **米家 BLE Spec v2 协议规范**（上游）：[docs/mijia-ble-protocol.md](docs/mijia-ble-protocol.md)
- **大金桥接槽位与上云限制**（上游）：[docs/daikin-mibeacon-limits.md](docs/daikin-mibeacon-limits.md)
- 固件详细说明：[esp32/t3pro_adv/README.md](esp32/t3pro_adv/README.md) ｜ Mac App 说明：[macos/AirTray/README.md](macos/AirTray/README.md)

## 致谢与免责

- 底层协议栈源自 [haohaozi328-arch/miot-ble-sdk](https://github.com/haohaozi328-arch/miot-ble-sdk)（经 [MYHealer/daikin-t3pro](https://github.com/MYHealer/daikin-t3pro) 移植），遵循其非商业许可协议（见 [LICENSE](LICENSE) 与 [NOTICE.md](NOTICE.md)）；传感器引脚与 PM2005/PM2105 协议参考 [louliangsheng/daikin-air-sensor](https://github.com/louliangsheng/daikin-air-sensor)。
- 本项目仅供个人学习研究与闲置硬件再利用，与小米公司无任何隶属或授权关系，禁止商业用途；刷机前建议备份原机固件。
