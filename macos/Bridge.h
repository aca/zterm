#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include "../src/Image.h"

// Borrowed until the next call to render or resize. Positions are in pixels.
typedef struct {
    uint32_t cp, fg, bg, line, cursor;
    uint32_t markStart;
    uint16_t x, y;
    uint8_t width, style, decorations, markCount;
} ZTermTile;
typedef struct {
    const ZTermTile *tiles;
    const ZTermImage *images;
    size_t imageCount;
    const uint32_t *marks;
    int32_t count, markCount, cursorX, cursorY;
    uint32_t background;
    bool clear;
} ZTermFrame;

#ifndef ZTERM_MAC
int zterm_start(char **argv, int width, int height, int cw, int ch);
int zterm_child_fd(void);
int zterm_close(void);
bool zterm_read(void);
int zterm_flush(void);
void zterm_resize(int width, int height, int cw, int ch);
void zterm_preedit(const uint32_t *points, size_t len);
void zterm_key(uint16_t code, uint32_t base, int mods, int action, const uint8_t *text, size_t len);
bool zterm_paste_event(void);
void zterm_clipboard_reply(const void *request, bool has_text, const uint8_t *text, size_t text_len,
                           bool has_png, const uint8_t *png, size_t png_len);
void zterm_clipboard_init(void *ctx, void (*read_fn)(void *, const void *, bool, bool),
                          bool (*write_fn)(void *, const uint8_t *, size_t, const uint8_t *, size_t));
void zterm_paste(uint8_t *data, size_t len);
const uint8_t *zterm_copy(size_t *length);
void zterm_pointer(int x, int y, int button, int mods, bool motion, bool press);
void zterm_focus(bool focused);
bool zterm_mouse_motion(void);
int64_t zterm_delay(void);
void zterm_render(ZTermFrame *frame);
void zterm_invalidate(void);
#endif
