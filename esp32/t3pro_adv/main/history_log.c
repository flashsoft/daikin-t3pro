/**
 * @file history_log.c
 * @brief 掉电安全的纯 C 追加式循环历史日志实现（无 ESP-IDF 依赖，可主机编译）
 *
 * 掉电安全要点：
 *   1. 记录两阶段提交：先写 [1..23]，再单独把 [0] 从 0xFF 写成 0x7E；
 *   2. 重启扫描最新扇区时遇全 0xFF 为空写位，遇半写/坏 CRC 脏槽跳过不覆写（NOR 仅 1->0）；
 *   3. 扇区满才擦下一扇区写新头（generation+1）：擦除/写头掉电时旧满扇区头仍有效，
 *      重启后继续以旧扇区为活跃扇区（cur_slot=170），下次追加自动重试轮换；
 *   4. 环形顺序不变式：从 (cur_sector + 1) % N 起按 +1 mod N 遍历即严格按时间从旧到新。
 */
#include "history_log.h"

#include <string.h>

#define READ_CHUNK_SLOTS  8U /* 每次批量读 8 条记录（192B），兼顾速度与栈占用 */

/* ---------------- 小端与 CRC ---------------- */

static uint16_t get_le16(const uint8_t *p)
{
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t get_le32(const uint8_t *p)
{
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static void put_le16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v & 0xFFU);
    p[1] = (uint8_t)((v >> 8) & 0xFFU);
}

static void put_le32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xFFU);
    p[1] = (uint8_t)((v >> 8) & 0xFFU);
    p[2] = (uint8_t)((v >> 16) & 0xFFU);
    p[3] = (uint8_t)((v >> 24) & 0xFFU);
}

uint16_t history_crc16_ccitt(const uint8_t *data, size_t len)
{
    uint16_t crc = 0xFFFFU;
    for (size_t i = 0; i < len; i++) {
        crc ^= (uint16_t)((uint16_t)data[i] << 8);
        for (int b = 0; b < 8; b++) {
            if ((crc & 0x8000U) != 0U) {
                crc = (uint16_t)((uint16_t)(crc << 1) ^ 0x1021U);
            } else {
                crc = (uint16_t)(crc << 1);
            }
        }
    }
    return crc;
}

/* ---------------- 记录与扇区头编解码 ---------------- */

void history_record_encode(const history_record_t *rec, uint8_t out[24])
{
    if (!rec || !out) {
        return;
    }
    out[0] = HISTORY_RECORD_COMMIT;
    out[1] = rec->flags;
    out[2] = HISTORY_RECORD_VERSION;
    out[3] = rec->health;
    put_le32(out + 4, rec->seq);
    put_le32(out + 8, rec->timestamp);
    put_le16(out + 12, (uint16_t)rec->temp_x10);
    put_le16(out + 14, rec->hum_x10);
    put_le16(out + 16, rec->co2_ppm);
    put_le16(out + 18, rec->pm25);
    put_le16(out + 20, rec->pm10);
    put_le16(out + 22, history_crc16_ccitt(out + 1, 21));
}

bool history_record_decode(const uint8_t in[24], history_record_t *rec)
{
    if (!in || !rec) {
        return false;
    }
    if (in[0] != HISTORY_RECORD_COMMIT || in[2] != HISTORY_RECORD_VERSION) {
        return false;
    }
    if (history_crc16_ccitt(in + 1, 21) != get_le16(in + 22)) {
        return false;
    }
    uint32_t seq = get_le32(in + 4);
    if (seq == 0U || seq == 0xFFFFFFFFU) {
        return false;
    }
    rec->flags     = in[1];
    rec->health    = in[3];
    rec->seq       = seq;
    rec->timestamp = get_le32(in + 8);
    rec->temp_x10  = (int16_t)get_le16(in + 12);
    rec->hum_x10   = get_le16(in + 14);
    rec->co2_ppm   = get_le16(in + 16);
    rec->pm25      = get_le16(in + 18);
    rec->pm10      = get_le16(in + 20);
    return true;
}

static bool slot_is_erased(const uint8_t raw[HISTORY_RECORD_SIZE])
{
    for (size_t i = 0; i < HISTORY_RECORD_SIZE; i++) {
        if (raw[i] != HISTORY_RECORD_ERASED) {
            return false;
        }
    }
    return true;
}

