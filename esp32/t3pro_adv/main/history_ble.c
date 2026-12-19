/**
 * @file history_ble.c
 * @brief 0xDA20 蓝牙校时与历史记录同步实现
 */
#include "history_ble.h"

#include <string.h>

#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "host/ble_att.h"
#include "host/ble_gap.h"
#include "host/ble_hs.h"

#include "history_store.h"
#include "ota_ble.h"

static const char *TAG = "HIST-BLE";

/* 由 gatt_miot.c 提供的 0xDA20 notify 出口 */
extern int gatt_miot_notify_history(const uint8_t *d, size_t len);

#define HIST_CMD_TIME_SYNC          0x10U
#define HIST_CMD_READ_HISTORY       0x11U
#define HIST_CMD_DATA               0x12U
#define HIST_CMD_ACK                0x13U
#define HIST_CMD_END                0x14U
#define HIST_CMD_ABORT              0x15U

#define HIST_STATUS_OK              0U
#define HIST_STATUS_UNAVAILABLE     1U
#define HIST_STATUS_BUSY            2U
#define HIST_STATUS_CURSOR_RESET    3U

#define HIST_WINDOW_PACKETS         4U
#define HIST_MAX_RECS_PER_PKT       6U
#define HIST_MAX_RECORDS_PER_REQ    1008U /* 7 天 × 24 小时 × 6 条/小时 */
#define HIST_MAX_PACKETS            HIST_MAX_RECORDS_PER_REQ /* 最坏情况每包 1 条 */
#define HIST_BATCH_MAX_RECS         (HIST_WINDOW_PACKETS * HIST_MAX_RECS_PER_PKT) /* 24 */
#define HIST_EVT_QUEUE_LEN          16U

#define HIST_ACK_TIMEOUT_MS         5000U
#define HIST_ACK_GRACE_MS           60U   /* 兼容逐包累计 ACK 的短聚合窗口 */
#define HIST_NOTIFY_RETRY_MS        20U   /* NimBLE ENOMEM 短延迟重试 */
#define HIST_NOTIFY_MAX_RETRIES     50
#define HIST_MAX_WINDOW_RETRIES     8
#define HIST_DISCONNECT_DELAY_US    (2000 * 1000)
#define HIST_BLE_ERR_REM_USER_TERM  0x13  /* BLE_ERR_REM_USER_CONN_TERM */

#define HIST_WORKER_STACK           4096U
#define HIST_WORKER_PRIO            4U

typedef enum {
    HIST_BLE_IDLE = 0,
    HIST_BLE_SENDING,
} hist_ble_state_t;

typedef enum {
    HIST_EVT_ACK = 0,
    HIST_EVT_ABORT,
    HIST_EVT_DISCONNECT,
} hist_evt_type_t;

typedef struct {
    uint8_t  type;
    uint16_t next_seq;
} hist_evt_t;

typedef struct {
    uint16_t conn_handle;
    uint16_t max_count;
    uint8_t  recs_per_pkt;
    uint32_t since_seq;
    uint32_t snapshot_latest_seq;
    uint32_t oldest_seq;
    uint32_t boot_first_seq;
    uint32_t epoch_now;
    uint32_t uptime_now;
} hist_job_t;

enum {
    ACK_OK = 0,
    ACK_TIMEOUT = -1,
    ACK_ABORTED = -2,
};

static SemaphoreHandle_t  s_mutex;
static QueueHandle_t      s_evt_queue;
static esp_timer_handle_t s_disc_timer;
static TaskHandle_t       s_worker_task;

static volatile hist_ble_state_t s_state = HIST_BLE_IDLE;
static volatile bool             s_abort;
static uint16_t                  s_conn = BLE_HS_CONN_HANDLE_NONE;
static uint16_t                  s_disc_conn = BLE_HS_CONN_HANDLE_NONE;
static hist_job_t                s_job;

/* ---------------- 基础工具 ---------------- */

static uint16_t hist_get_le16(const uint8_t *p)
{
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t hist_get_le32(const uint8_t *p)
{
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static void hist_put_le16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v & 0xFFU);
    p[1] = (uint8_t)((v >> 8) & 0xFFU);
}

static void hist_put_le32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xFFU);
    p[1] = (uint8_t)((v >> 8) & 0xFFU);
    p[2] = (uint8_t)((v >> 16) & 0xFFU);
    p[3] = (uint8_t)((v >> 24) & 0xFFU);
}

