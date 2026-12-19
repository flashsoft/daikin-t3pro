#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "esp_flash.h"
#include "esp_flash_encrypt.h"
#include "esp_partition.h"
#include "history_store.h"

#define PART_SIZE (224U * 4096U) /* 与真实 history 分区一致：896KiB */
#define TAIL_ADDR 0x320000U

static uint8_t g_flash[PART_SIZE];
static bool g_has_history_part = true;
static int64_t g_mono_us;
static uint32_t g_flash_size = 0x400000U;
static bool g_encrypted = false;
static esp_flash_t g_chip;
esp_flash_t *esp_flash_default_chip = &g_chip;

static esp_partition_t g_history_part = {
    .flash_chip = &g_chip, .type = ESP_PARTITION_TYPE_DATA, .subtype = 0x40,
    .address = TAIL_ADDR, .size = PART_SIZE, .erase_size = 4096, .label = "history",
};

/* 模拟 v1.1.7 双 OTA 分区表：ota_1 恰好结束于 0x320000，尾部空闲 */
static esp_partition_t g_table[8];
static size_t g_table_len;
static size_t g_iter_idx;

static void load_v117_table(void)
{
    memset(g_table, 0, sizeof(g_table));
    g_table[0] = (esp_partition_t){ .address = 0x9000,   .size = 0x6000,   .label = "nvs" };
    g_table[1] = (esp_partition_t){ .address = 0xF000,   .size = 0x2000,   .label = "otadata" };
    g_table[2] = (esp_partition_t){ .address = 0x11000,  .size = 0x1000,   .label = "phy_init" };
    g_table[3] = (esp_partition_t){ .address = 0x20000,  .size = 0x180000, .label = "ota_0" };
    g_table[4] = (esp_partition_t){ .address = 0x1A0000, .size = 0x180000, .label = "ota_1" };
    g_table_len = 5;
}

int64_t esp_timer_get_time(void) { return g_mono_us; }
bool esp_flash_encryption_enabled(void) { return g_encrypted; }

esp_err_t esp_flash_get_size(esp_flash_t *chip, uint32_t *out_size)
{
    assert(chip == NULL || chip == &g_chip);
    *out_size = g_flash_size;
    return ESP_OK;
}

const esp_partition_t *esp_partition_find_first(esp_partition_type_t type, esp_partition_subtype_t subtype, const char *label)
{
    (void)type; (void)subtype;
    return (g_has_history_part && strcmp(label, "history") == 0) ? &g_history_part : NULL;
}

static struct esp_partition_iterator_opaque_ { int tag; } g_iter;

esp_partition_iterator_t esp_partition_find(esp_partition_type_t type, esp_partition_subtype_t subtype, const char *label)
{
    (void)type; (void)subtype; (void)label;
    g_iter_idx = 0;
    return g_table_len > 0 ? &g_iter : NULL;
}

esp_partition_iterator_t esp_partition_next(esp_partition_iterator_t iterator)
{
    assert(iterator == &g_iter);
    g_iter_idx++;
    return g_iter_idx < g_table_len ? &g_iter : NULL;
}

const esp_partition_t *esp_partition_get(esp_partition_iterator_t iterator)
{
    assert(iterator == &g_iter && g_iter_idx < g_table_len);
    return &g_table[g_iter_idx];
}

void esp_partition_iterator_release(esp_partition_iterator_t iterator) { assert(iterator == &g_iter); }

static size_t backing_offset(const esp_partition_t *p, size_t offset, size_t len)
{
    /* 伪分区必须带有效 flash_chip 与 4KB erase_size，且位于 0x320000 尾部 */
    assert(p->flash_chip == &g_chip);
    assert(p->erase_size == 4096);
    assert(!p->encrypted && !p->readonly);
    assert(p->address == TAIL_ADDR && offset + len <= p->size && offset + len <= sizeof(g_flash));
    return offset;
}

esp_err_t esp_partition_read(const esp_partition_t *p, size_t offset, void *dst, size_t len)
{
    size_t off = backing_offset(p, offset, len);
    memcpy(dst, g_flash + off, len);
    return ESP_OK;
}

esp_err_t esp_partition_write(const esp_partition_t *p, size_t offset, const void *src, size_t len)
{
    size_t off = backing_offset(p, offset, len);
    const uint8_t *s = src;
    for (size_t i = 0; i < len; i++) {
        assert((g_flash[off + i] & s[i]) == s[i]); /* NOR 只能 1 -> 0 */
        g_flash[off + i] &= s[i];
    }
    return ESP_OK;
}

esp_err_t esp_partition_erase_range(const esp_partition_t *p, size_t offset, size_t len)
{
    if (offset % 4096 != 0 || len % 4096 != 0) return ESP_FAIL;
    size_t off = backing_offset(p, offset, len);
    memset(g_flash + off, 0xFF, len);
    return ESP_OK;
}

