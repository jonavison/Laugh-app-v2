#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Loads libavutil/libavcodec/libavformat from `lib_dir` (bundled codec-tools/lib).
/// 0 on success. Fails (and stays failed) when a library or symbol is missing or the
/// major versions differ from the pinned headers. Safe to call more than once.
int lav_embed_load(const char *lib_dir);
int lav_embed_is_loaded(void);
const char *lav_embed_version(void);
const char *lav_embed_load_error(void);

/// Opaque demuxer. Swift never sees FFmpeg structs.
typedef struct LavFile LavFile;

enum { LAV_VIDEO = 0, LAV_AUDIO = 1, LAV_SUBTITLE = 2, LAV_OTHER = 3 };

typedef struct {
    int index;
    int media;
    char codec_name[32];
    int profile;
    int tb_num, tb_den;
    int width, height;
    int sample_rate, channels;
    int64_t bit_rate;
    const uint8_t *extradata;      /* owned by the LavFile */
    int extradata_size;
    char language[16];
    char title[128];
    int is_default, is_forced;
    int color_primaries, color_trc, colorspace, color_range;
    uint8_t dovi_box[24];          /* dvcC/dvvC payload */
    int dovi_profile;              /* -1 when absent */
    uint8_t mastering_display[24]; /* CoreMedia big-endian MDCV payload */
    int has_mastering_display;
    uint8_t content_light[4];
    int has_content_light;
} LavStreamInfo;

typedef struct {
    int stream;
    int64_t pts, dts, duration;    /* stream time base; INT64_MIN when unknown */
    int keyframe;
    const uint8_t *data;           /* valid until the next lav_read / lav_seek / lav_close */
    int size;
} LavPacket;

LavFile *lav_open(const char *path, char *err, int errlen);
void lav_close(LavFile *f);
int lav_stream_count(const LavFile *f);
int lav_stream_info(const LavFile *f, int index, LavStreamInfo *out);
double lav_duration_sec(const LavFile *f);
/// 0 = packet, 1 = end of file, < 0 = error.
int lav_read(LavFile *f, LavPacket *out);
/// Next packets start at the keyframe at or before `sec`.
int lav_seek(LavFile *f, double sec);

#ifdef __cplusplus
}
#endif
