#ifndef AUDIOMIRROR_TRAY_WIN32_H
#define AUDIOMIRROR_TRAY_WIN32_H

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <stdint.h>
#include <string.h>

#define AM_WM_TRAY       (WM_APP + 1)
#define AM_WM_STATUS_UPD (WM_APP + 2)
#define AM_WM_OPEN_MENU  (WM_APP + 3)

#define AM_ID_TOGGLE      1001
#define AM_ID_RECONNECT   1002
#define AM_ID_AUTOSTART   1003
#define AM_ID_EXIT        1004
#define AM_ID_STATUS      1005
#define AM_ID_SOURCE_BASE 2000
#define AM_ID_TARGET_BASE 3000
#define AM_MAX_MENU_DEVS  64

typedef void (*am_tray_action_cb)(int action_id);
typedef void (*am_tray_refresh_cb)(void);

typedef struct {
    wchar_t name[256];
    int is_source;
    int is_target;
} am_menu_dev_t;

static HWND g_am_hwnd = NULL;
static NOTIFYICONDATAW g_am_nid;
static UINT g_am_wm_taskbar_created = 0;
static HICON g_am_icons[3] = {NULL, NULL, NULL}; /* 0=active(green), 1=paused(gray), 2=waiting(amber) */
static am_tray_action_cb g_am_cb = NULL;
static am_tray_refresh_cb g_am_refresh_cb = NULL;
static int g_am_status_code = 2; /* 0=active, 1=paused, 2=waiting */
static wchar_t g_am_status_label[128] = L"Starting...";
static int g_am_autostart_enabled = 0;
static HANDLE g_am_mutex = NULL;
static CRITICAL_SECTION g_am_cs;
static int g_am_cs_init = 0;

static am_menu_dev_t g_am_devs[AM_MAX_MENU_DEVS];
static int g_am_dev_count = 0;

static int am_acquire_single_instance(void) {
    g_am_mutex = CreateMutexW(NULL, TRUE, L"Local\\NimEcho_SingleInstance");
    if (!g_am_mutex) return 0;
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        CloseHandle(g_am_mutex);
        g_am_mutex = NULL;
        HWND existing = FindWindowW(L"NimEchoTrayWndClass", NULL);
        if (existing) {
            PostMessageW(existing, AM_WM_OPEN_MENU, 0, 0);
        }
        return 0;
    }
    return 1;
}

static void am_release_single_instance(void) {
    if (g_am_mutex) {
        ReleaseMutex(g_am_mutex);
        CloseHandle(g_am_mutex);
        g_am_mutex = NULL;
    }
}

static void am_tray_clear_devices(void) {
    g_am_dev_count = 0;
}

static void am_tray_add_device(const char* utf8_name, int is_source, int is_target) {
    if (g_am_dev_count >= AM_MAX_MENU_DEVS || !utf8_name) return;
    am_menu_dev_t* d = &g_am_devs[g_am_dev_count++];
    MultiByteToWideChar(CP_UTF8, 0, utf8_name, -1, d->name, 256);
    d->name[255] = L'\0';
    d->is_source = is_source ? 1 : 0;
    d->is_target = is_target ? 1 : 0;
}