static void encode_sector_header(uint8_t hdr[HISTORY_SECTOR_HEADER_SIZE],
                                 uint32_t gen, uint32_t first_seq)
{
    hdr[0] = HISTORY_SECTOR_MAGIC_0;
    hdr[1] = HISTORY_SECTOR_MAGIC_1;
    hdr[2] = HISTORY_SECTOR_VERSION;
    hdr[3] = 0U;
    put_le32(hdr + 4, gen);
    put_le32(hdr + 8, first_seq);
    hdr[12] = 0U;
    hdr[13] = 0U;
    put_le16(hdr + 14, history_crc16_ccitt(hdr, 14));
}

static bool decode_sector_header(const uint8_t hdr[HISTORY_SECTOR_HEADER_SIZE],
                                 uint32_t *gen_out, uint32_t *first_seq_out)
{
    if (hdr[0] != HISTORY_SECTOR_MAGIC_0 || hdr[1] != HISTORY_SECTOR_MAGIC_1) {
        return false;
    }
    if (hdr[2] != HISTORY_SECTOR_VERSION || hdr[3] != 0U) {
        return false;
    }
    if (hdr[12] != 0U || hdr[13] != 0U) {
        return false;
    }
    if (history_crc16_ccitt(hdr, 14) != get_le16(hdr + 14)) {
        return false;
    }
    uint32_t gen = get_le32(hdr + 4);
    uint32_t first_seq = get_le32(hdr + 8);
    if (gen == 0U || gen == 0xFFFFFFFFU || first_seq == 0U || first_seq == 0xFFFFFFFFU) {
        return false;
    }
    if (gen_out) {
        *gen_out = gen;
    }
    if (first_seq_out) {
        *first_seq_out = first_seq;
    }
    return true;
}

/* ---------------- Flash 访问辅助 ---------------- */

static uint32_t sector_offset(const history_log_t *log, uint32_t sector)
{
    return log->base_offset + sector * HISTORY_SECTOR_SIZE;
}

static int read_sector_header(const history_log_t *log, uint32_t sector,
                              uint32_t *gen_out, uint32_t *first_seq_out, bool *valid_out)
{
    uint8_t hdr[HISTORY_SECTOR_HEADER_SIZE];
    if (log->read(log->ctx, sector_offset(log, sector), hdr, sizeof(hdr)) != 0) {
        return HISTORY_LOG_ERR_IO;
    }
    *valid_out = decode_sector_header(hdr, gen_out, first_seq_out);
    return HISTORY_LOG_OK;
}

static int read_slots_chunk(const history_log_t *log, uint32_t sector,
                            uint32_t start_slot, uint32_t count,
                            uint8_t *buf)
{
    uint32_t off = sector_offset(log, sector) + HISTORY_SECTOR_HEADER_SIZE +
                   start_slot * HISTORY_RECORD_SIZE;
    if (log->read(log->ctx, off, buf, (size_t)count * HISTORY_RECORD_SIZE) != 0) {
        return HISTORY_LOG_ERR_IO;
    }
    return HISTORY_LOG_OK;
}

static int erase_and_write_header(history_log_t *log, uint32_t sector,
                                  uint32_t gen, uint32_t first_seq)
{
    uint32_t off = sector_offset(log, sector);
    if (log->erase(log->ctx, off, HISTORY_SECTOR_SIZE) != 0) {
        return HISTORY_LOG_ERR_IO;
    }
    uint8_t hdr[HISTORY_SECTOR_HEADER_SIZE];
    encode_sector_header(hdr, gen, first_seq);
    if (log->write(log->ctx, off, hdr, sizeof(hdr)) != 0) {
        return HISTORY_LOG_ERR_IO;
    }
    /* 读回校验，确保新扇区头真正落盘后再切换活跃扇区 */
    uint8_t verify[HISTORY_SECTOR_HEADER_SIZE];
    if (log->read(log->ctx, off, verify, sizeof(verify)) != 0) {
        return HISTORY_LOG_ERR_IO;
    }
    if (memcmp(hdr, verify, sizeof(hdr)) != 0) {
        return HISTORY_LOG_ERR_IO;
    }
    return HISTORY_LOG_OK;
}

/* generation 比较（允许 u32 回绕的安全比较） */
static bool gen_newer(uint32_t a, uint32_t b)
{
    return (int32_t)(a - b) > 0;
}

