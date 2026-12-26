#include "flutter_window.h"

#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <wincodec.h>
#include <windowsx.h>

#include <atomic>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif

namespace {

std::string WideToUtf8(const std::wstring& wstr) {
  if (wstr.empty()) return {};
  int size_needed = WideCharToMultiByte(
      CP_UTF8, 0, wstr.data(), static_cast<int>(wstr.size()),
      nullptr, 0, nullptr, nullptr);
  if (size_needed <= 0) return {};
  std::string out(static_cast<size_t>(size_needed), '\0');
  WideCharToMultiByte(
      CP_UTF8, 0, wstr.data(), static_cast<int>(wstr.size()),
      out.data(), size_needed, nullptr, nullptr);
  return out;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  int size_needed = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (size_needed <= 0) return {};
  std::wstring out(static_cast<size_t>(size_needed), L'\0');
  MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
      out.data(), size_needed);
  return out;
}

bool RevealPathInExplorer(const std::string& utf8_path) {
  std::wstring wide = Utf8ToWide(utf8_path);
  if (wide.empty()) return false;
  for (wchar_t& ch : wide) {
    if (ch == L'/') ch = L'\\';
  }
  PIDLIST_ABSOLUTE pidl = ILCreateFromPathW(wide.c_str());
  if (pidl) {
    HRESULT hr = SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
    ILFree(pidl);
    if (SUCCEEDED(hr)) return true;
  }
  // Fallback: open parent directory in Explorer (handles root paths like D:\output.mp4 cleanly)
  std::filesystem::path fs_path(wide);
  std::wstring dir = fs_path.parent_path().wstring();
  if (dir.empty()) dir = wide;
  HINSTANCE res = ShellExecuteW(nullptr, L"open", dir.c_str(), nullptr,
                                nullptr, SW_SHOWNORMAL);
  return reinterpret_cast<INT_PTR>(res) > 32;
}

std::vector<std::string> ExtractDropPaths(IDataObject* data_obj) {
  std::vector<std::string> results;
  if (!data_obj) return results;

  FORMATETC fmt = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  STGMEDIUM stg{};
  if (SUCCEEDED(data_obj->GetData(&fmt, &stg))) {
    HDROP hdrop = static_cast<HDROP>(GlobalLock(stg.hGlobal));
    if (hdrop) {
      const UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
      for (UINT i = 0; i < count; ++i) {
        const UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
        if (len > 0) {
          std::wstring buf(len + 1, L'\0');
          DragQueryFileW(hdrop, i, buf.data(), len + 1);
          buf.resize(len);
          results.push_back(WideToUtf8(buf));
        }
      }
      GlobalUnlock(stg.hGlobal);
    }
    ReleaseStgMedium(&stg);
  }
  return results;
}

bool HasDropFiles(IDataObject* data_obj) {
  if (!data_obj) return false;
  FORMATETC fmt = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  return data_obj->QueryGetData(&fmt) == S_OK;
}

std::wstring MakeTempClipboardPath(const wchar_t* ext) {
  wchar_t temp_dir[MAX_PATH] = {};
  DWORD len = GetTempPathW(MAX_PATH, temp_dir);
  std::wstring base = (len > 0 && len < MAX_PATH) ? std::wstring(temp_dir) : L".\\";
  static std::atomic<uint64_t> seq{1};
  const uint64_t id = seq.fetch_add(1);
  const ULONGLONG ticks = GetTickCount64();
  return base + L"lumina_clip_" + std::to_wstring(ticks) + L"_" +
         std::to_wstring(id) + ext;
}