static bool lock_ble(void)
{
    if (!s_mutex) {
        return false;
    }
    return xSemaphoreTake(s_mutex, portMAX_DELAY) == pdTRUE;
}

static void unlock_ble(void)
{
    if (s_mutex) {
        xSemaphoreGive(s_mutex);
    }
}

static void deferred_disconnect_cb(void *arg)
{
    (void)arg;
    uint16_t target = BLE_HS_CONN_HANDLE_NONE;
    if (lock_ble()) {
        /* 仅在仍为同一空闲连接时断开，避免误断新连接 */
        if (s_state == HIST_BLE_IDLE &&
            s_disc_conn != BLE_HS_CONN_HANDLE_NONE &&
            s_conn == s_disc_conn) {
            target = s_disc_conn;
        }
        s_disc_conn = BLE_HS_CONN_HANDLE_NONE;
        unlock_ble();
    }
    if (target != BLE_HS_CONN_HANDLE_NONE) {
        ESP_LOGW(TAG, "safety disconnect conn=%u", target);
        ble_gap_terminate(target, HIST_BLE_ERR_REM_USER_TERM);
    }
}

static void cancel_deferred_disconnect(void)
{
    if (s_disc_timer) {
        esp_timer_stop(s_disc_timer);
    }
    if (lock_ble()) {
        s_disc_conn = BLE_HS_CONN_HANDLE_NONE;
        unlock_ble();
    }
}

static void schedule_deferred_disconnect(uint16_t conn_handle)
{
    if (!s_disc_timer || conn_handle == BLE_HS_CONN_HANDLE_NONE) {
        return;
    }
    bool ok = false;
    if (lock_ble()) {
        if (s_conn == conn_handle) {
            s_disc_conn = conn_handle;
            ok = true;
        }
        unlock_ble();
    }
    if (!ok) {
        return;
    }
    esp_timer_stop(s_disc_timer);
    esp_timer_start_once(s_disc_timer, HIST_DISCONNECT_DELAY_US);
}

static bool is_aborted(uint16_t conn_handle)
{
    if (s_abort) {
        return true;
    }
    bool active_conn = false;
    if (lock_ble()) {
        active_conn = (s_state == HIST_BLE_SENDING && s_conn == conn_handle);
        unlock_ble();
    }
    return !active_conn;
}

static void signal_worker(hist_evt_type_t type, uint16_t next_seq)
{
    if (!s_evt_queue) {
        return;
    }
    hist_evt_t evt = { .type = (uint8_t)type, .next_seq = next_seq };
    if (type == HIST_EVT_ACK) {
        if (xQueueSend(s_evt_queue, &evt, 0) != pdTRUE) {
            /* 队列满时丢弃最旧 ACK，保留最新累计 ACK */
            hist_evt_t drop;
            (void)xQueueReceive(s_evt_queue, &drop, 0);
            (void)xQueueSend(s_evt_queue, &evt, 0);
        }
    } else {
        /* ABORT / DISCONNECT 优先级最高，清空滞留 ACK 确保 worker 立即唤醒退出 */
        xQueueReset(s_evt_queue);
        (void)xQueueSend(s_evt_queue, &evt, 0);
    }
}

/** worker 任务内带 ENOMEM 重试的 notify（绝不在 BLE host 回调中调用） */
static bool notify_with_retry(uint16_t conn_handle, const uint8_t *data, size_t len)
{
    for (int attempt = 0; attempt < HIST_NOTIFY_MAX_RETRIES; attempt++) {
        if (is_aborted(conn_handle)) {
            return false;
        }
        int rc = gatt_miot_notify_history(data, len);
        if (rc == 0) {
            return true;
        }
        /* NimBLE BLE_HS_ENOMEM / ENOMEM 等临时缓冲不足：短延迟重试 */
        vTaskDelay(pdMS_TO_TICKS(HIST_NOTIFY_RETRY_MS));
    }
    ESP_LOGW(TAG, "notify failed after %d retries (len=%u)",
             HIST_NOTIFY_MAX_RETRIES, (unsigned)len);
    return false;
}

