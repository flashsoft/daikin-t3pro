/**
 * @file ota_ble.c
 * @brief BLE OTA 状态机（esp_ota_ops 双分区，写备用分区，校验通过才切换启动）
 *
 * 特征值 0xDA1F 协议（小端）：
 *   Mac → 板子:
 *     [0x01][total_u32][crc32_u32]   BEGIN：开始 OTA（total 为固件字节数）
 *     [0x02][seq_u16][payload≤160B]  DATA ：第 seq 包数据（每 4 包回一次 ACK）
 *     [0x03]                         END  ：结束并校验镜像、切换启动分区、重启
 *     [0x04]                         ABORT：中止本次 OTA
 *   板子 → Mac (Notify):
 *     [0x01][status]                 BEGIN 应答（0=就绪）
 *     [0x02][next_seq_lo][next_seq_hi][status]  每 4 包/最后一包确认下一包序号
 *     [0x03][status]                 END 应答（0=校验成功，即将重启）
 *     [0x04][status]                 ABORT 应答
 *   status: 0=成功, 1=状态错误, 2=序号错误(需重传), 3=写Flash失败, 4=镜像校验失败
 */
#include "ota_ble.h"
#include "history_ble.h"

#include <string.h>
#include "esp_log.h"
#include "esp_ota_ops.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "nimble/nimble_port.h"
#include "host/ble_hs.h"

static const char *TAG = "BLE-OTA";

#define OTA_ACK_EVERY   4
#define OTA_MAX_PAYLOAD 160

typedef enum {
    OTA_IDLE = 0,
    OTA_RECEIVING,
    OTA_DONE,
} ota_state_t;

static ota_state_t s_state = OTA_IDLE;
static esp_ota_handle_t s_ota_handle;
static const esp_partition_t *s_part;
static uint32_t s_total;
static uint32_t s_received;
static uint16_t s_expected_seq;
static uint16_t s_conn = BLE_HS_CONN_HANDLE_NONE;

/* 由 gatt_miot 提供的实时 notify 出口（句柄在 host sync 后才有效，不能启动时按值拷贝） */
extern int gatt_miot_notify_ota(const uint8_t *d, size_t len);

void ota_ble_init(void)
{
    s_state = OTA_IDLE;
}

int ota_ble_is_active(void)
{
    return s_state == OTA_RECEIVING;
}

static void ota_reply(uint8_t cmd, uint16_t seq, uint8_t status)
{
    uint8_t buf[4];
    size_t n = 0;
    buf[n++] = cmd;
    if (cmd == 0x02) {
        buf[n++] = (uint8_t)(seq & 0xFF);
        buf[n++] = (uint8_t)(seq >> 8);
    }
    buf[n++] = status;
    gatt_miot_notify_ota(buf, n);
}

static void restart_task(void *arg)
{
    (void)arg;
    vTaskDelay(pdMS_TO_TICKS(600));
    esp_restart();
}

static void ota_abort_internal(void)
{
    if (s_state == OTA_RECEIVING) {
        esp_ota_abort(s_ota_handle);
    }
    s_state = OTA_IDLE;
    s_received = 0;
    s_expected_seq = 0;
}

void ota_ble_on_disconnect(void)
{
    if (s_state == OTA_RECEIVING) {
        ESP_LOGW(TAG, "BLE disconnected during OTA (%lu/%lu), aborting",
                 (unsigned long)s_received, (unsigned long)s_total);
        ota_abort_internal();
    }
}