/* 在指定扇区中从前向后找第一条有效记录 */
static int find_first_valid_in_sector(const history_log_t *log, uint32_t sector,
                                      uint32_t *seq_out, bool *found_out)
{
    uint8_t buf[READ_CHUNK_SLOTS * HISTORY_RECORD_SIZE];
    *found_out = false;
    for (uint32_t base = 0; base < HISTORY_RECORDS_PER_SECTOR; base += READ_CHUNK_SLOTS) {
        uint32_t cnt = HISTORY_RECORDS_PER_SECTOR - base;
        if (cnt > READ_CHUNK_SLOTS) {
            cnt = READ_CHUNK_SLOTS;
        }
        int rc = read_slots_chunk(log, sector, base, cnt, buf);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        bool chunk_all_erased = true;
        for (uint32_t i = 0; i < cnt; i++) {
            const uint8_t *raw = buf + i * HISTORY_RECORD_SIZE;
            if (slot_is_erased(raw)) {
                continue;
            }
            chunk_all_erased = false;
            history_record_t rec;
            if (history_record_decode(raw, &rec)) {
                *seq_out = rec.seq;
                *found_out = true;
                return HISTORY_LOG_OK;
            }
        }
        if (chunk_all_erased) {
            return HISTORY_LOG_OK;
        }
    }
    return HISTORY_LOG_OK;
}

/* 在指定扇区中从后向前找最后一条有效记录 */
static int find_last_valid_in_sector(const history_log_t *log, uint32_t sector,
                                     uint32_t *seq_out, bool *found_out)
{
    uint8_t buf[READ_CHUNK_SLOTS * HISTORY_RECORD_SIZE];
    *found_out = false;
    for (uint32_t end = HISTORY_RECORDS_PER_SECTOR; end > 0; ) {
        uint32_t start = (end > READ_CHUNK_SLOTS) ? (end - READ_CHUNK_SLOTS) : 0U;
        uint32_t cnt = end - start;
        int rc = read_slots_chunk(log, sector, start, cnt, buf);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        for (uint32_t i = cnt; i > 0; i--) {
            const uint8_t *raw = buf + (i - 1U) * HISTORY_RECORD_SIZE;
            if (slot_is_erased(raw)) {
                continue;
            }
            history_record_t rec;
            if (history_record_decode(raw, &rec)) {
                *seq_out = rec.seq;
                *found_out = true;
                return HISTORY_LOG_OK;
            }
        }
        end = start;
    }
    return HISTORY_LOG_OK;
}

/* 按环形时间顺序（最旧 -> 最新）刷新 oldest_seq */
static int refresh_oldest_seq(history_log_t *log)
{
    uint32_t n = log->sector_count;
    log->oldest_seq = 0;
    for (uint32_t step = 1; step <= n; step++) {
        uint32_t sector = (log->cur_sector + step) % n;
        uint32_t gen = 0, first_seq = 0;
        bool valid = false;
        int rc = read_sector_header(log, sector, &gen, &first_seq, &valid);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        if (!valid) {
            continue;
        }
        uint32_t seq = 0;
        bool found = false;
        rc = find_first_valid_in_sector(log, sector, &seq, &found);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        if (found) {
            log->oldest_seq = seq;
            return HISTORY_LOG_OK;
        }
    }
    return HISTORY_LOG_OK;
}

/* 活跃扇区无有效记录时，向旧扇区回查 latest_seq */
static int refresh_latest_before_cur(history_log_t *log)
{
    uint32_t n = log->sector_count;
    log->latest_seq = 0;
    for (uint32_t step = 1; step < n; step++) {
        uint32_t sector = (log->cur_sector + n - step) % n;
        uint32_t gen = 0, first_seq = 0;
        bool valid = false;
        int rc = read_sector_header(log, sector, &gen, &first_seq, &valid);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        if (!valid) {
            continue;
        }
        uint32_t seq = 0;
        bool found = false;
        rc = find_last_valid_in_sector(log, sector, &seq, &found);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        if (found) {
            log->latest_seq = seq;
            return HISTORY_LOG_OK;
        }
    }
    return HISTORY_LOG_OK;
}

