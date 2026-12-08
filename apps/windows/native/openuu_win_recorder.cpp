// Included by openuu_win_media.cpp so the existing single-translation-unit
// Windows build keeps producing one DLL without changing its source list.
#ifndef OPENUU_WIN_RECORDER_CPP
#define OPENUU_WIN_RECORDER_CPP

#include <mfreadwrite.h>

#include <algorithm>
#include <cstring>
#include <mutex>

namespace {

using CreateSinkWriterFromURLFn = HRESULT(WINAPI *)(
    LPCWSTR,
    IMFByteStream *,
    IMFAttributes *,
    IMFSinkWriter **
);

CreateSinkWriterFromURLFn sink_writer_factory() {
    static CreateSinkWriterFromURLFn factory = []() -> CreateSinkWriterFromURLFn {
        HMODULE module = LoadLibraryW(L"mfreadwrite.dll");
        if (!module) return nullptr;
        return reinterpret_cast<CreateSinkWriterFromURLFn>(
            GetProcAddress(module, "MFCreateSinkWriterFromURL")
        );
    }();
    return factory;
}

} // namespace

struct OpenUURecorder {
    ComPtr<IMFSinkWriter> writer;
    DWORD videoStream = 0;
    DWORD audioStream = 0;
    int32_t width = 0;
    int32_t height = 0;
    int32_t fps = 0;
    int32_t audioSampleRate = 0;
    int32_t audioChannels = 0;
    bool hasAudio = false;
    uint64_t lastVideoUs = 0;
    uint64_t lastAudioUs = 0;
    bool finalized = false;
    std::mutex mutex;

    ~OpenUURecorder() {
        finalize();
    }

    int32_t finalize() {
        std::lock_guard<std::mutex> lock(mutex);
        if (finalized) return 0;
        finalized = true;
        if (!writer) return 0;
        return SUCCEEDED(writer->Finalize()) ? 1 : -1;
    }
};

extern "C" {

OPENUU_MEDIA_API int32_t openuu_recorder_available(void) {
    return sink_writer_factory() ? 1 : 0;
}

OPENUU_MEDIA_API OpenUURecorder *openuu_recorder_create(
    const wchar_t *path,
    int32_t width,
    int32_t height,
    int32_t fps,
    int32_t video_bitrate_bps,
    int32_t audio_sample_rate,
    int32_t audio_channels
) {
    ensure_mf_started();
    auto factory = sink_writer_factory();
    if (!path || width <= 1 || height <= 1 || fps <= 0 || fps > 240 ||
        video_bitrate_bps <= 0 || !factory || FAILED(g_mfInitHr)) {
        return nullptr;
    }

    auto *recorder = new OpenUURecorder();
    recorder->width = width;
    recorder->height = height;
    recorder->fps = fps;
    recorder->audioSampleRate = std::max(0, audio_sample_rate);
    recorder->audioChannels = std::max(0, audio_channels);

    if (FAILED(factory(path, nullptr, nullptr, &recorder->writer)) || !recorder->writer) {
        delete recorder;
        return nullptr;
    }

    ComPtr<IMFMediaType> videoOut;
    ComPtr<IMFMediaType> videoIn;
    if (FAILED(MFCreateMediaType(&videoOut)) ||
        FAILED(videoOut->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video)) ||
        FAILED(videoOut->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264)) ||
        FAILED(videoOut->SetUINT32(MF_MT_AVG_BITRATE, static_cast<UINT32>(video_bitrate_bps))) ||
        FAILED(videoOut->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive)) ||
        FAILED(MFSetAttributeSize(videoOut.Get(), MF_MT_FRAME_SIZE, width, height)) ||
        FAILED(MFSetAttributeRatio(videoOut.Get(), MF_MT_FRAME_RATE, fps, 1)) ||
        FAILED(MFSetAttributeRatio(videoOut.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1)) ||
        FAILED(recorder->writer->AddStream(videoOut.Get(), &recorder->videoStream))) {
        delete recorder;
        return nullptr;
    }

    if (FAILED(MFCreateMediaType(&videoIn)) ||
        FAILED(videoIn->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video)) ||
        FAILED(videoIn->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32)) ||
        FAILED(videoIn->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive)) ||
        FAILED(MFSetAttributeSize(videoIn.Get(), MF_MT_FRAME_SIZE, width, height)) ||
        FAILED(MFSetAttributeRatio(videoIn.Get(), MF_MT_FRAME_RATE, fps, 1)) ||
        FAILED(MFSetAttributeRatio(videoIn.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1)) ||
        FAILED(videoIn->SetUINT32(MF_MT_DEFAULT_STRIDE, static_cast<UINT32>(-width * 4))) ||
        FAILED(recorder->writer->SetInputMediaType(recorder->videoStream, videoIn.Get(), nullptr))) {
        delete recorder;
        return nullptr;
    }

    if (recorder->audioSampleRate > 0 && recorder->audioChannels > 0) {
        const int32_t frameBytes = recorder->audioChannels * 2;
        ComPtr<IMFMediaType> audioOut;
        ComPtr<IMFMediaType> audioIn;
        const bool audioOk =
            SUCCEEDED(MFCreateMediaType(&audioOut)) &&
            SUCCEEDED(audioOut->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio)) &&
            SUCCEEDED(audioOut->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_AAC)) &&
            SUCCEEDED(audioOut->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16)) &&
            SUCCEEDED(audioOut->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, recorder->audioSampleRate)) &&
            SUCCEEDED(audioOut->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, recorder->audioChannels)) &&
            SUCCEEDED(audioOut->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 16000)) &&
            SUCCEEDED(recorder->writer->AddStream(audioOut.Get(), &recorder->audioStream)) &&
            SUCCEEDED(MFCreateMediaType(&audioIn)) &&
            SUCCEEDED(audioIn->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio)) &&
            SUCCEEDED(audioIn->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM)) &&
            SUCCEEDED(audioIn->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16)) &&
            SUCCEEDED(audioIn->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, recorder->audioSampleRate)) &&
            SUCCEEDED(audioIn->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, recorder->audioChannels)) &&
            SUCCEEDED(audioIn->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, frameBytes)) &&
            SUCCEEDED(audioIn->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND,
                                         recorder->audioSampleRate * frameBytes)) &&
            SUCCEEDED(recorder->writer->SetInputMediaType(recorder->audioStream, audioIn.Get(), nullptr));
        recorder->hasAudio = audioOk;
    }

    if (FAILED(recorder->writer->BeginWriting())) {
        delete recorder;
        return nullptr;
    }
    return recorder;
}