static void send_read_header_direct(uint8_t status, uint16_t count, uint32_t first_seq,
                                    const history_status_t *st)
{
    uint8_t hdr[24];
    hdr[0] = HIST_CMD_READ_HISTORY;
    hdr[1] = status;
    hist_put_le16(hdr + 2, count);
    hist_put_le32(hdr + 4, first_seq);
    hist_put_le32(hdr + 8, st->latest_seq);
    hist_put_le32(hdr + 12, st->boot_first_seq);
    hist_put_le32(hdr + 16, st->epoch_now);
    hist_put_le32(hdr + 20, st->uptime_now);
    (void)gatt_miot_notify_history(hdr, sizeof(hdr));
}

/* ---------------- 同步 worker ---------------- */

static int wait_window_ack(uint16_t conn_handle, uint16_t win_start, uint16_t win_end,
                           uint32_t total_packets, uint16_t *resume_out)
{
    TickType_t deadline = xTaskGetTickCount() + pdMS_TO_TICKS(HIST_ACK_TIMEOUT_MS);
    bool has_partial = false;
    uint16_t best_partial = win_start;
    TickType_t grace_deadline = 0;

    for (;;) {
        if (is_aborted(conn_handle)) {
            return ACK_ABORTED;
        }
        TickType_t now = xTaskGetTickCount();
        if ((int32_t)(now - deadline) >= 0) {
            return ACK_TIMEOUT;
        }
        TickType_t wait_ticks = deadline - now;
        if (has_partial) {
            if ((int32_t)(now - grace_deadline) >= 0) {
                /* 窗口内中间 ACK 后无后续 ACK：按 go-back-N 从已确认序号重发 */
                *resume_out = best_partial;
                return ACK_OK;
            }
            TickType_t g = grace_deadline - now;
            if (g < wait_ticks) {
                wait_ticks = g;
            }
        }

        hist_evt_t evt;
        if (xQueueReceive(s_evt_queue, &evt, wait_ticks) != pdTRUE) {
            continue;
        }
        if (evt.type == HIST_EVT_ABORT || evt.type == HIST_EVT_DISCONNECT) {
            return ACK_ABORTED;
        }
        if (evt.type != HIST_EVT_ACK) {
            continue;
        }

        uint16_t ack = evt.next_seq;
        if (ack == win_end) {
            *resume_out = win_end;
            return ACK_OK;
        }
        if (ack > win_start && ack < win_end) {
            /* 预留：若对端逐包累计 ACK，短暂等待至 win_end（当前 Mac 仅在窗口末尾/末包回 ACK） */
            if (!has_partial || (int16_t)(ack - best_partial) > 0) {
                best_partial = ack;
            }
            has_partial = true;
            grace_deadline = xTaskGetTickCount() + pdMS_TO_TICKS(HIST_ACK_GRACE_MS);
            continue;
        }
        if (ack <= win_start) {
            if ((uint32_t)ack > total_packets) {
                ack = (uint16_t)total_packets;
            }
            *resume_out = ack;
            return ACK_OK;
        }
        /* ack > win_end：对端序号越界，不能跳过未确认包，从当前窗口起点重发 */
        *resume_out = win_start;
        return ACK_OK;
    }
}

typedef struct {
    history_record_t recs[HIST_BATCH_MAX_RECS];
    uint32_t         start_idx; /* recs[0] 在整条传输中的记录偏移 */
    size_t           count;
    uint32_t         next_read_seq;
} hist_batch_buf_t;

static bool ensure_batch_for_packet(hist_batch_buf_t *b, const hist_job_t *job,
                                    uint32_t first_seq, uint32_t total,
                                    uint16_t pkt_seq, const uint32_t *pkt_first_seq)
{
    uint32_t rec_off = (uint32_t)pkt_seq * job->recs_per_pkt;
    if (rec_off >= b->start_idx && rec_off < b->start_idx + b->count) {
        return true;
    }

    uint32_t read_since;
    if (rec_off == b->start_idx + b->count && b->next_read_seq > 0U) {
        read_since = b->next_read_seq;
    } else if (pkt_seq < HIST_MAX_PACKETS && pkt_first_seq && pkt_first_seq[pkt_seq] != 0U) {
        /* 跨窗口回退重发：用该包首次发送时的真实首条 seq 定位，兼容 Flash 坏块空洞 */
        read_since = pkt_first_seq[pkt_seq];
    } else {
        read_since = first_seq + rec_off;
    }

    size_t want = total - rec_off;
    if (want > HIST_BATCH_MAX_RECS) {
        want = HIST_BATCH_MAX_RECS;
    }
    size_t got = history_store_read_batch(read_since, job->snapshot_latest_seq, b->recs, want);
    if (got == 0U) {
        return false;
    }
    b->start_idx = rec_off;
    b->count = got;
    b->next_read_seq = b->recs[got - 1U].seq + 1U;
    return true;
}