/* 扫描活跃扇区：遇全 0xFF 为写位，脏槽跳过不覆写 */
static int scan_active_sector(history_log_t *log, uint32_t first_seq,
                              uint32_t *max_seq_out, bool *has_valid_out)
{
    uint8_t buf[READ_CHUNK_SLOTS * HISTORY_RECORD_SIZE];
    log->cur_slot = (uint16_t)HISTORY_RECORDS_PER_SECTOR;
    *max_seq_out = 0;
    *has_valid_out = false;

    for (uint32_t base = 0; base < HISTORY_RECORDS_PER_SECTOR; base += READ_CHUNK_SLOTS) {
        uint32_t cnt = HISTORY_RECORDS_PER_SECTOR - base;
        if (cnt > READ_CHUNK_SLOTS) {
            cnt = READ_CHUNK_SLOTS;
        }
        int rc = read_slots_chunk(log, log->cur_sector, base, cnt, buf);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        for (uint32_t i = 0; i < cnt; i++) {
            const uint8_t *raw = buf + i * HISTORY_RECORD_SIZE;
            uint32_t slot = base + i;
            if (slot_is_erased(raw)) {
                log->cur_slot = (uint16_t)slot;
                return HISTORY_LOG_OK;
            }
            history_record_t rec;
            if (history_record_decode(raw, &rec) && rec.seq >= first_seq) {
                if (!*has_valid_out || (int32_t)(rec.seq - *max_seq_out) > 0) {
                    *max_seq_out = rec.seq;
                }
                *has_valid_out = true;
            }
            /* 半写/坏 CRC 脏槽：跳过，绝不覆写 */
        }
    }
    return HISTORY_LOG_OK;
}

/* ---------------- 公开 API ---------------- */

int history_log_init(history_log_t *log,
                     history_flash_read_fn read_fn,
                     history_flash_write_fn write_fn,
                     history_flash_erase_fn erase_fn,
                     void *ctx,
                     uint32_t base_offset,
                     uint32_t size)
{
    if (!log) {
        return HISTORY_LOG_ERR_INVALID;
    }
    memset(log, 0, sizeof(*log));
    if (!read_fn || !write_fn || !erase_fn || size < HISTORY_SECTOR_SIZE) {
        return HISTORY_LOG_ERR_INVALID;
    }

    log->read = read_fn;
    log->write = write_fn;
    log->erase = erase_fn;
    log->ctx = ctx;
    log->base_offset = base_offset;
    log->size = size - (size % HISTORY_SECTOR_SIZE);
    log->sector_count = log->size / HISTORY_SECTOR_SIZE;
    log->available = false;

    /* 1. 扫描所有扇区头，选最新有效 generation */
    bool found_any = false;
    uint32_t best_sector = 0;
    uint32_t best_gen = 0;
    uint32_t best_first_seq = 1;

    for (uint32_t s = 0; s < log->sector_count; s++) {
        uint32_t gen = 0, first_seq = 0;
        bool valid = false;
        int rc = read_sector_header(log, s, &gen, &first_seq, &valid);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        if (!valid) {
            continue;
        }
        if (!found_any || gen_newer(gen, best_gen)) {
            found_any = true;
            best_sector = s;
            best_gen = gen;
            best_first_seq = first_seq;
        }
    }

    /* 2. 空分区（或无任何有效扇区头）：擦 sector0 写 gen=1 */
    if (!found_any) {
        int rc = erase_and_write_header(log, 0, 1U, 1U);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
        log->cur_sector = 0;
        log->cur_gen = 1;
        log->cur_slot = 0;
        log->next_seq = 1;
        log->latest_seq = 0;
        log->oldest_seq = 0;
        log->available = true;
        return HISTORY_LOG_OK;
    }

    /* 3. 扫描最新扇区定位写位 */
    log->cur_sector = best_sector;
    log->cur_gen = best_gen;
    uint32_t max_seq = 0;
    bool has_valid = false;
    int rc = scan_active_sector(log, best_first_seq, &max_seq, &has_valid);
    if (rc != HISTORY_LOG_OK) {
        return rc;
    }

    if (has_valid) {
        log->latest_seq = max_seq;
    } else {
        rc = refresh_latest_before_cur(log);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
    }

    rc = refresh_oldest_seq(log);
    if (rc != HISTORY_LOG_OK) {
        return rc;
    }

    uint32_t next = (log->latest_seq > 0U) ? (log->latest_seq + 1U) : 1U;
    if (next == 0U || next == 0xFFFFFFFFU) {
        next = 1U;
    }
    if ((int32_t)(next - best_first_seq) < 0) {
        next = best_first_seq;
    }
    log->next_seq = next;
    log->available = true;
    return HISTORY_LOG_OK;
}

