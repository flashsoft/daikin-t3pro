/**
 * @file history_log.h
 * @brief 掉电安全的纯 C 追加式循环历史日志（4KB 扇区，可主机编译测试）
 *
 * 扇区布局（4096B = 16B 头 + 170 × 24B 记录，全小端）：
 *   Header[16]:
 *     [0..1]   'H','S' (0x48, 0x53)
 *     [2]      version = 1
 *     [3]      0
 *     [4..7]   sector_gen u32 LE（从 1 递增，跨重启/回绕）
 *     [8..11]  first_seq  u32 LE（本扇区首条记录的 seq）
 *     [12..13] 0
 *     [14..15] CRC16 LE（对 [0..13]，CRC-16/CCITT-FALSE）
 *
 *   Record[24]:
 *     [0]      commit = 0x7E（先写 [1..23]，再单独把 [0] 从 0xFF 写成 0x7E 提交）
 *     [1]      flags（bit0 time_valid, bit1 pm_valid, bit2 th_valid, bit3 co2_valid）
 *     [2]      version = 1
 *     [3]      health
 *     [4..7]   seq u32 LE（从 1 单调递增，跨重启/回绕）
 *     [8..11]  timestamp u32 LE（time_valid 时为 Unix UTC 秒，否则为开机秒数）
 *     [12..13] temp_x10 i16 LE
 *     [14..15] hum_x10 u16 LE
 *     [16..17] co2 u16 LE
 *     [18..19] pm25 u16 LE（无效 0xFFFF）
 *     [20..21] pm10 u16 LE（无效 0xFFFF）
 *     [22..23] CRC16 LE（对 [1..21]，CRC-16/CCITT-FALSE）
 */
#ifndef HISTORY_LOG_H
#define HISTORY_LOG_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define HISTORY_SECTOR_SIZE         4096U
#define HISTORY_SECTOR_HEADER_SIZE  16U
#define HISTORY_RECORD_SIZE         24U
#define HISTORY_RECORDS_PER_SECTOR  170U

#define HISTORY_SECTOR_MAGIC_0      0x48U /* 'H' */
#define HISTORY_SECTOR_MAGIC_1      0x53U /* 'S' */
#define HISTORY_SECTOR_VERSION      1U

#define HISTORY_RECORD_COMMIT       0x7EU
#define HISTORY_RECORD_ERASED       0xFFU
#define HISTORY_RECORD_VERSION      1U

#define HISTORY_FLAG_TIME_VALID     0x01U /* bit0 */
#define HISTORY_FLAG_PM_VALID       0x02U /* bit1 */
#define HISTORY_FLAG_TH_VALID       0x04U /* bit2 */
#define HISTORY_FLAG_CO2_VALID      0x08U /* bit3 */

#define HISTORY_PM_INVALID          0xFFFFU

#define HISTORY_EPOCH_MIN           1704067200U /* 2024-01-01 00:00:00 UTC */
#define HISTORY_EPOCH_MAX           4102444800U /* 2100-01-01 00:00:00 UTC */

/* 旧分区表（如 v1.1.7 双 OTA，结束于 0x320000）未登记 history 分区时，可安全回退使用的 4MB 尾部空闲区 */
#define HISTORY_FALLBACK_OFFSET     0x320000U
#define HISTORY_FALLBACK_SIZE       0x0E0000U   /* 896KiB，结束于 0x400000 */

typedef enum {
    HISTORY_LOG_OK              =  0,
    HISTORY_LOG_ERR_INVALID     = -1,
    HISTORY_LOG_ERR_IO          = -2,
    HISTORY_LOG_ERR_UNAVAILABLE = -3,
} history_log_err_t;

typedef struct {
    uint32_t seq;
    uint32_t timestamp;
    int16_t  temp_x10;
    uint16_t hum_x10;
    uint16_t co2_ppm;
    uint16_t pm25;
    uint16_t pm10;
    uint8_t  flags;
    uint8_t  health;
} history_record_t;

/** Flash 回调：offset 为相对分区起点的字节偏移（已含 base_offset），返回 0 表示成功 */
typedef int (*history_flash_read_fn)(void *ctx, uint32_t offset, void *dst, size_t len);
typedef int (*history_flash_write_fn)(void *ctx, uint32_t offset, const void *src, size_t len);
typedef int (*history_flash_erase_fn)(void *ctx, uint32_t offset, size_t len);

typedef struct {
    history_flash_read_fn  read;
    history_flash_write_fn write;
    history_flash_erase_fn erase;
    void                  *ctx;
    uint32_t               base_offset;
    uint32_t               size;
    uint32_t               sector_count;

    bool                   available;
    uint32_t               cur_sector;  /* 当前活跃扇区索引 [0, sector_count) */
    uint32_t               cur_gen;     /* 当前活跃扇区 generation */
    uint16_t               cur_slot;    /* 下一条写入槽位 [0, 170]；170 表示已满 */
    uint32_t               next_seq;    /* 下一条待分配 seq（>=1） */
    uint32_t               latest_seq;  /* 最新有效记录 seq（空日志为 0） */
    uint32_t               oldest_seq;  /* 最旧有效记录 seq（空日志为 0） */
} history_log_t;

/** CRC-16/CCITT-FALSE（poly 0x1021, init 0xFFFF, 无反射, 无 xorout；"123456789"=0x29B1） */
uint16_t history_crc16_ccitt(const uint8_t *data, size_t len);

/** 将记录编码为 24B 原始 Flash 记录（含 commit=0x7E 与 CRC16） */
void history_record_encode(const history_record_t *rec, uint8_t out[24]);

/** 校验并解码 24B 原始 Flash 记录（检查 commit/ver/seq/CRC16），非法返回 false */
bool history_record_decode(const uint8_t in[24], history_record_t *rec);

/**
 * 初始化循环日志：扫描所有扇区头选最新有效 generation；
 * 空分区擦除 sector0 并写入 gen=1；扫描最新扇区跳过脏槽定位写位。
 */
int history_log_init(history_log_t *log,
                     history_flash_read_fn read_fn,
                     history_flash_write_fn write_fn,
                     history_flash_erase_fn erase_fn,
                     void *ctx,
                     uint32_t base_offset,
                     uint32_t size);

/**
 * 追加一条记录（自动分配 rec->seq = next_seq，成功后递增 next_seq/latest_seq）。
 * 先写 [1..23]，再单独写 [0]=0x7E 提交；扇区满时先擦下一扇区并写新头。
 */
int history_log_append(history_log_t *log, history_record_t *rec);

/**
 * 读取记录（按 seq 升序，自动过滤 CRC 损坏/未提交槽位）：
 *   since_seq == 0：取 seq <= snapshot_latest_seq 的最新 max_count 条；
 *   since_seq >  0：取 since_seq <= seq <= snapshot_latest_seq 的最旧 max_count 条。
 *   snapshot_latest_seq == 0 表示使用当前 latest_seq。
 */
size_t history_log_read(history_log_t *log,
                        uint32_t since_seq,
                        uint32_t snapshot_latest_seq,
                        history_record_t *out,
                        size_t max_count);

/** [offset, offset+size) 是否按 4KB 对齐且完全落在物理 Flash 容量内 */
bool history_range_within_flash(uint32_t offset, uint32_t size, uint32_t flash_size);

/** [offset, offset+size) 是否与分区 [part_addr, part_addr+part_size) 重叠（紧邻不算重叠） */
bool history_range_overlaps(uint32_t offset, uint32_t size, uint32_t part_addr, uint32_t part_size);

#ifdef __cplusplus
}
#endif
#endif /* HISTORY_LOG_H */
