#include "openuu_vpx.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>

#ifdef OPENUU_HAS_AOM
#include <aom/aom_encoder.h>
#include <aom/aom_decoder.h>
#include <aom/aomcx.h>
#include <aom/aomdx.h>
#endif

struct OpenUUVideoEncoder {
    uint8_t codec;
    int width;
    int height;
    int fps;
    bool chroma444;
    size_t frame_bytes;
    uint8_t *planar;
    OpenUUVpxEncoder *vpx;
#ifdef OPENUU_HAS_AOM
    aom_codec_ctx_t aom;
    aom_codec_enc_cfg_t config;
#endif
};

struct OpenUUVideoDecoder {
    uint8_t codec;
    int width;
    int height;
    bool chroma444;
    bool has_keyframe;
    size_t frame_bytes;
    uint8_t *planar;
    OpenUUVpxDecoder *vpx;
#ifdef OPENUU_HAS_AOM
    aom_codec_ctx_t aom;
#endif
};

static size_t frame_bytes(int width, int height, bool chroma444) {
    if (width < 2 || height < 2 || width > 3840 || height > 3840 || width % 2 || height % 2) return 0;
    return (size_t)width * height * 3 / (chroma444 ? 1 : 2);
}

bool openuu_video_codec_available(uint8_t codec) {
    if (codec == 3 || codec == 4) return openuu_vpx_available();
#ifdef OPENUU_HAS_AOM
    if (codec == 5) return true;
#endif
    return false;
}

OpenUUVideoEncoder *openuu_video_encoder_create(uint8_t codec, int width, int height, int fps, int bitrate_kbps, bool chroma444) {
    size_t bytes = frame_bytes(width, height, chroma444);
    if (!openuu_video_codec_available(codec) || !bytes || (codec == 3 && chroma444) ||
        fps < 1 || fps > 120 || bitrate_kbps < 1 || bitrate_kbps > 120000) return NULL;
    OpenUUVideoEncoder *encoder = calloc(1, sizeof(*encoder));
    if (!encoder) return NULL;
    encoder->codec = codec;
    encoder->width = width;
    encoder->height = height;
    encoder->fps = fps;
    encoder->chroma444 = chroma444;
    encoder->frame_bytes = bytes;
    if (codec == 3 || codec == 4) {
        encoder->vpx = openuu_vpx_encoder_create_for_codec(codec, width, height, fps, bitrate_kbps, chroma444);
        if (encoder->vpx) return encoder;
        free(encoder);
        return NULL;
    }
#ifdef OPENUU_HAS_AOM
    aom_codec_enc_cfg_t *config = &encoder->config;
    if (aom_codec_enc_config_default(aom_codec_av1_cx(), config, AOM_USAGE_REALTIME) != AOM_CODEC_OK) {
        free(encoder);
        return NULL;
    }
    config->g_w = (unsigned int)width;
    config->g_h = (unsigned int)height;
    config->g_profile = chroma444 ? 1 : 0;
    config->g_threads = 4;
    config->g_timebase.num = 1;
    config->g_timebase.den = 1000000;
    config->g_lag_in_frames = 0;
    config->g_error_resilient = AOM_ERROR_RESILIENT_DEFAULT;
    config->rc_end_usage = AOM_CBR;
    config->rc_target_bitrate = (unsigned int)bitrate_kbps;
    config->rc_min_quantizer = 4;
    config->rc_max_quantizer = 56;
    config->kf_max_dist = (unsigned int)fps * 2;
    if (aom_codec_enc_init(&encoder->aom, aom_codec_av1_cx(), config, 0) != AOM_CODEC_OK) {
        free(encoder);
        return NULL;
    }
    aom_codec_control(&encoder->aom, AOME_SET_CPUUSED, 10);
    aom_codec_control(&encoder->aom, AV1E_SET_ROW_MT, 1u);
    aom_codec_control(&encoder->aom, AV1E_SET_TILE_COLUMNS, 1u);
    aom_codec_control(&encoder->aom, AV1E_SET_COLOR_RANGE, AOM_CR_FULL_RANGE);
    aom_codec_control(&encoder->aom, AV1E_SET_COLOR_PRIMARIES, AOM_CICP_CP_BT_709);
    aom_codec_control(&encoder->aom, AV1E_SET_TRANSFER_CHARACTERISTICS, AOM_CICP_TC_SRGB);
    aom_codec_control(&encoder->aom, AV1E_SET_MATRIX_COEFFICIENTS, AOM_CICP_MC_BT_709);
    return encoder;
#else
    free(encoder);
    return NULL;
#endif
}

bool openuu_video_encoder_set_bitrate(OpenUUVideoEncoder *encoder, int bitrate_kbps) {
    if (!encoder || bitrate_kbps < 1 || bitrate_kbps > 120000) return false;
    if (encoder->vpx) return openuu_vpx_encoder_set_bitrate(encoder->vpx, bitrate_kbps);
#ifdef OPENUU_HAS_AOM
    aom_codec_enc_cfg_t config = encoder->config;
    config.rc_target_bitrate = (unsigned int)bitrate_kbps;
    if (aom_codec_enc_config_set(&encoder->aom, &config) != AOM_CODEC_OK) return false;
    encoder->config = config;
    return true;
#else
    return false;
#endif
}