static int rotate_to_next_sector(history_log_t *log)
{
    uint32_t next_sector = (log->cur_sector + 1U) % log->sector_count;
    uint32_t new_gen = log->cur_gen + 1U;
    if (new_gen == 0U || new_gen == 0xFFFFFFFFU) {
        new_gen = 1U;
    }

    int rc = erase_and_write_header(log, next_sector, new_gen, log->next_seq);
    if (rc != HISTORY_LOG_OK) {
        /* 旧满扇区状态保持不变，下次追加可安全重试 */
        return rc;
    }

    log->cur_sector = next_sector;
    log->cur_gen = new_gen;
    log->cur_slot = 0;

    /* 若刚刚覆盖了最旧扇区，刷新 oldest_seq */
    return refresh_oldest_seq(log);
}

int history_log_append(history_log_t *log, history_record_t *rec)
{
    if (!log || !rec) {
        return HISTORY_LOG_ERR_INVALID;
    }
    if (!log->available) {
        return HISTORY_LOG_ERR_UNAVAILABLE;
    }

    if (log->cur_slot >= HISTORY_RECORDS_PER_SECTOR) {
        int rc = rotate_to_next_sector(log);
        if (rc != HISTORY_LOG_OK) {
            return rc;
        }
    }

    rec->seq = log->next_seq;
    uint8_t raw[HISTORY_RECORD_SIZE];
    history_record_encode(rec, raw);

    uint32_t slot_off = sector_offset(log, log->cur_sector) + HISTORY_SECTOR_HEADER_SIZE +
                        (uint32_t)log->cur_slot * HISTORY_RECORD_SIZE;

    /* 阶段 1：先写 [1..23]（保持 [0]=0xFF 未提交） */
    if (log->write(log->ctx, slot_off + 1U, raw + 1, HISTORY_RECORD_SIZE - 1U) != 0) {
        log->cur_slot++; /* 跳过可能已半写的脏槽，绝不覆写 */
        return HISTORY_LOG_ERR_IO;
    }

    /* 阶段 2：单独把 [0] 从 0xFF 写成 0x7E 提交 */
    const uint8_t commit = HISTORY_RECORD_COMMIT;
    if (log->write(log->ctx, slot_off, &commit, 1U) != 0) {
        log->cur_slot++;
        return HISTORY_LOG_ERR_IO;
    }

    log->cur_slot++;
    log->latest_seq = rec->seq;
    log->next_seq = rec->seq + 1U;
    if (log->oldest_seq == 0U) {
        log->oldest_seq = rec->seq;
    }
    return HISTORY_LOG_OK;
}

static size_t read_latest(history_log_t *log, uint32_t cap_seq,
                          history_record_t *out, size_t max_count)
{
    uint8_t buf[READ_CHUNK_SLOTS * HISTORY_RECORD_SIZE];
    size_t collected = 0;
    uint32_t n = log->sector_count;

    for (uint32_t step = 0; step < n && collected < max_count; step++) {
        uint32_t sector = (log->cur_sector + n - step) % n;
        uint32_t gen = 0, first_seq = 0;
        bool valid = false;
        if (read_sector_header(log, sector, &gen, &first_seq, &valid) != HISTORY_LOG_OK) {
            break;
        }
        if (!valid) {
            continue;
        }
        if ((int32_t)(first_seq - cap_seq) > 0) {
            continue; /* 整个扇区都新于快照 */
        }

        uint32_t end = HISTORY_RECORDS_PER_SECTOR;
        if (sector == log->cur_sector) {
            end = log->cur_slot;
        }
        while (end > 0 && collected < max_count) {
            uint32_t start = (end > READ_CHUNK_SLOTS) ? (end - READ_CHUNK_SLOTS) : 0U;
            uint32_t cnt = end - start;
            if (read_slots_chunk(log, sector, start, cnt, buf) != HISTORY_LOG_OK) {
                goto done;
            }
            for (uint32_t i = cnt; i > 0 && collected < max_count; i--) {
                const uint8_t *raw = buf + (i - 1U) * HISTORY_RECORD_SIZE;
                if (slot_is_erased(raw)) {
                    continue;
                }
                history_record_t rec;
                if (!history_record_decode(raw, &rec)) {
                    continue;
                }
                if ((int32_t)(rec.seq - cap_seq) > 0) {
                    continue;
                }
                out[max_count - 1U - collected] = rec;
                collected++;
            }
            end = start;
        }
    }

done:
    if (collected > 0 && collected < max_count) {
        memmove(out, out + (max_count - collected), collected * sizeof(*out));
    }
    return collected;
}

