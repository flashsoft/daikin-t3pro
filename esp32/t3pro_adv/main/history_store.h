/**
 * @file history_store.h
 * @brief 历史记录存储 ESP-IDF 适配层（esp_partition "history" + FreeRTOS mutex + esp_timer）
 */
#ifndef HISTORY_STORE_H
#define HISTORY_STORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "history_log.h" /* history_record_t / flags / history_record_encode / decode */

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool     available;
    bool     time_synced;
    uint32_t epoch_now;
    uint32_t uptime_now;
    uint32_t boot_first_seq;
    uint32_t latest_seq;
    uint32_t oldest_seq;
} history_status_t;

/** 初始化 history 分区与循环日志；缺分区或初始化失败时安全降级为 unavailable（返回 false） */
bool history_store_init(void);

/** 分区与日志是否可用 */
bool history_store_available(void);

/** 蓝牙校时（合法范围 1704067200..4102444800，即 2024-01-01..2100-01-01 UTC） */
bool history_store_sync_time(uint32_t epoch_sec);

/** 本次启动是否已校时 */
bool history_store_time_synced(void);

/** 当前 Unix UTC 秒（未校时返回 0；基于 esp_timer_get_time 单调推算） */
uint32_t history_store_epoch_now(void);

/** 读取运行状态快照 */
void history_store_get_status(history_status_t *out);

/**
 * 追加一条历史记录（内部分配 seq/timestamp）：
 *   - 已校时：timestamp = epoch_now，置位 HISTORY_FLAG_TIME_VALID；
 *   - 未校时：清除 HISTORY_FLAG_TIME_VALID，timestamp = uptime 秒；
 *   - 未置位 HISTORY_FLAG_PM_VALID 时 pm25/pm10 存为 0xFFFF；
 *   - 本次启动首条成功记录的 seq 记为 boot_first_seq。
 */
bool history_store_record(int16_t temp_x10, uint16_t hum_x10, uint16_t co2_ppm,
                          uint16_t pm25, uint16_t pm10, uint8_t flags, uint8_t health);

/**
 * 批量读取历史记录（按 seq 升序；持锁期间仅做 Flash 读取，不调用外部回调或阻塞 BLE）：
 *   since_seq == 0：取不超过 snapshot_latest_seq 的最新 max_count 条；
 *   since_seq >  0：取 seq >= since_seq 且不超过 snapshot_latest_seq 的最旧 max_count 条；
 *   snapshot_latest_seq == 0 表示使用当前 latest_seq。
 */
size_t history_store_read_batch(uint32_t since_seq, uint32_t snapshot_latest_seq,
                                history_record_t *out, size_t max_count);

#ifdef __cplusplus
}
#endif
#endif /* HISTORY_STORE_H */