static void history_worker_task(void *arg)
{
    (void)arg;
    hist_job_t job;
    if (lock_ble()) {
        job = s_job;
        unlock_ble();
    } else {
        vTaskDelete(NULL);
        return;
    }

    static hist_batch_buf_t s_batch; /* 单 worker 实例，静态分配避免占栈 */
    history_record_t count_tmp[HIST_BATCH_MAX_RECS];
    uint32_t first_seq = 0;
    uint32_t total = 0;
    uint32_t last_sent_seq = 0;
    uint8_t end_status = HIST_STATUS_OK;
    bool send_end = false;
    bool need_disconnect = false;

    /* 1. 计算起始 seq */
    uint32_t start_seq = job.since_seq;
    if (job.since_seq == 0U) {
        uint32_t back = (job.max_count > 0U) ? ((uint32_t)job.max_count - 1U) : 0U;
        start_seq = (job.snapshot_latest_seq > back) ? (job.snapshot_latest_seq - back) : 1U;
        if (job.oldest_seq > 0U && (int32_t)(start_seq - job.oldest_seq) < 0) {
            start_seq = job.oldest_seq;
        }
    }

    /* 2. 预扫描精确记录数与 first_seq（若存在 CRC 空洞且为最新 N 条查询则向前补足） */
    s_batch.start_idx = 0;
    s_batch.count = 0;
    s_batch.next_read_seq = 0;

    if (job.max_count > 0U && job.snapshot_latest_seq > 0U &&
        (int32_t)(start_seq - job.snapshot_latest_seq) <= 0) {
        for (int attempt = 0; attempt < 4; attempt++) {
            total = 0;
            first_seq = 0;
            s_batch.count = 0;
            s_batch.start_idx = 0;
            s_batch.next_read_seq = 0;
            uint32_t cur = start_seq;

            while (total < job.max_count) {
                if (is_aborted(job.conn_handle)) {
                    goto out;
                }
                size_t want = (size_t)(job.max_count - total);
                if (want > HIST_BATCH_MAX_RECS) {
                    want = HIST_BATCH_MAX_RECS;
                }
                history_record_t *dst = (total == 0U) ? s_batch.recs : count_tmp;
                size_t got = history_store_read_batch(cur, job.snapshot_latest_seq, dst, want);
                if (got == 0U) {
                    break;
                }
                if (total == 0U) {
                    first_seq = dst[0].seq;
                    s_batch.count = got;
                    s_batch.next_read_seq = dst[got - 1U].seq + 1U;
                }
                total += (uint32_t)got;
                cur = dst[got - 1U].seq + 1U;
            }

            if (job.since_seq == 0U && total < job.max_count &&
                job.oldest_seq > 0U && (int32_t)(start_seq - job.oldest_seq) > 0) {
                uint32_t deficit = (uint32_t)job.max_count - total;
                uint32_t min_start = job.oldest_seq;
                start_seq = (start_seq - min_start > deficit) ? (start_seq - deficit) : min_start;
                continue;
            }
            break;
        }
    }

    /* 3. 发送 Header Notify (24B) */
    {
        uint8_t hdr[24];
        hdr[0] = HIST_CMD_READ_HISTORY;
        hdr[1] = HIST_STATUS_OK;
        hist_put_le16(hdr + 2, (uint16_t)total);
        hist_put_le32(hdr + 4, (total > 0U) ? first_seq : 0U);
        hist_put_le32(hdr + 8, job.snapshot_latest_seq);
        hist_put_le32(hdr + 12, job.boot_first_seq);
        hist_put_le32(hdr + 16, job.epoch_now);
        hist_put_le32(hdr + 20, job.uptime_now);
        if (!notify_with_retry(job.conn_handle, hdr, sizeof(hdr))) {
            if (!is_aborted(job.conn_handle)) {
                need_disconnect = true;
            }
            goto out;
        }
    }

    if (total == 0U) {
        /* count==0 直接结束，不发 END */
        ESP_LOGI(TAG, "READ_HISTORY since=%lu -> count=0", (unsigned long)job.since_seq);
        need_disconnect = true;
        goto out;
    }

    ESP_LOGI(TAG, "READ_HISTORY since=%lu max=%u -> count=%lu first=%lu latest=%lu rpp=%u",
             (unsigned long)job.since_seq, (unsigned)job.max_count,
             (unsigned long)total, (unsigned long)first_seq,
             (unsigned long)job.snapshot_latest_seq, (unsigned)job.recs_per_pkt);

    /* 4. 按 4 包窗口发送 Data Notify 并等待 ACK */
    {
        static uint32_t s_pkt_first_seq[HIST_MAX_PACKETS]; /* 单 worker 实例，静态分配 */
        uint32_t total_packets = (total + job.recs_per_pkt - 1U) / job.recs_per_pkt;
        uint16_t pkt_seq = 0;
        int window_retries = 0;
        if (total_packets > HIST_MAX_PACKETS) {
            end_status = HIST_STATUS_UNAVAILABLE;
            need_disconnect = true;
            goto out;
        }
        memset(s_pkt_first_seq, 0, total_packets * sizeof(s_pkt_first_seq[0]));

        while ((uint32_t)pkt_seq < total_packets) {
            uint16_t win_start = pkt_seq;
            uint32_t we = (uint32_t)win_start + HIST_WINDOW_PACKETS;
            uint16_t win_end = (we > total_packets) ? (uint16_t)total_packets : (uint16_t)we;

            for (uint16_t p = win_start; p < win_end; p++) {
                if (is_aborted(job.conn_handle)) {
                    goto out;
                }
                if (!ensure_batch_for_packet(&s_batch, &job, first_seq, total, p, s_pkt_first_seq)) {
                    ESP_LOGW(TAG, "batch reload failed at pkt=%u", (unsigned)p);
                    end_status = HIST_STATUS_BUSY;
                    send_end = (last_sent_seq > 0U);
                    need_disconnect = true;
                    goto out;
                }
                uint32_t idx = (uint32_t)p * job.recs_per_pkt - s_batch.start_idx;
                size_t avail = s_batch.count - idx;
                uint8_t cnt = (avail > job.recs_per_pkt) ? job.recs_per_pkt : (uint8_t)avail;
                s_pkt_first_seq[p] = s_batch.recs[idx].seq;

                uint8_t pkt[4U + HIST_MAX_RECS_PER_PKT * HISTORY_RECORD_SIZE];
                pkt[0] = HIST_CMD_DATA;
                hist_put_le16(pkt + 1, p);
                pkt[3] = cnt;
                for (uint8_t i = 0; i < cnt; i++) {
                    history_record_encode(&s_batch.recs[idx + i],
                                          pkt + 4U + (size_t)i * HISTORY_RECORD_SIZE);
                }
                if (!notify_with_retry(job.conn_handle, pkt,
                                       4U + (size_t)cnt * HISTORY_RECORD_SIZE)) {
                    if (!is_aborted(job.conn_handle)) {
                        end_status = HIST_STATUS_BUSY;
                        send_end = (last_sent_seq > 0U);
                        need_disconnect = true;
                    }
                    goto out;
                }
                last_sent_seq = s_batch.recs[idx + cnt - 1U].seq;
            }

            uint16_t resume_seq = win_end;
            int arc = wait_window_ack(job.conn_handle, win_start, win_end,
                                      total_packets, &resume_seq);
            if (arc == ACK_ABORTED) {
                ESP_LOGW(TAG, "sync aborted at pkt=%u", (unsigned)win_start);
                goto out;
            }
            if (arc == ACK_TIMEOUT) {
                ESP_LOGW(TAG, "ACK timeout at window [%u,%u)", (unsigned)win_start, (unsigned)win_end);
                end_status = HIST_STATUS_BUSY;
                send_end = true;
                need_disconnect = true;
                goto out;
            }
            if (resume_seq < win_end) {
                window_retries++;
                ESP_LOGW(TAG, "go-back-N resend from pkt=%u (retry %d)",
                         (unsigned)resume_seq, window_retries);
                if (window_retries > HIST_MAX_WINDOW_RETRIES) {
                    end_status = HIST_STATUS_BUSY;
                    send_end = true;
                    need_disconnect = true;
                    goto out;
                }
            } else {
                window_retries = 0;
            }
            pkt_seq = resume_seq;
        }
    }

    /* 5. 全部窗口 ACK 后发送 END [0x14][status=0][last_seq_u32] */
    end_status = HIST_STATUS_OK;
    send_end = true;
    need_disconnect = true;

out:
    if (send_end && !is_aborted(job.conn_handle)) {
        uint8_t end_pkt[6];
        end_pkt[0] = HIST_CMD_END;
        end_pkt[1] = end_status;
        hist_put_le32(end_pkt + 2, last_sent_seq);
        (void)notify_with_retry(job.conn_handle, end_pkt, sizeof(end_pkt));
        ESP_LOGI(TAG, "END status=%u last_seq=%lu", (unsigned)end_status,
                 (unsigned long)last_sent_seq);
    }

    if (lock_ble()) {
        s_state = HIST_BLE_IDLE;
        s_worker_task = NULL;
        s_abort = false;
        unlock_ble();
    }
    if (need_disconnect) {
        schedule_deferred_disconnect(job.conn_handle);
    }
    vTaskDelete(NULL);
}