static size_t read_since(history_log_t *log, uint32_t since_seq, uint32_t cap_seq,
                         history_record_t *out, size_t max_count)
{
    uint8_t buf[READ_CHUNK_SLOTS * HISTORY_RECORD_SIZE];
    size_t collected = 0;
    uint32_t n = log->sector_count;

    for (uint32_t step = 1; step <= n && collected < max_count; step++) {
        uint32_t sector = (log->cur_sector + step) % n;
        uint32_t gen = 0, first_seq = 0;
        bool valid = false;
        if (read_sector_header(log, sector, &gen, &first_seq, &valid) != HISTORY_LOG_OK) {
            break;
        }
        if (!valid) {
            continue;
        }
        if ((int32_t)(first_seq - cap_seq) > 0) {
            break; /* 该扇区及更新扇区全部超出快照 */
        }
        if ((int32_t)(since_seq - first_seq) > 0 &&
            (uint32_t)(since_seq - first_seq) >= HISTORY_RECORDS_PER_SECTOR) {
            continue; /* 整个扇区都旧于 since_seq */
        }

        bool stop_all = false;
        for (uint32_t base = 0; base < HISTORY_RECORDS_PER_SECTOR && collected < max_count;
             base += READ_CHUNK_SLOTS) {
            uint32_t cnt = HISTORY_RECORDS_PER_SECTOR - base;
            if (cnt > READ_CHUNK_SLOTS) {
                cnt = READ_CHUNK_SLOTS;
            }
            if (read_slots_chunk(log, sector, base, cnt, buf) != HISTORY_LOG_OK) {
                stop_all = true;
                break;
            }
            bool hit_empty = false;
            for (uint32_t i = 0; i < cnt && collected < max_count; i++) {
                const uint8_t *raw = buf + i * HISTORY_RECORD_SIZE;
                if (slot_is_erased(raw)) {
                    hit_empty = true;
                    break;
                }
                history_record_t rec;
                if (!history_record_decode(raw, &rec)) {
                    continue;
                }
                if ((int32_t)(rec.seq - cap_seq) > 0) {
                    stop_all = true;
                    break;
                }
                if ((int32_t)(rec.seq - since_seq) >= 0) {
                    out[collected++] = rec;
                }
            }
            if (hit_empty || stop_all) {
                break;
            }
        }
        if (stop_all) {
            break;
        }
    }
    return collected;
}

size_t history_log_read(history_log_t *log,
                        uint32_t since_seq,
                        uint32_t snapshot_latest_seq,
                        history_record_t *out,
                        size_t max_count)
{
    if (!log || !log->available || !out || max_count == 0U || log->latest_seq == 0U) {
        return 0;
    }

    uint32_t cap_seq = (snapshot_latest_seq == 0U) ? log->latest_seq : snapshot_latest_seq;
    if ((int32_t)(cap_seq - log->latest_seq) > 0) {
        cap_seq = log->latest_seq;
    }
    if (since_seq > 0U && (int32_t)(since_seq - cap_seq) > 0) {
        return 0;
    }

    if (since_seq == 0U) {
        return read_latest(log, cap_seq, out, max_count);
    }
    return read_since(log, since_seq, cap_seq, out, max_count);
}

bool history_range_within_flash(uint32_t offset, uint32_t size, uint32_t flash_size)
{
    if (size == 0U || (offset % HISTORY_SECTOR_SIZE) != 0U || (size % HISTORY_SECTOR_SIZE) != 0U) {
        return false;
    }
    return (uint64_t)offset + (uint64_t)size <= (uint64_t)flash_size;
}

bool history_range_overlaps(uint32_t offset, uint32_t size, uint32_t part_addr, uint32_t part_size)
{
    if (part_size == 0U || size == 0U) {
        return false;
    }
    uint64_t end = (uint64_t)offset + (uint64_t)size;
    uint64_t part_end = (uint64_t)part_addr + (uint64_t)part_size;
    return (uint64_t)part_addr < end && part_end > (uint64_t)offset;
}