flutter::EncodableMap ReadClipboardMedia(HWND hwnd) {
  flutter::EncodableMap res;
  res[flutter::EncodableValue("kind")] = flutter::EncodableValue("none");
  if (!OpenClipboard(hwnd)) return res;

  struct ClipboardGuard {
    ~ClipboardGuard() { CloseClipboard(); }
  } guard;

  // 1. Check copied files (CF_HDROP) first
  if (IsClipboardFormatAvailable(CF_HDROP)) {
    HANDLE hdata = GetClipboardData(CF_HDROP);
    if (hdata) {
      HDROP hdrop = static_cast<HDROP>(GlobalLock(hdata));
      if (hdrop) {
        flutter::EncodableList paths;
        const UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
        for (UINT i = 0; i < count; ++i) {
          const UINT flen = DragQueryFileW(hdrop, i, nullptr, 0);
          if (flen > 0) {
            std::wstring buf(flen + 1, L'\0');
            DragQueryFileW(hdrop, i, buf.data(), flen + 1);
            buf.resize(flen);
            paths.emplace_back(WideToUtf8(buf));
          }
        }
        GlobalUnlock(hdata);
        if (!paths.empty()) {
          res[flutter::EncodableValue("kind")] = flutter::EncodableValue("files");
          res[flutter::EncodableValue("paths")] = flutter::EncodableValue(std::move(paths));
          return res;
        }
      }
    }
  }

  // 2. Check PNG clipboard format (browsers, Snipping Tool, Electron apps)
  const UINT png_fmt = RegisterClipboardFormatW(L"PNG");
  if (png_fmt != 0 && IsClipboardFormatAvailable(png_fmt)) {
    HANDLE hdata = GetClipboardData(png_fmt);
    if (hdata) {
      const SIZE_T sz = GlobalSize(hdata);
      const void* ptr = GlobalLock(hdata);
      if (ptr && sz > 16) {
        const std::wstring out_path = MakeTempClipboardPath(L".png");
        std::ofstream ofs(out_path, std::ios::binary | std::ios::trunc);
        if (ofs) {
          ofs.write(static_cast<const char*>(ptr), static_cast<std::streamsize>(sz));
          ofs.close();
          GlobalUnlock(hdata);
          res[flutter::EncodableValue("kind")] = flutter::EncodableValue("image");
          res[flutter::EncodableValue("path")] = flutter::EncodableValue(WideToUtf8(out_path));
          return res;
        }
      }
      if (ptr) GlobalUnlock(hdata);
    }
  }

  // 3. Fallback: standard Win32 CF_DIB bitmap -> write valid BMP file
  if (IsClipboardFormatAvailable(CF_DIB)) {
    HANDLE hdata = GetClipboardData(CF_DIB);
    if (hdata) {
      const SIZE_T sz = GlobalSize(hdata);
      const uint8_t* ptr = static_cast<const uint8_t*>(GlobalLock(hdata));
      if (ptr && sz >= sizeof(BITMAPINFOHEADER)) {
        BITMAPINFOHEADER bih{};
        std::memcpy(&bih, ptr, sizeof(BITMAPINFOHEADER));
        DWORD color_table_bytes = 0;
        if (bih.biBitCount <= 8) {
          DWORD colors = bih.biClrUsed ? bih.biClrUsed : (1u << bih.biBitCount);
          color_table_bytes = colors * sizeof(RGBQUAD);
        } else if (bih.biCompression == BI_BITFIELDS &&
                   bih.biSize == sizeof(BITMAPINFOHEADER)) {
          color_table_bytes = 3 * sizeof(DWORD);
        }
        BITMAPFILEHEADER bfh{};
        bfh.bfType = 0x4D42;  // 'BM'
        bfh.bfOffBits = static_cast<DWORD>(
            sizeof(BITMAPFILEHEADER) + bih.biSize + color_table_bytes);
        bfh.bfSize = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + sz);

        const std::wstring out_path = MakeTempClipboardPath(L".bmp");
        std::ofstream ofs(out_path, std::ios::binary | std::ios::trunc);
        if (ofs) {
          ofs.write(reinterpret_cast<const char*>(&bfh), sizeof(bfh));
          ofs.write(reinterpret_cast<const char*>(ptr),
                    static_cast<std::streamsize>(sz));
          ofs.close();
          GlobalUnlock(hdata);
          res[flutter::EncodableValue("kind")] = flutter::EncodableValue("image");
          res[flutter::EncodableValue("path")] = flutter::EncodableValue(WideToUtf8(out_path));
          return res;
        }
      }
      if (ptr) GlobalUnlock(hdata);
    }
  }

  return res;
}

