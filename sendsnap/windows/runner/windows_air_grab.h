#ifndef RUNNER_WINDOWS_AIR_GRAB_H_
#define RUNNER_WINDOWS_AIR_GRAB_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>

/// Native Windows bridge for background "View & Grab Outside App":
/// captures the active monitor via GDI BitBlt and shows a non-focus-stealing
/// floating toast pill on gesture capture.
class WindowsAirGrabBridge {
 public:
  WindowsAirGrabBridge(flutter::BinaryMessenger* messenger, HWND hwnd);
  ~WindowsAirGrabBridge();

  WindowsAirGrabBridge(const WindowsAirGrabBridge&) = delete;
  WindowsAirGrabBridge& operator=(const WindowsAirGrabBridge&) = delete;

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void CaptureActiveScreen(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void ShowToastOverlay(const std::wstring& message);
  void CloseToastOverlay();

  static LRESULT CALLBACK ToastWndProc(HWND hwnd,
                                       UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam);

  HWND hwnd_ = nullptr;
  HWND toast_hwnd_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_WINDOWS_AIR_GRAB_H_
