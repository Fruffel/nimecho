#ifndef AUDIOMIRROR_WASAPI_COM_H
#define AUDIOMIRROR_WASAPI_COM_H

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <mmsystem.h>
#include <avrt.h>
#include <propidl.h>
#include <string.h>
#include <ctype.h>
#include <stdio.h>

#ifndef AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#define AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM 0x80000000
#endif
#ifndef AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
#define AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY 0x08000000
#endif

static const GUID AM_CLSID_MMDeviceEnumerator = {
    0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}
};
static const GUID AM_IID_IMMDeviceEnumerator = {
    0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}
};
static const GUID AM_IID_IAudioClient = {
    0x1CB9AD4C, 0xDBFA, 0x4C32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}
};
static const GUID AM_IID_IAudioCaptureClient = {
    0xC8ADBD64, 0xE71E, 0x48A0, {0xA4, 0xDE, 0x18, 0x5C, 0x39, 0x5C, 0xD3, 0x17}
};
static const GUID AM_IID_IAudioRenderClient = {
    0xF294ACFC, 0x3146, 0x4483, {0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2}
};
static const GUID AM_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = {
    0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}
};
static const PROPERTYKEY AM_PKEY_Device_FriendlyName = {
    {0xA45C254E, 0xDF1C, 0x4EFD, {0x80, 0x20, 0x67, 0xD1, 0x46, 0xA8, 0x50, 0xE0}},
    14
};

static int am_strcasestr_ascii(const char* haystack, const char* needle) {
    if (!haystack || !needle || !*needle) return 0;
    size_t nlen = strlen(needle);
    for (const char* p = haystack; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen) return 1;
    }
    return 0;
}

static int am_co_init(void) {
    HRESULT hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    return (SUCCEEDED(hr) || hr == RPC_E_CHANGED_MODE) ? 0 : (int)hr;
}

static void am_co_uninit(void) {
    CoUninitialize();
}

static void am_timer_begin(void) {
    timeBeginPeriod(1);
}

static void am_timer_end(void) {
    timeEndPeriod(1);
}

static void am_sleep_ms(unsigned int ms) {
    Sleep(ms);
}

static void* am_mmcss_enter(unsigned int* out_task_idx) {
    DWORD idx = 0;
    HANDLE h = AvSetMmThreadCharacteristicsW(L"Pro Audio", &idx);
    if (out_task_idx) *out_task_idx = (unsigned int)idx;
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
    return (void*)h;
}

static void am_mmcss_leave(void* handle) {
    if (handle) {
        AvRevertMmThreadCharacteristics((HANDLE)handle);
    }
}

static int am_get_device_friendly_name(IMMDevice* dev, char* out_buf, int cap) {
    if (!dev || !out_buf || cap <= 0) return -1;
    out_buf[0] = '\0';
    IPropertyStore* store = NULL;
    HRESULT hr = IMMDevice_OpenPropertyStore(dev, STGM_READ, &store);
    if (FAILED(hr) || !store) return (int)hr;

    PROPVARIANT varName;
    PropVariantInit(&varName);
    hr = IPropertyStore_GetValue(store, &AM_PKEY_Device_FriendlyName, &varName);
    if (SUCCEEDED(hr) && varName.vt == VT_LPWSTR && varName.pwszVal != NULL) {
        WideCharToMultiByte(CP_UTF8, 0, varName.pwszVal, -1, out_buf, cap, NULL, NULL);
        out_buf[cap - 1] = '\0';
    }
    PropVariantClear(&varName);
    IPropertyStore_Release(store);
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

static int am_find_render_device(const char* needle, void** out_dev, char* out_name, int name_cap) {
    if (!needle || !out_dev) return -1;
    *out_dev = NULL;
    if (out_name && name_cap > 0) out_name[0] = '\0';

    IMMDeviceEnumerator* enumerator = NULL;
    HRESULT hr = CoCreateInstance(
        &AM_CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL,
        &AM_IID_IMMDeviceEnumerator, (void**)&enumerator
    );
    if (FAILED(hr) || !enumerator) return (int)hr;

    IMMDeviceCollection* col = NULL;
    hr = IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &col);
    if (FAILED(hr) || !col) {
        IMMDeviceEnumerator_Release(enumerator);
        return (int)hr;
    }

    UINT count = 0;
    IMMDeviceCollection_GetCount(col, &count);
    int found = 0;
    char name_buf[512];

    for (UINT i = 0; i < count; i++) {
        IMMDevice* dev = NULL;
        if (SUCCEEDED(IMMDeviceCollection_Item(col, i, &dev)) && dev) {
            if (am_get_device_friendly_name(dev, name_buf, sizeof(name_buf)) == 0) {
                if (am_strcasestr_ascii(name_buf, needle)) {
                    *out_dev = (void*)dev;
                    if (out_name && name_cap > 0) {
                        strncpy(out_name, name_buf, (size_t)(name_cap - 1));
                        out_name[name_cap - 1] = '\0';
                    }
                    found = 1;
                    break;
                }
            }
            IMMDevice_Release(dev);
        }
    }

    IMMDeviceCollection_Release(col);
    IMMDeviceEnumerator_Release(enumerator);
    return found ? 0 : 1;
}