HGLOBAL DecodeImageToDibGlobal(const std::wstring& wide_path) {
  IWICImagingFactory* factory = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory));
  if (FAILED(hr) || !factory) return nullptr;

  IWICBitmapDecoder* decoder = nullptr;
  IWICBitmapFrameDecode* frame = nullptr;
  IWICFormatConverter* converter = nullptr;
  HGLOBAL hmem = nullptr;

  hr = factory->CreateDecoderFromFilename(
      wide_path.c_str(), nullptr, GENERIC_READ, WICDecodeMetadataCacheOnLoad,
      &decoder);
  if (SUCCEEDED(hr) && decoder) {
    hr = decoder->GetFrame(0, &frame);
  }
  if (SUCCEEDED(hr) && frame) {
    hr = factory->CreateFormatConverter(&converter);
  }
  if (SUCCEEDED(hr) && converter) {
    hr = converter->Initialize(frame, GUID_WICPixelFormat32bppBGRA,
                               WICBitmapDitherTypeNone, nullptr, 0.0,
                               WICBitmapPaletteTypeCustom);
  }
  UINT w = 0, h = 0;
  if (SUCCEEDED(hr) && converter) {
    hr = converter->GetSize(&w, &h);
  }
  if (SUCCEEDED(hr) && w > 0 && h > 0 && w <= 16384 && h <= 16384) {
    const size_t stride = static_cast<size_t>(w) * 4;
    const size_t pixel_bytes = stride * static_cast<size_t>(h);
    std::vector<uint8_t> top_down(pixel_bytes);
    hr = converter->CopyPixels(nullptr, static_cast<UINT>(stride),
                               static_cast<UINT>(pixel_bytes), top_down.data());
    if (SUCCEEDED(hr)) {
      const size_t total = sizeof(BITMAPINFOHEADER) + pixel_bytes;
      hmem = GlobalAlloc(GMEM_MOVEABLE, total);
      if (hmem) {
        uint8_t* dst = static_cast<uint8_t*>(GlobalLock(hmem));
        if (dst) {
          BITMAPINFOHEADER bih{};
          bih.biSize = sizeof(BITMAPINFOHEADER);
          bih.biWidth = static_cast<LONG>(w);
          bih.biHeight = static_cast<LONG>(h);  // bottom-up DIB for maximum app compat
          bih.biPlanes = 1;
          bih.biBitCount = 32;
          bih.biCompression = BI_RGB;
          bih.biSizeImage = static_cast<DWORD>(pixel_bytes);
          std::memcpy(dst, &bih, sizeof(bih));
          uint8_t* dst_px = dst + sizeof(bih);
          for (UINT y = 0; y < h; ++y) {
            std::memcpy(dst_px + static_cast<size_t>(h - 1 - y) * stride,
                        top_down.data() + static_cast<size_t>(y) * stride,
                        stride);
          }
          GlobalUnlock(hmem);
        } else {
          GlobalFree(hmem);
          hmem = nullptr;
        }
      }
    }
  }

  if (converter) converter->Release();
  if (frame) frame->Release();
  if (decoder) decoder->Release();
  factory->Release();
  return hmem;
}