bool openuu_video_encoder_encode(OpenUUVideoEncoder *encoder, const uint8_t *input, size_t input_len,
                                int64_t pts, bool force_keyframe, const uint8_t **output,
                                size_t *output_len, bool *keyframe) {
    if (!encoder || !input || input_len != encoder->frame_bytes || !output || !output_len || !keyframe) return false;
    if (encoder->vpx) return openuu_vpx_encoder_encode(encoder->vpx, input, input_len, pts, force_keyframe, output, output_len, keyframe);
    *output = NULL;
    *output_len = 0;
    *keyframe = false;
#ifdef OPENUU_HAS_AOM
    aom_image_t image;
    if (!aom_img_wrap(&image, encoder->chroma444 ? AOM_IMG_FMT_I444 : AOM_IMG_FMT_I420,
                      (unsigned int)encoder->width, (unsigned int)encoder->height, 1, (uint8_t *)input)) return false;
    image.cp = AOM_CICP_CP_BT_709;
    image.tc = AOM_CICP_TC_SRGB;
    image.mc = AOM_CICP_MC_BT_709;
    image.range = AOM_CR_FULL_RANGE;
    if (aom_codec_encode(&encoder->aom, &image, pts, (unsigned long)(1000000 / encoder->fps),
                         force_keyframe ? AOM_EFLAG_FORCE_KF : 0) != AOM_CODEC_OK) return false;
    aom_codec_iter_t iter = NULL;
    const aom_codec_cx_pkt_t *packet;
    while ((packet = aom_codec_get_cx_data(&encoder->aom, &iter))) {
        if (packet->kind != AOM_CODEC_CX_FRAME_PKT) continue;
        *output = packet->data.frame.buf;
        *output_len = packet->data.frame.sz;
        *keyframe = (packet->data.frame.flags & AOM_FRAME_IS_KEY) != 0;
        return true;
    }
    return true;
#else
    return false;
#endif
}

static uint8_t clamp_color(int value) {
    if (value < 0) return 0;
    return value > 255 ? 255 : (uint8_t)value;
}

bool openuu_video_encoder_encode_bgra(OpenUUVideoEncoder *encoder, const uint8_t *input, size_t input_len,
                                     int64_t pts, bool force_keyframe, const uint8_t **output,
                                     size_t *output_len, bool *keyframe) {
    if (!encoder || !input || input_len != (size_t)encoder->width * encoder->height * 4) return false;
    if (!encoder->planar) encoder->planar = malloc(encoder->frame_bytes);
    if (!encoder->planar) return false;
    int width = encoder->width;
    int height = encoder->height;
    int chroma_width = encoder->chroma444 ? width : width / 2;
    int step = encoder->chroma444 ? 1 : 2;
    uint8_t *luma = encoder->planar;
    uint8_t *cb = luma + (size_t)width * height;
    uint8_t *cr = cb + (size_t)chroma_width * (height / step);
    for (int row = 0; row < height; row++) {
        for (int column = 0; column < width; column++) {
            const uint8_t *pixel = input + ((size_t)row * width + column) * 4;
            luma[(size_t)row * width + column] = clamp_color((3483 * pixel[2] + 11718 * pixel[1] + 1183 * pixel[0] + 8192) >> 14);
        }
    }
    for (int row = 0; row < height; row += step) {
        for (int column = 0; column < width; column += step) {
            int red = 0, green = 0, blue = 0;
            for (int dy = 0; dy < step; dy++) {
                for (int dx = 0; dx < step; dx++) {
                    const uint8_t *pixel = input + ((size_t)(row + dy) * width + column + dx) * 4;
                    blue += pixel[0]; green += pixel[1]; red += pixel[2];
                }
            }
            int count = step * step;
            red /= count; green /= count; blue /= count;
            size_t offset = (size_t)(row / step) * chroma_width + column / step;
            cb[offset] = clamp_color(128 + ((-1877 * red - 6315 * green + 8192 * blue + 8192) >> 14));
            cr[offset] = clamp_color(128 + ((8192 * red - 7441 * green - 751 * blue + 8192) >> 14));
        }
    }
    return openuu_video_encoder_encode(encoder, encoder->planar, encoder->frame_bytes, pts, force_keyframe, output, output_len, keyframe);
}

void openuu_video_encoder_destroy(OpenUUVideoEncoder *encoder) {
    if (!encoder) return;
    if (encoder->vpx) openuu_vpx_encoder_destroy(encoder->vpx);
#ifdef OPENUU_HAS_AOM
    else aom_codec_destroy(&encoder->aom);
#endif
    free(encoder->planar);
    free(encoder);
}

