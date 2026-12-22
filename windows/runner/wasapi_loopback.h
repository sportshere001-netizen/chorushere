#ifndef RUNNER_WASAPI_LOOPBACK_H_
#define RUNNER_WASAPI_LOOPBACK_H_

#include <windows.h>
#include <objbase.h>
#include <mmreg.h>
#include <audioclient.h>
#include <endpointvolume.h>
#include <mmdeviceapi.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <thread>
#include <vector>

#pragma comment(lib, "ole32.lib")

inline bool SetWindowsMasterVolume(float normalized_level) {
  if (normalized_level < 0.0f) normalized_level = 0.0f;
  if (normalized_level > 1.0f) normalized_level = 1.0f;

  HRESULT hr_com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  const bool need_uninit = (hr_com == S_OK || hr_com == S_FALSE);

  IMMDeviceEnumerator* enumerator = nullptr;
  IMMDevice* device = nullptr;
  IAudioEndpointVolume* endpoint_vol = nullptr;
  bool success = false;

  do {
    HRESULT hr = CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
        __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator));
    if (FAILED(hr) || !enumerator) break;

    hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
    if (FAILED(hr) || !device) break;

    hr = device->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                          reinterpret_cast<void**>(&endpoint_vol));
    if (FAILED(hr) || !endpoint_vol) break;

    hr = endpoint_vol->SetMasterVolumeLevelScalar(normalized_level, nullptr);
    endpoint_vol->SetMute(normalized_level <= 0.005f ? TRUE : FALSE, nullptr);
    success = SUCCEEDED(hr);
  } while (false);

  if (endpoint_vol) endpoint_vol->Release();
  if (device) device->Release();
  if (enumerator) enumerator->Release();
  if (need_uninit) CoUninitialize();
  return success;
}

class WasapiLoopbackCapture {
 public:
  using ChunkCallback = std::function<void(std::vector<uint8_t>&&)>;

  WasapiLoopbackCapture() = default;
  ~WasapiLoopbackCapture() { Stop(); }

  bool Start(ChunkCallback callback) {
    if (running_.load()) return true;
    callback_ = std::move(callback);
    running_.store(true);
    worker_ = std::thread(&WasapiLoopbackCapture::CaptureLoop, this);
    return true;
  }

  void Stop() {
    running_.store(false);
    if (worker_.joinable()) {
      worker_.join();
    }
  }

 private:
  static bool IsIeeeFloatFormat(const WAVEFORMATEX* wf) {
    if (wf->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) return true;
    if (wf->wFormatTag == WAVE_FORMAT_EXTENSIBLE && wf->cbSize >= 22) {
      const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wf);
      static const GUID kIeeeFloatGuid = {
          0x00000003, 0x0000, 0x0010,
          {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
      return IsEqualGUID(ext->SubFormat, kIeeeFloatGuid) != 0;
    }
    return false;
  }

  void CaptureLoop() {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool com_inited = SUCCEEDED(hr);

    IMMDeviceEnumerator* enumerator = nullptr;
    IMMDevice* device = nullptr;
    IAudioClient* audio_client = nullptr;
    IAudioCaptureClient* capture_client = nullptr;
    WAVEFORMATEX* pwfx = nullptr;

    do {
      hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                            __uuidof(IMMDeviceEnumerator),
                            reinterpret_cast<void**>(&enumerator));
      if (FAILED(hr) || !enumerator) break;

      hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
      if (FAILED(hr) || !device) break;

      hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                            reinterpret_cast<void**>(&audio_client));
      if (FAILED(hr) || !audio_client) break;

      hr = audio_client->GetMixFormat(&pwfx);
      if (FAILED(hr) || !pwfx) break;

      hr = audio_client->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                    AUDCLNT_STREAMFLAGS_LOOPBACK,
                                    200000, 0, pwfx, nullptr);
      if (FAILED(hr)) break;