bool CopyImageFileToClipboard(HWND hwnd, const std::string& utf8_path) {
  std::wstring wide = Utf8ToWide(utf8_path);
  if (wide.empty()) return false;
  for (wchar_t& ch : wide) {
    if (ch == L'/') ch = L'\\';
  }
  if (!std::filesystem::exists(wide)) return false;

  // Prepare both CF_DIB (for direct image paste in chat/browsers/editors)
  // and CF_HDROP (for file paste in Explorer/apps).
  HGLOBAL hdib = DecodeImageToDibGlobal(wide);
  const size_t drop_bytes =
      sizeof(DROPFILES) + (wide.size() + 2) * sizeof(wchar_t);
  HGLOBAL hdrop = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, drop_bytes);
  if (hdrop) {
    uint8_t* ptr = static_cast<uint8_t*>(GlobalLock(hdrop));
    if (ptr) {
      auto* df = reinterpret_cast<DROPFILES*>(ptr);
      df->pFiles = sizeof(DROPFILES);
      df->fWide = TRUE;
      std::memcpy(ptr + sizeof(DROPFILES), wide.c_str(),
                  wide.size() * sizeof(wchar_t));
      GlobalUnlock(hdrop);
    } else {
      GlobalFree(hdrop);
      hdrop = nullptr;
    }
  }

  if (!OpenClipboard(hwnd)) {
    if (hdib) GlobalFree(hdib);
    if (hdrop) GlobalFree(hdrop);
    return false;
  }
  EmptyClipboard();
  bool ok = false;
  if (hdib) {
    if (SetClipboardData(CF_DIB, hdib)) {
      ok = true;
    } else {
      GlobalFree(hdib);
    }
  }
  if (hdrop) {
    if (SetClipboardData(CF_HDROP, hdrop)) {
      ok = true;
    } else {
      GlobalFree(hdrop);
    }
  }
  CloseClipboard();
  return ok;
}

flutter::EncodableMap ReadWindowBoundsMap(HWND hwnd) {
  WINDOWPLACEMENT wp{};
  wp.length = sizeof(WINDOWPLACEMENT);
  flutter::EncodableMap m;
  if (GetWindowPlacement(hwnd, &wp)) {
    const RECT& r = wp.rcNormalPosition;
    m[flutter::EncodableValue("x")] = flutter::EncodableValue(static_cast<int>(r.left));
    m[flutter::EncodableValue("y")] = flutter::EncodableValue(static_cast<int>(r.top));
    m[flutter::EncodableValue("width")] =
        flutter::EncodableValue(static_cast<int>(r.right - r.left));
    m[flutter::EncodableValue("height")] =
        flutter::EncodableValue(static_cast<int>(r.bottom - r.top));
    m[flutter::EncodableValue("maximized")] =
        flutter::EncodableValue(IsZoomed(hwnd) != FALSE);
  }
  return m;
}

constexpr const wchar_t kOrigChildProcProp[] = L"LuminaOrigChildProc";

int ResizeBorderPx(HWND hwnd) {
  UINT dpi = 96;
  if (hwnd) {
    dpi = GetDpiForWindow(hwnd);
    if (dpi == 0) dpi = 96;
  }
  const int px = MulDiv(8, static_cast<int>(dpi), 96);
  return px < 7 ? 7 : px;
}

LRESULT CALLBACK ChildResizeWndProc(HWND hwnd, UINT message, WPARAM wparam,
                                    LPARAM lparam) {
  auto orig_proc = reinterpret_cast<WNDPROC>(
      GetPropW(hwnd, kOrigChildProcProp));

  if (message == WM_NCHITTEST) {
    HWND parent = GetParent(hwnd);
    if (parent && (GetWindowLongPtrW(parent, GWL_STYLE) & WS_THICKFRAME) && !IsZoomed(parent)) {
      RECT rect{};
      if (GetWindowRect(parent, &rect)) {
        const int x = GET_X_LPARAM(lparam);
        const int y = GET_Y_LPARAM(lparam);
        const int border = ResizeBorderPx(parent);
        if (x < rect.left + border || x >= rect.right - border ||
            y < rect.top + border || y >= rect.bottom - border) {
          // Forward edge hit-test to parent FlutterWindow so native 8-way resize works!
          return HTTRANSPARENT;
        }
      }
    }
  } else if (message == WM_NCDESTROY) {
    RemovePropW(hwnd, kOrigChildProcProp);
    if (orig_proc) {
      SetWindowLongPtrW(hwnd, GWLP_WNDPROC,
                        reinterpret_cast<LONG_PTR>(orig_proc));
    }
  }

  return orig_proc ? CallWindowProcW(orig_proc, hwnd, message, wparam, lparam)
                   : DefWindowProcW(hwnd, message, wparam, lparam);
}

}  // namespace

class LuminaDropTarget : public IDropTarget {
 public:
  explicit LuminaDropTarget(FlutterWindow* owner) : owner_(owner) {}

