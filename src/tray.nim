import std/os

const headerPath = currentSourcePath().parentDir() / "tray_win32.h"
{.pragma: trayH, header: headerPath.}
{.passL: "-luser32 -lgdi32 -lshell32 -ladvapi32".}

const
  AM_ID_TOGGLE*      = 1001'i32
  AM_ID_RECONNECT*   = 1002'i32
  AM_ID_AUTOSTART*   = 1003'i32
  AM_ID_EXIT*        = 1004'i32
  AM_ID_SOURCE_BASE* = 2000'i32
  AM_ID_TARGET_BASE* = 3000'i32
  AM_MAX_MENU_DEVS*  = 64'i32

type
  TrayActionCb* = proc(actionId: cint) {.cdecl.}
  TrayRefreshCb* = proc() {.cdecl.}

proc am_acquire_single_instance*(): cint {.importc, trayH.}
proc am_release_single_instance*() {.importc, trayH.}
proc am_tray_init*(cb: TrayActionCb, refresh_cb: TrayRefreshCb, autostart_enabled: cint): cint {.importc, trayH.}
proc am_tray_clear_devices*() {.importc, trayH.}
proc am_tray_add_device*(utf8_name: cstring, is_source: cint, is_target: cint) {.importc, trayH.}
proc am_tray_set_status*(status_code: cint, utf8_label: cstring) {.importc, trayH.}
proc am_tray_set_autostart_flag*(enabled: cint) {.importc, trayH.}
proc am_tray_quit*() {.importc, trayH.}
proc am_tray_run_loop*() {.importc, trayH.}
proc am_autostart_get*(value_name: cstring): cint {.importc, trayH.}
proc am_autostart_set*(value_name: cstring, cmdline: cstring, enable: cint): cint {.importc, trayH.}

const StartupValueName* = "NimEcho"

proc isAutostartEnabled*(): bool =
  am_autostart_get(StartupValueName.cstring) != 0

proc setAutostartEnabled*(enable: bool): bool =
  let exePath = getAppFilename()
  let cmd = "\"" & exePath & "\""
  am_autostart_set(StartupValueName.cstring, cmd.cstring, if enable: 1 else: 0) == 0
