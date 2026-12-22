#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

#define DXGI_RING_N 2

typedef struct dxgi_info {
    uint32_t width;
    uint32_t height;
    uint32_t refresh_hz;
    uint8_t  luid[8];
    int      has_luid;
    int      is_nt_handle;
    void    *shared_handles[DXGI_RING_N];
} dxgi_info;

typedef struct dxgi_cap {
    IDXGIFactory1          *factory;
    IDXGIAdapter1          *adapter;
    IDXGIOutput            *output;
    IDXGIOutput1           *output1;
    ID3D11Device           *dev;
    ID3D11DeviceContext    *ctx;
    IDXGIOutputDuplication *dupl;
    ID3D11Texture2D        *shared_tex[DXGI_RING_N];
    ID3D11Query            *copy_ev[DXGI_RING_N];
    uint32_t                width;
    uint32_t                height;
    uint32_t                refresh_hz;
    int                     co_inited;
} dxgi_cap;

dxgi_cap *dxgi_cap_open(int mon_idx, dxgi_info *out_info) {
    memset(out_info, 0, sizeof(*out_info));
    dxgi_cap *c = (dxgi_cap *)calloc(1, sizeof(*c));
    if (!c) return NULL;

    if (SUCCEEDED(CoInitializeEx(NULL, COINIT_MULTITHREADED))) {
        c->co_inited = 1;
    }

    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&c->factory))) {
        fprintf(stderr, "specula: CreateDXGIFactory1 failed\n");
        free(c);
        return NULL;
    }

    int seen = 0;
    for (UINT ai = 0; !c->output; ai++) {
        IDXGIAdapter1 *ad = NULL;
        if (IDXGIFactory1_EnumAdapters1(c->factory, ai, &ad) == DXGI_ERROR_NOT_FOUND) break;
        for (UINT oi = 0; ; oi++) {
            IDXGIOutput *out = NULL;
            if (IDXGIAdapter1_EnumOutputs(ad, oi, &out) == DXGI_ERROR_NOT_FOUND) break;
            if (seen == mon_idx) {
                c->adapter = ad;
                c->output = out;
                IDXGIAdapter1_AddRef(c->adapter);
                break;
            }
            IDXGIOutput_Release(out);
            seen++;
        }
        IDXGIAdapter1_Release(ad);
    }
    if (!c->output) {
        fprintf(stderr, "specula: monitor %d not found (total=%d)\n", mon_idx, seen);
        goto fail;
    }

    DXGI_ADAPTER_DESC1 adesc;
    if (SUCCEEDED(IDXGIAdapter1_GetDesc1(c->adapter, &adesc))) {
        memcpy(out_info->luid, &adesc.AdapterLuid, 8);
        out_info->has_luid = 1;
    }

    DXGI_OUTPUT_DESC odesc;
    IDXGIOutput_GetDesc(c->output, &odesc);
    c->width  = (uint32_t)(odesc.DesktopCoordinates.right  - odesc.DesktopCoordinates.left);
    c->height = (uint32_t)(odesc.DesktopCoordinates.bottom - odesc.DesktopCoordinates.top);
    DEVMODEW dm;
    memset(&dm, 0, sizeof(dm));
    dm.dmSize = sizeof(dm);
    c->refresh_hz = (EnumDisplaySettingsW(odesc.DeviceName, ENUM_CURRENT_SETTINGS, &dm) && dm.dmDisplayFrequency > 0)
                    ? (uint32_t)dm.dmDisplayFrequency : 60;

    D3D_FEATURE_LEVEL fl;
    HRESULT hr = D3D11CreateDevice((IDXGIAdapter *)c->adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL,
                                   D3D11_CREATE_DEVICE_BGRA_SUPPORT, NULL, 0, D3D11_SDK_VERSION,
                                   &c->dev, &fl, &c->ctx);
    if (FAILED(hr)) {
        fprintf(stderr, "specula: D3D11CreateDevice failed: 0x%08lx\n", (unsigned long)hr);
        goto fail;
    }

    // Lowest WDDM GPU scheduling priority (-7) so DXGI copy always yields to games!
    IDXGIDevice *dxgi_dev = NULL;
    if (SUCCEEDED(ID3D11Device_QueryInterface(c->dev, &IID_IDXGIDevice, (void **)&dxgi_dev))) {
        IDXGIDevice_SetGPUThreadPriority(dxgi_dev, -7);
        IDXGIDevice_Release(dxgi_dev);
    }

    if (FAILED(IDXGIOutput_QueryInterface(c->output, &IID_IDXGIOutput1, (void **)&c->output1))) {
        fprintf(stderr, "specula: IDXGIOutput1 QI failed\n");
        goto fail;
    }

    hr = IDXGIOutput1_DuplicateOutput(c->output1, (IUnknown *)c->dev, &c->dupl);
    if (FAILED(hr)) {
        fprintf(stderr, "specula: DuplicateOutput failed: 0x%08lx (requires active desktop session)\n", (unsigned long)hr);
        goto fail;
    }

    // Allocate DXGI_RING_N shared VRAM textures for zero-copy Vulkan import (prefer NT handle, fallback KMT)
    D3D11_TEXTURE2D_DESC td;
    memset(&td, 0, sizeof(td));
    td.Width = c->width;
    td.Height = c->height;
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_SHADER_RESOURCE;

    int try_nt = 1;
    for (int i = 0; i < DXGI_RING_N; i++) {
        td.MiscFlags = try_nt ? D3D11_RESOURCE_MISC_SHARED_NTHANDLE : D3D11_RESOURCE_MISC_SHARED;
        hr = ID3D11Device_CreateTexture2D(c->dev, &td, NULL, &c->shared_tex[i]);
        if (FAILED(hr) && try_nt && i == 0) {
            try_nt = 0;
            td.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
            hr = ID3D11Device_CreateTexture2D(c->dev, &td, NULL, &c->shared_tex[i]);
        }
        if (FAILED(hr)) {
            fprintf(stderr, "specula: CreateTexture2D(shared[%d]) failed: 0x%08lx\n", i, (unsigned long)hr);
            goto fail;
        }

        if (try_nt) {
            IDXGIResource1 *r1 = NULL;
            if (FAILED(ID3D11Texture2D_QueryInterface(c->shared_tex[i], &IID_IDXGIResource1, (void **)&r1))) {
                goto fail;
            }
            HANDLE h = NULL;
            hr = IDXGIResource1_CreateSharedHandle(r1, NULL, DXGI_SHARED_RESOURCE_READ, NULL, &h);
            IDXGIResource1_Release(r1);
            if (FAILED(hr) || !h) {
                fprintf(stderr, "specula: CreateSharedHandle[%d] failed: 0x%08lx\n", i, (unsigned long)hr);
                goto fail;
            }
            out_info->shared_handles[i] = (void *)h;
        } else {
            IDXGIResource *r0 = NULL;
            if (FAILED(ID3D11Texture2D_QueryInterface(c->shared_tex[i], &IID_IDXGIResource, (void **)&r0))) {
                goto fail;
            }
            HANDLE h = NULL;
            hr = IDXGIResource_GetSharedHandle(r0, &h);
            IDXGIResource_Release(r0);
            if (FAILED(hr) || !h) {
                fprintf(stderr, "specula: GetSharedHandle[%d] failed: 0x%08lx\n", i, (unsigned long)hr);
                goto fail;
            }
            out_info->shared_handles[i] = (void *)h;
        }

        D3D11_QUERY_DESC qd = { D3D11_QUERY_EVENT, 0 };
        if (FAILED(ID3D11Device_CreateQuery(c->dev, &qd, &c->copy_ev[i]))) {
            goto fail;
        }
    }

    out_info->width = c->width;
    out_info->height = c->height;
    out_info->refresh_hz = c->refresh_hz;
    out_info->is_nt_handle = try_nt;
    return c;

