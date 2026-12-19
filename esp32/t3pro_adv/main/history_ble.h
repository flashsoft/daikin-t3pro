/**
 * @file history_ble.h
 * @brief 0xDA20 特征值：蓝牙校时与历史记录窗口化同步（FreeRTOS worker，不阻塞 BLE host）
 *
 * 协议（全小端）：
 *   Mac → 板子 (Write 0xDA20):
 *     [0x10][epoch_u32]                     TIME_SYNC 校时
 *     [0x11][since_seq_u32][max_count_u16]  READ_HISTORY 读取历史
 *     [0x13][next_packet_seq_u16]           ACK 窗口确认 / 请求重发序号
 *     [0x15]                                ABORT 取消同步
 *   板子 → Mac (Notify 0xDA20):
 *     [0x10][status][epoch_now_u32][uptime_now_u32][boot_first_seq_u32][latest_seq_u32] (18B)
 *     [0x11][status][count_u16][first_seq_u32][latest_seq_u32][boot_first_seq_u32]
 *           [epoch_now_u32][uptime_now_u32] (24B；status 0=OK, 1=不可用, 2=忙/MTU不足, 3=游标重置)
 *     [0x12][packet_seq_u16][count_u8][count × 24B 原始 Flash 记录]
 *     [0x14][status][last_seq_u32] (6B；全部窗口 ACK 后发送)
 */
#ifndef HISTORY_BLE_H
#define HISTORY_BLE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** 初始化历史 BLE 同步模块（互斥锁、事件队列、延迟断连定时器） */
void history_ble_init(void);

/** 处理 0xDA20 特征值写入，返回 0 表示已处理，负值表示 ATT 错误 */
int history_ble_on_write(uint16_t conn_handle, const uint8_t *data, size_t len);

/** 蓝牙断开连接时调用：取消进行中的同步并清理状态 */
void history_ble_on_disconnect(void);

/** 当前是否正在同步历史记录 */
bool history_ble_is_active(void);

/** 取消同步结束后排定的安全延迟断连（例如同一连接紧接着开始 OTA 时调用） */
void history_ble_cancel_deferred_disconnect(void);

#ifdef __cplusplus
}
#endif
#endif /* HISTORY_BLE_H */