/* ---------------- 公开 API ---------------- */

void history_ble_init(void)
{
    if (!s_mutex) {
        s_mutex = xSemaphoreCreateMutex();
    }
    if (!s_evt_queue) {
        s_evt_queue = xQueueCreate(HIST_EVT_QUEUE_LEN, sizeof(hist_evt_t));
    }
    if (!s_disc_timer) {
        const esp_timer_create_args_t cfg = {
            .callback = deferred_disconnect_cb,
            .arg = NULL,
            .dispatch_method = ESP_TIMER_TASK,
            .name = "hist_disc",
            .skip_unhandled_events = true,
        };
        (void)esp_timer_create(&cfg, &s_disc_timer);
    }
    s_state = HIST_BLE_IDLE;
    s_abort = false;
    s_conn = BLE_HS_CONN_HANDLE_NONE;
    s_worker_task = NULL;
}

bool history_ble_is_active(void)
{
    return s_state == HIST_BLE_SENDING;
}

void history_ble_cancel_deferred_disconnect(void)
{
    cancel_deferred_disconnect();
}

void history_ble_on_disconnect(void)
{
    cancel_deferred_disconnect();
    bool was_sending = false;
    if (lock_ble()) {
        s_conn = BLE_HS_CONN_HANDLE_NONE;
        if (s_state == HIST_BLE_SENDING) {
            s_abort = true;
            was_sending = true;
        }
        unlock_ble();
    }
    if (was_sending) {
        ESP_LOGW(TAG, "BLE disconnected during history sync, aborting");
        signal_worker(HIST_EVT_DISCONNECT, 0);
    }
}

