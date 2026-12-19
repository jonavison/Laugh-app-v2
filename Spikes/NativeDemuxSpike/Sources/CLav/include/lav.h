#ifndef LAV_H
#define LAV_H
#include <stdint.h>

/// Opaque libavformat demux handle. Swift never sees FFmpeg structs.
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
    uint64_t channel_mask;   /* 0 if unknown/custom order */
    int frame_size;
    int64_t bit_rate;
    const uint8_t *extradata;
    int extradata_size;
    char language[16];
    char title[128];
    int is_default;
    int color_primaries, color_trc, colorspace, color_range;
    /* Dolby Vision: config box payload (dvcC for profile <= 7, dvvC for 8..10). */
    uint8_t dovi_box[24];
    int dovi_profile;        /* -1 when absent */
    /* HDR10 static metadata, already encoded as the CoreMedia big-endian SEI payloads. */
    uint8_t mastering_display[24];
    int has_mastering_display;
    uint8_t content_light[4];
    int has_content_light;
} LavStreamInfo;

typedef struct {
    int stream;
    int64_t pts, dts, duration;  /* stream time base; INT64_MIN when unknown */
    int keyframe;
    const uint8_t *data;         /* valid until the next lav_read / lav_seek / lav_close */
    int size;
} LavPacket;

LavFile *lav_open(const char *path, char *err, int errlen);
void lav_close(LavFile *f);
int lav_stream_count(const LavFile *f);
int lav_stream_info(const LavFile *f, int index, LavStreamInfo *out);
double lav_duration_sec(const LavFile *f);
/// 0 = packet, 1 = end of file, < 0 = error.
int lav_read(LavFile *f, LavPacket *out);
/// Seek so the next packets start at the keyframe at or before `sec` (all streams).
int lav_seek(LavFile *f, double sec);
const char *lav_version(void);

#endif
