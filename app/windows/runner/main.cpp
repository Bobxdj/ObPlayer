#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {
bool ForwardToExistingInstance(const std::vector<std::string>& args) {
  HANDLE mutex = ::CreateMutexW(nullptr, TRUE, L"Local\\ObPlayer_SingleInstance_Mutex");
  if (mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    // Another instance is running: forward CLI files over named pipe and focus it.
    bool enqueue = false;
    std::vector<std::string> files;
    for (const auto& a : args) {
      if (a == "--enqueue") {
        enqueue = true;
      } else if (!a.empty() && a[0] != '-') {
        files.push_back(a);
      }
    }

    HANDLE pipe = ::CreateFileW(
        L"\\\\.\\pipe\\obplayer_ipc", GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
    if (pipe != INVALID_HANDLE_VALUE) {
      std::string json = "{\"kind\":\"";
      json += enqueue ? "enqueue_files" : "open_files";
      json += "\",\"paths\":[";
      for (size_t i = 0; i < files.size(); ++i) {
        if (i > 0) json += ",";
        json += "\"";
        for (char c : files[i]) {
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

    HWND existing = ::FindWindowW(nullptr, L"ObPlayer");
    if (existing != nullptr) {
      ::ShowWindow(existing, SW_RESTORE);
      ::SetForegroundWindow(existing);
    }
    ::CloseHandle(mutex);
    return true;
  }
  return false;
}
}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  std::vector<std::string> command_line_arguments = GetCommandLineArguments();
  if (ForwardToExistingInstance(command_line_arguments)) {
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);

  bool start_minimized = false;
  for (const auto& a : command_line_arguments) {
    if (a == "--minimized") start_minimized = true;
  }
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1360, 840);
  if (!window.Create(L"ObPlayer", origin, size)) {
    return EXIT_FAILURE;
  }
  if (start_minimized) {
    ::ShowWindow(window.GetHandle(), SW_HIDE);
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
