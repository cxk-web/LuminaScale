#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <oleidl.h>
#include <shobjidl.h>

#include <memory>
#include <string>
#include <vector>

#include "win32_window.h"

class LuminaDropTarget;

// Hosts the Flutter view with borderless Win11 DWM integration and native OLE Drag & Drop.
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

  void NotifyDragStateChanged(bool dragging);
  void NotifyFilesDropped(const std::vector<std::string>& utf8_paths);

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void SetupWindowChannel();
  void ApplyBorderlessDwmFrame(HWND hwnd);
  void SetImmersiveDarkMode(HWND hwnd, bool is_dark);
  void EnsureTaskbarList();
  void NotifyBoundsChanged(HWND hwnd);

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;
  LuminaDropTarget* drop_target_ = nullptr;
  HWND drop_registered_hwnd_ = nullptr;
  HWND subclassed_child_hwnd_ = nullptr;
  ITaskbarList3* taskbar_list_ = nullptr;
  bool prevent_close_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
