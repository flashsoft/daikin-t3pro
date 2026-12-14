# 本地 BLE 通信协议说明

固件在兼容米家 `0xFE95` 服务的同时，提供一组独立的本地 BLE 接口，供 macOS AirTray（或其他客户端）免云端读取全量数据、执行设备管理与无线刷机。

## 1. 双通道共存机制

| 通道 | UUID | 用途 | 特点 |
|---|---|---|---|
| 米家通道 | `0xFE95` | 米家 App 绑定、GATT 属性读写、MiBeacon v5 加密广播 | AES-CCM 加密，手机连接时暂停广播 |
| 本地通道 | `0xDA1C` | 全量数据明文广播、无线校准、配对/解绑、OTA 刷机 | 明文、免配对，与米家互不干扰 |

广播调度：未建立 GATT 连接时，每 1.5 秒轮换一次米家广播（温度 / 湿度 / CO₂与电量），**每 4 轮插播 1 次本地全量广播（约 6 秒一次）**。手机连接米家通道时本地广播同步暂停。

## 2. 本地全量广播（Service Data UUID `0xDA1C`）

AD Structure 总长 30 字节（含 `0xDA1C` 16-bit UUID 列表与 Service Data）。Payload 共 **22 字节，小端序**：

| 偏移 | 长度 | 字段 | 说明 |
|---|---|---|---|
| 0 | 1 | magic | 固定 `0xD1` |
| 1 | 1 | proto_ver | 协议版本，当前 `0x01` |
| 2 | 2 | temp_x10 | `int16`，温度 ×10（0.1 ℃） |
| 4 | 2 | hum_x10 | `uint16`，湿度 ×10（0.1 %RH） |
| 6 | 2 | co2_ppm | `uint16`，CO₂ 浓度（ppm） |
| 8 | 2 | pm25 | `uint16`，PM2.5（µg/m³） |
| 10 | 2 | pm10 | `uint16`，PM10（µg/m³） |
| 12 | 2 | hcho_x100 | `uint16`，甲醛 ×100（0.01 mg/m³），`0xFFFF` 表示无模块 |
| 14 | 1 | battery | `uint8`，电量百分比（0~100） |
| 15 | 1 | health | 传感器健康位掩码：`bit0`=TH，`bit1`=CO₂，`bit2`=PM，`bit3`=HCHO |
| 16 | 1 | state | 设备状态：`bit0`=米家已绑定，`bit1`=GATT 连接中，`bit2`=蓝牙 OTA 可用（存在备用 OTA 分区），`bit3~4`=当前运行槽位（`0`=factory/其他，`1`=`ota_0`，`2`=`ota_1`，v1.1.7 起） |
| 17 | 2 | seq | `uint16`，广播序号（客户端去重；设备重启后归零） |
| 19 | 1 | fw_major | 固件主版本号（v1.1.1 起上报） |
| 20 | 1 | fw_minor | 固件次版本号 |
| 21 | 1 | fw_patch | 固件修订号 |

### 扫描响应包：PM2.5 间歇测量状态（v1.1.5 起）

为延长激光风扇寿命，PM2.5 采用间歇测量：**每 300s 为一个周期，唤醒测量 40s（前 10s 预热、后 30s 采样），随后发送 I2C 关闭测量指令让风扇停转休眠 260s**（CO₂ 与温湿度保持连续测量以保证 ABC 精度）。

本地广播的**扫描响应包（Scan Response）**通过 Manufacturer Data（AD type `0xFF`）携带 10 字节状态，Mac 主动扫描即可免连接获取精确倒计时：

| 偏移 | 长度 | 字段 | 说明 |
|---|---|---|---|
| 0 | 2 | magic | 固定 `1C DA`（小端 `0xDA1C`） |
| 2 | 1 | pm_state | `0`=休眠中，`1`=预热中，`2`=测量中 |
| 3 | 2 | elapsed_sec | `uint16 LE`，当前阶段已持续秒数 |
| 5 | 2 | remain_sec | `uint16 LE`，距下次状态切换秒数 |
| 7 | 2 | cycle_sec | `uint16 LE`，完整周期秒数（默认 `300`） |
| 9 | 1 | pm_health | `1`=最近一轮采样有效，`0`=异常 |

## 3. 设备管理特征值（`0xDA1C` 服务 / `0xDA1D` 特征值）

属性：`Write` / `Write Without Response` / `Read` / `Notify`。
客户端连接后订阅 `0xDA1D` 的 Notify，写入指令，设备通过 Notify 返回 2 字节回执 `[0xA5, code]`：

| 功能 | 写入数据（Hex） | 回执 `code` | 设备行为 |
|---|---|---|---|
| CO₂ 零点校准 | `[ppm_hi, ppm_lo]`（如 420ppm = `01 A4`）或 `"CAL" + [ppm_hi, ppm_lo]` | `0x01` | 关闭 CM1106 ABC → 写入零点 → 等待 1s → 重置 ABC（1 天周期 / 400ppm 基准）；约 30~60 秒后读数稳定 |
| 清除米家绑定 | `DE AD BE EF` | `0x02` | 擦除 NVS 中 `t3pro/ident` 绑定身份，600ms 后自动重启为未绑定态 |
| 进入配对模式 | `B1 01` | `0x03` | 开启 120 秒唤醒窗口（`solicited=1` + 快广播），等价短按板载 SW1 键 |

## 4. 蓝牙 OTA 刷机（`0xDA1C` 服务 / `0xDA1F` 特征值）

属性：`Write` / `Write Without Response` / `Notify`。
采用双分区（`ota_0` / `ota_1`），新固件写入备用分区，`esp_ota_end` 镜像校验通过后才切换启动分区。

### 数据帧（小端序）

- **BEGIN**：`[0x01][total_size_u32][crc32_u32]`
  - 板子应答：`[0x01][status]`
- **DATA**：`[0x02][seq_u16][payload]`
  - 每包 payload 建议 ≤ 160 字节（客户端根据 `maximumWriteValueLength` 自适应调整）；
  - 每 **4 包**（或最后一包）板子应答一次：`[0x02][next_seq_lo][next_seq_hi][status]`；
  - 若 `status=2`（序号错误），客户端从 `next_seq` 重传当前窗口。
- **END**：`[0x03]`
  - 板子校验总长度与 ESP 镜像 SHA256，切换启动分区，应答 `[0x03][0x00]` 并在 600ms 后自动重启。
- **ABORT**：`[0x04]`
  - 中止刷写，应答 `[0x04][0x00]`。

`status` 定义：`0`=成功，`1`=状态错误，`2`=序号需重传，`3`=Flash 写入失败，`4`=镜像校验失败。
刷机过程中 GPIO26 与面板系统灯以 100ms 快闪；若蓝牙意外断开，板子自动中止本次 OTA 并恢复旧固件运行。
