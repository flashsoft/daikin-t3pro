/**
 * @file sensors_sim.c
 * @brief 纯软件模拟传感器数据源（用于 ESP32-S3 等无大金板载传感器的开发板）
 *
 * 实现与 sensors.h 相同的接口，生成缓慢波动的温湿度与 CO2 数据：
 *   - 温度：约 24.0 ~ 28.0 ℃（0.1℃ 分辨率），正弦慢漂 + 微小随机抖动
 *   - 湿度：约 45 ~ 68 %RH，与温度反向慢漂 + 微小随机抖动
 *   - CO2 ：约 420 ~ 880 ppm，模拟室内人员活动起伏 + 微小随机抖动
 *
 * 注意：蓝牙网关通常只对“发生变化”的属性重复上报，历史曲线需要数值持续
 * 缓慢变化才能绘制，因此这里不写死固定值。
 */
#include "sensors.h"

#include <math.h>
#include "esp_log.h"
#include "esp_random.h"
#include "esp_timer.h"

static const char *TAG = "SIM_SENS";
int daikin_pm_sample_ok = 1;   /* 模拟数据始终有效 */

static float s_phase;       /* 慢漂相位（rad） */
static float s_co2_phase;   /* CO2 相位（rad），与温湿度错开 */

static float frand_range(float lo, float hi)
{
    return lo + (hi - lo) * ((float)(esp_random() & 0xFFFF) / 65535.0f);
}

bool daikin_sensors_init(void)
{
    /* 上电随机相位，避免每次烧录/重启曲线完全重合 */
    s_phase     = frand_range(0.0f, 2.0f * (float)M_PI);
    s_co2_phase = frand_range(0.0f, 2.0f * (float)M_PI);
    ESP_LOGI(TAG, "simulated sensors ready (no HDC1080 / CM1106 hardware)");
    return true;
}

int daikin_sensors_read(int16_t *temp_x10, uint8_t *hum_pct, uint16_t *co2_ppm)
{
    /* 每次轮询推进一点相位（正常 10s 一次；即使被更频繁调用也有步长上限） */
    static int64_t s_last_us;
    int64_t now = esp_timer_get_time();
    float dt = (s_last_us == 0) ? 10.0f : (float)(now - s_last_us) / 1e6f;
    s_last_us = now;
    if (dt > 30.0f) dt = 30.0f;

    /* 约 20 分钟一个温湿度周期，约 8 分钟一个 CO2 周期 */
    s_phase     += dt * (2.0f * (float)M_PI / 1200.0f);
    s_co2_phase += dt * (2.0f * (float)M_PI / 480.0f);
    if (s_phase > 2.0f * (float)M_PI) s_phase -= 2.0f * (float)M_PI;
    if (s_co2_phase > 2.0f * (float)M_PI) s_co2_phase -= 2.0f * (float)M_PI;

    float t = 26.0f + 2.0f * sinf(s_phase) + frand_range(-0.08f, 0.08f);
    float h = 56.0f - 9.0f * sinf(s_phase) + frand_range(-0.6f, 0.6f);
    float c = 650.0f + 220.0f * sinf(s_co2_phase) + frand_range(-8.0f, 8.0f);

    if (h < 0.0f) h = 0.0f;
    if (h > 100.0f) h = 100.0f;
    if (c < 400.0f) c = 400.0f;

    *temp_x10 = (int16_t)(t * 10.0f + 0.5f);
    *hum_pct  = (uint8_t)(h + 0.5f);
    *co2_ppm  = (uint16_t)(c + 0.5f);
    return DAIKIN_SENS_TH | DAIKIN_SENS_CO2;
}

int daikin_sensors_read_pm(uint16_t *pm25, uint16_t *pm10)
{
    float phase = s_phase * 1.7f;
    *pm25 = (uint16_t)(12.0f + 8.0f * sinf(phase) + frand_range(0.0f, 2.0f));
    *pm10 = (uint16_t)(18.0f + 12.0f * sinf(phase) + frand_range(0.0f, 3.0f));
    return 1;
}

int daikin_sensors_calibrate_co2(uint16_t ppm)
{
    (void)ppm;
    return 1;
}

pm_duty_state_t daikin_sensors_pm_duty_tick(uint16_t *pm25, uint16_t *pm10,
                                            uint16_t *elapsed_sec, uint16_t *remain_sec)
{
    static pm_schedule_t s_sched;
    static uint32_t s_last_try_ms;
    pm_duty_state_t state;
    uint32_t now = (uint32_t)(esp_timer_get_time() / 1000);
    uint32_t ev = pm_schedule_tick(&s_sched, now, &state, elapsed_sec, remain_sec);
    if (ev & PM_SCHEDULE_EVENT_START) {
        daikin_pm_sample_ok = 0;
    }
    if (state == PM_DUTY_MEASURE && (now - s_last_try_ms >= 2000)) {
        s_last_try_ms = now;
        if (daikin_sensors_read_pm(pm25, pm10)) {
            s_sched.sampled_this_round = true;
            daikin_pm_sample_ok = 1;
        }
    }
    return state;
}
