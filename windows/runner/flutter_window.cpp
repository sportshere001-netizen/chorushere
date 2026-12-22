#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  audio_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.netizenherelab.chorushere/windows_audio",
          &flutter::StandardMethodCodec::GetInstance());

  audio_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "startSystemAudio") {
          HWND hwnd = GetHandle();
          bool ok = loopback_.Start([this, hwnd](std::vector<uint8_t>&& chunk) {
            {
              std::lock_guard<std::mutex> lock(queue_mutex_);
              if (pending_chunks_.size() < 24) {
                pending_chunks_.push_back(std::move(chunk));
              }
            }
            PostMessage(hwnd, kWmAudioChunk, 0, 0);
          });
          result->Success(flutter::EncodableValue(ok));
        } else if (call.method_name() == "stopSystemAudio") {
          loopback_.Stop();
          {
            std::lock_guard<std::mutex> lock(queue_mutex_);
            pending_chunks_.clear();
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "setSystemVolume") {
          double vol = 0.75;
          if (const auto* val = std::get_if<double>(call.arguments())) {
            vol = *val;
          }
          bool ok = SetWindowsMasterVolume(static_cast<float>(vol));
          result->Success(flutter::EncodableValue(ok));
        } else {
          result->NotImplemented();
        }
      });

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  loopback_.Stop();
  audio_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }
  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kWmAudioChunk && audio_channel_) {
    std::deque<std::vector<uint8_t>> batch;
    {
      std::lock_guard<std::mutex> lock(queue_mutex_);
      batch.swap(pending_chunks_);
    }
    for (auto& chunk : batch) {
      audio_channel_->InvokeMethod(
          "onAudioChunk",
          std::make_unique<flutter::EncodableValue>(std::move(chunk)));
    }
    return 0;
  }

  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