static int am_list_render_devices(char* out_buf, int cap) {
    if (!out_buf || cap <= 0) return -1;
    out_buf[0] = '\0';

    IMMDeviceEnumerator* enumerator = NULL;
    HRESULT hr = CoCreateInstance(
        &AM_CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL,
        &AM_IID_IMMDeviceEnumerator, (void**)&enumerator
    );
    if (FAILED(hr) || !enumerator) return (int)hr;

    IMMDeviceCollection* col = NULL;
    hr = IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &col);
    if (FAILED(hr) || !col) {
        IMMDeviceEnumerator_Release(enumerator);
        return (int)hr;
    }

    UINT count = 0;
    IMMDeviceCollection_GetCount(col, &count);
    int pos = 0;
    char name_buf[512];

    for (UINT i = 0; i < count; i++) {
        IMMDevice* dev = NULL;
        if (SUCCEEDED(IMMDeviceCollection_Item(col, i, &dev)) && dev) {
            if (am_get_device_friendly_name(dev, name_buf, sizeof(name_buf)) == 0) {
                int written = snprintf(out_buf + pos, (size_t)(cap - pos), "%s\n", name_buf);
                if (written > 0 && pos + written < cap) {
                    pos += written;
                }
            }
            IMMDevice_Release(dev);
        }
    }

    IMMDeviceCollection_Release(col);
    IMMDeviceEnumerator_Release(enumerator);
    return 0;
}

static int am_open_loopback(
    void* dev_ptr,
    void** out_client,
    void** out_cap,
    void** out_wfx,
    unsigned int* out_buf_frames
) {
    IMMDevice* dev = (IMMDevice*)dev_ptr;
    IAudioClient* client = NULL;
    IAudioCaptureClient* cap = NULL;
    WAVEFORMATEX* wfx = NULL;
    UINT32 buf_frames = 0;

    *out_client = NULL;
    *out_cap = NULL;
    *out_wfx = NULL;
    *out_buf_frames = 0;

    HRESULT hr = IMMDevice_Activate(dev, &AM_IID_IAudioClient, CLSCTX_ALL, NULL, (void**)&client);
    if (FAILED(hr) || !client) return (int)hr;

    hr = IAudioClient_GetMixFormat(client, &wfx);
    if (FAILED(hr) || !wfx) {
        IAudioClient_Release(client);
        return (int)hr;
    }

    /* 40 ms shared-mode loopback buffer */
    REFERENCE_TIME hnsBuf = 400000;
    hr = IAudioClient_Initialize(
        client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK,
        hnsBuf, 0, wfx, NULL
    );
    if (FAILED(hr)) {
        CoTaskMemFree(wfx);
        IAudioClient_Release(client);
        return (int)hr;
    }

    hr = IAudioClient_GetBufferSize(client, &buf_frames);
    if (FAILED(hr)) {
        CoTaskMemFree(wfx);
        IAudioClient_Release(client);
        return (int)hr;
    }

    hr = IAudioClient_GetService(client, &AM_IID_IAudioCaptureClient, (void**)&cap);
    if (FAILED(hr) || !cap) {
        CoTaskMemFree(wfx);
        IAudioClient_Release(client);
        return (int)hr;
    }

    hr = IAudioClient_Start(client);
    if (FAILED(hr)) {
        IAudioCaptureClient_Release(cap);
        CoTaskMemFree(wfx);
        IAudioClient_Release(client);
        return (int)hr;
    }

    *out_client = (void*)client;
    *out_cap = (void*)cap;
    *out_wfx = (void*)wfx;
    *out_buf_frames = (unsigned int)buf_frames;
    return 0;
}

