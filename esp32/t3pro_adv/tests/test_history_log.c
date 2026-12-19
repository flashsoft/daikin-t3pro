/**
 * @file test_history_log.c
 * @brief history_log 主机端单元测试（内存 NOR Flash：4KB 扇区擦除 + 仅允许 1->0 写入）
 *
 * 编译运行：
 *   cc -std=c11 -Wall -Wextra -Werror -pedantic -I../main \
 *      test_history_log.c ../main/history_log.c -o /tmp/test_history_log && /tmp/test_history_log
 */
#include "history_log.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---------------- 内存 NOR Flash 模拟器 ---------------- */

typedef struct {
    uint8_t *mem;
    size_t   size;
    size_t   read_calls;
    size_t   write_calls;
    size_t   erase_calls;
    size_t   bit_violations;   /* 0->1 写入违规次数（必须为 0） */
    size_t   align_violations; /* 擦除未按 4KB 对齐次数（必须为 0） */

    /* 记录最后一次对某地址写入前的调用序号，用于验证两阶段提交顺序 */
    uint32_t write_seq;
    uint32_t first_body_write_seq[4096]; /* 按扇区内 slot 记录最近一次 [1..23] 写入序号 */
    uint32_t commit_write_seq[4096];     /* 按扇区内 slot 记录最近一次 [0]=0x7E 写入序号 */
    size_t   commit_write_len[4096];

    /* 故障注入 */
    int      fail_next_erase;
    int      fail_next_write;
    int      partial_write_bytes; /* >0 时本次 write 只写前 N 字节后模拟掉电返回错误 */
} mock_flash_t;

static void mock_init(mock_flash_t *f, size_t size)
{
    memset(f, 0, sizeof(*f));
    f->mem = (uint8_t *)malloc(size);
    assert(f->mem != NULL);
    memset(f->mem, 0xFF, size);
    f->size = size;
}

static void mock_free(mock_flash_t *f)
{
    free(f->mem);
    f->mem = NULL;
    f->size = 0;
}

static int mock_read(void *ctx, uint32_t offset, void *dst, size_t len)
{
    mock_flash_t *f = (mock_flash_t *)ctx;
    assert((size_t)offset + len <= f->size);
    f->read_calls++;
    memcpy(dst, f->mem + offset, len);
    return 0;
}

static int mock_write(void *ctx, uint32_t offset, const void *src, size_t len)
{
    mock_flash_t *f = (mock_flash_t *)ctx;
    assert((size_t)offset + len <= f->size);
    f->write_calls++;
    f->write_seq++;

    if (f->fail_next_write) {
        f->fail_next_write = 0;
        return -1;
    }

    const uint8_t *p = (const uint8_t *)src;
    size_t n = len;
    int ret = 0;
    if (f->partial_write_bytes > 0 && (size_t)f->partial_write_bytes < len) {
        n = (size_t)f->partial_write_bytes;
        f->partial_write_bytes = 0;
        ret = -1; /* 模拟写到一半掉电 */
    }

    uint32_t sector_off = offset % HISTORY_SECTOR_SIZE;
    if (sector_off >= HISTORY_SECTOR_HEADER_SIZE) {
        uint32_t rel = sector_off - HISTORY_SECTOR_HEADER_SIZE;
        uint32_t slot = rel / HISTORY_RECORD_SIZE;
        uint32_t in_rec = rel % HISTORY_RECORD_SIZE;
        if (slot < 4096) {
            if (in_rec == 0 && len == 1 && p[0] == HISTORY_RECORD_COMMIT) {
                f->commit_write_seq[slot] = f->write_seq;
                f->commit_write_len[slot] = len;
            } else if (in_rec >= 1) {
                f->first_body_write_seq[slot] = f->write_seq;
            }
        }
    }

    for (size_t i = 0; i < n; i++) {
        uint8_t oldb = f->mem[offset + i];
        uint8_t newb = p[i];
        /* NOR Flash 物理约束：只允许 1 -> 0，禁止 0 -> 1 */
        if ((oldb & newb) != newb) {
            f->bit_violations++;
        }
        f->mem[offset + i] = (uint8_t)(oldb & newb);
    }
    return ret;
}

static int mock_erase(void *ctx, uint32_t offset, size_t len)
{
    mock_flash_t *f = (mock_flash_t *)ctx;
    assert((size_t)offset + len <= f->size);
    f->erase_calls++;
    if ((offset % HISTORY_SECTOR_SIZE) != 0 || (len % HISTORY_SECTOR_SIZE) != 0) {
        f->align_violations++;
    }
    if (f->fail_next_erase) {
        f->fail_next_erase = 0;
        return -1;
    }
    memset(f->mem + offset, 0xFF, len);
    return 0;
}

/* ---------------- 测试辅助 ---------------- */