  void Detach() { owner_ = nullptr; }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *ppv = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_count_; }

  ULONG STDMETHODCALLTYPE Release() override {
    ULONG count = --ref_count_;
    if (count == 0) {
      delete this;
    }
    return count;
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* pDataObj, DWORD grfKeyState,
                                      POINTL pt, DWORD* pdwEffect) override {
    (void)grfKeyState;
    (void)pt;
    if (!pdwEffect) return E_POINTER;
    has_files_ = HasDropFiles(pDataObj);
    accepting_ = has_files_ && (*pdwEffect & DROPEFFECT_COPY) != 0;
    *pdwEffect = accepting_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    if (accepting_ && owner_) {
      owner_->NotifyDragStateChanged(true);
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD grfKeyState, POINTL pt,
                                     DWORD* pdwEffect) override {
    (void)grfKeyState;
    (void)pt;
    if (!pdwEffect) return E_POINTER;
    const bool allow = has_files_ && (*pdwEffect & DROPEFFECT_COPY) != 0;
    if (allow != accepting_ && owner_) owner_->NotifyDragStateChanged(allow);
    accepting_ = allow;
    *pdwEffect = accepting_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    if (accepting_ && owner_) {
      owner_->NotifyDragStateChanged(false);
    }
    has_files_ = false;
    accepting_ = false;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* pDataObj, DWORD grfKeyState,
                                 POINTL pt, DWORD* pdwEffect) override {
    (void)grfKeyState;
    (void)pt;
    if (!pdwEffect) return E_POINTER;
    if (owner_) {
      owner_->NotifyDragStateChanged(false);
    }
    if (has_files_ && owner_ && (*pdwEffect & DROPEFFECT_COPY) != 0) {
      auto paths = ExtractDropPaths(pDataObj);
      *pdwEffect = paths.empty() ? DROPEFFECT_NONE : DROPEFFECT_COPY;
      if (!paths.empty()) {
        owner_->NotifyFilesDropped(paths);
      }
    } else {
      *pdwEffect = DROPEFFECT_NONE;
    }
    has_files_ = false;
    accepting_ = false;
    return S_OK;
  }

 private:
  std::atomic<ULONG> ref_count_{1};
  FlutterWindow* owner_ = nullptr;
  bool has_files_ = false;
  bool accepting_ = false;
};

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::ApplyBorderlessDwmFrame(HWND hwnd) {
  // Preserve native Win11 rounded corners & drop shadow while removing white title bar
  MARGINS margins = {0, 0, 1, 0};
  DwmExtendFrameIntoClientArea(hwnd, &margins);

  // DWMWCP_ROUND = 2 (Windows 11 rounded corners)
  DWORD corner_pref = 2;
  DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                        sizeof(corner_pref));

  SetImmersiveDarkMode(hwnd, true);

  // Trigger WM_NCCALCSIZE recalculation cleanly
  SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
               SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                   SWP_NOOWNERZORDER);
}

void FlutterWindow::SetImmersiveDarkMode(HWND hwnd, bool is_dark) {
  BOOL val = is_dark ? TRUE : FALSE;
  DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &val, sizeof(val));
}

void FlutterWindow::EnsureTaskbarList() {
  if (taskbar_list_) return;
  ITaskbarList3* tb = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_TaskbarList, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&tb));
  if (SUCCEEDED(hr) && tb) {
    if (SUCCEEDED(tb->HrInit())) {
      taskbar_list_ = tb;
    } else {
      tb->Release();
    }
  }
}

void FlutterWindow::NotifyBoundsChanged(HWND hwnd) {
  if (!window_channel_ || !hwnd || IsIconic(hwnd)) return;
  auto bounds = ReadWindowBoundsMap(hwnd);
  if (!bounds.empty()) {
    window_channel_->InvokeMethod(
        "onBoundsChanged",
        std::make_unique<flutter::EncodableValue>(std::move(bounds)));
  }
}

