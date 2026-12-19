#include "lav.h"
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/avstring.h>
#include <string.h>

struct LavFile {
    AVFormatContext *fmt;
    AVPacket *pkt;
};

const char *lav_version(void) { return av_version_info(); }

LavFile *lav_open(const char *path, char *err, int errlen) {
    LavFile *f = calloc(1, sizeof *f);
    int r = avformat_open_input(&f->fmt, path, NULL, NULL);
    if (r < 0) { av_strerror(r, err, errlen); free(f); return NULL; }
    /* Matroska headers already describe every track; skip the slow probe-decode pass. */
    f->fmt->probesize = 1 << 20;
    f->fmt->max_analyze_duration = 0;
    r = avformat_find_stream_info(f->fmt, NULL);
    if (r < 0) { av_strerror(r, err, errlen); avformat_close_input(&f->fmt); free(f); return NULL; }
    f->pkt = av_packet_alloc();
    return f;
}

void lav_close(LavFile *f) {
    if (!f) return;
    av_packet_free(&f->pkt);
    avformat_close_input(&f->fmt);
    free(f);
}

int lav_stream_count(const LavFile *f) { return (int)f->fmt->nb_streams; }
double lav_duration_sec(const LavFile *f) {
    return f->fmt->duration > 0 ? (double)f->fmt->duration / AV_TIME_BASE : 0;
}

static void put_be16(uint8_t *p, unsigned v) { p[0] = v >> 8; p[1] = v; }
static void put_be32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }

int lav_stream_info(const LavFile *f, int index, LavStreamInfo *o) {
    if (index < 0 || index >= (int)f->fmt->nb_streams) return -1;
    AVStream *st = f->fmt->streams[index];
    AVCodecParameters *cp = st->codecpar;
    memset(o, 0, sizeof *o);
    o->index = index;
    o->media = cp->codec_type == AVMEDIA_TYPE_VIDEO ? LAV_VIDEO
             : cp->codec_type == AVMEDIA_TYPE_AUDIO ? LAV_AUDIO
             : cp->codec_type == AVMEDIA_TYPE_SUBTITLE ? LAV_SUBTITLE : LAV_OTHER;
    av_strlcpy(o->codec_name, avcodec_get_name(cp->codec_id), sizeof o->codec_name);
    o->profile = cp->profile;
    o->tb_num = st->time_base.num; o->tb_den = st->time_base.den;
    o->width = cp->width; o->height = cp->height;
    o->sample_rate = cp->sample_rate;
    o->channels = cp->ch_layout.nb_channels;
    o->channel_mask = cp->ch_layout.order == AV_CHANNEL_ORDER_NATIVE ? cp->ch_layout.u.mask : 0;
    o->frame_size = cp->frame_size;
    o->bit_rate = cp->bit_rate;
    o->extradata = cp->extradata; o->extradata_size = cp->extradata_size;
    AVDictionaryEntry *e;
    if ((e = av_dict_get(st->metadata, "language", NULL, 0))) av_strlcpy(o->language, e->value, sizeof o->language);
    if ((e = av_dict_get(st->metadata, "title", NULL, 0))) av_strlcpy(o->title, e->value, sizeof o->title);
    o->is_default = (st->disposition & AV_DISPOSITION_DEFAULT) != 0;
    o->color_primaries = cp->color_primaries; o->color_trc = cp->color_trc;
    o->colorspace = cp->color_space; o->color_range = cp->color_range;
    o->dovi_profile = -1;

    const AVPacketSideData *sd;
    sd = av_packet_side_data_get(cp->coded_side_data, cp->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (sd) {
        const AVDOVIDecoderConfigurationRecord *d = (const void *)sd->data;
        uint8_t *b = o->dovi_box;  /* ISO/IEC 14496-15 Dolby Vision configuration (24 bytes) */
        b[0] = d->dv_version_major; b[1] = d->dv_version_minor;
        put_be16(b + 2, (d->dv_profile & 0x7f) << 9 | (d->dv_level & 0x3f) << 3
                        | (d->rpu_present_flag & 1) << 2 | (d->el_present_flag & 1) << 1 | (d->bl_present_flag & 1));
        b[4] = (d->dv_bl_signal_compatibility_id & 0xf) << 4 | (d->dv_md_compression & 0x3) << 2;
        o->dovi_profile = d->dv_profile;
    }
    sd = av_packet_side_data_get(cp->coded_side_data, cp->nb_coded_side_data, AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    if (sd) {
        const AVMasteringDisplayMetadata *m = (const void *)sd->data;
        if (m->has_primaries && m->has_luminance) {
            /* SMPTE ST 2086 SEI order: G, B, R primaries (units 0.00002), white point, max/min luminance. */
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
    sd = av_packet_side_data_get(cp->coded_side_data, cp->nb_coded_side_data, AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    if (sd) {
        const AVContentLightMetadata *c = (const void *)sd->data;
        put_be16(o->content_light, c->MaxCLL); put_be16(o->content_light + 2, c->MaxFALL);
        o->has_content_light = 1;
    }
    return 0;
}

int lav_read(LavFile *f, LavPacket *o) {
    av_packet_unref(f->pkt);
    int r = av_read_frame(f->fmt, f->pkt);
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
    av_packet_unref(f->pkt);
    int64_t ts = (int64_t)(sec * AV_TIME_BASE);
    return avformat_seek_file(f->fmt, -1, INT64_MIN, ts, ts, AVSEEK_FLAG_BACKWARD);
}