static uint16_t rd_le16(const uint8_t *p)
{
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t rd_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint32_t slot_offset(uint32_t sector, uint32_t slot)
{
    return sector * HISTORY_SECTOR_SIZE + HISTORY_SECTOR_HEADER_SIZE + slot * HISTORY_RECORD_SIZE;
}

static history_record_t make_rec(uint32_t seed)
{
    history_record_t r;
    memset(&r, 0, sizeof(r));
    r.timestamp = 1704067200U + seed;
    r.temp_x10  = (int16_t)(-200 + (int)(seed % 600)); /* 含负温度 */
    r.hum_x10   = (uint16_t)(300 + (seed % 600));
    r.co2_ppm   = (uint16_t)(400 + (seed % 2000));
    r.pm25      = (seed % 5 == 0) ? HISTORY_PM_INVALID : (uint16_t)(seed % 250);
    r.pm10      = (seed % 5 == 0) ? HISTORY_PM_INVALID : (uint16_t)(seed % 300);
    r.flags     = HISTORY_FLAG_TIME_VALID | HISTORY_FLAG_TH_VALID | HISTORY_FLAG_CO2_VALID;
    if (seed % 5 != 0) r.flags |= HISTORY_FLAG_PM_VALID;
    r.health    = (uint8_t)(seed & 0x7F);
    return r;
}

static void append_n(history_log_t *log, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        history_record_t r = make_rec(log->next_seq);
        int rc = history_log_append(log, &r);
        assert(rc == HISTORY_LOG_OK);
    }
}

static void assert_no_flash_violations(const mock_flash_t *f)
{
    assert(f->bit_violations == 0);
    assert(f->align_violations == 0);
}

static int init_log(history_log_t *log, mock_flash_t *f)
{
    return history_log_init(log, mock_read, mock_write, mock_erase, f, 0, (uint32_t)f->size);
}

#define TEST_PASS(name) printf("  [PASS] %s\n", (name))

/* ---------------- 测试用例 ---------------- */

static void test_crc16_ccitt_vector(void)
{
    const uint8_t *s = (const uint8_t *)"123456789";
    assert(history_crc16_ccitt(s, 9) == 0x29B1U);
    assert(history_crc16_ccitt(s, 0) == 0xFFFFU);

    const uint8_t one[1] = { 0x00 };
    assert(history_crc16_ccitt(one, 1) == 0xE1F0U);

    /* 与 Python binascii.crc_hqx(b"\xff\xff", 0xFFFF) 对照 */
    const uint8_t ff[2] = { 0xFF, 0xFF };
    assert(history_crc16_ccitt(ff, 2) == 0x0000U);
    TEST_PASS("crc16_ccitt_vector");
}

static void test_record_encode_decode_layout(void)
{
    history_record_t r;
    memset(&r, 0, sizeof(r));
    r.seq       = 0x12345678U;
    r.timestamp = 0x65A1B2C3U;
    r.temp_x10  = -105; /* 0xFF97 -> LE 97 FF */
    r.hum_x10   = 654;  /* 0x028E -> LE 8E 02 */
    r.co2_ppm   = 1234; /* 0x04D2 -> LE D2 04 */
    r.pm25      = 0xFFFFU;
    r.pm10      = 56;   /* 0x0038 -> LE 38 00 */
    r.flags     = HISTORY_FLAG_TIME_VALID | HISTORY_FLAG_TH_VALID | HISTORY_FLAG_CO2_VALID;
    r.health    = 0x42U;

    uint8_t buf[24];
    memset(buf, 0xAA, sizeof(buf));
    history_record_encode(&r, buf);

    assert(buf[0] == 0x7EU);
    assert(buf[1] == r.flags);
    assert(buf[2] == 1U);
    assert(buf[3] == 0x42U);
    assert(rd_le32(buf + 4) == 0x12345678U);
    assert(rd_le32(buf + 8) == 0x65A1B2C3U);
    assert(buf[12] == 0x97U && buf[13] == 0xFFU);
    assert(rd_le16(buf + 14) == 654U);
    assert(rd_le16(buf + 16) == 1234U);
    assert(rd_le16(buf + 18) == 0xFFFFU);
    assert(rd_le16(buf + 20) == 56U);
    assert(rd_le16(buf + 22) == history_crc16_ccitt(buf + 1, 21));

    history_record_t d;
    memset(&d, 0, sizeof(d));
    assert(history_record_decode(buf, &d));
    assert(d.seq == r.seq && d.timestamp == r.timestamp && d.temp_x10 == r.temp_x10);
    assert(d.hum_x10 == r.hum_x10 && d.co2_ppm == r.co2_ppm);
    assert(d.pm25 == r.pm25 && d.pm10 == r.pm10);
    assert(d.flags == r.flags && d.health == r.health);

    /* 非法 commit / 版本 / CRC / seq=0 / seq=0xFFFFFFFF 必须拒绝 */
    uint8_t bad[24];
    memcpy(bad, buf, 24);
    bad[0] = 0xFFU;
    assert(!history_record_decode(bad, &d));

    memcpy(bad, buf, 24);
    bad[2] = 2U;
    bad[22] = (uint8_t)(history_crc16_ccitt(bad + 1, 21) & 0xFF);
    bad[23] = (uint8_t)(history_crc16_ccitt(bad + 1, 21) >> 8);
    assert(!history_record_decode(bad, &d));

    memcpy(bad, buf, 24);
    bad[12] ^= 0x01U;
    assert(!history_record_decode(bad, &d));

    history_record_t z = r;
    z.seq = 0;
    history_record_encode(&z, bad);
    assert(!history_record_decode(bad, &d));

    z.seq = 0xFFFFFFFFU;
    history_record_encode(&z, bad);
    assert(!history_record_decode(bad, &d));

    TEST_PASS("record_encode_decode_layout");
}

