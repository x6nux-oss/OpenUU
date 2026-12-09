#include "openuu_vpx.h"

#ifdef OPENUU_HAS_VPX
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <vpx/vp8cx.h>
#include <vpx/vp8dx.h>
#include <vpx/vpx_decoder.h>

struct OpenUUVpxEncoder {
    vpx_codec_ctx_t codec;
    vpx_codec_enc_cfg_t config;
    vpx_img_fmt_t format;
    size_t frame_bytes;
    unsigned long frame_duration;
};

struct OpenUUVpxDecoder {
    vpx_codec_ctx_t codec;
    vpx_codec_iface_t *iface;
    vpx_img_fmt_t format;
    unsigned int width;
    unsigned int height;
    size_t frame_bytes;
    bool has_keyframe;
};

static size_t image_bytes(int width, int height, bool chroma444) {
    if (width < 2 || height < 2 || width > 3840 || height > 3840 || width % 2 || height % 2) return 0;
    return (size_t)width * height * 3 / (chroma444 ? 1 : 2);
}

bool openuu_vpx_available(void) { return true; }

OpenUUVpxEncoder *openuu_vpx_encoder_create(int width, int height, int fps, int bitrate_kbps, bool chroma444) {
    return openuu_vpx_encoder_create_for_codec(4, width, height, fps, bitrate_kbps, chroma444);
}

OpenUUVpxEncoder *openuu_vpx_encoder_create_for_codec(uint8_t codec, int width, int height, int fps, int bitrate_kbps, bool chroma444) {
    if ((codec != 3 && codec != 4) || (codec == 3 && chroma444)) return NULL;
    size_t frame_bytes = image_bytes(width, height, chroma444);
    if (!frame_bytes || fps < 1 || fps > 120 || bitrate_kbps < 1 || bitrate_kbps > 120000) return NULL;
    OpenUUVpxEncoder *encoder = calloc(1, sizeof(*encoder));
    if (!encoder) return NULL;
    vpx_codec_iface_t *iface = codec == 3 ? vpx_codec_vp8_cx() : vpx_codec_vp9_cx();
    vpx_codec_enc_cfg_t *config = &encoder->config;
    if (vpx_codec_enc_config_default(iface, config, 0) != VPX_CODEC_OK) {
        free(encoder);
        return NULL;
    }
    config->g_w = (unsigned int)width;
    config->g_h = (unsigned int)height;
    config->g_profile = chroma444 ? 1 : 0;
    config->g_timebase.num = 1;
    config->g_timebase.den = 1000000;
    config->g_threads = 4;
    config->g_lag_in_frames = 0;
    config->rc_end_usage = VPX_CBR;
    config->rc_target_bitrate = (unsigned int)bitrate_kbps;
    config->kf_max_dist = (unsigned int)fps * 2;
    if (vpx_codec_enc_init(&encoder->codec, iface, config, 0) != VPX_CODEC_OK) {
        free(encoder);
        return NULL;
    }
    vpx_codec_control(&encoder->codec, VP8E_SET_CPUUSED, codec == 3 ? 12 : 8);
    vpx_codec_control(&encoder->codec, VP8E_SET_ENABLEAUTOALTREF, 0u);
    vpx_codec_control(&encoder->codec, VP8E_SET_MAX_INTRA_BITRATE_PCT, (unsigned int)fps * 5u);
    if (codec == 4) vpx_codec_control(&encoder->codec, VP9E_SET_ROW_MT, 1u);
    encoder->format = chroma444 ? VPX_IMG_FMT_I444 : VPX_IMG_FMT_I420;
    encoder->frame_bytes = frame_bytes;
    encoder->frame_duration = (unsigned long)(1000000 / fps);
    return encoder;
}

bool openuu_vpx_encoder_set_bitrate(OpenUUVpxEncoder *encoder, int bitrate_kbps) {
    if (!encoder || bitrate_kbps < 1 || bitrate_kbps > 120000) return false;
    vpx_codec_enc_cfg_t config = encoder->config;
    config.rc_target_bitrate = (unsigned int)bitrate_kbps;
    if (vpx_codec_enc_config_set(&encoder->codec, &config) != VPX_CODEC_OK) return false;
    encoder->config = config;
    return true;
}

