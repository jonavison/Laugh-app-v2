// dlopen shim over the bundled FFmpeg (direct builds only). Same pattern as LibmpvEmbed:
// nothing links FFmpeg at build time, so App Store builds and missing dylibs just report
// "not loaded" and the player keeps its other routes.
#include "lav_embed.h"
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/mastering_display_metadata.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#define API_FN(name) __typeof__(&name) name
static struct {
    API_FN(avutil_version);
    API_FN(av_version_info);
    API_FN(av_strerror);
    API_FN(av_dict_get);
    API_FN(av_log_set_level);
    API_FN(avcodec_version);
    API_FN(avcodec_get_name);
    API_FN(av_packet_alloc);
    API_FN(av_packet_free);
    API_FN(av_packet_unref);
    API_FN(av_packet_side_data_get);
    API_FN(avformat_version);
    API_FN(avformat_open_input);
    API_FN(avformat_find_stream_info);
    API_FN(avformat_close_input);
    API_FN(av_read_frame);
    API_FN(avformat_seek_file);
} L;
static int loaded = 0;      /* 1 ok, -1 failed */
static char load_error[256];

static void *open_lib(const char *dir, const char *name) {
    char path[1024];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) snprintf(load_error, sizeof load_error, "dlopen %s: %s", name, dlerror());
    return h;
}