void FlutterWindow::SetupWindowChannel() {
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.luminascale/window",
          &flutter::StandardMethodCodec::GetInstance());

  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HWND hwnd = GetHandle();
        if (!hwnd) {
          result->Error("NO_HWND", "Window handle not available");
          return;
        }
        const std::string& method = call.method_name();
        if (method == "startDrag") {
          ReleaseCapture();
          SendMessage(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
          result->Success();
        } else if (method == "minimize") {
          ShowWindowAsync(hwnd, SW_MINIMIZE);
          result->Success();
        } else if (method == "toggleMaximize") {
          bool is_max = IsZoomed(hwnd) != FALSE;
          ShowWindowAsync(hwnd, is_max ? SW_RESTORE : SW_MAXIMIZE);
          result->Success(flutter::EncodableValue(!is_max));
        } else if (method == "isMaximized") {
          result->Success(flutter::EncodableValue(IsZoomed(hwnd) != FALSE));
        } else if (method == "close") {
          result->Success();
          PostMessage(hwnd, WM_CLOSE, 0, 0);
        } else if (method == "forceClose") {
          prevent_close_ = false;
          result->Success();
          DestroyWindow(hwnd);
        } else if (method == "setPreventClose") {
          if (const auto* b = std::get_if<bool>(call.arguments())) {
            prevent_close_ = *b;
          }
          result->Success();
        } else if (method == "revealInExplorer") {
          bool ok = false;
          if (const auto* s = std::get_if<std::string>(call.arguments())) {
            ok = RevealPathInExplorer(*s);
          }
          result->Success(flutter::EncodableValue(ok));
        } else if (method == "setDarkMode") {
          bool is_dark = true;
          if (const auto* b = std::get_if<bool>(call.arguments())) {
            is_dark = *b;
          }
          SetImmersiveDarkMode(hwnd, is_dark);
          result->Success();
        } else if (method == "setTaskbarProgress") {
          EnsureTaskbarList();
          if (taskbar_list_) {
            std::string state = "none";
            double progress = 0.0;
            if (const auto* map =
                    std::get_if<flutter::EncodableMap>(call.arguments())) {
              auto it_s = map->find(flutter::EncodableValue("state"));
              if (it_s != map->end()) {
                if (const auto* s = std::get_if<std::string>(&it_s->second)) {
                  state = *s;
                }
              }
              auto it_p = map->find(flutter::EncodableValue("progress"));
              if (it_p != map->end()) {
                if (const auto* d = std::get_if<double>(&it_p->second)) {
                  progress = *d;
                } else if (const auto* i = std::get_if<int32_t>(&it_p->second)) {
                  progress = static_cast<double>(*i);
                }
              }
            }
            TBPFLAG flag = TBPF_NOPROGRESS;
            if (state == "indeterminate") {
              flag = TBPF_INDETERMINATE;
            } else if (state == "normal") {
              flag = TBPF_NORMAL;
            } else if (state == "paused") {
              flag = TBPF_PAUSED;
            } else if (state == "error") {
              flag = TBPF_ERROR;
            }
            taskbar_list_->SetProgressState(hwnd, flag);
            if (flag == TBPF_NORMAL || flag == TBPF_PAUSED ||
                flag == TBPF_ERROR) {
              if (progress < 0.0) progress = 0.0;
              if (progress > 1.0) progress = 1.0;
              taskbar_list_->SetProgressValue(
                  hwnd, static_cast<ULONGLONG>(progress * 10000.0), 10000ULL);
            }
          }
          result->Success();
        } else if (method == "flashTaskbar") {
          if (GetForegroundWindow() != hwnd) {
            FLASHWINFO fw{};
            fw.cbSize = sizeof(FLASHWINFO);
            fw.hwnd = hwnd;
            fw.dwFlags = FLASHW_TRAY | FLASHW_TIMERNOFG;
            fw.uCount = 3;
            fw.dwTimeout = 0;
            FlashWindowEx(&fw);
          }
          result->Success();
        } else if (method == "getWindowBounds") {
          result->Success(flutter::EncodableValue(ReadWindowBoundsMap(hwnd)));
        } else if (method == "setWindowBounds") {
          bool applied = false;
          if (const auto* map =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto get_int = [&](const char* key, int fallback) -> int {
              auto it = map->find(flutter::EncodableValue(key));
              if (it == map->end()) return fallback;
              if (const auto* v = std::get_if<int32_t>(&it->second)) return *v;
              if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
                return static_cast<int>(*v64);
              }
              return fallback;
            };
            int x = get_int("x", 0);
            int y = get_int("y", 0);
            int w = get_int("width", 0);
            int h = get_int("height", 0);
            bool max_flag = false;
            auto it_m = map->find(flutter::EncodableValue("maximized"));
            if (it_m != map->end()) {
              if (const auto* b = std::get_if<bool>(&it_m->second)) {
                max_flag = *b;
              }
            }
            if (w >= 840 && h >= 560) {
              RECT rc{x, y, x + w, y + h};
              // Only restore coordinates if visible on a connected monitor
              if (MonitorFromRect(&rc, MONITOR_DEFAULTTONULL) != nullptr) {
                WINDOWPLACEMENT wp{};
                wp.length = sizeof(WINDOWPLACEMENT);
                if (GetWindowPlacement(hwnd, &wp)) {
                  wp.rcNormalPosition = rc;
                  wp.showCmd = max_flag ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL;
                  SetWindowPlacement(hwnd, &wp);
                  applied = true;
                }
              }
            }
          }
          result->Success(flutter::EncodableValue(applied));
        } else if (method == "readClipboardMedia") {
          result->Success(flutter::EncodableValue(ReadClipboardMedia(hwnd)));
        } else if (method == "copyImageFileToClipboard") {
          bool ok = false;
          if (const auto* s = std::get_if<std::string>(call.arguments())) {
            ok = CopyImageFileToClipboard(hwnd, *s);
          }
          result->Success(flutter::EncodableValue(ok));
        } else if (method == "openExternalUrl") {
          bool ok = false;
          if (const auto* s = std::get_if<std::string>(call.arguments())) {
            if (s->rfind("https://", 0) == 0 || s->rfind("http://", 0) == 0) {
              std::wstring wide = Utf8ToWide(*s);
              if (!wide.empty()) {
                HINSTANCE res = ShellExecuteW(
                    hwnd, L"open", wide.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
                ok = reinterpret_cast<INT_PTR>(res) > 32;
              }
            }
          }
          result->Success(flutter::EncodableValue(ok));
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::NotifyDragStateChanged(bool dragging) {
  if (window_channel_) {
    window_channel_->InvokeMethod(
        "onDragStateChanged",
        std::make_unique<flutter::EncodableValue>(dragging));
  }
}

void FlutterWindow::NotifyFilesDropped(const std::vector<std::string>& utf8_paths) {
  if (window_channel_) {
    flutter::EncodableList list;
    list.reserve(utf8_paths.size());
    for (const auto& p : utf8_paths) {
      list.emplace_back(p);
    }
    window_channel_->InvokeMethod(
        "onFilesDropped",
        std::make_unique<flutter::EncodableValue>(std::move(list)));
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  ApplyBorderlessDwmFrame(GetHandle());

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  HWND child_hwnd = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(child_hwnd);

  // Subclass Flutter child view HWND so edge WM_NCHITTEST forwards to parent border resize
  if (child_hwnd) {
    LONG_PTR prev = SetWindowLongPtrW(
        child_hwnd, GWLP_WNDPROC,
        reinterpret_cast<LONG_PTR>(&ChildResizeWndProc));
    if (prev != 0) {
      SetPropW(child_hwnd, kOrigChildProcProp, reinterpret_cast<HANDLE>(prev));
      subclassed_child_hwnd_ = child_hwnd;
    }
  }

  SetupWindowChannel();

  // Register native Win32 OLE Drag & Drop on the Flutter view HWND so dropping
  // anywhere in the app works with real-time hover feedback and UTF-16 paths.
  drop_target_ = new LuminaDropTarget(this);
  if (SUCCEEDED(RegisterDragDrop(child_hwnd, drop_target_))) {
    drop_registered_hwnd_ = child_hwnd;
  } else if (SUCCEEDED(RegisterDragDrop(GetHandle(), drop_target_))) {
    drop_registered_hwnd_ = GetHandle();
  }

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (subclassed_child_hwnd_ && IsWindow(subclassed_child_hwnd_)) {
    auto orig_proc = reinterpret_cast<WNDPROC>(
        RemovePropW(subclassed_child_hwnd_, kOrigChildProcProp));
    if (orig_proc) {
      SetWindowLongPtrW(subclassed_child_hwnd_, GWLP_WNDPROC,
                        reinterpret_cast<LONG_PTR>(orig_proc));
    }
  }
  subclassed_child_hwnd_ = nullptr;
  if (drop_registered_hwnd_) {
    RevokeDragDrop(drop_registered_hwnd_);
    drop_registered_hwnd_ = nullptr;
  }
  if (drop_target_) {
    drop_target_->Detach();
    drop_target_->Release();
    drop_target_ = nullptr;
  }
  if (taskbar_list_) {
    taskbar_list_->Release();
    taskbar_list_ = nullptr;
  }
  window_channel_.reset();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Borderless frame calculation & resize hit-testing (before Flutter consumes them)
  switch (message) {
    case WM_NCCALCSIZE: {
      if (wparam == TRUE) {
        auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
        if (IsZoomed(hwnd) && (GetWindowLongPtrW(hwnd, GWL_STYLE) & WS_OVERLAPPEDWINDOW)) {
          // Inset maximized window by system frame thickness so content is never clipped off-screen
          HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
          MONITORINFO mi{};
          mi.cbSize = sizeof(mi);
          if (GetMonitorInfo(monitor, &mi)) {
            params->rgrc[0] = mi.rcWork;
          }
        }
        return 0;
      }
      break;
    }

    case WM_NCHITTEST: {
      if (!IsZoomed(hwnd) && (GetWindowLongPtrW(hwnd, GWL_STYLE) & WS_THICKFRAME)) {
        RECT rect{};
        GetWindowRect(hwnd, &rect);
        const int x = GET_X_LPARAM(lparam);
        const int y = GET_Y_LPARAM(lparam);
        const int border = ResizeBorderPx(hwnd);
        const bool left = (x >= rect.left && x < rect.left + border);
        const bool right = (x <= rect.right && x >= rect.right - border);
        const bool top = (y >= rect.top && y < rect.top + border);
        const bool bottom = (y <= rect.bottom && y >= rect.bottom - border);

        if (top && left) return HTTOPLEFT;
        if (top && right) return HTTOPRIGHT;
        if (bottom && left) return HTBOTTOMLEFT;
        if (bottom && right) return HTBOTTOMRIGHT;
        if (left) return HTLEFT;
        if (right) return HTRIGHT;
        if (top) return HTTOP;
        if (bottom) return HTBOTTOM;
      }
      break;
    }

    case WM_GETMINMAXINFO: {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      UINT dpi = GetDpiForWindow(hwnd);
      if (dpi == 0) dpi = 96;
      mmi->ptMinTrackSize.x = MulDiv(840, static_cast<int>(dpi), 96);
      mmi->ptMinTrackSize.y = MulDiv(560, static_cast<int>(dpi), 96);
      return 0;
    }

    case WM_SIZE: {
      if (window_channel_) {
        bool is_max = (wparam == SIZE_MAXIMIZED);
        window_channel_->InvokeMethod(
            "onMaximizeChanged",
            std::make_unique<flutter::EncodableValue>(is_max));
        if (wparam == SIZE_MAXIMIZED || wparam == SIZE_RESTORED) {
          NotifyBoundsChanged(hwnd);
        }
      }
      break;
    }

    case WM_EXITSIZEMOVE: {
      NotifyBoundsChanged(hwnd);
      break;
    }

    case WM_CLOSE: {
      if (prevent_close_ && window_channel_) {
        window_channel_->InvokeMethod("onCloseRequested", nullptr);
        return 0;
      }
      break;
    }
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
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
