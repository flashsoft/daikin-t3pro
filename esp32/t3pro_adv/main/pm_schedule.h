/**
 * @file pm_schedule.h
 * @brief PM2.5 间歇测量纯软件调度（真机与模拟传感器共用，便于主机测试）
 */
#ifndef DAIKIN_PM_SCHEDULE_H
#define DAIKIN_PM_SCHEDULE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** PM2.5 间歇测量工作状态 */
typedef enum {
    PM_DUTY_SLEEP = 0,      /* 休眠中（风扇停转） */
    PM_DUTY_WARMUP = 1,     /* 预热中（风扇启动） */
    PM_DUTY_MEASURE = 2,    /* 测量采样中 */
} pm_duty_state_t;

#define PM_SCHEDULE_CYCLE_SEC   600u
#define PM_SCHEDULE_WARMUP_SEC  10u
#define PM_SCHEDULE_MEASURE_SEC 40u
#define PM_SCHEDULE_SLEEP_SEC   (PM_SCHEDULE_CYCLE_SEC - PM_SCHEDULE_MEASURE_SEC)

enum {
    PM_SCHEDULE_EVENT_NONE  = 0,
    PM_SCHEDULE_EVENT_START = 1u << 0,  /* 进入预热：打开风扇，并清零本轮采样有效标记 */
    PM_SCHEDULE_EVENT_STOP  = 1u << 1,  /* 测量结束：关闭风扇，此刻写入一条历史记录 */
};

typedef struct {
    pm_duty_state_t state;
    uint32_t phase_start_ms;
    bool initialized;
    bool sampled_this_round;
} pm_schedule_t;

/**
 * 推进调度状态机（无符号差值，兼容毫秒计数回绕）。
 * 返回 PM_SCHEDULE_EVENT_* 位掩码；每次测量结束仅产生一次 STOP 边沿。
 */
static inline uint32_t pm_schedule_tick(pm_schedule_t *s, uint32_t now_ms,
                                        pm_duty_state_t *out_state,
                                        uint16_t *elapsed_sec, uint16_t *remain_sec)
{
    uint32_t events = PM_SCHEDULE_EVENT_NONE;
    if (!s->initialized) {
        s->initialized = true;
        s->state = PM_DUTY_WARMUP;
        s->phase_start_ms = now_ms;
        s->sampled_this_round = false;
        events |= PM_SCHEDULE_EVENT_START;
    }

    uint32_t elapsed = (uint32_t)(now_ms - s->phase_start_ms) / 1000u;
    if (s->state == PM_DUTY_WARMUP) {
        if (elapsed >= PM_SCHEDULE_WARMUP_SEC) {
            s->state = PM_DUTY_MEASURE;
        }
    } else if (s->state == PM_DUTY_MEASURE) {
        if (elapsed >= PM_SCHEDULE_MEASURE_SEC) {
            s->state = PM_DUTY_SLEEP;
            s->phase_start_ms = now_ms;
            events |= PM_SCHEDULE_EVENT_STOP;
        }
    } else {
        if (elapsed >= PM_SCHEDULE_SLEEP_SEC) {
            s->state = PM_DUTY_WARMUP;
            s->phase_start_ms = now_ms;
            s->sampled_this_round = false;
            events |= PM_SCHEDULE_EVENT_START;
        }
    }

    elapsed = (uint32_t)(now_ms - s->phase_start_ms) / 1000u;
    uint32_t remain = (s->state == PM_DUTY_SLEEP)
        ? (PM_SCHEDULE_SLEEP_SEC > elapsed ? PM_SCHEDULE_SLEEP_SEC - elapsed : 0u)
        : (PM_SCHEDULE_MEASURE_SEC > elapsed ? PM_SCHEDULE_MEASURE_SEC - elapsed : 0u);

    if (out_state) *out_state = s->state;
    if (elapsed_sec) *elapsed_sec = (uint16_t)elapsed;
    if (remain_sec) *remain_sec = (uint16_t)remain;
    return events;
}

/* 扫描响应（Manufacturer Data，14B，小端；前 10B 与 v1.1.5~v1.1.8 完全兼容）：
 *   [0..1]=1C DA  [2]=pm_state  [3..4]=elapsed_sec  [5..6]=remain_sec  [7..8]=cycle_sec
 *   [9]=flags：bit0=pm_health（1 正常 / 0 异常）
 *              bit1=时间基准标志：1 表示 [10..13] 为 Unix UTC 秒；0 表示开机秒数（uptime）
 *   [10..13]=timestamp（本次派发时刻，每次本地广播约 6s 派发一次，客户端据此去重与校正倒计时） */
#define PM_SCAN_RSP_LEN        14u
#define PM_SCAN_FLAG_HEALTH    0x01u
#define PM_SCAN_FLAG_TS_EPOCH  0x02u

static inline void pm_scan_response_pack(uint8_t out[PM_SCAN_RSP_LEN],
                                         pm_duty_state_t state,
                                         uint16_t elapsed_sec, uint16_t remain_sec,
                                         bool pm_healthy, uint32_t timestamp,
                                         bool ts_is_epoch)
{
    out[0] = 0x1C; out[1] = 0xDA;
    out[2] = (uint8_t)state;
    out[3] = (uint8_t)(elapsed_sec & 0xFFu); out[4] = (uint8_t)(elapsed_sec >> 8);
    out[5] = (uint8_t)(remain_sec & 0xFFu);  out[6] = (uint8_t)(remain_sec >> 8);
    out[7] = (uint8_t)(PM_SCHEDULE_CYCLE_SEC & 0xFFu);
    out[8] = (uint8_t)(PM_SCHEDULE_CYCLE_SEC >> 8);
    out[9] = (uint8_t)((pm_healthy ? PM_SCAN_FLAG_HEALTH : 0u) |
                       (ts_is_epoch ? PM_SCAN_FLAG_TS_EPOCH : 0u));
    out[10] = (uint8_t)(timestamp & 0xFFu);
    out[11] = (uint8_t)((timestamp >> 8) & 0xFFu);
    out[12] = (uint8_t)((timestamp >> 16) & 0xFFu);
    out[13] = (uint8_t)((timestamp >> 24) & 0xFFu);
}

#ifdef __cplusplus
}
#endif
#endif /* DAIKIN_PM_SCHEDULE_H */
