#include "windows_air_grab.h"

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cstdint>
#include <vector>

namespace {

constexpr wchar_t kToastClassName[] = L"SendSnapAirGrabToast";
constexpr UINT_PTR kToastTimerId = 1;
constexpr UINT kToastDurationMs = 2600;

struct ToastState {
  std::wstring message;
  HFONT font = nullptr;
};

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return L"";
  const int needed = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return L"";
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      &wide[0], needed);
  return wide;
}

RECT GetActiveMonitorRect(HWND fallback_hwnd) {
  HWND fg = GetForegroundWindow();
  HMONITOR mon = MonitorFromWindow(fg ? fg : fallback_hwnd,
                                   MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (mon && GetMonitorInfoW(mon, &mi)) {
    return mi.rcMonitor;
  }
  RECT r{0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)};
  return r;
}

}  // namespace

WindowsAirGrabBridge::WindowsAirGrabBridge(flutter::BinaryMessenger* messenger,
                                           HWND hwnd)
    : hwnd_(hwnd) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.the356company.sendsnap/desktop_air_grab",
      &flutter::StandardMethodCodec::GetInstance());

  channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        this->HandleMethodCall(call, std::move(result));
      });
}

WindowsAirGrabBridge::~WindowsAirGrabBridge() {
  CloseToastOverlay();
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
}

void WindowsAirGrabBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() == "captureActiveScreen") {
    CaptureActiveScreen(std::move(result));
  } else if (call.method_name() == "showGrabFeedback") {
    std::wstring message = L"Grabbed! Open your hand at your paired device to drop.";
    if (const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments())) {
      auto it = args->find(flutter::EncodableValue("message"));
      if (it != args->end()) {
        if (const auto* s = std::get_if<std::string>(&it->second)) {
          auto converted = Utf8ToWide(*s);
          if (!converted.empty()) {
            message = std::move(converted);
          }
        }
      }
    }
    MessageBeep(MB_OK);
    ShowToastOverlay(message);
    result->Success(flutter::EncodableValue(true));
  } else {
    result->NotImplemented();
  }
}

void WindowsAirGrabBridge::CaptureActiveScreen(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const RECT mon = GetActiveMonitorRect(hwnd_);
  const int width = mon.right - mon.left;
  const int height = mon.bottom - mon.top;
  if (width <= 0 || height <= 0) {
    result->Error("CAPTURE_FAILED", "Invalid monitor bounds");
    return;
  }

  HDC hdc_screen = GetDC(nullptr);
  if (!hdc_screen) {
    result->Error("CAPTURE_FAILED", "GetDC failed");
    return;
  }

  HDC hdc_mem = CreateCompatibleDC(hdc_screen);
  HBITMAP hbm = CreateCompatibleBitmap(hdc_screen, width, height);
  if (!hdc_mem || !hbm) {
    if (hbm) DeleteObject(hbm);
    if (hdc_mem) DeleteDC(hdc_mem);
    ReleaseDC(nullptr, hdc_screen);
    result->Error("CAPTURE_FAILED", "CreateCompatibleBitmap failed");
    return;
  }

  HGDIOBJ old_obj = SelectObject(hdc_mem, hbm);
  const BOOL blt_ok = BitBlt(hdc_mem, 0, 0, width, height, hdc_screen, mon.left,
                             mon.top, SRCCOPY | CAPTUREBLT);
  SelectObject(hdc_mem, old_obj);

  if (!blt_ok) {
    DeleteObject(hbm);
    DeleteDC(hdc_mem);
    ReleaseDC(nullptr, hdc_screen);
    result->Error("CAPTURE_FAILED", "BitBlt failed");
    return;
  }

  BITMAPINFOHEADER bmi{};
  bmi.biSize = sizeof(bmi);
  bmi.biWidth = width;
  bmi.biHeight = -height;  // Top-down BGRA
  bmi.biPlanes = 1;
  bmi.biBitCount = 32;
  bmi.biCompression = BI_RGB;

  const size_t byte_count =
      static_cast<size_t>(width) * static_cast<size_t>(height) * 4u;
  std::vector<uint8_t> pixels(byte_count);

  const int scanlines = GetDIBits(
      hdc_mem, hbm, 0, static_cast<UINT>(height), pixels.data(),
      reinterpret_cast<BITMAPINFO*>(&bmi), DIB_RGB_COLORS);

  DeleteObject(hbm);
  DeleteDC(hdc_mem);
  ReleaseDC(nullptr, hdc_screen);

  if (scanlines == 0) {
    result->Error("CAPTURE_FAILED", "GetDIBits failed");
    return;
  }

  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("width")] = flutter::EncodableValue(width);
  payload[flutter::EncodableValue("height")] = flutter::EncodableValue(height);
  payload[flutter::EncodableValue("bytes")] =
      flutter::EncodableValue(std::move(pixels));
  result->Success(flutter::EncodableValue(std::move(payload)));
}