static void test_blank_init_and_sector_header(void)
{
    mock_flash_t f;
    mock_init(&f, 4 * HISTORY_SECTOR_SIZE);

    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.available);
    assert(log.sector_count == 4);
    assert(log.cur_sector == 0);
    assert(log.cur_gen == 1);
    assert(log.cur_slot == 0);
    assert(log.next_seq == 1);
    assert(log.latest_seq == 0);
    assert(log.oldest_seq == 0);

    /* 精确校验 16B 扇区头 */
    const uint8_t *h = f.mem;
    assert(h[0] == 0x48U && h[1] == 0x53U);
    assert(h[2] == 1U && h[3] == 0U);
    assert(rd_le32(h + 4) == 1U);
    assert(rd_le32(h + 8) == 1U);
    assert(h[12] == 0U && h[13] == 0U);
    assert(rd_le16(h + 14) == history_crc16_ccitt(h, 14));

    /* 其余扇区仍为全 0xFF */
    for (size_t i = HISTORY_SECTOR_HEADER_SIZE; i < f.size; i++) {
        assert(f.mem[i] == 0xFFU);
    }

    /* 空日志重启仍选 sector0 gen1，不重复擦除 */
    size_t erases_before = f.erase_calls;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.cur_sector == 0 && log.cur_gen == 1 && log.cur_slot == 0);
    assert(log.next_seq == 1 && log.latest_seq == 0 && log.oldest_seq == 0);
    assert(f.erase_calls == erases_before);

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("blank_init_and_sector_header");
}

static void test_two_phase_commit_order(void)
{
    mock_flash_t f;
    mock_init(&f, 2 * HISTORY_SECTOR_SIZE);

    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    append_n(&log, 175); /* 跨到 sector 1 */

    for (uint32_t s = 0; s < 170; s++) {
        assert(f.first_body_write_seq[s] > 0);
        assert(f.commit_write_seq[s] > f.first_body_write_seq[s]);
        assert(f.commit_write_len[s] == 1);
        assert(f.mem[slot_offset(0, s)] == HISTORY_RECORD_COMMIT);
    }
    for (uint32_t s = 0; s < 5; s++) {
        assert(f.first_body_write_seq[s] > f.commit_write_seq[169]);
        assert(f.commit_write_seq[s] > f.first_body_write_seq[s]);
        assert(f.commit_write_len[s] == 1);
        assert(f.mem[slot_offset(1, s)] == HISTORY_RECORD_COMMIT);
    }

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("two_phase_commit_order");
}

static void test_170_records_cross_sector(void)
{
    mock_flash_t f;
    mock_init(&f, 3 * HISTORY_SECTOR_SIZE);

    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);

    /* 写满 sector 0（恰好 170 条），sector 1 不应被擦除 */
    size_t erases_after_init = f.erase_calls;
    append_n(&log, 170);
    assert(log.cur_sector == 0);
    assert(log.cur_slot == 170);
    assert(log.latest_seq == 170);
    assert(log.oldest_seq == 1);
    assert(log.next_seq == 171);
    assert(f.erase_calls == erases_after_init);
    assert(f.mem[HISTORY_SECTOR_SIZE] == 0xFFU);

    /* 第 171 条触发轮换到 sector 1，gen=2，first_seq=171 */
    append_n(&log, 1);
    assert(log.cur_sector == 1);
    assert(log.cur_gen == 2);
    assert(log.cur_slot == 1);
    assert(log.latest_seq == 171);
    assert(log.oldest_seq == 1);
    assert(log.next_seq == 172);

    const uint8_t *h1 = f.mem + HISTORY_SECTOR_SIZE;
    assert(h1[0] == 0x48U && h1[1] == 0x53U && h1[2] == 1U && h1[3] == 0U);
    assert(rd_le32(h1 + 4) == 2U);
    assert(rd_le32(h1 + 8) == 171U);
    assert(rd_le16(h1 + 14) == history_crc16_ccitt(h1, 14));

    /* 全量顺序读取 */
    history_record_t out[200];
    size_t n = history_log_read(&log, 1, 0, out, 200);
    assert(n == 171);
    for (size_t i = 0; i < n; i++) {
        assert(out[i].seq == (uint32_t)(i + 1));
    }

    /* 重启后状态一致 */
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.cur_sector == 1 && log.cur_gen == 2 && log.cur_slot == 1);
    assert(log.latest_seq == 171 && log.oldest_seq == 1 && log.next_seq == 172);

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("170_records_cross_sector");
}