int main(void)
{
    memset(g_flash, 0xFF, sizeof(g_flash));
    load_v117_table();
    g_mono_us = 0;
    assert(history_store_init());
    assert(history_store_available());

    history_status_t st;
    history_store_get_status(&st);
    assert(st.available && !st.time_synced);
    assert(st.latest_seq == 0 && st.boot_first_seq == 1);

    /* 未校时：记录开机秒数、清 time_valid、PM 无效存 0xFFFF */
    g_mono_us = 40LL * 1000000LL;
    assert(history_store_record(235, 500, 640, 12, 18,
                                HISTORY_FLAG_TH_VALID | HISTORY_FLAG_CO2_VALID, 0x03));
    history_record_t out[4];
    assert(history_store_read_batch(1, 0, out, 4) == 1);
    assert(out[0].seq == 1 && out[0].timestamp == 40);
    assert((out[0].flags & HISTORY_FLAG_TIME_VALID) == 0);
    assert(out[0].pm25 == 0xFFFF && out[0].pm10 == 0xFFFF);

    /* 校时后再重启：RAM 状态重置，Flash 保留；新开机 uptime 从 5s 开始 */
    g_mono_us = 100LL * 1000000LL;
    assert(history_store_sync_time(1760000000U));
    assert(history_store_time_synced());
    g_mono_us = 5LL * 1000000LL;
    assert(history_store_init());

    /* 关键回归：重启后、首条新记录写入前，boot_first_seq 必须已是 next_seq(=2)，且未校时 */
    history_store_get_status(&st);
    assert(st.latest_seq == 1);
    assert(st.boot_first_seq == 2);
    assert(!st.time_synced);
    assert(!history_store_sync_time(1000U));

    g_mono_us = 600LL * 1000000LL;
    assert(history_store_sync_time(1760000000U));
    assert(history_store_record(240, 510, 650, 15, 20,
                                HISTORY_FLAG_TH_VALID | HISTORY_FLAG_CO2_VALID | HISTORY_FLAG_PM_VALID, 0x07));
    assert(history_store_read_batch(2, 0, out, 4) == 1);
    assert(out[0].seq == 2 && out[0].seq >= st.boot_first_seq);
    assert((out[0].flags & HISTORY_FLAG_TIME_VALID) != 0);
    assert(out[0].timestamp == 1760000000U && out[0].pm25 == 15 && out[0].pm10 == 20);
    g_mono_us = 1200LL * 1000000LL;
    assert(history_store_epoch_now() == 1760000600U);

    /* 纯函数边界：范围检查与重叠判断 */
    assert(history_range_within_flash(0x320000U, 0xE0000U, 0x400000U));
    assert(!history_range_within_flash(0x320000U, 0xE0000U, 0x200000U));
    assert(!history_range_overlaps(0x320000U, 0xE0000U, 0x1A0000U, 0x180000U)); /* 紧邻不重叠 */
    assert(history_range_overlaps(0x320000U, 0xE0000U, 0x300000U, 0x40000U));   /* 跨起点 */
    assert(history_range_overlaps(0x320000U, 0xE0000U, 0x3FF000U, 0x1000U));    /* 落在内部 */

    /* 旧 v1.1.7 分区表无 history 项、但 4MB 尾部空闲：应回退使用尾部且保留已有数据 */
    g_has_history_part = false;
    memset(g_flash, 0xFF, sizeof(g_flash));
    g_mono_us = 60LL * 1000000LL;
    assert(history_store_init());
    assert(history_store_available());
    assert(history_store_record(250, 520, 700, 9, 11,
                                HISTORY_FLAG_TH_VALID | HISTORY_FLAG_CO2_VALID | HISTORY_FLAG_PM_VALID, 0x07));
    assert(history_store_read_batch(1, 0, out, 4) == 1 && out[0].co2_ppm == 700);

    /* 有分区占用尾部 -> 安全拒绝 */
    g_table[5] = (esp_partition_t){ .address = 0x300000, .size = 0x40000, .label = "big_data" };
    g_table_len = 6;
    assert(!history_store_init());
    assert(!history_store_available());
    g_table_len = 5;

    /* Flash 小于 4MB -> 安全拒绝 */
    g_flash_size = 0x200000U;
    assert(!history_store_init());
    g_flash_size = 0x400000U;

    /* 启用 Flash 加密 -> 安全拒绝 */
    g_encrypted = true;
    assert(!history_store_init());
    assert(!history_store_record(1, 1, 1, 1, 1, 0, 0));
    g_encrypted = false;

    puts("test_history_store: all assertions passed");
    return 0;
}