static HICON am_create_headphone_icon(uint8_t r, uint8_t g, uint8_t b) {
    const int size = 32;
    BITMAPV5HEADER bi;
    memset(&bi, 0, sizeof(bi));
    bi.bV5Size = sizeof(BITMAPV5HEADER);
    bi.bV5Width = size;
    bi.bV5Height = -size;
    bi.bV5Planes = 1;
    bi.bV5BitCount = 32;
    bi.bV5Compression = BI_BITFIELDS;
    bi.bV5RedMask   = 0x00FF0000;
    bi.bV5GreenMask = 0x0000FF00;
    bi.bV5BlueMask  = 0x000000FF;
    bi.bV5AlphaMask = 0xFF000000;

    uint32_t* pixels = NULL;
    HDC hdc = GetDC(NULL);
    HBITMAP hColor = CreateDIBSection(hdc, (BITMAPINFO*)&bi, DIB_RGB_COLORS, (void**)&pixels, NULL, 0);
    ReleaseDC(NULL, hdc);
    if (!hColor || !pixels) return NULL;

    memset(pixels, 0, (size_t)(size * size * 4));
    uint32_t fg = (0xFFu << 24) | ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
    uint32_t bg = (0xFFu << 24) | (0x1Eu << 16) | (0x20u << 8) | 0x26u;

    for (int y = 0; y < size; y++) {
        for (int x = 0; x < size; x++) {
            float dx = (float)x - 15.5f;
            float dy = (float)y - 15.5f;
            float dist2 = dx * dx + dy * dy;

            if (dist2 <= 15.2f * 15.2f) {
                pixels[y * size + x] = bg;
            }

            float ady = (float)y - 16.5f;
            float adist2 = dx * dx + ady * ady;
            if (y <= 17 && adist2 >= 7.2f * 7.2f && adist2 <= 10.6f * 10.6f) {
                pixels[y * size + x] = fg;
            }

            if (y >= 15 && y <= 24) {
                if ((x >= 5 && x <= 10) || (x >= 21 && x <= 26)) {
                    pixels[y * size + x] = fg;
                }
            }

            float cdy = (float)y - 20.5f;
            if (dx * dx + cdy * cdy <= 2.3f * 2.3f) {
                pixels[y * size + x] = fg;
            }
        }
    }

    HBITMAP hMask = CreateBitmap(size, size, 1, 1, NULL);
    ICONINFO ii;
    memset(&ii, 0, sizeof(ii));
    ii.fIcon = TRUE;
    ii.hbmMask = hMask;
    ii.hbmColor = hColor;
    HICON hIcon = CreateIconIndirect(&ii);

    DeleteObject(hColor);
    DeleteObject(hMask);
    return hIcon;
}

static void am_tray_apply_icon(void) {
    if (!g_am_hwnd) return;
    int idx;
    wchar_t tip[128];
    EnterCriticalSection(&g_am_cs);
    idx = g_am_status_code;
    wcsncpy(tip, g_am_status_label, 127);
    tip[127] = L'\0';
    LeaveCriticalSection(&g_am_cs);

    if (idx < 0 || idx > 2) idx = 2;
    g_am_nid.hIcon = g_am_icons[idx];
    wcsncpy(g_am_nid.szTip, tip, 127);
    g_am_nid.szTip[127] = L'\0';
    g_am_nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    Shell_NotifyIconW(NIM_MODIFY, &g_am_nid);
}