bool openuu_vpx_encoder_encode(OpenUUVpxEncoder *encoder, const uint8_t *input, size_t input_len,
                               int64_t pts, bool force_keyframe, const uint8_t **output,
                               size_t *output_len, bool *keyframe) {
    if (!encoder || !input || input_len != encoder->frame_bytes || !output || !output_len || !keyframe) return false;
    *output = NULL;
    *output_len = 0;
    *keyframe = false;
    vpx_image_t image;
    if (!vpx_img_wrap(&image, encoder->format, encoder->config.g_w, encoder->config.g_h, 1, (uint8_t *)input)) return false;
    image.cs = VPX_CS_BT_709;
    image.range = VPX_CR_FULL_RANGE;
    vpx_enc_frame_flags_t flags = force_keyframe ? VPX_EFLAG_FORCE_KF : 0;
    if (vpx_codec_encode(&encoder->codec, &image, pts, encoder->frame_duration, flags, VPX_DL_REALTIME) != VPX_CODEC_OK) return false;
    vpx_codec_iter_t iter = NULL;
    const vpx_codec_cx_pkt_t *packet;
    while ((packet = vpx_codec_get_cx_data(&encoder->codec, &iter))) {
        if (packet->kind != VPX_CODEC_CX_FRAME_PKT) continue;
        *output = packet->data.frame.buf;
        *output_len = packet->data.frame.sz;
        *keyframe = (packet->data.frame.flags & VPX_FRAME_IS_KEY) != 0;
        return true;
    }
    return true;
}

void openuu_vpx_encoder_destroy(OpenUUVpxEncoder *encoder) {
    if (!encoder) return;
    vpx_codec_destroy(&encoder->codec);
    free(encoder);
}

OpenUUVpxDecoder *openuu_vpx_decoder_create(int width, int height, bool chroma444) {
    return openuu_vpx_decoder_create_for_codec(4, width, height, chroma444);
}

OpenUUVpxDecoder *openuu_vpx_decoder_create_for_codec(uint8_t codec, int width, int height, bool chroma444) {
    if ((codec != 3 && codec != 4) || (codec == 3 && chroma444)) return NULL;
    size_t frame_bytes = image_bytes(width, height, chroma444);
    if (!frame_bytes) return NULL;
    OpenUUVpxDecoder *decoder = calloc(1, sizeof(*decoder));
    if (!decoder) return NULL;
    vpx_codec_dec_cfg_t config = { .threads = 4, .w = (unsigned int)width, .h = (unsigned int)height };
    decoder->iface = codec == 3 ? vpx_codec_vp8_dx() : vpx_codec_vp9_dx();
    if (vpx_codec_dec_init(&decoder->codec, decoder->iface, &config, 0) != VPX_CODEC_OK) {
        free(decoder);
        return NULL;
    }
    decoder->format = chroma444 ? VPX_IMG_FMT_I444 : VPX_IMG_FMT_I420;
    decoder->width = (unsigned int)width;
    decoder->height = (unsigned int)height;
    decoder->frame_bytes = frame_bytes;
    return decoder;
}

static vpx_image_t *decode_frame(OpenUUVpxDecoder *decoder, const uint8_t *input, size_t input_len) {
    if (!input || input_len == 0 || input_len > UINT_MAX) return NULL;
    vpx_codec_stream_info_t stream = { .sz = sizeof(stream) };
    vpx_codec_err_t peek = vpx_codec_peek_stream_info(decoder->iface, input, (unsigned int)input_len, &stream);
    if (peek == VPX_CODEC_OK && stream.is_kf && (stream.w != decoder->width || stream.h != decoder->height)) return NULL;
    if (!decoder->has_keyframe && (peek != VPX_CODEC_OK || !stream.is_kf)) return NULL;
    if (vpx_codec_decode(&decoder->codec, input, (unsigned int)input_len, NULL, 0) != VPX_CODEC_OK) return NULL;
    vpx_codec_iter_t iter = NULL;
    vpx_image_t *image = vpx_codec_get_frame(&decoder->codec, &iter);
    if (!image || image->fmt != decoder->format || image->d_w != decoder->width || image->d_h != decoder->height) return NULL;
    decoder->has_keyframe = true;
    return image;
}

