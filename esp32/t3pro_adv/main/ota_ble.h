/**
 * @file ota_ble.h
 * @brief 基于 BLE GATT 的 ESP32 双分区 OTA 刷机服务（供 Mac AirTray 无线刷机）
 */
#ifndef OTA_BLE_H
#define OTA_BLE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/** 初始化 OTA 状态（在 gatt_miot_register_svcs 前调用） */
void ota_ble_init(void);

/** 注入特征值 notify 出口与句柄 */
void ota_ble_set_transport(int (*notify_fn)(uint16_t, const uint8_t *, size_t), uint16_t chr_handle);

/** 处理 0xDA1F 特征值写入，返回 0 表示已处理 */
int ota_ble_on_write(uint16_t conn_handle, const uint8_t *data, size_t len);

/** 当前是否正在通过 BLE 接收 OTA 固件（用于状态灯快闪） */
int ota_ble_is_active(void);

/** 蓝牙断连时调用：若正在 OTA 则自动中止并回到空闲态 */
void ota_ble_on_disconnect(void);

#ifdef __cplusplus
}
#endif
#endif /* OTA_BLE_H */
