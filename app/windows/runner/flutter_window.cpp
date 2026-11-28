#include "flutter_window.h"

#include <shellapi.h>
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
  ::DragAcceptFiles(GetHandle(), TRUE);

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
    case WM_COMMAND:
      if (HIWORD(wparam) == 0x1800) {  // THBN_CLICKED from Taskbar ThumbBar
        HWND tray_hwnd = ::FindWindowW(L"ObPlayerNativeMsgWindow", nullptr);
        if (tray_hwnd != nullptr) {
          ::PostMessageW(tray_hwnd, WM_COMMAND, LOWORD(wparam), 0);
          return 0;
        }
      }
      break;
    case WM_DROPFILES: {
      HDROP hdrop = reinterpret_cast<HDROP>(wparam);
      UINT count = ::DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
      std::vector<std::string> paths;
      for (UINT i = 0; i < count; ++i) {
        UINT len = ::DragQueryFileW(hdrop, i, nullptr, 0);
        if (len > 0) {
          std::wstring wpath(len + 1, L'\0');
          ::DragQueryFileW(hdrop, i, wpath.data(), len + 1);
          int utf8_len = ::WideCharToMultiByte(
              CP_UTF8, 0, wpath.c_str(), static_cast<int>(len), nullptr, 0, nullptr, nullptr);
          if (utf8_len > 0) {
            std::string utf8(utf8_len, '\0');
            ::WideCharToMultiByte(
                CP_UTF8, 0, wpath.c_str(), static_cast<int>(len), utf8.data(), utf8_len, nullptr, nullptr);
            paths.push_back(std::move(utf8));
          }
        }
      }
      ::DragFinish(hdrop);
      if (!paths.empty()) {
        HANDLE pipe = ::CreateFileW(
            L"\\\\.\\pipe\\obplayer_ipc", GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        if (pipe != INVALID_HANDLE_VALUE) {
          std::string json = "{\"kind\":\"open_files\",\"paths\":[";
          for (size_t i = 0; i < paths.size(); ++i) {
            if (i > 0) json += ",";
            json += "\"";
            for (char c : paths[i]) {
              if (c == '\\') json += "\\\\";
              else if (c == '"') json += "\\\"";
              else json += c;
            }
            json += "\"";
          }
          json += "]}\n";
          DWORD written = 0;
          ::WriteFile(pipe, json.data(), static_cast<DWORD>(json.size()), &written, nullptr);
          ::CloseHandle(pipe);
        }
      }
      return 0;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