static void test_wraparound_overwrite_and_order(void)
{
    mock_flash_t f;
    mock_init(&f, 3 * HISTORY_SECTOR_SIZE); /* 容量 = 3 * 170 = 510 */

    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);

    /* 写 1190 条：恰好填满 7 个扇区代次（s0 gen7=1021..1190, s1 gen5=681..850, s2 gen6=851..1020） */
    append_n(&log, 1190);
    assert(log.latest_seq == 1190);
    assert(log.oldest_seq == 1190 - 510 + 1); /* 681，三环全满 */
    assert(log.cur_sector == 0 && log.cur_gen == 7 && log.cur_slot == 170);

    /* 再写 10 条到 1200：轮换擦除 s1（原 681..850），写 s1 gen8=1191..1200，最旧变为 s2 的 851 */
    append_n(&log, 10);
    assert(log.latest_seq == 1200);
    assert(log.next_seq == 1201);
    assert(log.oldest_seq == 851);
    assert(log.cur_sector == 1 && log.cur_gen == 8 && log.cur_slot == 10);

    /* since_seq=0 取全部可读记录：应为 851..1200（350 条）严格升序 */
    history_record_t *all = (history_record_t *)malloc(600 * sizeof(*all));
    assert(all != NULL);
    size_t n = history_log_read(&log, 0, 0, all, 600);
    assert(n == 350);
    for (size_t i = 0; i < n; i++) {
        assert(all[i].seq == (uint32_t)(851 + i));
        history_record_t exp = make_rec(all[i].seq);
        assert(all[i].timestamp == exp.timestamp);
        assert(all[i].temp_x10 == exp.temp_x10);
        assert(all[i].co2_ppm == exp.co2_ppm);
    }

    /* 跨回绕边界的增量读取：since_seq=860, max=50 -> 860..909 */
    history_record_t win[64];
    n = history_log_read(&log, 860, 0, win, 50);
    assert(n == 50);
    for (size_t i = 0; i < n; i++) {
        assert(win[i].seq == (uint32_t)(860 + i));
    }

    /* 已被覆盖的 since_seq=1 应从 oldest_seq=851 开始返回 */
    n = history_log_read(&log, 1, 0, win, 10);
    assert(n == 10);
    for (size_t i = 0; i < n; i++) {
        assert(win[i].seq == (uint32_t)(851 + i));
    }

    /* 回绕后重启并续写 */
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.latest_seq == 1200);
    assert(log.oldest_seq == 851);
    assert(log.next_seq == 1201);
    append_n(&log, 200);
    assert(log.latest_seq == 1400);
    n = history_log_read(&log, 1190, 0, win, 30);
    assert(n == 30);
    for (size_t i = 0; i < n; i++) {
        assert(win[i].seq == (uint32_t)(1190 + i));
    }

    free(all);
    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("wraparound_overwrite_and_order");
}

static void test_reboot_continue_append(void)
{
    mock_flash_t f;
    mock_init(&f, 3 * HISTORY_SECTOR_SIZE);

    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    append_n(&log, 250);

    /* 模拟重启：清空 RAM 状态重新 init */
    memset(&log, 0, sizeof(log));
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.cur_sector == 1);
    assert(log.cur_gen == 2);
    assert(log.cur_slot == 80);
    assert(log.latest_seq == 250);
    assert(log.oldest_seq == 1);
    assert(log.next_seq == 251);

    append_n(&log, 100);
    assert(log.latest_seq == 350);
    assert(log.next_seq == 351);

    history_record_t out[400];
    size_t n = history_log_read(&log, 1, 0, out, 400);
    assert(n == 350);
    for (size_t i = 0; i < n; i++) {
        assert(out[i].seq == (uint32_t)(i + 1));
    }

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("reboot_continue_append");
}

