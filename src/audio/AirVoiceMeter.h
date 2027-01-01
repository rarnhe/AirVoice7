#pragma once
#include <math.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

// Signed little-endian PCM16, mono, 16 kHz. Keep raw audio in the recorder.
typedef struct { unsigned peak, rms; } AVMeter;
static inline AVMeter AVMeasure(const void *data, size_t length) {
    const int16_t *samples = (const int16_t *)data;
    size_t count = length / 2;
    uint64_t sum = 0;
    unsigned peak = 0;
    for (size_t i = 0; i < count; i++) {
        int v = samples[i];
        unsigned a = v < 0 ? -v : v;
        if (a > peak) peak = a;
        sum += a * a;
    }
    return (AVMeter){peak, count ? (unsigned)sqrt((double)sum/count) : 0};
}

static inline const char *AVCheckPCM(size_t length, AVMeter meter) {
    if (length % 2 || length > 1920000) return "invalid PCM length";
    if (length < 6400) return "recording shorter than 200 ms";
    if (meter.peak < 32 || meter.rms < 4) return "silent or near-silent recording";
    return NULL;
}

static inline int AVValidWav(const void *data, size_t bytes, size_t pcm) {
    if (!data || bytes != 44 + pcm || bytes < 44) return 0;
    const unsigned char *p = data;
    uint32_t riff, size;
    memcpy(&riff, p + 4, 4);
    memcpy(&size, p + 40, 4);
    return !memcmp(p, "RIFF", 4) && riff == bytes - 8 &&
        !memcmp(p+8, "WAVEfmt ", 8) && !memcmp(p+36, "data", 4) && size == pcm &&
        !memcmp(p+16, "\x10\0\0\0\1\0\1\0\x80\x3e\0\0\0\x7d\0\0\2\0\x10\0", 20);
}
