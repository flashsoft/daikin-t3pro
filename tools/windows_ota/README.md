# Windows 原厂免拆机一键刷机工具

无需拆机、无需 USB 转串口线、无需安装 ESP-IDF，直接在 Windows 上把大金 BRY88AB151K 刷成米家温湿度计 3 Pro 固件。

## 方式一：一体化 GUI 程序（推荐）

- **`stock_ota_gui.py`**：图形界面刷机工具（基于 Python 标准库 Tkinter），集成：
  - 固件文件选择与 SHA256 自动计算；
  - **嗅探 `192.168.4.1:8555`** 设备在线状态；
  - **无损探测大金版本标签**；
  - **一键刷机 + 实时进度条 + 滚动日志**。

### 获取 Windows `.exe`
1. **云端自动构建（推荐）**：本仓库已配置 GitHub Actions（`.github/workflows/build-windows-ota.yml`），推送后自动在 Windows 环境打包 `DaikinT3Pro-OTA.exe`（含 `t3pro_adv.bin`），可在 GitHub **Actions → Artifacts** 或 **Releases** 下载，双击即用，无需安装 Python。
2. **本地自行打包**：在装有 Python 3 的 Windows 上双击 **`build_exe.bat`**，会自动安装 PyInstaller 并在 `dist/` 下生成 `DaikinT3Pro-OTA.exe`。

## 方式二：批处理一键脚本（零安装依赖）
- **`一键刷机.bat`**：双击运行，自动调用 `auto_stock_ota.py` 完成离线校验、分段探测版本与刷写（仅需 Python 3 标准库，无需 pip 安装任何第三方库）。

## 刷机操作步骤（3 步）
1. **连接设备热点**：大金板子插电启动 5 秒后，用取卡针按**背面 RESET 小孔**：**按住 3 秒 → 松 0.5 秒，连续 3 次**；电脑 Wi-Fi 连接 **`daikin!xxxxxxxx`**（密码 **`12345678`**）。
2. **关闭代理 TUN 模式**：若开着代理/VPN 软件，请暂时关闭其 **TUN / 增强模式**（避免劫持 `192.168.4.1`）。
3. **打开刷机工具**：
   - 点击 **「嗅探 8555 / 探测版本」**，确认设备在线并获取可接受标签；
   - 确认固件路径（默认加载同目录 `t3pro_adv.bin`），点击 **「开始刷机」**，等待进度条到 100% 提示成功即可。

## 注意事项
- 若板子已刷过本仓库 `v1.1.1+` 固件，日常升级直接在 Mac App 里走**蓝牙 OTA** 即可，无需使用本工具。
- 刷机过程中请勿断电；若提示热点超时/连接断开，重新按一次 RESET 三连按后重试即可。
