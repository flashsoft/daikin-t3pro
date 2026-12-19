#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "esp_err.h"
#include "esp_flash.h"

typedef int esp_partition_type_t;
typedef int esp_partition_subtype_t;
typedef struct esp_partition_t esp_partition_t;
typedef struct esp_partition_iterator_opaque_ *esp_partition_iterator_t;

#define ESP_PARTITION_TYPE_APP 0
#define ESP_PARTITION_TYPE_DATA 1
#define ESP_PARTITION_TYPE_ANY 0xFF
#define ESP_PARTITION_SUBTYPE_ANY 0xFF

struct esp_partition_t {
    esp_flash_t *flash_chip;
    esp_partition_type_t type;
    esp_partition_subtype_t subtype;
    uint32_t address;
    uint32_t size;
    uint32_t erase_size;
    char label[17];
    bool encrypted;
    bool readonly;
};

const esp_partition_t *esp_partition_find_first(esp_partition_type_t type, esp_partition_subtype_t subtype, const char *label);
esp_partition_iterator_t esp_partition_find(esp_partition_type_t type, esp_partition_subtype_t subtype, const char *label);
esp_partition_iterator_t esp_partition_next(esp_partition_iterator_t iterator);
const esp_partition_t *esp_partition_get(esp_partition_iterator_t iterator);
void esp_partition_iterator_release(esp_partition_iterator_t iterator);
esp_err_t esp_partition_read(const esp_partition_t *p, size_t offset, void *dst, size_t len);
esp_err_t esp_partition_write(const esp_partition_t *p, size_t offset, const void *src, size_t len);
esp_err_t esp_partition_erase_range(const esp_partition_t *p, size_t offset, size_t len);
