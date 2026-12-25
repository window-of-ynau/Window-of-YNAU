#include "flutter_window.h"

#include <dwmapi.h>
#include <wincrypt.h>
#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  titlebar_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "yunong/titlebar",
          &flutter::StandardMethodCodec::GetInstance());
  titlebar_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "setDark") {
          result->NotImplemented();
          return;
        }
        bool dark = false;
        if (const auto* args =
                std::get_if<flutter::EncodableMap>(call.arguments())) {
          const auto it = args->find(flutter::EncodableValue("dark"));
          if (it != args->end()) {
            if (const auto* flag = std::get_if<bool>(&it->second)) {
              dark = *flag;
            }
          }
        }
        HWND hwnd = GetHandle();
        if (!hwnd) {
          result->Success(flutter::EncodableValue(std::string("NOT_FOUND")));
          return;
        }
        BOOL value = dark ? TRUE : FALSE;
        // 20 = DWMWA_USE_IMMERSIVE_DARK_MODE (Win10 20H1+/Win11);
        // 19 = legacy attribute on Win10 1809/1903.
        HRESULT hr = DwmSetWindowAttribute(hwnd, 20, &value, sizeof(value));
        if (FAILED(hr)) {
          hr = DwmSetWindowAttribute(hwnd, 19, &value, sizeof(value));
        }
        result->Success(flutter::EncodableValue(
            SUCCEEDED(hr) ? std::string("") : std::string("UNSUPPORTED")));
      });

  secure_storage_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "yunong/secure_storage",
          &flutter::StandardMethodCodec::GetInstance());
  secure_storage_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (!args) {
          result->Error("BAD_ARGS", "Expected map arguments");
          return;
        }
        const auto it = args->find(flutter::EncodableValue("bytes"));
        if (it == args->end()) {
          result->Error("BAD_ARGS", "Missing bytes argument");
          return;
        }
        const auto* input = std::get_if<std::vector<uint8_t>>(&it->second);
        if (!input) {
          result->Error("BAD_ARGS", "Expected Uint8List bytes");
          return;
        }
        DATA_BLOB in_blob;
        in_blob.cbData = static_cast<DWORD>(input->size());
        in_blob.pbData = input->empty()
                             ? nullptr
                             : const_cast<BYTE*>(
                                   reinterpret_cast<const BYTE*>(input->data()));
        DATA_BLOB out_blob = {0, nullptr};

        if (call.method_name() == "protect") {
          if (!CryptProtectData(&in_blob, L"yunong-secret", nullptr, nullptr,
                                nullptr, CRYPTPROTECT_UI_FORBIDDEN, &out_blob)) {
            result->Error("DPAPI_PROTECT_FAILED",
                          "CryptProtectData failed",
                          flutter::EncodableValue(
                              static_cast<int>(GetLastError())));
            return;
          }
          std::vector<uint8_t> out(out_blob.pbData,
                                   out_blob.pbData + out_blob.cbData);
          LocalFree(out_blob.pbData);
          result->Success(flutter::EncodableValue(out));
          return;
        }

        if (call.method_name() == "unprotect") {
          if (!CryptUnprotectData(&in_blob, nullptr, nullptr, nullptr, nullptr,
                                  CRYPTPROTECT_UI_FORBIDDEN, &out_blob)) {
            result->Error("DPAPI_UNPROTECT_FAILED",
                          "CryptUnprotectData failed",
                          flutter::EncodableValue(
                              static_cast<int>(GetLastError())));
            return;
          }
          std::vector<uint8_t> out(out_blob.pbData,
                                   out_blob.pbData + out_blob.cbData);
          if (out_blob.pbData && out_blob.cbData > 0) {
            SecureZeroMemory(out_blob.pbData, out_blob.cbData);
          }
          LocalFree(out_blob.pbData);
          result->Success(flutter::EncodableValue(out));
          return;
        }

        result->NotImplemented();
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
  if (secure_storage_channel_) {
    secure_storage_channel_->SetMethodCallHandler(nullptr);
    secure_storage_channel_ = nullptr;
  }
  if (titlebar_channel_) {
    titlebar_channel_->SetMethodCallHandler(nullptr);
    titlebar_channel_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