bool openuu_vpx_decoder_decode(OpenUUVpxDecoder *decoder, const uint8_t *input, size_t input_len,
                               uint8_t *output, size_t output_len) {
    if (!decoder || !output || output_len != decoder->frame_bytes) return false;
    vpx_image_t *image = decode_frame(decoder, input, input_len);
    if (!image) return false;
    for (int plane = 0; plane < 3; plane++) {
        unsigned int width = decoder->width;
        unsigned int height = decoder->height;
        if (plane > 0 && decoder->format == VPX_IMG_FMT_I420) {
            width /= 2;
            height /= 2;
        }
        for (unsigned int row = 0; row < height; row++) {
            memcpy(output, image->planes[plane] + row * image->stride[plane], width);
            output += width;
        }
    }
    return true;
}

static uint8_t rounded_color(int scaled) {
    if (scaled <= 0) return 0;
    if (scaled >= (255 << 14)) return 255;
    return (uint8_t)((scaled + (1 << 13)) >> 14);
}

bool openuu_win_vp9_decode_bgra(OpenUUVpxDecoder *decoder, const uint8_t *input, size_t input_len,
                                uint8_t *output, size_t output_len) {
    if (!decoder || !input || input_len <= 4 || !output ||
        output_len < (size_t)decoder->width * decoder->height * 4) return false;
    unsigned int width = ((unsigned int)input[0] << 8) | input[1];
    unsigned int height = ((unsigned int)input[2] << 8) | input[3];
    if (width != decoder->width || height != decoder->height) return false;

    vpx_image_t *image = decode_frame(decoder, input + 4, input_len - 4);
    if (!image) return false;
    const int blue_from_cb = 30402;
    const int green_from_cb = -3069;
    const int green_from_cr = -7669;
    const int red_from_cr = 25802;
    for (unsigned int row = 0; row < height; row++) {
        const uint8_t *luma = image->planes[VPX_PLANE_Y] + row * image->stride[VPX_PLANE_Y];
        unsigned int chroma_row = row >> image->y_chroma_shift;
        const uint8_t *cb_row = image->planes[VPX_PLANE_U] + chroma_row * image->stride[VPX_PLANE_U];
        const uint8_t *cr_row = image->planes[VPX_PLANE_V] + chroma_row * image->stride[VPX_PLANE_V];
        for (unsigned int column = 0; column < width; column++) {
            unsigned int chroma_column = column >> image->x_chroma_shift;
            int cb = cb_row[chroma_column] - 128;
            int cr = cr_row[chroma_column] - 128;
            int luminance = luma[column] << 14;
            output[0] = rounded_color(luminance + blue_from_cb * cb);
            output[1] = rounded_color(luminance + green_from_cb * cb + green_from_cr * cr);
            output[2] = rounded_color(luminance + red_from_cr * cr);
            output[3] = 255;
            output += 4;
        }
    }
    return true;
}

void openuu_vpx_decoder_destroy(OpenUUVpxDecoder *decoder) {
    if (!decoder) return;
    vpx_codec_destroy(&decoder->codec);
    free(decoder);
}
#else
OpenUUVpxEncoder *openuu_vpx_encoder_create_for_codec(uint8_t codec, int width, int height, int fps, int bitrate_kbps, bool chroma444) { return NULL; }
OpenUUVpxDecoder *openuu_vpx_decoder_create_for_codec(uint8_t codec, int width, int height, bool chroma444) { return NULL; }
bool openuu_vpx_available(void) { return false; }
OpenUUVpxEncoder *openuu_vpx_encoder_create(int width, int height, int fps, int bitrate_kbps, bool chroma444) { return NULL; }
bool openuu_vpx_encoder_set_bitrate(OpenUUVpxEncoder *encoder, int bitrate_kbps) { return false; }
bool openuu_vpx_encoder_encode(OpenUUVpxEncoder *encoder, const uint8_t *input, size_t input_len,
                               int64_t pts, bool force_keyframe, const uint8_t **output,
                               size_t *output_len, bool *keyframe) { return false; }
void openuu_vpx_encoder_destroy(OpenUUVpxEncoder *encoder) {}
OpenUUVpxDecoder *openuu_vpx_decoder_create(int width, int height, bool chroma444) { return NULL; }
bool openuu_vpx_decoder_decode(OpenUUVpxDecoder *decoder, const uint8_t *input, size_t input_len,
                               uint8_t *output, size_t output_len) { return false; }
bool openuu_win_vp9_decode_bgra(OpenUUVpxDecoder *decoder, const uint8_t *input, size_t input_len,
                                uint8_t *output, size_t output_len) { return false; }
void openuu_vpx_decoder_destroy(OpenUUVpxDecoder *decoder) {}
#endif