void WindowsAirGrabBridge::CloseToastOverlay() {
  if (toast_hwnd_ && IsWindow(toast_hwnd_)) {
    DestroyWindow(toast_hwnd_);
  }
  toast_hwnd_ = nullptr;
}

void WindowsAirGrabBridge::ShowToastOverlay(const std::wstring& message) {
  CloseToastOverlay();

  HINSTANCE instance = GetModuleHandleW(nullptr);
  static bool class_registered = false;
  if (!class_registered) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = &WindowsAirGrabBridge::ToastWndProc;
    wc.hInstance = instance;
    wc.lpszClassName = kToastClassName;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    if (RegisterClassExW(&wc) || GetLastError() == ERROR_CLASS_ALREADY_EXISTS) {
      class_registered = true;
    }
  }
  if (!class_registered) {
    return;
  }

  const RECT mon = GetActiveMonitorRect(hwnd_);
  const int mon_w = mon.right - mon.left;

  auto* state = new ToastState();
  state->message = message;
  state->font = CreateFontW(
      -15, 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
      OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
      DEFAULT_PITCH | FF_SWISS, L"Segoe UI");

  int pill_w = 420;
  constexpr int pill_h = 44;
  HDC measure_dc = GetDC(nullptr);
  if (measure_dc) {
    HGDIOBJ old_f = state->font ? SelectObject(measure_dc, state->font) : nullptr;
    RECT text_rc{0, 0, 700, pill_h};
    DrawTextW(measure_dc, state->message.c_str(),
              static_cast<int>(state->message.size()), &text_rc,
              DT_CALCRECT | DT_SINGLELINE);
    if (old_f) SelectObject(measure_dc, old_f);
    ReleaseDC(nullptr, measure_dc);
    pill_w = std::clamp(static_cast<int>(text_rc.right - text_rc.left) + 48,
                        280, std::max(280, mon_w - 48));
  }

  const int x = mon.left + (mon_w - pill_w) / 2;
  const int y = mon.top + 28;

  HWND popup = CreateWindowExW(
      WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
      kToastClassName, L"", WS_POPUP, x, y, pill_w, pill_h, nullptr, nullptr,
      instance, state);
  if (!popup) {
    if (state->font) DeleteObject(state->font);
    delete state;
    return;
  }

  toast_hwnd_ = popup;
  HRGN rgn = CreateRoundRectRgn(0, 0, pill_w + 1, pill_h + 1, 22, 22);
  if (rgn) {
    SetWindowRgn(popup, rgn, TRUE);
  }
  SetLayeredWindowAttributes(popup, 0, 240, LWA_ALPHA);
  ShowWindow(popup, SW_SHOWNOACTIVATE);
  UpdateWindow(popup);
  SetTimer(popup, kToastTimerId, kToastDurationMs, nullptr);
}

LRESULT CALLBACK WindowsAirGrabBridge::ToastWndProc(HWND hwnd,
                                                    UINT message,
                                                    WPARAM wparam,
                                                    LPARAM lparam) {
  if (message == WM_NCCREATE) {
    const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    return TRUE;
  }

  auto* state = reinterpret_cast<ToastState*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));

  switch (message) {
    case WM_TIMER:
      if (wparam == kToastTimerId) {
        KillTimer(hwnd, kToastTimerId);
        DestroyWindow(hwnd);
        return 0;
      }
      break;

    case WM_PAINT: {
      PAINTSTRUCT ps{};
      HDC hdc = BeginPaint(hwnd, &ps);
      RECT rc{};
      GetClientRect(hwnd, &rc);

      HBRUSH bg = CreateSolidBrush(RGB(43, 80, 236));
      HPEN border = CreatePen(PS_SOLID, 1, RGB(120, 155, 255));
      HGDIOBJ old_brush = SelectObject(hdc, bg);
      HGDIOBJ old_pen = SelectObject(hdc, border);
      RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, 22, 22);
      SelectObject(hdc, old_pen);
      SelectObject(hdc, old_brush);
      DeleteObject(border);
      DeleteObject(bg);

      if (state) {
        SetBkMode(hdc, TRANSPARENT);
        SetTextColor(hdc, RGB(255, 255, 255));
        HGDIOBJ old_font =
            state->font ? SelectObject(hdc, state->font) : nullptr;
        DrawTextW(hdc, state->message.c_str(),
                  static_cast<int>(state->message.size()), &rc,
                  DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
        if (old_font) SelectObject(hdc, old_font);
      }

      EndPaint(hwnd, &ps);
      return 0;
    }

    case WM_NCDESTROY:
      if (state) {
        if (state->font) DeleteObject(state->font);
        delete state;
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
      }
      break;
  }

  return DefWindowProcW(hwnd, message, wparam, lparam);
}
