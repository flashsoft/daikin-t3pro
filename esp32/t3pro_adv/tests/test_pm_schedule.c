#include <assert.h>
#include <stdint.h>
#include <stdio.h>

#include "pm_schedule.h"

static uint32_t run_until_next_stop(pm_schedule_t *s, uint32_t *now_ms)
{
    for (int i = 0; i < 2000; i++) {
        *now_ms += 1000u;
        pm_duty_state_t st;
        uint16_t elapsed, remain;
        if (pm_schedule_tick(s, *now_ms, &st, &elapsed, &remain) & PM_SCHEDULE_EVENT_STOP) {
            assert(st == PM_DUTY_SLEEP);
            return *now_ms;
        }
    }
    assert(!"no STOP event within bound");
    return 0;
}

int main(void)
{
    pm_schedule_t s = {0};
    pm_duty_state_t st;
    uint16_t elapsed, remain;

    uint32_t ev = pm_schedule_tick(&s, 1000u, &st, &elapsed, &remain);
    assert(ev & PM_SCHEDULE_EVENT_START);
    assert(st == PM_DUTY_WARMUP && remain == 40);

    pm_schedule_tick(&s, 10000u, &st, &elapsed, &remain);
    assert(st == PM_DUTY_WARMUP && elapsed == 9 && remain == 31);
    pm_schedule_tick(&s, 11000u, &st, &elapsed, &remain);
    assert(st == PM_DUTY_MEASURE && remain == 30);

    /* 标记本轮已采样，下次唤醒必须清零 */
    s.sampled_this_round = true;

    pm_schedule_tick(&s, 40000u, &st, &elapsed, &remain);
    assert(st == PM_DUTY_MEASURE && remain == 1);
    ev = pm_schedule_tick(&s, 41000u, &st, &elapsed, &remain);
    assert(ev & PM_SCHEDULE_EVENT_STOP);
    assert(st == PM_DUTY_SLEEP && elapsed == 0 && remain == 560);

    /* 旧的 5 分钟周期此时已唤醒；10 分钟周期必须仍在休眠 */
    pm_schedule_tick(&s, 301000u, &st, &elapsed, &remain);
    assert(st == PM_DUTY_SLEEP && remain == 300);
    pm_schedule_tick(&s, 600000u, &st, &elapsed, &remain);
    assert(st == PM_DUTY_SLEEP && remain == 1);

    ev = pm_schedule_tick(&s, 601000u, &st, &elapsed, &remain);
    assert(ev & PM_SCHEDULE_EVENT_START);
    assert(st == PM_DUTY_WARMUP);
    assert(!s.sampled_this_round);

    /* 连续两个记录点间隔必须为 600 秒 */
    uint32_t t = 601000u;
    uint32_t first_stop = run_until_next_stop(&s, &t);
    uint32_t second_stop = run_until_next_stop(&s, &t);
    assert(first_stop == 641000u);
    assert(second_stop - first_stop == 600000u);

    /* 毫秒计数回绕仍能正确推进 */
    pm_schedule_t w = {0};
    uint32_t base = UINT32_MAX - 5000u;
    pm_schedule_tick(&w, base, &st, &elapsed, &remain);
    assert(st == PM_DUTY_WARMUP);
    pm_schedule_tick(&w, base + 10000u, &st, &elapsed, &remain);
    assert(st == PM_DUTY_MEASURE);
    ev = pm_schedule_tick(&w, base + 40000u, &st, &elapsed, &remain);
    assert((ev & PM_SCHEDULE_EVENT_STOP) && st == PM_DUTY_SLEEP && remain == 560);

    /* 扫描响应 14B 打包：前 10B 兼容旧版，[9] 显式标志位（bit0 健康, bit1=1 Unix 秒 / 0 开机秒数），[10..13] 时间戳 LE */
    uint8_t rsp[PM_SCAN_RSP_LEN];
    pm_scan_response_pack(rsp, PM_DUTY_SLEEP, 183, 77, true, 0x68C34012u, true);
    const uint8_t expect_epoch[PM_SCAN_RSP_LEN] = {
        0x1C, 0xDA, 0x00, 0xB7, 0x00, 0x4D, 0x00, 0x58, 0x02,
        0x03, 0x12, 0x40, 0xC3, 0x68
    };
    for (size_t i = 0; i < PM_SCAN_RSP_LEN; i++) assert(rsp[i] == expect_epoch[i]);

    /* 未校时：bit1 必须为 0，timestamp 为开机秒数 */
    pm_scan_response_pack(rsp, PM_DUTY_MEASURE, 20, 20, true, 42u, false);
    assert(rsp[2] == PM_DUTY_MEASURE);
    assert((rsp[9] & PM_SCAN_FLAG_TS_EPOCH) == 0 && (rsp[9] & PM_SCAN_FLAG_HEALTH) == PM_SCAN_FLAG_HEALTH);
    assert(rsp[10] == 42 && rsp[11] == 0 && rsp[12] == 0 && rsp[13] == 0);

    puts("test_pm_schedule: all assertions passed");
    return 0;
}
