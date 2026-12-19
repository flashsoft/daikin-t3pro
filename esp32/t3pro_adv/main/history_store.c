/**
 * @file history_store.c
 * @brief 历史记录存储 ESP-IDF 适配层实现
 */
#include "history_store.h"

#include <string.h>

#include "esp_flash.h"
#include "esp_flash_encrypt.h"
#include "esp_log.h"
#include "esp_partition.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"

static const char *TAG = "HIST_STORE";

#define HISTORY_PART_LABEL  "history"

static SemaphoreHandle_t      s_mutex;
static const esp_partition_t *s_part;
static esp_partition_t        s_tail_part;
static history_log_t          s_log;

static bool                   s_time_synced;
static uint32_t               s_sync_epoch;
static int64_t                s_sync_mono_us;
static uint32_t               s_boot_first_seq;

/* ---------------- esp_partition 回调适配 ---------------- */

static int part_read(void *ctx, uint32_t offset, void *dst, size_t len)
{
    const esp_partition_t *p = (const esp_partition_t *)ctx;
    return (esp_partition_read(p, offset, dst, len) == ESP_OK) ? 0 : -1;
}

static int part_write(void *ctx, uint32_t offset, const void *src, size_t len)
{
    const esp_partition_t *p = (const esp_partition_t *)ctx;
    return (esp_partition_write(p, offset, src, len) == ESP_OK) ? 0 : -1;
}

static int part_erase(void *ctx, uint32_t offset, size_t len)
{
    const esp_partition_t *p = (const esp_partition_t *)ctx;
    return (esp_partition_erase_range(p, offset, len) == ESP_OK) ? 0 : -1;
}

/* ---------------- 内部时间辅助（除 uptime_now 外需持锁调用） ---------------- */

static uint32_t uptime_now_sec(void)
{
    int64_t us = esp_timer_get_time();
    if (us < 0) {
        us = 0;
    }
    return (uint32_t)(us / 1000000LL);
}

static uint32_t epoch_now_locked(void)
{
    if (!s_time_synced) {
        return 0;
    }
    int64_t delta_us = esp_timer_get_time() - s_sync_mono_us;
    if (delta_us < 0) {
        delta_us = 0;
    }
    return s_sync_epoch + (uint32_t)(delta_us / 1000000LL);
}

static bool lock_store(void)
{
    if (!s_mutex) {
        return false;
    }
    return xSemaphoreTake(s_mutex, portMAX_DELAY) == pdTRUE;
}

static void unlock_store(void)
{
    if (s_mutex) {
        xSemaphoreGive(s_mutex);
    }
}

/**
 * 旧分区表（如 v1.1.7 双 OTA）未登记 history 分区时，校验 4MB Flash 尾部 0x320000..0x400000
 * 确实空闲后构造等价伪分区，使蓝牙 OTA 升级即可启用历史同步，无需改写分区表。
 * 地址/大小/格式与新 partitions.csv 的 history 分区一致，日后有线刷新分区表可无缝沿用数据。
 */
static const esp_partition_t *find_fallback_tail(void)
{
    if (esp_flash_encryption_enabled()) {
        ESP_LOGW(TAG, "flash encryption enabled, tail fallback disabled");
        return NULL;
    }
    uint32_t flash_size = 0;
    if (esp_flash_get_size(NULL, &flash_size) != ESP_OK ||
        !history_range_within_flash(HISTORY_FALLBACK_OFFSET, HISTORY_FALLBACK_SIZE, flash_size)) {
        ESP_LOGW(TAG, "flash size %lu cannot hold tail history region", (unsigned long)flash_size);
        return NULL;
    }

    esp_partition_iterator_t it = esp_partition_find(ESP_PARTITION_TYPE_ANY, ESP_PARTITION_SUBTYPE_ANY, NULL);
    while (it) {
        const esp_partition_t *p = esp_partition_get(it);
        if (history_range_overlaps(HISTORY_FALLBACK_OFFSET, HISTORY_FALLBACK_SIZE, p->address, p->size)) {
            ESP_LOGW(TAG, "tail region overlaps partition '%s' (0x%lx+0x%lx), fallback disabled",
                     p->label, (unsigned long)p->address, (unsigned long)p->size);
            esp_partition_iterator_release(it);
            return NULL;
        }
        it = esp_partition_next(it);
    }

    memset(&s_tail_part, 0, sizeof(s_tail_part));
    s_tail_part.flash_chip = esp_flash_default_chip;
    s_tail_part.type       = ESP_PARTITION_TYPE_DATA;
    s_tail_part.subtype    = 0x40;
    s_tail_part.address    = HISTORY_FALLBACK_OFFSET;
    s_tail_part.size       = HISTORY_FALLBACK_SIZE;
    s_tail_part.erase_size = HISTORY_SECTOR_SIZE;
    strncpy(s_tail_part.label, "history_raw", sizeof(s_tail_part.label) - 1);
    s_tail_part.encrypted  = false;
    s_tail_part.readonly   = false;
    return &s_tail_part;
}

/* ---------------- 公开 API ---------------- */