static void test_dirty_half_written_slot_recovery(void)
{
    mock_flash_t f;
    mock_init(&f, 2 * HISTORY_SECTOR_SIZE);

    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    append_n(&log, 10);

    /* 场景 1：写 [1..23] 时掉电（只写了 [1..7]，[0] 仍为 0xFF） */
    history_record_t r11 = make_rec(11);
    r11.seq = 11;
    uint8_t raw[24];
    history_record_encode(&r11, raw);
    uint32_t s10 = slot_offset(0, 10);
    assert(mock_write(&f, s10 + 1, raw + 1, 7) == 0); /* 半写脏槽 */
    assert(f.mem[s10] == 0xFFU);

    memset(&log, 0, sizeof(log));
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.cur_slot == 11); /* 必须跳过脏槽 10，绝不能覆写 */
    assert(log.latest_seq == 10);
    assert(log.next_seq == 11);

    append_n(&log, 1); /* 写到 slot 11，seq=11 */
    assert(log.cur_slot == 12);
    assert(f.mem[s10] == 0xFFU); /* 脏槽 commit 字节保持 0xFF 未被触碰 */

    /* 场景 2：[1..23] 写完但 commit 字节未写就掉电 */
    history_record_t r12 = make_rec(12);
    r12.seq = 12;
    history_record_encode(&r12, raw);
    uint32_t s12 = slot_offset(0, 12);
    assert(mock_write(&f, s12 + 1, raw + 1, 23) == 0);
    assert(f.mem[s12] == 0xFFU);

    /* 场景 3：commit 已写但 CRC 损坏（1->0 翻转） */
    uint32_t s13 = slot_offset(0, 13);
    history_record_t r13 = make_rec(13);
    r13.seq = 13;
    history_record_encode(&r13, raw);
    assert(mock_write(&f, s13 + 1, raw + 1, 23) == 0);
    uint8_t bad_commit = 0x7EU;
    assert(mock_write(&f, s13, &bad_commit, 1) == 0);
    uint8_t zero = 0x00;
    assert(mock_write(&f, s13 + 12, &zero, 1) == 0); /* 破坏温度字段使 CRC 失败 */

    memset(&log, 0, sizeof(log));
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.cur_slot == 14); /* 跳过 slot 12（未提交）和 slot 13（坏 CRC） */
    assert(log.latest_seq == 11);
    assert(log.next_seq == 12);

    append_n(&log, 3); /* seq 12,13,14 -> slot 14,15,16 */
    assert(log.cur_slot == 17);
    assert(log.latest_seq == 14);

    /* 场景 4：扇区末尾 slot 169 脏槽，重启后应视为扇区满并轮换 */
    while (log.cur_slot < 169) {
        append_n(&log, 1);
    }
    assert(log.cur_slot == 169);
    uint32_t s169 = slot_offset(0, 169);
    assert(mock_write(&f, s169 + 1, raw + 1, 5) == 0); /* 半写 slot 169 */

    memset(&log, 0, sizeof(log));
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.cur_sector == 0);
    assert(log.cur_slot == 170); /* 无空槽 -> 满 */
    append_n(&log, 1);           /* 轮换到 sector 1 */
    assert(log.cur_sector == 1 && log.cur_gen == 2 && log.cur_slot == 1);

    /* 读取全部有效记录：seq 应连续 1..latest_seq，不含任何脏槽 */
    history_record_t out[200];
    size_t n = history_log_read(&log, 1, 0, out, 200);
    assert(n == log.latest_seq);
    for (size_t i = 0; i < n; i++) {
        assert(out[i].seq == (uint32_t)(i + 1));
    }

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("dirty_half_written_slot_recovery");
}