static int handle_time_sync(uint16_t conn_handle, const uint8_t *data, size_t len)
{
    if (len < 5U) {
        return -1;
    }
    cancel_deferred_disconnect();
    if (lock_ble()) {
        s_conn = conn_handle;
        unlock_ble();
    }

    uint32_t epoch = hist_get_le32(data + 1);
    bool ok = false;
    if (history_store_available()) {
        ok = history_store_sync_time(epoch);
    }

    history_status_t st;
    history_store_get_status(&st);

    uint8_t resp[18];
    resp[0] = HIST_CMD_TIME_SYNC;
    resp[1] = ok ? HIST_STATUS_OK : HIST_STATUS_UNAVAILABLE;
    hist_put_le32(resp + 2, st.epoch_now);
    hist_put_le32(resp + 6, st.uptime_now);
    hist_put_le32(resp + 10, st.boot_first_seq);
    hist_put_le32(resp + 14, st.latest_seq);
    (void)gatt_miot_notify_history(resp, sizeof(resp));
    return 0;
}

static int handle_read_history(uint16_t conn_handle, const uint8_t *data, size_t len)
{
    if (len < 7U) {
        return -1;
    }
    if (!s_mutex || !s_evt_queue) {
        history_ble_init();
    }

    uint32_t since_seq = hist_get_le32(data + 1);
    uint16_t max_count = hist_get_le16(data + 5);
    if (max_count > HIST_MAX_RECORDS_PER_REQ) {
        max_count = HIST_MAX_RECORDS_PER_REQ;
    }

    history_status_t st;
    history_store_get_status(&st);

    /* 先判忙：OTA 进行中即使无 history 分区也不能排定延迟断连去打断 OTA */
    if (ota_ble_is_active() || history_ble_is_active()) {
        send_read_header_direct(HIST_STATUS_BUSY, 0, 0, &st);
        return 0;
    }

    if (!st.available) {
        send_read_header_direct(HIST_STATUS_UNAVAILABLE, 0, 0, &st);
        if (lock_ble()) {
            s_conn = conn_handle;
            unlock_ble();
        }
        schedule_deferred_disconnect(conn_handle);
        return 0;
    }

    /* since_seq > latest_seq + 1：游标超出范围，通知 Mac 重置游标 */
    if (since_seq > 0U && (uint64_t)since_seq > (uint64_t)st.latest_seq + 1ULL) {
        send_read_header_direct(HIST_STATUS_CURSOR_RESET, 0, 0, &st);
        if (lock_ble()) {
            s_conn = conn_handle;
            unlock_ble();
        }
        schedule_deferred_disconnect(conn_handle);
        return 0;
    }

    /* 动态计算每包记录数：min(6, (att_mtu - 7) / 24)，<1 回 status=2 */
    uint16_t mtu = ble_att_mtu(conn_handle);
    uint16_t rpp = (mtu >= 7U + HISTORY_RECORD_SIZE)
                       ? (uint16_t)((mtu - 7U) / HISTORY_RECORD_SIZE)
                       : 0U;
    if (rpp > HIST_MAX_RECS_PER_PKT) {
        rpp = HIST_MAX_RECS_PER_PKT;
    }
    if (rpp < 1U) {
        ESP_LOGW(TAG, "MTU too small (%u), cannot fit history record", (unsigned)mtu);
        send_read_header_direct(HIST_STATUS_BUSY, 0, 0, &st);
        if (lock_ble()) {
            s_conn = conn_handle;
            unlock_ble();
        }
        schedule_deferred_disconnect(conn_handle);
        return 0;
    }

    cancel_deferred_disconnect();

    bool started = false;
    if (lock_ble()) {
        if (s_state == HIST_BLE_IDLE) {
            s_job.conn_handle         = conn_handle;
            s_job.max_count           = max_count;
            s_job.recs_per_pkt        = (uint8_t)rpp;
            s_job.since_seq           = since_seq;
            s_job.snapshot_latest_seq = st.latest_seq;
            s_job.oldest_seq          = st.oldest_seq;
            s_job.boot_first_seq      = st.boot_first_seq;
            s_job.epoch_now           = st.epoch_now;
            s_job.uptime_now          = st.uptime_now;
            s_conn                    = conn_handle;
            s_abort                   = false;
            s_state                   = HIST_BLE_SENDING;
            xQueueReset(s_evt_queue);
            if (xTaskCreate(history_worker_task, "hist_ble", HIST_WORKER_STACK,
                            NULL, HIST_WORKER_PRIO, &s_worker_task) == pdPASS) {
                started = true;
            } else {
                s_state = HIST_BLE_IDLE;
                s_worker_task = NULL;
            }
        }
        unlock_ble();
    }

    if (!started) {
        ESP_LOGE(TAG, "failed to start history worker");
        send_read_header_direct(HIST_STATUS_BUSY, 0, 0, &st);
        schedule_deferred_disconnect(conn_handle);
    }
    return 0;
}

