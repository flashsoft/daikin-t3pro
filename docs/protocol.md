# 本地 BLE 通信协议说明

固件在兼容米家 `0xFE95` 服务的同时，提供一组独立的本地 BLE 接口，供 macOS AirTray（或其他客户端）免云端读取全量数据、执行设备管理与无线刷机。

## 1. 双通道共存机制

| 通道 | UUID | 用途 | 特点 |
|---|---|---|---|
| 米家通道 | `0xFE95` | 米家 App 绑定、GATT 属性读写、MiBeacon v5 加密广播 | AES-CCM 加密，手机连接时暂停广播 |
| 本地通道 | `0xDA1C` | 全量数据明文广播、无线校准、配对/解绑、OTA 刷机、校时与历史同步 | 明文、免配对，与米家互不干扰 |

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
| 16 | 1 | state | 设备状态：`bit0`=米家已绑定，`bit1`=GATT 连接中，`bit2`=蓝牙 OTA 可用（存在备用 OTA 分区），`bit3~4`=当前运行槽位（`0`=factory/其他，`1`=`ota_0`，`2`=`ota_1`，v1.1.7 起），`bit5`=历史分区可用（支持 `0xDA20` 校时与历史同步，v1.1.8 起） |
| 17 | 2 | seq | `uint16`，广播序号（客户端去重；设备重启后归零） |
| 19 | 1 | fw_major | 固件主版本号（v1.1.1 起上报） |
| 20 | 1 | fw_minor | 固件次版本号 |
| 21 | 1 | fw_patch | 固件修订号 |

### 扫描响应包：PM2.5 间歇测量状态（v1.1.5 起）

为延长激光风扇寿命，PM2.5 采用间歇测量：**v1.1.8 起每 600s 为一个周期，唤醒测量 40s（前 10s 预热、后 30s 采样），随后发送 I2C 关闭测量指令让风扇停转休眠 560s**（旧版为 300s 周期；CO₂ 与温湿度保持连续测量以保证 ABC 精度）。每次测量结束（`测量中 → 休眠中`）即为一个 10 分钟历史记录点，同时刷新温湿度/CO₂ 后写入 Flash，保证每条历史中的 PM 均为本轮新测。

本地广播的**扫描响应包（Scan Response）**通过 Manufacturer Data（AD type `0xFF`）携带状态，Mac 主动扫描即可免连接获取精确倒计时。**v1.1.9 起为 14 字节**（前 10 字节与旧版兼容）：

| 偏移 | 长度 | 字段 | 说明 |
|---|---|---|---|
| 0 | 2 | magic | 固定 `1C DA`（小端 `0xDA1C`） |
| 2 | 1 | pm_state | `0`=休眠中，`1`=预热中，`2`=测量中 |
| 3 | 2 | elapsed_sec | `uint16 LE`，当前阶段已持续秒数 |
| 5 | 2 | remain_sec | `uint16 LE`，距下次状态切换秒数 |
| 7 | 2 | cycle_sec | `uint16 LE`，完整周期秒数（v1.1.8 起为 `600`，旧版 `300`） |
| 9 | 1 | flags | `bit0`=PM 健康（`1`=最近一轮采样有效）；**`bit1`（v1.1.9 起）=时间基准：`1` 表示 `timestamp` 为 Unix UTC 秒，`0` 表示开机秒数** |
| 10 | 4 | timestamp | `uint32 LE`（v1.1.9 起），本次派发时刻；客户端据此识别重复投递的旧扫描响应，`bit1=1` 时按真实采样时刻校正倒计时 |

> 注：扫描响应仅在本地广播时隙（约每 6 秒中的 1.5 秒）携带 PM 状态，其余时隙为米家 V2 信标；macOS CoreBluetooth 可能缓存并重复投递旧扫描响应，客户端应去重并在长时间无新样本时停止倒计时外推。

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

## 5. 校时与历史同步（`0xDA1C` 服务 / `0xDA20` 特征值，v1.1.8 起）

属性：`Write` / `Write Without Response` / `Read` / `Notify`。仅当本地广播 `state.bit5 = 1`（存在可用 `history` 分区）时客户端才发起同步；同步与 `0xDA1D` 校准、`0xDA1F` OTA 互斥，完成后客户端立即断开以恢复广播。

### 5.1 历史记录格式（24 字节，小端，与 Flash 存储格式一致）