fail:
    for (int i = 0; i < DXGI_RING_N; i++) {
        if (out_info->shared_handles[i] && out_info->is_nt_handle) CloseHandle((HANDLE)out_info->shared_handles[i]);
        if (c->copy_ev[i]) ID3D11Query_Release(c->copy_ev[i]);
        if (c->shared_tex[i]) ID3D11Texture2D_Release(c->shared_tex[i]);
    }
    if (c->dupl) IDXGIOutputDuplication_Release(c->dupl);
    if (c->output1) IDXGIOutput1_Release(c->output1);
    if (c->output) IDXGIOutput_Release(c->output);
    if (c->ctx) ID3D11DeviceContext_Release(c->ctx);
    if (c->dev) ID3D11Device_Release(c->dev);
    if (c->adapter) IDXGIAdapter1_Release(c->adapter);
    if (c->factory) IDXGIFactory1_Release(c->factory);
    if (c->co_inited) CoUninitialize();
    free(c);
    return NULL;
}

// Acquire next DXGI frame and copy it GPU-to-GPU into shared_tex[slot].
// Returns: 1=captured new frame, 0=timeout/cursor-only (no pixel change), -1=fatal error.
int dxgi_cap_acquire_into(dxgi_cap *c, int slot, int allow_initial, uint32_t timeout_ms) {
    DXGI_OUTDUPL_FRAME_INFO fi;
    memset(&fi, 0, sizeof(fi));
    IDXGIResource *res = NULL;

    HRESULT hr = IDXGIOutputDuplication_AcquireNextFrame(c->dupl, timeout_ms, &fi, &res);
    if (hr == DXGI_ERROR_WAIT_TIMEOUT) return 0;
    if (hr == DXGI_ERROR_ACCESS_LOST) {
        // Auto-recover across fullscreen transitions, Alt-Tab, UAC
        IDXGIOutputDuplication_Release(c->dupl);
        c->dupl = NULL;
        for (int tries = 0; tries < 40 && !c->dupl; tries++) {
            Sleep(25);
            if (SUCCEEDED(IDXGIOutput1_DuplicateOutput(c->output1, (IUnknown *)c->dev, &c->dupl))) break;
        }
        return c->dupl ? 0 : -1;
    }
    if (FAILED(hr)) return -1;

    // Skip pure cursor-only wakeups when no framebuffer pixels changed (0% GPU/NVENC on idle!)
    if (fi.LastPresentTime.QuadPart == 0 && !allow_initial) {
        if (res) IDXGIResource_Release(res);
        IDXGIOutputDuplication_ReleaseFrame(c->dupl);
        return 0;
    }

    int ok = 0;
    ID3D11Texture2D *frame_tex = NULL;
    if (res && SUCCEEDED(IDXGIResource_QueryInterface(res, &IID_ID3D11Texture2D, (void **)&frame_tex))) {
        D3D11_TEXTURE2D_DESC fd;
        ID3D11Texture2D_GetDesc(frame_tex, &fd);
        if (fd.Width == c->width && fd.Height == c->height) {
            ID3D11DeviceContext_CopyResource(c->ctx, (ID3D11Resource *)c->shared_tex[slot], (ID3D11Resource *)frame_tex);
            ID3D11DeviceContext_End(c->ctx, (ID3D11Asynchronous *)c->copy_ev[slot]);
            ID3D11DeviceContext_Flush(c->ctx);
            ok = 1;
        }
        ID3D11Texture2D_Release(frame_tex);
    }
    if (res) IDXGIResource_Release(res);

    // Release DXGI Desktop Duplication surface immediately so DWM/games are never held back!
    IDXGIOutputDuplication_ReleaseFrame(c->dupl);

    if (!ok) return 0;

    // Wait (~30-60us) for the VRAM-to-VRAM CopyResource DMA to complete before Vulkan compute reads it
    BOOL done = FALSE;
    while (ID3D11DeviceContext_GetData(c->ctx, (ID3D11Asynchronous *)c->copy_ev[slot], &done, sizeof(done), 0) == S_FALSE) {
        SwitchToThread();
    }
    return 1;
}

void dxgi_cap_close(dxgi_cap *c) {
    if (!c) return;
    for (int i = 0; i < DXGI_RING_N; i++) {
        if (c->copy_ev[i]) ID3D11Query_Release(c->copy_ev[i]);
        if (c->shared_tex[i]) ID3D11Texture2D_Release(c->shared_tex[i]);
    }
    if (c->dupl) IDXGIOutputDuplication_Release(c->dupl);
    if (c->output1) IDXGIOutput1_Release(c->output1);
    if (c->output) IDXGIOutput_Release(c->output);
    if (c->ctx) ID3D11DeviceContext_Release(c->ctx);
    if (c->dev) ID3D11Device_Release(c->dev);
    if (c->adapter) IDXGIAdapter1_Release(c->adapter);
    if (c->factory) IDXGIFactory1_Release(c->factory);
    if (c->co_inited) CoUninitialize();
    free(c);
}