static void am_tray_show_menu(HWND hwnd) {
    if (g_am_refresh_cb) {
        g_am_refresh_cb();
    }

    HMENU menu = CreatePopupMenu();
    if (!menu) return;

    int status;
    wchar_t label[128];
    EnterCriticalSection(&g_am_cs);
    status = g_am_status_code;
    wcsncpy(label, g_am_status_label, 127);
    label[127] = L'\0';
    LeaveCriticalSection(&g_am_cs);

    AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, AM_ID_STATUS, label);
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);

    /* Main Output (Source) submenu */
    HMENU srcMenu = CreatePopupMenu();
    if (g_am_dev_count == 0) {
        AppendMenuW(srcMenu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, L"(No active audio devices)");
    } else {
        for (int i = 0; i < g_am_dev_count; i++) {
            UINT flags = MF_STRING | (g_am_devs[i].is_source ? MF_CHECKED : MF_UNCHECKED);
            AppendMenuW(srcMenu, flags, (UINT_PTR)(AM_ID_SOURCE_BASE + i), g_am_devs[i].name);
        }
    }
    AppendMenuW(menu, MF_POPUP, (UINT_PTR)srcMenu, L"Main Output (Source)");

    /* Mirror To (Targets) multi-select submenu */
    HMENU dstMenu = CreatePopupMenu();
    if (g_am_dev_count == 0) {
        AppendMenuW(dstMenu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, L"(No active audio devices)");
    } else {
        for (int i = 0; i < g_am_dev_count; i++) {
            if (g_am_devs[i].is_source) {
                wchar_t mainLbl[280];
                wcsncpy(mainLbl, g_am_devs[i].name, 240);
                mainLbl[240] = L'\0';
                wcscat(mainLbl, L"  (main)");
                AppendMenuW(dstMenu, MF_STRING | MF_DISABLED | MF_GRAYED, (UINT_PTR)(AM_ID_TARGET_BASE + i), mainLbl);
            } else {
                UINT flags = MF_STRING | (g_am_devs[i].is_target ? MF_CHECKED : MF_UNCHECKED);
                AppendMenuW(dstMenu, flags, (UINT_PTR)(AM_ID_TARGET_BASE + i), g_am_devs[i].name);
            }
        }
    }
    AppendMenuW(menu, MF_POPUP, (UINT_PTR)dstMenu, L"Mirror To (Targets)");

    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);

    if (status == 1) {
        AppendMenuW(menu, MF_STRING, AM_ID_TOGGLE, L"Resume Mirroring");
    } else {
        AppendMenuW(menu, MF_STRING, AM_ID_TOGGLE, L"Pause Mirroring");
    }
    AppendMenuW(menu, MF_STRING, AM_ID_RECONNECT, L"Reconnect Audio Devices");
    AppendMenuW(
        menu,
        MF_STRING | (g_am_autostart_enabled ? MF_CHECKED : MF_UNCHECKED),
        AM_ID_AUTOSTART,
        L"Start with Windows"
    );
    AppendMenuW(menu, MF_SEPARATOR, 0, NULL);
    AppendMenuW(menu, MF_STRING, AM_ID_EXIT, L"Exit");

    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(hwnd);
    TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_LEFTALIGN, pt.x, pt.y, 0, hwnd, NULL);
    PostMessageW(hwnd, WM_NULL, 0, 0);
    DestroyMenu(menu);
}

static LRESULT CALLBACK am_tray_wndproc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    if (msg == g_am_wm_taskbar_created && g_am_wm_taskbar_created != 0) {
        Shell_NotifyIconW(NIM_ADD, &g_am_nid);
        am_tray_apply_icon();
        return 0;
    }

    switch (msg) {
        case AM_WM_TRAY:
            if (lParam == WM_RBUTTONUP || lParam == WM_CONTEXTMENU) {
                am_tray_show_menu(hwnd);
            } else if (lParam == WM_LBUTTONUP) {
                if (g_am_cb) g_am_cb(AM_ID_TOGGLE);
            }
            return 0;

        case AM_WM_STATUS_UPD:
            am_tray_apply_icon();
            return 0;

        case AM_WM_OPEN_MENU:
            am_tray_show_menu(hwnd);
            return 0;

        case WM_COMMAND: {
            int id = (int)LOWORD(wParam);
            if (g_am_cb) g_am_cb(id);
            return 0;
        }

        case WM_DESTROY:
            Shell_NotifyIconW(NIM_DELETE, &g_am_nid);
            PostQuitMessage(0);
            return 0;

        default:
            return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}

