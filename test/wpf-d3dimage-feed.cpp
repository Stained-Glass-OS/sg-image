// wpf-d3dimage-feed: the native half of test/wpf-d3dimage-test.sh, see wpf-d3dimage-probe.cs
// the native half of a WPF program that shows Direct3D 11 output in a D3DImage, as SharpDX/WPF samples do:
// a D3D11 shared texture, drawn once, then opened by a D3D9Ex device whose surface goes to SetBackBuffer
#define INITGUID
#include <windows.h>
#include <d3d11.h>
#include <d3d9.h>
static ID3D11Device *d; static ID3D11DeviceContext *c; static ID3D11Texture2D *t; static ID3D11RenderTargetView *rt; static IDirect3D9Ex *d3d; static IDirect3DDevice9Ex *d9; static IDirect3DTexture9 *t9; static IDirect3DSurface9 *s9;
extern "C" __declspec(dllexport) void Draw11(float r, float g, float b)
{
    float col[4] = { r, g, b, 1 }; c->ClearRenderTargetView(rt, col); c->Flush();
}
extern "C" __declspec(dllexport) void *Start(HWND w, int size)
{
    HANDLE h = NULL; IDXGIResource *x; D3DPRESENT_PARAMETERS pp = { 0 };
    if (FAILED(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT, NULL, 0, D3D11_SDK_VERSION, &d, NULL, &c))) return NULL;
    D3D11_TEXTURE2D_DESC td = { (UINT)size, (UINT)size, 1, 1, DXGI_FORMAT_B8G8R8A8_UNORM, { 1, 0 }, D3D11_USAGE_DEFAULT, D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0, D3D11_RESOURCE_MISC_SHARED };
    if (FAILED(d->CreateTexture2D(&td, NULL, &t)) || FAILED(d->CreateRenderTargetView(t, NULL, &rt))) return NULL;
    t->QueryInterface(IID_IDXGIResource, (void **)&x); x->GetSharedHandle(&h);
    Draw11(1, 0.5f, 0);          /* once, before Direct3D 9 opens it: orange */
    pp.Windowed = TRUE; pp.SwapEffect = D3DSWAPEFFECT_DISCARD; pp.hDeviceWindow = w; pp.BackBufferWidth = pp.BackBufferHeight = 1; pp.BackBufferFormat = D3DFMT_A8R8G8B8;
    if (FAILED(Direct3DCreate9Ex(D3D_SDK_VERSION, &d3d)) || FAILED(d3d->CreateDeviceEx(0, D3DDEVTYPE_HAL, w, D3DCREATE_HARDWARE_VERTEXPROCESSING | D3DCREATE_MULTITHREADED | D3DCREATE_FPU_PRESERVE, &pp, NULL, &d9))) return NULL;
    if (FAILED(d9->CreateTexture(size, size, 1, D3DUSAGE_RENDERTARGET, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &t9, &h))) return NULL;
    t9->GetSurfaceLevel(0, &s9);
    return s9;
}
extern "C" __declspec(dllexport) void *Start9(HWND w, int size)
{
    D3DPRESENT_PARAMETERS pp = { 0 }; pp.Windowed = TRUE; pp.SwapEffect = D3DSWAPEFFECT_DISCARD; pp.hDeviceWindow = w; pp.BackBufferWidth = pp.BackBufferHeight = 1; pp.BackBufferFormat = D3DFMT_A8R8G8B8;
    if (FAILED(Direct3DCreate9Ex(D3D_SDK_VERSION, &d3d)) || FAILED(d3d->CreateDeviceEx(0, D3DDEVTYPE_HAL, w, D3DCREATE_HARDWARE_VERTEXPROCESSING | D3DCREATE_MULTITHREADED | D3DCREATE_FPU_PRESERVE, &pp, NULL, &d9))) return NULL;
    if (FAILED(d9->CreateRenderTarget(size, size, D3DFMT_A8R8G8B8, D3DMULTISAMPLE_NONE, 0, TRUE, &s9, NULL))) return NULL;
    d9->ColorFill(s9, NULL, 0xffff8000); return s9;
}
extern "C" __declspec(dllexport) void Draw9(unsigned c) { d9->ColorFill(s9, NULL, c); }
extern "C" __declspec(dllexport) unsigned Pixel9()
{
    IDirect3DSurface9 *sys; D3DLOCKED_RECT lr; D3DSURFACE_DESC sd; unsigned p = 0; s9->GetDesc(&sd);
    d9->CreateOffscreenPlainSurface(sd.Width, sd.Height, sd.Format, D3DPOOL_SYSTEMMEM, &sys, NULL);
    if (SUCCEEDED(d9->GetRenderTargetData(s9, sys)) && SUCCEEDED(sys->LockRect(&lr, NULL, D3DLOCK_READONLY))) { p = ((unsigned *)lr.pBits)[5]; sys->UnlockRect(); }
    sys->Release(); return p;
}