| 偏移 | 长度 | 字段 | 说明 |
|---|---|---|---|
| 0 | 1 | commit | 固定 `0x7E`（Flash 中最后单独写入，作为掉电提交标记） |
| 1 | 1 | flags | `bit0`=时间已校时，`bit1`=PM 有效，`bit2`=温湿度有效，`bit3`=CO₂ 有效 |
| 2 | 1 | version | 记录版本，当前 `0x01` |
| 3 | 1 | health | 传感器健康位掩码（同广播 `health`） |
| 4 | 4 | seq | `uint32 LE`，从 1 单调递增，跨重启与回绕不重置（仅擦除分区后从 1 重新开始） |
| 8 | 4 | timestamp | `uint32 LE`；`flags.bit0=1` 时为 Unix UTC 秒，否则为本次开机秒数 |
| 12 | 2 | temp_x10 | `int16 LE`，温度 ×10 |
| 14 | 2 | hum_x10 | `uint16 LE`，湿度 ×10 |
| 16 | 2 | co2_ppm | `uint16 LE` |
| 18 | 2 | pm25 | `uint16 LE`，无效为 `0xFFFF` |
| 20 | 2 | pm10 | `uint16 LE`，无效为 `0xFFFF` |
| 22 | 2 | crc16 | `uint16 LE`，CRC-16/CCITT-FALSE（poly `0x1021`，init `0xFFFF`），覆盖字节 `[1..21]` |

客户端校时前先记录的数据：`seq >= boot_first_seq` 表示属于本次开机，可用 `epoch_now - (uptime_now - timestamp)` 换算为 Unix 秒；更早开机且未校时的记录无法得知断电时长，客户端跳过但仍推进游标。

### 5.2 命令与通知（小端）

- **TIME_SYNC**：写入 `[0x10][epoch_u32]`（合法范围 2024-01-01 ~ 2100-01-01）
  - 应答 `[0x10][status][epoch_now_u32][uptime_now_u32][boot_first_seq_u32][latest_seq_u32]`（18B）
- **READ_HISTORY**：写入 `[0x11][since_seq_u32][max_count_u16]`
  - `since_seq = 0`：取最新 `max_count` 条；`since_seq > 0`：从 `seq >= since_seq` 起取最旧 `max_count` 条（Mac 最多请求 1008 条 = 7 天）
  - 头应答 `[0x11][status][count_u16][first_seq_u32][latest_seq_u32][boot_first_seq_u32][epoch_now_u32][uptime_now_u32]`（24B）
  - `status`：`0`=成功（`count=0` 表示无新数据，直接结束）；`1`=不可用/非法；`2`=忙或 MTU 过小；`3`=客户端游标高于设备（分区已重置），客户端清零游标后以 `since_seq=0` 重试
- **DATA**：通知 `[0x12][packet_seq_u16][count_u8][count × 24B 记录]`，`packet_seq` 从 0 递增，每包 1~6 条（按协商 MTU 自适应）。设备每发 **4 包**等待客户端写 **ACK** `[0x13][next_packet_seq_u16]`，序号不匹配则重发，5 秒超时中止。
- **END**：全部窗口 ACK 后通知 `[0x14][status=0][last_seq_u32]`（6B）；设备随后延迟自动断开以防客户端异常占用唯一连接。
- **ABORT**：写入 `[0x15]` 中止本次同步。

## 6. 历史分区（`history`，`0x320000`，896KiB）

`partitions.csv` 在不改动 `nvs` / `otadata` / `ota_0` / `ota_1` 偏移的前提下，使用 4MB Flash 尾部 896KiB（224 个 4KB 扇区）作为追加式循环日志：

- 每扇区 16B 头（magic `HS`、版本、`sector_gen`、`first_seq`、CRC16）+ 恰好 170 条 24B 记录 = 4096B。
- 每 10 分钟直接追加写入预擦除扇区，写满一个扇区约需 28 小时才擦下一个扇区，整圈约 265 天轮一次，擦写寿命远超设备使用年限。
- 半写记录（commit 未写入或 CRC 错误）在重启时跳过且不覆写脏槽；新扇区写头掉电时，旧满扇区仍可恢复。
- **旧分区表免接线回退**：若分区表中没有 `history` 项（例如 v1.1.7 双 OTA 布局，`ota_1` 恰好结束于 `0x320000`），固件会在确认「未启用 Flash 加密、物理 Flash ≥ 4MB、遍历所有分区均不与 `0x320000–0x400000` 重叠」后，直接使用这段空闲尾部（伪分区 `history_raw`，地址/大小/格式与 `history` 分区完全一致）。因此 v1.1.7 设备可**直接蓝牙 OTA 升级并立即开启历史同步**，无需改写分区表；日后若有线刷新分区表，已有历史数据无缝保留。任一校验不通过则安全降级为 `state.bit5 = 0`。
- **v1.1.4～v1.1.6 设备**：广播 `bit2/bit3~4` 自 v1.1.7 起才上报，旧固件这几位恒为 0 并不代表不支持蓝牙 OTA（实测 v1.1.6 可直接蓝牙 OTA 升级并启用尾部历史区）；Mac 端对未上报能力的旧固件允许直接尝试升级，若确为单 `factory` 分区表，固件会安全拒绝 OTA BEGIN，此时才需串口 `idf.py -p PORT flash`（无需 `erase-flash`，保留米家绑定）。