int history_ble_on_write(uint16_t conn_handle, const uint8_t *data, size_t len)
{
    if (!data || len < 1U) {
        return -1;
    }
    if (!s_mutex || !s_evt_queue) {
        history_ble_init();
    }

    switch (data[0]) {
    case HIST_CMD_TIME_SYNC:
        return handle_time_sync(conn_handle, data, len);

    case HIST_CMD_READ_HISTORY:
        return handle_read_history(conn_handle, data, len);

    case HIST_CMD_ACK: {
        if (len < 3U) {
            return -1;
        }
        uint16_t next_seq = hist_get_le16(data + 1);
        bool deliver = false;
        if (lock_ble()) {
            deliver = (s_state == HIST_BLE_SENDING && s_conn == conn_handle);
            unlock_ble();
        }
        if (deliver) {
            signal_worker(HIST_EVT_ACK, next_seq);
        }
        return 0;
    }

    case HIST_CMD_ABORT: {
        bool was_sending = false;
        if (lock_ble()) {
            s_conn = conn_handle;
            if (s_state == HIST_BLE_SENDING) {
                s_abort = true;
                was_sending = true;
            }
            unlock_ble();
        }
        if (was_sending) {
            ESP_LOGW(TAG, "ABORT received from Mac");
            signal_worker(HIST_EVT_ABORT, 0);
        }
        return 0;
    }

    default:
        return -1;
    }
}