static int am_tray_init(am_tray_action_cb cb, am_tray_refresh_cb refresh_cb, int autostart_enabled) {
    if (!g_am_cs_init) {
        InitializeCriticalSection(&g_am_cs);
        g_am_cs_init = 1;
    }
    g_am_cb = cb;
    g_am_refresh_cb = refresh_cb;
    g_am_autostart_enabled = autostart_enabled;
    g_am_wm_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");

    g_am_icons[0] = am_create_headphone_icon(46, 204, 113);  /* green: active */
    g_am_icons[1] = am_create_headphone_icon(149, 165, 166); /* gray: paused */
    g_am_icons[2] = am_create_headphone_icon(243, 156, 18);  /* amber: waiting */

    HINSTANCE hInst = GetModuleHandleW(NULL);
    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = am_tray_wndproc;
    wc.hInstance = hInst;
    wc.lpszClassName = L"NimEchoTrayWndClass";
    RegisterClassExW(&wc);

    g_am_hwnd = CreateWindowExW(
        0, wc.lpszClassName, L"NimEcho", WS_OVERLAPPED,
        0, 0, 0, 0, NULL, NULL, hInst, NULL
    );
    if (!g_am_hwnd) return -1;

    memset(&g_am_nid, 0, sizeof(g_am_nid));
    g_am_nid.cbSize = sizeof(g_am_nid);
    g_am_nid.hWnd = g_am_hwnd;
    g_am_nid.uID = 1;
    g_am_nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    g_am_nid.uCallbackMessage = AM_WM_TRAY;
    g_am_nid.hIcon = g_am_icons[2];
    wcsncpy(g_am_nid.szTip, L"NimEcho: Starting...", 127);

    Shell_NotifyIconW(NIM_ADD, &g_am_nid);
    return 0;
}

static void am_tray_set_status(int status_code, const char* utf8_label) {
    if (g_am_cs_init) EnterCriticalSection(&g_am_cs);
    g_am_status_code = status_code;
    if (utf8_label) {
        MultiByteToWideChar(CP_UTF8, 0, utf8_label, -1, g_am_status_label, 128);
        g_am_status_label[127] = L'\0';
    }
    if (g_am_cs_init) LeaveCriticalSection(&g_am_cs);
    if (g_am_hwnd) {
        PostMessageW(g_am_hwnd, AM_WM_STATUS_UPD, 0, 0);
    }
}

static void am_tray_set_autostart_flag(int enabled) {
    g_am_autostart_enabled = enabled ? 1 : 0;
}

static void am_tray_quit(void) {
    if (g_am_hwnd) {
        PostMessageW(g_am_hwnd, WM_CLOSE, 0, 0);
    }
}

static void am_tray_run_loop(void) {
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    for (int i = 0; i < 3; i++) {
        if (g_am_icons[i]) {
            DestroyIcon(g_am_icons[i]);
            g_am_icons[i] = NULL;
        }
    }
}

static int am_autostart_get(const char* value_name) {
    HKEY hKey = NULL;
    if (RegOpenKeyExA(HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\CurrentVersion\\Run", 0, KEY_READ, &hKey) != ERROR_SUCCESS) {
        return 0;
    }
    DWORD type = 0;
    DWORD cb = 0;
    LONG rc = RegQueryValueExA(hKey, value_name, NULL, &type, NULL, &cb);
    RegCloseKey(hKey);
    return (rc == ERROR_SUCCESS && (type == REG_SZ || type == REG_EXPAND_SZ)) ? 1 : 0;
}

static int am_autostart_set(const char* value_name, const char* cmdline, int enable) {
    HKEY hKey = NULL;
    if (RegOpenKeyExA(HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\CurrentVersion\\Run", 0, KEY_SET_VALUE, &hKey) != ERROR_SUCCESS) {
        return -1;
    }
    LONG rc;
    if (enable) {
        rc = RegSetValueExA(hKey, value_name, 0, REG_SZ, (const BYTE*)cmdline, (DWORD)(strlen(cmdline) + 1));
    } else {
        rc = RegDeleteValueA(hKey, value_name);
        if (rc == ERROR_FILE_NOT_FOUND) rc = ERROR_SUCCESS;
    }
    RegCloseKey(hKey);
    return (rc == ERROR_SUCCESS) ? 0 : (int)rc;
}

#endif /* AUDIOMIRROR_TRAY_WIN32_H */
