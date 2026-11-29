#include "flutter_window.h"

#include <commctrl.h>
#include <shellapi.h>

#include <optional>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "utils.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  HWND view = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(view);
  video_channel_ =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "reelva/external_video",
          &flutter::StandardMethodCodec::GetInstance());
  video_channel_->SetStreamHandler(std::make_unique<
      flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
      [this](const flutter::EncodableValue*, auto&& events) {
        video_events_ = std::move(events);
        if (!pending_video_path_.empty()) {
          video_events_->Success(flutter::EncodableValue(pending_video_path_));
          pending_video_path_.clear();
        }
        return nullptr;
      },
      [this](const flutter::EncodableValue*) {
        video_events_.reset();
        return nullptr;
      }));
  DragAcceptFiles(GetHandle(), TRUE);
  if (SetWindowSubclass(view, HandleViewMessage, 0,
                        reinterpret_cast<DWORD_PTR>(this))) {
    DragAcceptFiles(view, TRUE);
  }
  input_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "reelva/player_input",
          &flutter::StandardMethodCodec::GetInstance());
  input_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() != "setImeEnabled") {
          result->NotImplemented();
          return;
        }
        const auto* enabled = std::get_if<bool>(call.arguments());
        if (!enabled) {
          result->Error("INVALID_ARGUMENT", "Expected an IME enabled flag");
          return;
        }
        SetImeEnabled(*enabled);
        result->Success();
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (video_channel_) {
    HWND view = flutter_controller_->view()->GetNativeWindow();
    DragAcceptFiles(view, FALSE);
    RemoveWindowSubclass(view, HandleViewMessage, 0);
    video_channel_->SetStreamHandler(nullptr);
    video_channel_.reset();
    video_events_.reset();
    pending_video_path_.clear();
  }
  if (input_channel_) {
    input_channel_->SetMethodCallHandler(nullptr);
    input_channel_ = nullptr;
  }
  SetImeEnabled(true);
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT CALLBACK FlutterWindow::HandleViewMessage(
    HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam,
    UINT_PTR subclass_id, DWORD_PTR window) {
  if (message == WM_DROPFILES) {
    reinterpret_cast<FlutterWindow*>(window)->HandleVideoDrop(wparam);
    return 0;
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

void FlutterWindow::HandleVideoDrop(WPARAM wparam) {
  const auto drop = reinterpret_cast<HDROP>(wparam);
  std::wstring path;
  if (DragQueryFileW(drop, 0xffffffff, nullptr, 0) == 1) {
    const UINT length = DragQueryFileW(drop, 0, nullptr, 0);
    if (length != 0) {
      path.resize(length + 1);
      if (DragQueryFileW(drop, 0, path.data(), length + 1) != length) {
        path.clear();
      }
    }
  }
  DragFinish(drop);
  if (path.empty()) return;

  auto video_path = Utf8FromUtf16(path.c_str());
  if (video_path.empty()) return;
  if (video_events_) {
    video_events_->Success(flutter::EncodableValue(std::move(video_path)));
  } else {
    pending_video_path_ = std::move(video_path);
  }
}

void FlutterWindow::SetImeEnabled(bool enabled) {
  if (!flutter_controller_ || !flutter_controller_->view()) return;
  HWND view = flutter_controller_->view()->GetNativeWindow();
  if (!enabled && !ime_disabled_) {
    saved_ime_context_ = ImmAssociateContext(view, nullptr);
    ime_disabled_ = true;
  } else if (enabled && ime_disabled_) {
    ImmAssociateContext(view, saved_ime_context_);
    saved_ime_context_ = nullptr;
    ime_disabled_ = false;
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_DROPFILES) {
    HandleVideoDrop(wparam);
    return 0;
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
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