bool history_store_init(void)
{
    if (!s_mutex) {
        s_mutex = xSemaphoreCreateMutex();
        if (!s_mutex) {
            ESP_LOGE(TAG, "failed to create mutex");
            return false;
        }
    }

    if (!lock_store()) {
        return false;
    }

    s_boot_first_seq = 0;
    s_time_synced = false;
    s_sync_epoch = 0;
    s_sync_mono_us = 0;
    s_part = esp_partition_find_first(ESP_PARTITION_TYPE_DATA,
                                      ESP_PARTITION_SUBTYPE_ANY,
                                      HISTORY_PART_LABEL);
    if (!s_part) {
        s_part = find_fallback_tail();
    }
    if (!s_part) {
        ESP_LOGW(TAG, "partition '%s' not found and tail unavailable, history disabled", HISTORY_PART_LABEL);
        memset(&s_log, 0, sizeof(s_log));
        unlock_store();
        return false;
    }

    if (s_part->size < HISTORY_SECTOR_SIZE) {
        ESP_LOGE(TAG, "partition '%s' too small (%lu bytes)",
                 HISTORY_PART_LABEL, (unsigned long)s_part->size);
        memset(&s_log, 0, sizeof(s_log));
        s_part = NULL;
        unlock_store();
        return false;
    }

    int rc = history_log_init(&s_log, part_read, part_write, part_erase,
                              (void *)s_part, 0, s_part->size);
    if (rc != HISTORY_LOG_OK) {
        ESP_LOGE(TAG, "history_log_init failed rc=%d, history unavailable", rc);
        memset(&s_log, 0, sizeof(s_log));
        s_part = NULL;
        unlock_store();
        return false;
    }
    /* 本次开机第一条记录将分配的 seq：即使尚未写入新记录，也能区分上次开机的未校时数据 */
    s_boot_first_seq = s_log.next_seq;

    ESP_LOGI(TAG, "ready (%s @0x%lx): sectors=%lu cur_sector=%lu gen=%lu slot=%u oldest=%lu latest=%lu next=%lu",
             s_part->label, (unsigned long)s_part->address,
             (unsigned long)s_log.sector_count,
             (unsigned long)s_log.cur_sector,
             (unsigned long)s_log.cur_gen,
             (unsigned)s_log.cur_slot,
             (unsigned long)s_log.oldest_seq,
             (unsigned long)s_log.latest_seq,
             (unsigned long)s_log.next_seq);

    unlock_store();
    return true;
}

bool history_store_available(void)
{
    if (!lock_store()) {
        return false;
    }
    bool avail = s_log.available;
    unlock_store();
    return avail;
}

bool history_store_sync_time(uint32_t epoch_sec)
{
    if (epoch_sec < HISTORY_EPOCH_MIN || epoch_sec > HISTORY_EPOCH_MAX) {
        return false;
    }
    if (!lock_store()) {
        return false;
    }
    s_sync_epoch = epoch_sec;
    s_sync_mono_us = esp_timer_get_time();
    s_time_synced = true;
    unlock_store();
    ESP_LOGI(TAG, "time synced: epoch=%lu", (unsigned long)epoch_sec);
    return true;
}

bool history_store_time_synced(void)
{
    if (!lock_store()) {
        return false;
    }
    bool synced = s_time_synced;
    unlock_store();
    return synced;
}

uint32_t history_store_epoch_now(void)
{
    if (!lock_store()) {
        return 0;
    }
    uint32_t now = epoch_now_locked();
    unlock_store();
    return now;
}

void history_store_get_status(history_status_t *out)
{
    if (!out) {
        return;
    }
    memset(out, 0, sizeof(*out));
    out->uptime_now = uptime_now_sec();
    if (!lock_store()) {
        return;
    }
    out->available      = s_log.available;
    out->time_synced    = s_time_synced;
    out->epoch_now      = epoch_now_locked();
    out->uptime_now     = uptime_now_sec();
    out->boot_first_seq = s_boot_first_seq;
    out->latest_seq     = s_log.available ? s_log.latest_seq : 0;
    out->oldest_seq     = s_log.available ? s_log.oldest_seq : 0;
    unlock_store();
}

bool history_store_record(int16_t temp_x10, uint16_t hum_x10, uint16_t co2_ppm,
                          uint16_t pm25, uint16_t pm10, uint8_t flags, uint8_t health)
{
    if (!lock_store()) {
        return false;
    }
    if (!s_log.available) {
        unlock_store();
        return false;
    }

    history_record_t rec;
    memset(&rec, 0, sizeof(rec));
    uint8_t f = flags;
    if (s_time_synced) {
        rec.timestamp = epoch_now_locked();
        f |= HISTORY_FLAG_TIME_VALID;
    } else {
        rec.timestamp = uptime_now_sec();
        f &= (uint8_t)~HISTORY_FLAG_TIME_VALID;
    }
    if ((f & HISTORY_FLAG_PM_VALID) == 0U) {
        pm25 = HISTORY_PM_INVALID;
        pm10 = HISTORY_PM_INVALID;
    }

    rec.temp_x10 = temp_x10;
    rec.hum_x10  = hum_x10;
    rec.co2_ppm  = co2_ppm;
    rec.pm25     = pm25;
    rec.pm10     = pm10;
    rec.flags    = f;
    rec.health   = health;

    int rc = history_log_append(&s_log, &rec);
    if (rc == HISTORY_LOG_OK && s_boot_first_seq == 0U) {
        s_boot_first_seq = rec.seq;
    }
    unlock_store();

    if (rc != HISTORY_LOG_OK) {
        ESP_LOGW(TAG, "append failed rc=%d", rc);
        return false;
    }
    return true;
}

size_t history_store_read_batch(uint32_t since_seq, uint32_t snapshot_latest_seq,
                                history_record_t *out, size_t max_count)
{
    if (!out || max_count == 0U) {
        return 0;
    }
    if (!lock_store()) {
        return 0;
    }
    size_t n = 0;
    if (s_log.available) {
        n = history_log_read(&s_log, since_seq, snapshot_latest_seq, out, max_count);
    }
    unlock_store();
    return n;
}