      hr = audio_client->GetService(__uuidof(IAudioCaptureClient),
                                    reinterpret_cast<void**>(&capture_client));
      if (FAILED(hr) || !capture_client) break;

      hr = audio_client->Start();
      if (FAILED(hr)) break;

      const uint32_t src_rate = pwfx->nSamplesPerSec;
      const uint16_t channels = pwfx->nChannels;
      const bool is_float = IsIeeeFloatFormat(pwfx);
      const double step = static_cast<double>(src_rate) / 44100.0;
      double frac_pos = 0.0;

      std::vector<uint8_t> out_pcm;
      out_pcm.reserve(1760);

      while (running_.load()) {
        UINT32 packet_frames = 0;
        hr = capture_client->GetNextPacketSize(&packet_frames);
        if (FAILED(hr)) break;

        if (packet_frames == 0) {
          Sleep(2);
          continue;
        }

        while (packet_frames > 0 && running_.load()) {
          BYTE* data = nullptr;
          UINT32 frames = 0;
          DWORD flags = 0;
          hr = capture_client->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
          if (FAILED(hr)) break;

          if (frames > 0) {
            std::vector<float> mono(frames, 0.0f);
            if (!(flags & AUDCLNT_BUFFERFLAGS_SILENT) && data != nullptr) {
              if (is_float) {
                const float* fdata = reinterpret_cast<const float*>(data);
                for (UINT32 i = 0; i < frames; ++i) {
                  float sum = 0.0f;
                  for (uint16_t ch = 0; ch < channels; ++ch) {
                    sum += fdata[i * channels + ch];
                  }
                  mono[i] = sum / static_cast<float>(channels);
                }
              } else if (pwfx->wBitsPerSample == 16) {
                const int16_t* idata = reinterpret_cast<const int16_t*>(data);
                for (UINT32 i = 0; i < frames; ++i) {
                  float sum = 0.0f;
                  for (uint16_t ch = 0; ch < channels; ++ch) {
                    sum += static_cast<float>(idata[i * channels + ch]) / 32768.0f;
                  }
                  mono[i] = sum / static_cast<float>(channels);
                }
              }
            }

            while (frac_pos < static_cast<double>(frames)) {
              const UINT32 idx = static_cast<UINT32>(frac_pos);
              const UINT32 next_idx = (idx + 1 < frames) ? (idx + 1) : idx;
              const float t = static_cast<float>(frac_pos - static_cast<double>(idx));
              float sample = mono[idx] * (1.0f - t) + mono[next_idx] * t;
              if (sample > 0.98f) sample = 0.98f;
              if (sample < -0.98f) sample = -0.98f;
              const int16_t pcm16 = static_cast<int16_t>(sample * 32767.0f);
              out_pcm.push_back(static_cast<uint8_t>(pcm16 & 0xFF));
              out_pcm.push_back(static_cast<uint8_t>((pcm16 >> 8) & 0xFF));
              frac_pos += step;

              if (out_pcm.size() >= 880) {
                if (callback_) {
                  callback_(std::move(out_pcm));
                }
                out_pcm = std::vector<uint8_t>();
                out_pcm.reserve(1760);
              }
            }
            frac_pos -= static_cast<double>(frames);
          }

          capture_client->ReleaseBuffer(frames);
          hr = capture_client->GetNextPacketSize(&packet_frames);
          if (FAILED(hr)) break;
        }
      }

      audio_client->Stop();
    } while (false);

    if (pwfx) CoTaskMemFree(pwfx);
    if (capture_client) capture_client->Release();
    if (audio_client) audio_client->Release();
    if (device) device->Release();
    if (enumerator) enumerator->Release();
    if (com_inited) CoUninitialize();
    running_.store(false);
  }

  std::atomic<bool> running_{false};
  std::thread worker_;
  ChunkCallback callback_;
};

#endif  // RUNNER_WASAPI_LOOPBACK_H_