int ota_ble_on_write(uint16_t conn_handle, const uint8_t *d, size_t len)
{
    if (len < 1) return -1;
    s_conn = conn_handle;
    uint8_t cmd = d[0];

    switch (cmd) {
    case 0x01: {  /* BEGIN */
        if (len < 9) return -1;
        if (history_ble_is_active()) {
            /* 历史同步占用唯一连接期间拒绝开始 OTA，避免两个状态机互相打断 */
            ota_reply(0x01, 0, 1);
            return 0;
        }
        /* 同一连接在历史同步结束 2s 内直接开始 OTA 时，取消历史模块的安全断连定时器 */
        history_ble_cancel_deferred_disconnect();
        ota_abort_internal();
        uint32_t total;
        memcpy(&total, d + 1, 4);
        if (total == 0 || total > 0x180000) {
            ota_reply(0x01, 0, 1);
            return 0;
        }
        s_part = esp_ota_get_next_update_partition(NULL);
        if (!s_part) {
            ESP_LOGE(TAG, "no ota partition");
            ota_reply(0x01, 0, 3);
            return 0;
        }
        esp_err_t err = esp_ota_begin(s_part, OTA_WITH_SEQUENTIAL_WRITES, &s_ota_handle);
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "ota_begin failed: %s", esp_err_to_name(err));
            ota_reply(0x01, 0, 3);
            return 0;
        }
        s_total = total;
        s_received = 0;
        s_expected_seq = 0;
        s_state = OTA_RECEIVING;
        ESP_LOGW(TAG, "OTA BEGIN: total=%lu -> %s", (unsigned long)total, s_part->label);
        ota_reply(0x01, 0, 0);
        return 0;
    }

    case 0x02: {  /* DATA */
        if (len < 3 || len > 3 + OTA_MAX_PAYLOAD) return -1;
        if (s_state != OTA_RECEIVING) {
            ota_reply(0x02, s_expected_seq, 1);
            return 0;
        }
        uint16_t seq = (uint16_t)d[1] | ((uint16_t)d[2] << 8);
        if (seq != s_expected_seq) {
            /* 重复包直接回 ACK 让对端推进，跳号则要求从 expected_seq 重传 */
            ota_reply(0x02, s_expected_seq, seq < s_expected_seq ? 0 : 2);
            return 0;
        }
        size_t plen = len - 3;
        if (s_received + plen > s_total) {
            ota_reply(0x02, s_expected_seq, 3);
            ota_abort_internal();
            return 0;
        }
        esp_err_t err = esp_ota_write(s_ota_handle, d + 3, plen);
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "ota_write failed at %lu: %s", (unsigned long)s_received, esp_err_to_name(err));
            ota_reply(0x02, seq, 3);
            ota_abort_internal();
            return 0;
        }
        s_received += plen;
        s_expected_seq++;

        if ((s_expected_seq % OTA_ACK_EVERY) == 0 || s_received == s_total) {
            ota_reply(0x02, s_expected_seq, 0);
        }
        return 0;
    }

    case 0x03: {  /* END */
        if (s_state != OTA_RECEIVING) {
            ota_reply(0x03, 0, 1);
            return 0;
        }
        if (s_received != s_total) {
            ESP_LOGW(TAG, "OTA END size mismatch: %lu / %lu", (unsigned long)s_received, (unsigned long)s_total);
            ota_reply(0x03, 0, 3);
            ota_abort_internal();
            return 0;
        }
        esp_err_t err = esp_ota_end(s_ota_handle);
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "ota_end verify failed: %s", esp_err_to_name(err));
            ota_reply(0x03, 0, 4);
            ota_abort_internal();
            return 0;
        }
        err = esp_ota_set_boot_partition(s_part);
        if (err != ESP_OK) {
            ESP_LOGE(TAG, "set_boot_partition failed: %s", esp_err_to_name(err));
            ota_reply(0x03, 0, 4);
            ota_abort_internal();
            return 0;
        }
        s_state = OTA_DONE;
        ESP_LOGW(TAG, "OTA SUCCESS (%lu bytes) -> boot %s, restarting!", (unsigned long)s_received, s_part->label);
        ota_reply(0x03, 0, 0);
        xTaskCreate(restart_task, "ota_rst", 2048, NULL, 5, NULL);
        return 0;
    }

    case 0x04:  /* ABORT */
        ota_abort_internal();
        ota_reply(0x04, 0, 0);
        ESP_LOGW(TAG, "OTA ABORT");
        return 0;

    default:
        return -1;
    }
}