OpenUUVideoDecoder *openuu_video_decoder_create(uint8_t codec, int width, int height, bool chroma444) {
    size_t bytes = frame_bytes(width, height, chroma444);
    if (!openuu_video_codec_available(codec) || !bytes || (codec == 3 && chroma444)) return NULL;
    OpenUUVideoDecoder *decoder = calloc(1, sizeof(*decoder));
    if (!decoder) return NULL;
    decoder->codec = codec;
    decoder->width = width;
    decoder->height = height;
    decoder->chroma444 = chroma444;
    decoder->frame_bytes = bytes;
    if (codec == 3 || codec == 4) {
        decoder->vpx = openuu_vpx_decoder_create_for_codec(codec, width, height, chroma444);
        if (decoder->vpx) return decoder;
        free(decoder);
        return NULL;
    }
#ifdef OPENUU_HAS_AOM
    aom_codec_dec_cfg_t config = { .threads = 4, .w = (unsigned int)width, .h = (unsigned int)height, .allow_lowbitdepth = 1 };
    if (aom_codec_dec_init(&decoder->aom, aom_codec_av1_dx(), &config, 0) == AOM_CODEC_OK) return decoder;
#endif
    free(decoder);
    return NULL;
}

bool openuu_video_decoder_decode(OpenUUVideoDecoder *decoder, const uint8_t *input, size_t input_len,
                                uint8_t *output, size_t output_len) {
    if (!decoder || !input || input_len == 0 || input_len > 16 * 1024 * 1024 || !output || output_len != decoder->frame_bytes) return false;
    if (decoder->vpx) return openuu_vpx_decoder_decode(decoder->vpx, input, input_len, output, output_len);
#ifdef OPENUU_HAS_AOM
    aom_codec_stream_info_t stream = {0};
    aom_codec_err_t peek = aom_codec_peek_stream_info(aom_codec_av1_dx(), input, input_len, &stream);
    if (!decoder->has_keyframe && (peek != AOM_CODEC_OK || !stream.is_kf)) return false;
    if (peek == AOM_CODEC_OK && stream.is_kf && (stream.w != (unsigned int)decoder->width || stream.h != (unsigned int)decoder->height)) return false;
    if (aom_codec_decode(&decoder->aom, input, input_len, NULL) != AOM_CODEC_OK) return false;
    aom_codec_iter_t iter = NULL;
    aom_image_t *image = aom_codec_get_frame(&decoder->aom, &iter);
    if (!image || image->fmt != (decoder->chroma444 ? AOM_IMG_FMT_I444 : AOM_IMG_FMT_I420) ||
        image->d_w != (unsigned int)decoder->width || image->d_h != (unsigned int)decoder->height) return false;
    for (int plane = 0; plane < 3; plane++) {
        int width = decoder->width >> (plane ? image->x_chroma_shift : 0);
        int height = decoder->height >> (plane ? image->y_chroma_shift : 0);
        for (int row = 0; row < height; row++) {
            memcpy(output, image->planes[plane] + (size_t)row * image->stride[plane], (size_t)width);
            output += width;
        }
    }
    decoder->has_keyframe = true;
    return true;
#else
    return false;
#endif
}

bool openuu_video_decoder_decode_bgra(OpenUUVideoDecoder *decoder, const uint8_t *input, size_t input_len,
                                     uint8_t *output, size_t output_len) {
    if (!decoder || !input || input_len <= 4 || !output ||
        output_len < (size_t)decoder->width * decoder->height * 4 ||
        (((int)input[0] << 8) | input[1]) != decoder->width ||
        (((int)input[2] << 8) | input[3]) != decoder->height) return false;
    if (!decoder->planar) decoder->planar = malloc(decoder->frame_bytes);
    if (!decoder->planar || !openuu_video_decoder_decode(decoder, input + 4, input_len - 4, decoder->planar, decoder->frame_bytes)) return false;
    int step = decoder->chroma444 ? 1 : 2;
    int chroma_width = decoder->width / step;
    const uint8_t *cb_plane = decoder->planar + (size_t)decoder->width * decoder->height;
    const uint8_t *cr_plane = cb_plane + (size_t)chroma_width * (decoder->height / step);
    for (int row = 0; row < decoder->height; row++) {
        for (int column = 0; column < decoder->width; column++) {
            size_t offset = (size_t)(row / step) * chroma_width + column / step;
            int cb = cb_plane[offset] - 128;
            int cr = cr_plane[offset] - 128;
            int luminance = decoder->planar[(size_t)row * decoder->width + column] << 14;
            output[0] = clamp_color((luminance + 30402 * cb + 8192) >> 14);
            output[1] = clamp_color((luminance - 3069 * cb - 7669 * cr + 8192) >> 14);
            output[2] = clamp_color((luminance + 25802 * cr + 8192) >> 14);
            output[3] = 255;
            output += 4;
        }
    }
    return true;
}

void openuu_video_decoder_destroy(OpenUUVideoDecoder *decoder) {
    if (!decoder) return;
    if (decoder->vpx) openuu_vpx_decoder_destroy(decoder->vpx);
#ifdef OPENUU_HAS_AOM
    else aom_codec_destroy(&decoder->aom);
#endif
    free(decoder->planar);
    free(decoder);
}