OPENUU_MEDIA_API int32_t openuu_recorder_write_video(
    OpenUURecorder *recorder,
    const uint8_t *bgra,
    int32_t stride,
    int32_t width,
    int32_t height,
    uint64_t timestamp_us
) {
    if (!recorder || !bgra || width <= 1 || height <= 1) return -1;
    if (stride <= 0) stride = width * 4;
    if (stride < width * 4 || width != recorder->width || height != recorder->height) return -2;

    std::lock_guard<std::mutex> lock(recorder->mutex);
    if (recorder->finalized || !recorder->writer) return -1;
    const uint64_t ts = timestamp_us > recorder->lastVideoUs ? timestamp_us : recorder->lastVideoUs + 1;
    recorder->lastVideoUs = ts;

    const DWORD bytes = static_cast<DWORD>(stride) * static_cast<DWORD>(height);
    ComPtr<IMFMediaBuffer> buffer;
    ComPtr<IMFSample> sample;
    if (FAILED(MFCreateMemoryBuffer(bytes, &buffer)) || !buffer) return -3;
    BYTE *dst = nullptr;
    if (FAILED(buffer->Lock(&dst, nullptr, nullptr)) || !dst) return -4;
    std::memcpy(dst, bgra, bytes);
    buffer->Unlock();
    buffer->SetCurrentLength(bytes);
    if (FAILED(MFCreateSample(&sample)) || !sample) return -5;
    sample->AddBuffer(buffer.Get());
    sample->SetSampleTime(static_cast<LONGLONG>(ts) * 10);
    sample->SetSampleDuration(10'000'000LL / recorder->fps);
    return SUCCEEDED(recorder->writer->WriteSample(recorder->videoStream, sample.Get())) ? 0 : -6;
}

OPENUU_MEDIA_API int32_t openuu_recorder_write_audio(
    OpenUURecorder *recorder,
    const int16_t *pcm16,
    int32_t sample_count,
    int32_t sample_rate,
    int32_t channels,
    uint64_t timestamp_us
) {
    if (!recorder || !pcm16 || sample_count <= 0) return -1;
    std::lock_guard<std::mutex> lock(recorder->mutex);
    if (recorder->finalized || !recorder->writer) return -1;
    if (!recorder->hasAudio) return -3;
    if (sample_rate != recorder->audioSampleRate || channels != recorder->audioChannels) return -3;

    const uint64_t ts = timestamp_us > recorder->lastAudioUs ? timestamp_us : recorder->lastAudioUs + 1;
    recorder->lastAudioUs = ts;
    const DWORD bytes = static_cast<DWORD>(sample_count) * sizeof(int16_t);
    ComPtr<IMFMediaBuffer> buffer;
    ComPtr<IMFSample> sample;
    if (FAILED(MFCreateMemoryBuffer(bytes, &buffer)) || !buffer) return -4;
    BYTE *dst = nullptr;
    if (FAILED(buffer->Lock(&dst, nullptr, nullptr)) || !dst) return -5;
    std::memcpy(dst, pcm16, bytes);
    buffer->Unlock();
    buffer->SetCurrentLength(bytes);
    if (FAILED(MFCreateSample(&sample)) || !sample) return -6;
    sample->AddBuffer(buffer.Get());
    sample->SetSampleTime(static_cast<LONGLONG>(ts) * 10);
    sample->SetSampleDuration(
        static_cast<LONGLONG>(sample_count / recorder->audioChannels) * 10'000'000LL / recorder->audioSampleRate
    );
    return SUCCEEDED(recorder->writer->WriteSample(recorder->audioStream, sample.Get())) ? 0 : -7;
}

OPENUU_MEDIA_API int32_t openuu_recorder_finish(OpenUURecorder *recorder) {
    return recorder ? recorder->finalize() : -1;
}

OPENUU_MEDIA_API void openuu_recorder_destroy(OpenUURecorder *recorder) {
    delete recorder;
}

} // extern "C"

#endif