static void test_torn_new_sector_header_recovery(void)
{
    /* Case A: 轮换擦除新扇区时掉电（扇区 1 只擦了一半，头无效） */
    {
        mock_flash_t f;
        mock_init(&f, 3 * HISTORY_SECTOR_SIZE);
        history_log_t log;
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        append_n(&log, 170);
        assert(log.cur_sector == 0 && log.cur_slot == 170);

        /* 模拟 sector 1 有旧数据，擦到一半掉电 */
        memset(f.mem + HISTORY_SECTOR_SIZE, 0x00, HISTORY_SECTOR_SIZE);
        memset(f.mem + HISTORY_SECTOR_SIZE, 0xFF, 100); /* 只擦了前 100B */

        memset(&log, 0, sizeof(log));
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        assert(log.cur_sector == 0 && log.cur_gen == 1 && log.cur_slot == 170);
        assert(log.latest_seq == 170 && log.oldest_seq == 1 && log.next_seq == 171);

        history_record_t out[180];
        assert(history_log_read(&log, 1, 0, out, 180) == 170);

        /* 恢复后重试追加：重新擦 sector 1 写 gen=2 头并提交 seq=171 */
        append_n(&log, 1);
        assert(log.cur_sector == 1 && log.cur_gen == 2 && log.cur_slot == 1);
        assert(rd_le32(f.mem + HISTORY_SECTOR_SIZE + 4) == 2U);
        assert(rd_le32(f.mem + HISTORY_SECTOR_SIZE + 8) == 171U);
        assert(history_log_read(&log, 1, 0, out, 180) == 171);

        assert_no_flash_violations(&f);
        mock_free(&f);
    }

    /* Case B: 新扇区头写到一半掉电（CRC 不完整） */
    {
        mock_flash_t f;
        mock_init(&f, 3 * HISTORY_SECTOR_SIZE);
        history_log_t log;
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        append_n(&log, 170);

        /* 模拟 erase 完成、header 只写了前 9 字节就掉电 */
        mock_erase(&f, HISTORY_SECTOR_SIZE, HISTORY_SECTOR_SIZE);
        uint8_t hdr[16] = { 'H', 'S', 1, 0, 2, 0, 0, 0, 171, 0, 0, 0, 0, 0, 0, 0 };
        assert(mock_write(&f, HISTORY_SECTOR_SIZE, hdr, 9) == 0);

        memset(&log, 0, sizeof(log));
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        assert(log.cur_sector == 0 && log.cur_gen == 1 && log.cur_slot == 170);
        assert(log.latest_seq == 170 && log.next_seq == 171);

        append_n(&log, 1);
        assert(log.cur_sector == 1 && log.cur_gen == 2 && log.cur_slot == 1);
        assert(log.latest_seq == 171);
        assert(rd_le16(f.mem + HISTORY_SECTOR_SIZE + 14) ==
               history_crc16_ccitt(f.mem + HISTORY_SECTOR_SIZE, 14));

        assert_no_flash_violations(&f);
        mock_free(&f);
    }

    /* Case C: 新扇区头已完整写入，首条记录尚未写就掉电 */
    {
        mock_flash_t f;
        mock_init(&f, 3 * HISTORY_SECTOR_SIZE);
        history_log_t log;
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        append_n(&log, 170);

        mock_erase(&f, HISTORY_SECTOR_SIZE, HISTORY_SECTOR_SIZE);
        uint8_t hdr[16] = { 'H', 'S', 1, 0, 2, 0, 0, 0, 171, 0, 0, 0, 0, 0, 0, 0 };
        uint16_t crc = history_crc16_ccitt(hdr, 14);
        hdr[14] = (uint8_t)(crc & 0xFFU);
        hdr[15] = (uint8_t)(crc >> 8);
        assert(mock_write(&f, HISTORY_SECTOR_SIZE, hdr, 16) == 0);

        memset(&log, 0, sizeof(log));
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        assert(log.cur_sector == 1 && log.cur_gen == 2 && log.cur_slot == 0);
        assert(log.latest_seq == 170 && log.oldest_seq == 1 && log.next_seq == 171);

        history_record_t out[180];
        assert(history_log_read(&log, 1, 0, out, 180) == 170);
        assert(out[169].seq == 170);

        append_n(&log, 1);
        assert(log.cur_slot == 1 && log.latest_seq == 171);
        assert(history_log_read(&log, 170, 0, out, 10) == 2);
        assert(out[0].seq == 170 && out[1].seq == 171);

        assert_no_flash_violations(&f);
        mock_free(&f);
    }

    /* Case D: 回绕擦除最旧扇区（sector 0）写头时掉电，旧满扇区（sector 2）仍有效 */
    {
        mock_flash_t f;
        mock_init(&f, 3 * HISTORY_SECTOR_SIZE);
        history_log_t log;
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        append_n(&log, 510); /* s0 gen1(1..170), s1 gen2(171..340), s2 gen3(341..510) */
        assert(log.cur_sector == 2 && log.cur_slot == 170);

        /* 回绕到 sector 0：擦除后头写坏 */
        mock_erase(&f, 0, HISTORY_SECTOR_SIZE);
        uint8_t torn[4] = { 'H', 'S', 1, 0 };
        assert(mock_write(&f, 0, torn, 4) == 0);

        memset(&log, 0, sizeof(log));
        assert(init_log(&log, &f) == HISTORY_LOG_OK);
        assert(log.cur_sector == 2 && log.cur_gen == 3 && log.cur_slot == 170);
        assert(log.latest_seq == 510);
        assert(log.oldest_seq == 171); /* sector 0 已不可用，最旧为 sector 1 */

        history_record_t out[400];
        size_t n = history_log_read(&log, 1, 0, out, 400);
        assert(n == 340 && out[0].seq == 171 && out[339].seq == 510);

        append_n(&log, 1); /* 重试回绕 sector 0 -> gen=4, first_seq=511 */
        assert(log.cur_sector == 0 && log.cur_gen == 4 && log.cur_slot == 1);
        assert(log.latest_seq == 511 && log.oldest_seq == 171);
        assert(rd_le32(f.mem + 4) == 4U && rd_le32(f.mem + 8) == 511U);

        assert_no_flash_violations(&f);
        mock_free(&f);
    }

    TEST_PASS("torn_new_sector_header_recovery");
}