static int am_open_render(
    void* dev_ptr,
    void* wfx_ptr,
    void** out_client,
    void** out_ren,
    unsigned int* out_buf_frames
) {
    IMMDevice* dev = (IMMDevice*)dev_ptr;
    const WAVEFORMATEX* wfx = (const WAVEFORMATEX*)wfx_ptr;
    IAudioClient* client = NULL;
    IAudioRenderClient* ren = NULL;
    UINT32 buf_frames = 0;

    *out_client = NULL;
    *out_ren = NULL;
    *out_buf_frames = 0;

    HRESULT hr = IMMDevice_Activate(dev, &AM_IID_IAudioClient, CLSCTX_ALL, NULL, (void**)&client);
    if (FAILED(hr) || !client) return (int)hr;

    /* 60 ms shared-mode render buffer with automatic PCM/SRC format conversion */
    REFERENCE_TIME hnsBuf = 600000;
    DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, flags, hnsBuf, 0, wfx, NULL);
    if (FAILED(hr)) {
        IAudioClient_Release(client);
        return (int)hr;
    }

    hr = IAudioClient_GetBufferSize(client, &buf_frames);
    if (FAILED(hr)) {
        IAudioClient_Release(client);
        return (int)hr;
    }

    hr = IAudioClient_GetService(client, &AM_IID_IAudioRenderClient, (void**)&ren);
    if (FAILED(hr) || !ren) {
        IAudioClient_Release(client);
        return (int)hr;
    }

    hr = IAudioClient_Start(client);
    if (FAILED(hr)) {
        IAudioRenderClient_Release(ren);
        IAudioClient_Release(client);
        return (int)hr;
    }

    *out_client = (void*)client;
    *out_ren = (void*)ren;
    *out_buf_frames = (unsigned int)buf_frames;
    return 0;
}

static void am_wfx_info(
    void* wfx_ptr,
    unsigned int* sample_rate,
    unsigned short* channels,
    unsigned short* block_align,
    unsigned short* bits_per_sample,
    int* is_float
) {
    const WAVEFORMATEX* wfx = (const WAVEFORMATEX*)wfx_ptr;
    *sample_rate = (unsigned int)wfx->nSamplesPerSec;
    *channels = (unsigned short)wfx->nChannels;
    *block_align = (unsigned short)wfx->nBlockAlign;
    *bits_per_sample = (unsigned short)wfx->wBitsPerSample;
    int flt = 0;
    if (wfx->wFormatTag == WAVE_FORMAT_IEEE_FLOAT && wfx->wBitsPerSample == 32) {
        flt = 1;
    } else if (wfx->wFormatTag == WAVE_FORMAT_EXTENSIBLE && wfx->cbSize >= 22) {
        const WAVEFORMATEXTENSIBLE* ext = (const WAVEFORMATEXTENSIBLE*)wfx;
        if (memcmp(&ext->SubFormat, &AM_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT, sizeof(GUID)) == 0 &&
            wfx->wBitsPerSample == 32) {
            flt = 1;
        }
    }
    *is_float = flt;
}

static int am_cap_next_size(void* cap_ptr, unsigned int* out_frames) {
    UINT32 frames = 0;
    HRESULT hr = IAudioCaptureClient_GetNextPacketSize((IAudioCaptureClient*)cap_ptr, &frames);
    *out_frames = (unsigned int)frames;
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

static int am_cap_get_buf(
    void* cap_ptr,
    void** out_data,
    unsigned int* out_frames,
    unsigned int* out_flags
) {
    BYTE* data = NULL;
    UINT32 frames = 0;
    DWORD flags = 0;
    HRESULT hr = IAudioCaptureClient_GetBuffer(
        (IAudioCaptureClient*)cap_ptr, &data, &frames, &flags, NULL, NULL
    );
    *out_data = (void*)data;
    *out_frames = (unsigned int)frames;
    *out_flags = (unsigned int)flags;
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

static int am_cap_release_buf(void* cap_ptr, unsigned int frames) {
    HRESULT hr = IAudioCaptureClient_ReleaseBuffer((IAudioCaptureClient*)cap_ptr, (UINT32)frames);
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

static int am_ren_get_padding(void* client_ptr, unsigned int* out_padding) {
    UINT32 pad = 0;
    HRESULT hr = IAudioClient_GetCurrentPadding((IAudioClient*)client_ptr, &pad);
    *out_padding = (unsigned int)pad;
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

static int am_ren_get_buf(void* ren_ptr, unsigned int frames, void** out_data) {
    BYTE* data = NULL;
    HRESULT hr = IAudioRenderClient_GetBuffer((IAudioRenderClient*)ren_ptr, (UINT32)frames, &data);
    *out_data = (void*)data;
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

static int am_ren_release_buf(void* ren_ptr, unsigned int frames, unsigned int flags) {
    HRESULT hr = IAudioRenderClient_ReleaseBuffer(
        (IAudioRenderClient*)ren_ptr, (UINT32)frames, (DWORD)flags
    );
    return SUCCEEDED(hr) ? 0 : (int)hr;
}

static void am_client_stop(void* client_ptr) {
    if (client_ptr) {
        IAudioClient_Stop((IAudioClient*)client_ptr);
        IAudioClient_Reset((IAudioClient*)client_ptr);
    }
}

static void am_release_com(void* ptr) {
    if (ptr) {
        IUnknown_Release((IUnknown*)ptr);
    }
}

static void am_free_wfx(void* ptr) {
    if (ptr) {
        CoTaskMemFree(ptr);
    }
}

#endif /* AUDIOMIRROR_WASAPI_COM_H */
