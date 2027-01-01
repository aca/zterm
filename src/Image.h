#pragma once
#include <stdint.h>

// One clipped placement. Pixel bytes are borrowed until the next VT mutation.
typedef struct {
    const uint8_t *pixels;
    uint64_t generation;
    uint32_t id, width, height, channels;
    uint32_t x, y, w, h;
    uint32_t skipX, skipY, drawW, drawH;
    uint32_t srcX, srcY, srcW, srcH;
    int32_t z;
    uint32_t layer;
} ZTermImage;