static void test_crc_corruption_filtering(void)
{
    mock_flash_t f;
    mock_init(&f, 2 * HISTORY_SECTOR_SIZE);
    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    append_n(&log, 20);

    /* 用 1->0 翻转破坏 seq=5 的 payload 与 seq=12 的 CRC（不擦除，符合 NOR 约束） */
    uint8_t zero = 0x00;
    assert(mock_write(&f, slot_offset(0, 4) + 8, &zero, 1) == 0);  /* seq=5 timestamp */
    assert(mock_write(&f, slot_offset(0, 11) + 22, &zero, 1) == 0); /* seq=12 CRC lo */

    history_record_t out[32];
    size_t n = history_log_read(&log, 0, 0, out, 32);
    assert(n == 18);
    uint32_t expect = 1;
    for (size_t i = 0; i < n; i++) {
        while (expect == 5 || expect == 12) expect++;
        assert(out[i].seq == expect);
        expect++;
    }

    /* 增量读取同样过滤损坏记录 */
    n = history_log_read(&log, 4, 0, out, 10);
    assert(n == 10);
    assert(out[0].seq == 4 && out[1].seq == 6 && out[2].seq == 7);
    for (size_t i = 0; i < n; i++) {
        assert(out[i].seq != 5 && out[i].seq != 12);
    }

    /* 最新 3 条若包含损坏记录（破坏 seq=20），应自动往前补足 3 条 */
    assert(mock_write(&f, slot_offset(0, 19) + 16, &zero, 1) == 0); /* seq=20 co2 */
    n = history_log_read(&log, 0, 0, out, 3);
    assert(n == 3);
    assert(out[0].seq == 17 && out[1].seq == 18 && out[2].seq == 19);

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("crc_corruption_filtering");
}

static void test_since_seq_latest_incremental_and_snapshot(void)
{
    mock_flash_t f;
    mock_init(&f, 3 * HISTORY_SECTOR_SIZE);
    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);

    history_record_t out[64];

    /* 空日志读取返回 0 */
    assert(history_log_read(&log, 0, 0, out, 10) == 0);
    assert(history_log_read(&log, 1, 0, out, 10) == 0);

    append_n(&log, 250); /* s0: 1..170, s1: 171..250 */

    /* since_seq=0 取最新 N 条（升序） */
    size_t n = history_log_read(&log, 0, 0, out, 5);
    assert(n == 5);
    for (size_t i = 0; i < 5; i++) assert(out[i].seq == (uint32_t)(246 + i));

    /* since_seq=0 跨扇区取最新 100 条：151..250 */
    history_record_t big[120];
    n = history_log_read(&log, 0, 0, big, 100);
    assert(n == 100);
    for (size_t i = 0; i < 100; i++) assert(big[i].seq == (uint32_t)(151 + i));

    /* since_seq>0 取最旧 max_count 条（含 since_seq） */
    n = history_log_read(&log, 165, 0, out, 10);
    assert(n == 10);
    for (size_t i = 0; i < 10; i++) assert(out[i].seq == (uint32_t)(165 + i));

    /* since_seq == latest_seq -> 1 条；since_seq == latest_seq+1 -> 0 条 */
    n = history_log_read(&log, 250, 0, out, 10);
    assert(n == 1 && out[0].seq == 250);
    assert(history_log_read(&log, 251, 0, out, 10) == 0);

    /* snapshot_latest_seq 截断：之后新写入的记录不可见 */
    append_n(&log, 20); /* latest_seq=270 */
    n = history_log_read(&log, 0, 250, out, 5);
    assert(n == 5);
    for (size_t i = 0; i < 5; i++) assert(out[i].seq == (uint32_t)(246 + i));

    n = history_log_read(&log, 245, 250, out, 20);
    assert(n == 6);
    for (size_t i = 0; i < 6; i++) assert(out[i].seq == (uint32_t)(245 + i));

    assert(history_log_read(&log, 251, 250, out, 20) == 0);

    /* 边界参数 */
    assert(history_log_read(&log, 0, 0, out, 0) == 0);
    assert(history_log_read(&log, 0, 0, NULL, 10) == 0);

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("since_seq_latest_incremental_and_snapshot");
}

static void test_full_partition_224_sectors(void)
{
    const size_t part_size = 0xE0000U; /* 896 KiB = 224 个 4KB 扇区 */
    mock_flash_t f;
    mock_init(&f, part_size);

    history_log_t log;
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    assert(log.sector_count == 224);
    assert(log.sector_count * HISTORY_RECORDS_PER_SECTOR == 38080U);

    append_n(&log, 38080); /* 恰好填满 224 个扇区 */
    assert(log.latest_seq == 38080);
    assert(log.oldest_seq == 1);
    assert(log.cur_sector == 223 && log.cur_gen == 224 && log.cur_slot == 170);

    append_n(&log, 5); /* 回绕擦除 sector 0（原 1..170），写 gen=225 first_seq=38081 */
    assert(log.latest_seq == 38085);
    assert(log.oldest_seq == 171);
    assert(log.cur_sector == 0);
    assert(log.cur_gen == 225);

    history_record_t out[16];
    size_t n = history_log_read(&log, 0, 0, out, 10);
    assert(n == 10);
    for (size_t i = 0; i < 10; i++) assert(out[i].seq == (uint32_t)(38076 + i));

    n = history_log_read(&log, 1, 0, out, 10);
    assert(n == 10);
    for (size_t i = 0; i < 10; i++) assert(out[i].seq == (uint32_t)(171 + i));

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("full_partition_224_sectors");
}

