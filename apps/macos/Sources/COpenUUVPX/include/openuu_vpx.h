#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct OpenUUVpxEncoder OpenUUVpxEncoder;
typedef struct OpenUUVpxDecoder OpenUUVpxDecoder;
typedef struct OpenUUVideoEncoder OpenUUVideoEncoder;
typedef struct OpenUUVideoDecoder OpenUUVideoDecoder;

bool openuu_video_codec_available(uint8_t codec);
OpenUUVideoEncoder *openuu_video_encoder_create(uint8_t codec, int width, int height, int fps, int bitrate_kbps, bool chroma444);
bool openuu_video_encoder_set_bitrate(OpenUUVideoEncoder *encoder, int bitrate_kbps);
bool openuu_video_encoder_encode(OpenUUVideoEncoder *encoder, const uint8_t *input, size_t input_len,
                                int64_t pts, bool force_keyframe, const uint8_t **output,
                                size_t *output_len, bool *keyframe);
bool openuu_video_encoder_encode_bgra(OpenUUVideoEncoder *encoder, const uint8_t *input, size_t input_len,
                                     int64_t pts, bool force_keyframe, const uint8_t **output,
                                     size_t *output_len, bool *keyframe);
void openuu_video_encoder_destroy(OpenUUVideoEncoder *encoder);
OpenUUVideoDecoder *openuu_video_decoder_create(uint8_t codec, int width, int height, bool chroma444);
bool openuu_video_decoder_decode(OpenUUVideoDecoder *decoder, const uint8_t *input, size_t input_len,
                                uint8_t *output, size_t output_len);
bool openuu_video_decoder_decode_bgra(OpenUUVideoDecoder *decoder, const uint8_t *input, size_t input_len,
                                     uint8_t *output, size_t output_len);
void openuu_video_decoder_destroy(OpenUUVideoDecoder *decoder);
OpenUUVpxEncoder *openuu_vpx_encoder_create_for_codec(uint8_t codec, int width, int height, int fps, int bitrate_kbps, bool chroma444);
OpenUUVpxDecoder *openuu_vpx_decoder_create_for_codec(uint8_t codec, int width, int height, bool chroma444);

bool openuu_vpx_available(void);
OpenUUVpxEncoder *openuu_vpx_encoder_create(int width, int height, int fps, int bitrate_kbps, bool chroma444);
bool openuu_vpx_encoder_set_bitrate(OpenUUVpxEncoder *encoder, int bitrate_kbps);
bool openuu_vpx_encoder_encode(OpenUUVpxEncoder *encoder, const uint8_t *input, size_t input_len,
                               int64_t pts, bool force_keyframe, const uint8_t **output,
                               size_t *output_len, bool *keyframe);
void openuu_vpx_encoder_destroy(OpenUUVpxEncoder *encoder);

OpenUUVpxDecoder *openuu_vpx_decoder_create(int width, int height, bool chroma444);
bool openuu_vpx_decoder_decode(OpenUUVpxDecoder *decoder, const uint8_t *input, size_t input_len,
                               uint8_t *output, size_t output_len);
bool openuu_win_vp9_decode_bgra(OpenUUVpxDecoder *decoder, const uint8_t *input, size_t input_len,
                                uint8_t *output, size_t output_len);
void openuu_vpx_decoder_destroy(OpenUUVpxDecoder *decoder);