#define SYM(lib, name) do { \
    *(void **)&L.name = dlsym(lib, #name); \
    if (!L.name) { snprintf(load_error, sizeof load_error, "missing symbol %s", #name); return (loaded = -1); } \
} while (0)

int lav_embed_load(const char *lib_dir) {
    if (loaded) return loaded == 1 ? 0 : -1;
    if (!lib_dir || !lib_dir[0]) { snprintf(load_error, sizeof load_error, "no lib dir"); return (loaded = -1); }
    void *u = open_lib(lib_dir, "libavutil.60.dylib");
    void *c = u ? open_lib(lib_dir, "libavcodec.62.dylib") : NULL;
    void *f = c ? open_lib(lib_dir, "libavformat.62.dylib") : NULL;
    if (!f) return (loaded = -1);
    SYM(u, avutil_version); SYM(u, av_version_info); SYM(u, av_strerror); SYM(u, av_dict_get); SYM(u, av_log_set_level);
    SYM(c, avcodec_version); SYM(c, avcodec_get_name); SYM(c, av_packet_alloc); SYM(c, av_packet_free);
    SYM(c, av_packet_unref); SYM(c, av_packet_side_data_get);
    SYM(f, avformat_version); SYM(f, avformat_open_input); SYM(f, avformat_find_stream_info);
    SYM(f, avformat_close_input); SYM(f, av_read_frame); SYM(f, avformat_seek_file);
    /* Struct layouts come from the pinned headers: majors must match exactly. */
    if (L.avutil_version() >> 16 != LIBAVUTIL_VERSION_MAJOR
        || L.avcodec_version() >> 16 != LIBAVCODEC_VERSION_MAJOR
        || L.avformat_version() >> 16 != LIBAVFORMAT_VERSION_MAJOR) {
        snprintf(load_error, sizeof load_error, "ABI mismatch: runtime %u/%u/%u, headers %d/%d/%d",
                 L.avutil_version() >> 16, L.avcodec_version() >> 16, L.avformat_version() >> 16,
                 LIBAVUTIL_VERSION_MAJOR, LIBAVCODEC_VERSION_MAJOR, LIBAVFORMAT_VERSION_MAJOR);
        return (loaded = -1);
    }
    L.av_log_set_level(AV_LOG_ERROR);
    loaded = 1;
    return 0;
}

int lav_embed_is_loaded(void) { return loaded == 1; }
const char *lav_embed_version(void) { return loaded == 1 ? L.av_version_info() : ""; }
const char *lav_embed_load_error(void) { return load_error; }

struct LavFile {
    AVFormatContext *fmt;
    AVPacket *pkt;
};

LavFile *lav_open(const char *path, char *err, int errlen) {
    if (loaded != 1) { snprintf(err, errlen, "libav not loaded"); return NULL; }
    LavFile *f = calloc(1, sizeof *f);
    int r = L.avformat_open_input(&f->fmt, path, NULL, NULL);
    if (r < 0) { L.av_strerror(r, err, errlen); free(f); return NULL; }
    /* Matroska headers describe every track; skip the slow probe-decode pass. */
    f->fmt->probesize = 1 << 20;
    f->fmt->max_analyze_duration = 0;
    r = L.avformat_find_stream_info(f->fmt, NULL);
    if (r < 0) { L.av_strerror(r, err, errlen); L.avformat_close_input(&f->fmt); free(f); return NULL; }
    f->pkt = L.av_packet_alloc();
    return f;
}

void lav_close(LavFile *f) {
    if (!f) return;
    L.av_packet_free(&f->pkt);
    L.avformat_close_input(&f->fmt);
    free(f);
}

int lav_stream_count(const LavFile *f) { return (int)f->fmt->nb_streams; }

double lav_duration_sec(const LavFile *f) {
    return f->fmt->duration > 0 ? (double)f->fmt->duration / AV_TIME_BASE : 0;
}

static void put_be16(uint8_t *p, unsigned v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static void put_be32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = (uint8_t)v; }

int lav_stream_info(const LavFile *f, int index, LavStreamInfo *o) {
    if (index < 0 || index >= (int)f->fmt->nb_streams) return -1;
    AVStream *st = f->fmt->streams[index];
    AVCodecParameters *cp = st->codecpar;
    memset(o, 0, sizeof *o);
    o->index = index;
    o->media = cp->codec_type == AVMEDIA_TYPE_VIDEO ? LAV_VIDEO
             : cp->codec_type == AVMEDIA_TYPE_AUDIO ? LAV_AUDIO
             : cp->codec_type == AVMEDIA_TYPE_SUBTITLE ? LAV_SUBTITLE : LAV_OTHER;
    if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) o->media = LAV_OTHER;
    strlcpy(o->codec_name, L.avcodec_get_name(cp->codec_id), sizeof o->codec_name);
    o->profile = cp->profile;
    o->tb_num = st->time_base.num; o->tb_den = st->time_base.den;
    o->width = cp->width; o->height = cp->height;
    o->sample_rate = cp->sample_rate;
    o->channels = cp->ch_layout.nb_channels;
    o->bit_rate = cp->bit_rate;
    o->extradata = cp->extradata; o->extradata_size = cp->extradata_size;
    AVDictionaryEntry *e;
    if ((e = L.av_dict_get(st->metadata, "language", NULL, 0))) strlcpy(o->language, e->value, sizeof o->language);
    if ((e = L.av_dict_get(st->metadata, "title", NULL, 0))) strlcpy(o->title, e->value, sizeof o->title);
    o->is_default = (st->disposition & AV_DISPOSITION_DEFAULT) != 0;
    o->is_forced = (st->disposition & AV_DISPOSITION_FORCED) != 0;
    o->color_primaries = cp->color_primaries; o->color_trc = cp->color_trc;
    o->colorspace = cp->color_space; o->color_range = cp->color_range;
    o->dovi_profile = -1;

    const AVPacketSideData *sd;
    sd = L.av_packet_side_data_get(cp->coded_side_data, cp->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (sd) {
        const AVDOVIDecoderConfigurationRecord *d = (const void *)sd->data;
        uint8_t *b = o->dovi_box;  /* ISO/IEC 14496-15 Dolby Vision configuration box payload */
        b[0] = d->dv_version_major; b[1] = d->dv_version_minor;
        put_be16(b + 2, (unsigned)(d->dv_profile & 0x7f) << 9 | (unsigned)(d->dv_level & 0x3f) << 3
                        | (unsigned)(d->rpu_present_flag & 1) << 2 | (unsigned)(d->el_present_flag & 1) << 1
                        | (unsigned)(d->bl_present_flag & 1));
        b[4] = (uint8_t)((d->dv_bl_signal_compatibility_id & 0xf) << 4 | (d->dv_md_compression & 0x3) << 2);
        o->dovi_profile = d->dv_profile;
    }
    sd = L.av_packet_side_data_get(cp->coded_side_data, cp->nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    if (sd) {
        const AVMasteringDisplayMetadata *m = (const void *)sd->data;
        if (m->has_primaries && m->has_luminance) {
            /* SMPTE ST 2086 SEI order: G, B, R (units 0.00002), white point, max/min luminance (0.0001 cd/m2). */
            static const int order[3] = {1, 2, 0};
            uint8_t *p = o->mastering_display;
            for (int i = 0; i < 3; i++) {
                put_be16(p, (unsigned)(av_q2d(m->display_primaries[order[i]][0]) * 50000 + 0.5)); p += 2;
                put_be16(p, (unsigned)(av_q2d(m->display_primaries[order[i]][1]) * 50000 + 0.5)); p += 2;
            }
            put_be16(p, (unsigned)(av_q2d(m->white_point[0]) * 50000 + 0.5)); p += 2;
            put_be16(p, (unsigned)(av_q2d(m->white_point[1]) * 50000 + 0.5)); p += 2;
            put_be32(p, (uint32_t)(av_q2d(m->max_luminance) * 10000 + 0.5)); p += 4;
            put_be32(p, (uint32_t)(av_q2d(m->min_luminance) * 10000 + 0.5));
            o->has_mastering_display = 1;
        }
    }
    sd = L.av_packet_side_data_get(cp->coded_side_data, cp->nb_coded_side_data, AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    if (sd) {
        const AVContentLightMetadata *c = (const void *)sd->data;
        put_be16(o->content_light, c->MaxCLL); put_be16(o->content_light + 2, c->MaxFALL);
        o->has_content_light = 1;
    }
    return 0;
}

int lav_read(LavFile *f, LavPacket *o) {
    L.av_packet_unref(f->pkt);
    int r = L.av_read_frame(f->fmt, f->pkt);
    if (r == AVERROR_EOF) return 1;
    if (r < 0) return r;
    o->stream = f->pkt->stream_index;
    o->pts = f->pkt->pts == AV_NOPTS_VALUE ? INT64_MIN : f->pkt->pts;
    o->dts = f->pkt->dts == AV_NOPTS_VALUE ? INT64_MIN : f->pkt->dts;
    o->duration = f->pkt->duration;
    o->keyframe = (f->pkt->flags & AV_PKT_FLAG_KEY) != 0;
    o->data = f->pkt->data;
    o->size = f->pkt->size;
    return 0;
}

int lav_seek(LavFile *f, double sec) {
    L.av_packet_unref(f->pkt);
    int64_t ts = (int64_t)(sec * AV_TIME_BASE);
    return L.avformat_seek_file(f->fmt, -1, INT64_MIN, ts, ts, AVSEEK_FLAG_BACKWARD);
}