static void test_invalid_args_and_io_errors(void)
{
    mock_flash_t f;
    mock_init(&f, 2 * HISTORY_SECTOR_SIZE);
    history_log_t log;

    assert(history_log_init(NULL, mock_read, mock_write, mock_erase, &f, 0, 4096) == HISTORY_LOG_ERR_INVALID);
    assert(history_log_init(&log, NULL, mock_write, mock_erase, &f, 0, 4096) == HISTORY_LOG_ERR_INVALID);
    assert(history_log_init(&log, mock_read, mock_write, mock_erase, &f, 0, 2048) == HISTORY_LOG_ERR_INVALID);
    assert(!log.available);

    history_record_t r = make_rec(1);
    assert(history_log_append(&log, &r) == HISTORY_LOG_ERR_UNAVAILABLE);
    assert(history_log_read(&log, 0, 0, &r, 1) == 0);

    /* 轮换擦除失败：旧扇区状态不变，重试成功 */
    assert(init_log(&log, &f) == HISTORY_LOG_OK);
    append_n(&log, 170);
    f.fail_next_erase = 1;
    assert(history_log_append(&log, &r) == HISTORY_LOG_ERR_IO);
    assert(log.cur_sector == 0 && log.cur_gen == 1 && log.cur_slot == 170);
    assert(log.latest_seq == 170 && log.next_seq == 171);

    /* 轮换写头失败：旧扇区状态不变，重试成功 */
    f.fail_next_write = 1;
    assert(history_log_append(&log, &r) == HISTORY_LOG_ERR_IO);
    assert(log.cur_sector == 0 && log.cur_gen == 1 && log.cur_slot == 170);

    assert(history_log_append(&log, &r) == HISTORY_LOG_OK);
    assert(r.seq == 171 && log.cur_sector == 1 && log.cur_gen == 2);

    assert_no_flash_violations(&f);
    mock_free(&f);
    TEST_PASS("invalid_args_and_io_errors");
}

static void test_power_cut_at_every_operation(void)
{
    /* 在扇区边界附近（已写 168 条）对每一次 erase/write 及其任意字节截断点注入掉电 */
    mock_flash_t base;
    mock_init(&base, 3 * HISTORY_SECTOR_SIZE); /* 容量 510 > 168+4+200 */
    history_log_t log;
    assert(init_log(&log, &base) == HISTORY_LOG_OK);
    append_n(&log, 168);

    for (int cut_op = 1; cut_op <= 12; cut_op++) {
        for (int partial = 0; partial <= 1; partial++) {
            mock_flash_t f;
            mock_init(&f, base.size);
            memcpy(f.mem, base.mem, base.size);

            assert(init_log(&log, &f) == HISTORY_LOG_OK);
            assert(log.latest_seq == 168);

            /* 逐条追加，直到触发第 cut_op 次写/擦操作掉电 */
            int ops = 0;
            for (int k = 0; k < 4; k++) {
                size_t w0 = f.write_calls, e0 = f.erase_calls;
                if (ops + 1 == cut_op) {
                    if (partial) f.partial_write_bytes = 3;
                    else f.fail_next_write = 1;
                }
                history_record_t r = make_rec(log.next_seq);
                (void)history_log_append(&log, &r);
                ops += (int)((f.write_calls - w0) + (f.erase_calls - e0));
                if (ops >= cut_op) break;
            }

            /* 模拟重启恢复 */
            memset(&log, 0, sizeof(log));
            assert(init_log(&log, &f) == HISTORY_LOG_OK);
            assert(log.available);

            /* 读取现有全部记录：必须严格连续 1..latest_seq */
            history_record_t out[400];
            size_t n = history_log_read(&log, 1, 0, out, 400);
            assert(n == log.latest_seq);
            for (size_t i = 0; i < n; i++) {
                assert(out[i].seq == (uint32_t)(i + 1));
            }

            /* 恢复后续写 200 条（跨扇区），记录仍连续且无 NOR 违规 */
            append_n(&log, 200);
            n = history_log_read(&log, 1, 0, out, 400);
            assert(n == log.latest_seq - log.oldest_seq + 1U);
            for (size_t i = 0; i < n; i++) {
                assert(out[i].seq == log.oldest_seq + (uint32_t)i);
            }
            assert_no_flash_violations(&f);
            mock_free(&f);
        }
    }

    mock_free(&base);
    TEST_PASS("power_cut_at_every_operation");
}

int main(void)
{
    printf("Running history_log host tests...\n");
    test_crc16_ccitt_vector();
    test_record_encode_decode_layout();
    test_blank_init_and_sector_header();
    test_two_phase_commit_order();
    test_170_records_cross_sector();
    test_wraparound_overwrite_and_order();
    test_reboot_continue_append();
    test_dirty_half_written_slot_recovery();
    test_torn_new_sector_header_recovery();
    test_crc_corruption_filtering();
    test_since_seq_latest_incremental_and_snapshot();
    test_full_partition_224_sectors();
    test_invalid_args_and_io_errors();
    test_power_cut_at_every_operation();
    printf("ALL 14 TESTS PASSED\n");
    return 0;
}
