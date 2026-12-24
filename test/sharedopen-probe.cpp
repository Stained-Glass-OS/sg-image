// sharedopen-probe: a shared texture keeps its contents when another device opens it by its handle
// (dxvk/patches/0020). A Direct3D 9Ex or 11 device makes a texture, fills its two halves with
// different colours, waits until the GPU is done, and reads it back; another device (Direct3D 9Ex,
// 10 or 11) opens it and must read the same bytes. Then the opener fills a small corner: the rest
// stays, for the maker too. And a newly made texture starts out zero.
// Prints "CREATOR>OPENER TYPE=1|0|n/a (...)" per combination, NEW:TYPE=1|0 for new textures.
#define INITGUID
#include <windows.h>
#include <d3d11_1.h>
#include <d3d10_1.h>
#include <d3d9.h>
#include <dxgi1_2.h>
#include <stdio.h>
#include <string.h>
#include <vector>
#define W 128
typedef std::vector<BYTE> Bytes;

static IDirect3DDevice9Ex *n9[2];
static ID3D11Device *d11[2]; static ID3D11DeviceContext *c11[2];
static ID3D10Device1 *d10;

struct Fmt { const char *name; D3DFORMAT f9; DXGI_FORMAT f11; int bpp; };
static const Fmt fmts[] = {
    { "a8r8g8b8", D3DFMT_A8R8G8B8, DXGI_FORMAT_B8G8R8A8_UNORM, 4 }, { "x8r8g8b8", D3DFMT_X8R8G8B8, DXGI_FORMAT_B8G8R8X8_UNORM, 4 },
    { "a8b8g8r8", D3DFMT_A8B8G8R8, DXGI_FORMAT_R8G8B8A8_UNORM, 4 }, { "a2b10g10r10", D3DFMT_A2B10G10R10, DXGI_FORMAT_R10G10B10A2_UNORM, 4 },
    { "a16b16g16r16f", D3DFMT_A16B16G16R16F, DXGI_FORMAT_R16G16B16A16_FLOAT, 8 }, { "r5g6b5", D3DFMT_R5G6B5, DXGI_FORMAT_B5G6R5_UNORM, 2 },
};
enum Kind { RTTEX, PLAINTEX, MIPTEX, RTSURF, OFFSCREEN, KINDS };
static const char *kinds[] = { "texture", "plain-texture", "mipmapped", "rendertarget", "offscreen" };

static void idle9(IDirect3DDevice9Ex *d) { IDirect3DQuery9 *q; d->CreateQuery(D3DQUERYTYPE_EVENT, &q); q->Issue(D3DISSUE_END); while (q->GetData(NULL, 0, D3DGETDATA_FLUSH) == S_FALSE) Sleep(0); q->Release(); }

/* one level of a Direct3D 9 texture or surface; the mipmapped kind uses level 1 */
static IDirect3DSurface9 *make9(int dev, Kind k, const Fmt &f, HANDLE *h)
{
    IDirect3DSurface9 *s = NULL; IDirect3DTexture9 *t = NULL; IDirect3DDevice9Ex *d = n9[dev]; UINT levels = k == MIPTEX ? 3 : 1;
    if (k == RTSURF) d->CreateRenderTarget(W, W, f.f9, D3DMULTISAMPLE_NONE, 0, FALSE, &s, h);
    else if (k == OFFSCREEN) d->CreateOffscreenPlainSurface(W, W, f.f9, D3DPOOL_DEFAULT, &s, h);
    else if (SUCCEEDED(d->CreateTexture(W, W, levels, k == PLAINTEX ? 0 : D3DUSAGE_RENDERTARGET, f.f9, D3DPOOL_DEFAULT, &t, h)))
    { t->GetSurfaceLevel(levels > 1, &s); t->Release(); }
    return s;
}

static Bytes read9(int dev, IDirect3DSurface9 *s, int bpp)
{
    IDirect3DDevice9Ex *d = n9[dev]; D3DSURFACE_DESC sd; IDirect3DSurface9 *sys = NULL, *rt = NULL; D3DLOCKED_RECT lr; Bytes b;
    s->GetDesc(&sd);
    if (FAILED(d->CreateOffscreenPlainSurface(sd.Width, sd.Height, sd.Format, D3DPOOL_SYSTEMMEM, &sys, NULL))) return b;
    if (!(sd.Usage & D3DUSAGE_RENDERTARGET))
    {
        if (FAILED(d->CreateRenderTarget(sd.Width, sd.Height, sd.Format, D3DMULTISAMPLE_NONE, 0, FALSE, &rt, NULL)) || FAILED(d->StretchRect(s, NULL, rt, NULL, D3DTEXF_NONE))) { sys->Release(); if (rt) rt->Release(); return b; }
        s = rt;
    }
    if (SUCCEEDED(d->GetRenderTargetData(s, sys)) && SUCCEEDED(sys->LockRect(&lr, NULL, D3DLOCK_READONLY)))
    {
        for (UINT y = 0; y < sd.Height; y++) b.insert(b.end(), (BYTE *)lr.pBits + y * lr.Pitch, (BYTE *)lr.pBits + y * lr.Pitch + sd.Width * bpp);
        sys->UnlockRect();
    }
    sys->Release(); if (rt) rt->Release();
    return b;
}

static bool fill9(int dev, IDirect3DSurface9 *s, const RECT *r, DWORD c)
{
    IDirect3DDevice9Ex *d = n9[dev]; D3DSURFACE_DESC sd; IDirect3DSurface9 *sys, *tmp; bool ok;
    if (SUCCEEDED(d->ColorFill(s, r, c))) return true;
    s->GetDesc(&sd);
    if (FAILED(d->CreateRenderTarget(r->right - r->left, r->bottom - r->top, sd.Format, D3DMULTISAMPLE_NONE, 0, FALSE, &tmp, NULL))) return false;
    d->CreateOffscreenPlainSurface(r->right - r->left, r->bottom - r->top, sd.Format, D3DPOOL_SYSTEMMEM, &sys, NULL);
    d->ColorFill(tmp, NULL, c);
    POINT p = { r->left, r->top };
    ok = SUCCEEDED(d->GetRenderTargetData(tmp, sys)) && SUCCEEDED(d->UpdateSurface(sys, NULL, s, &p));
    sys->Release(); tmp->Release();
    return ok;
}

static ID3D11Texture2D *make11(int dev, Kind k, const Fmt &f, HANDLE *h)
{
    D3D11_TEXTURE2D_DESC d = { W, W, k == MIPTEX ? 3u : 1u, 1, f.f11, { 1, 0 }, D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | (k == PLAINTEX ? 0u : D3D11_BIND_RENDER_TARGET), 0, D3D11_RESOURCE_MISC_SHARED };
    ID3D11Texture2D *t; IDXGIResource *x;
    if (FAILED(d11[dev]->CreateTexture2D(&d, NULL, &t))) return NULL;
    t->QueryInterface(IID_IDXGIResource, (void **)&x); x->GetSharedHandle(h); x->Release();
    return t;
}

static Bytes read11(int dev, ID3D11Texture2D *t, int level, int bpp)
{
    D3D11_TEXTURE2D_DESC d; D3D11_MAPPED_SUBRESOURCE m; ID3D11Texture2D *st; Bytes b;
    t->GetDesc(&d); d.Width >>= level; d.Height >>= level; d.MipLevels = 1; d.BindFlags = d.MiscFlags = 0; d.Usage = D3D11_USAGE_STAGING; d.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(d11[dev]->CreateTexture2D(&d, NULL, &st))) return b;
    c11[dev]->CopySubresourceRegion(st, 0, 0, 0, 0, t, level, NULL);
    if (SUCCEEDED(c11[dev]->Map(st, 0, D3D11_MAP_READ, 0, &m)))
    {
        for (UINT y = 0; y < d.Height; y++) b.insert(b.end(), (BYTE *)m.pData + y * m.RowPitch, (BYTE *)m.pData + y * m.RowPitch + d.Width * bpp);
        c11[dev]->Unmap(st, 0);
    }
    st->Release();
    return b;
}

static void fill11(int dev, ID3D11Texture2D *t, int level, const RECT *r, BYTE v, int bpp)
{
    static BYTE px[W * W * 8]; D3D11_BOX box = { (UINT)r->left, (UINT)r->top, 0, (UINT)r->right, (UINT)r->bottom, 1 };
    memset(px, v, sizeof(px));
    c11[dev]->UpdateSubresource(t, level, &box, px, W * bpp, 0);
}

static Bytes read10(ID3D10Texture2D *t, int level, int bpp)
{
    D3D10_TEXTURE2D_DESC d; D3D10_MAPPED_TEXTURE2D m; ID3D10Texture2D *st; Bytes b;
    t->GetDesc(&d); d.Width >>= level; d.Height >>= level; d.MipLevels = 1; d.BindFlags = d.MiscFlags = 0; d.Usage = D3D10_USAGE_STAGING; d.CPUAccessFlags = D3D10_CPU_ACCESS_READ;
    if (FAILED(d10->CreateTexture2D(&d, NULL, &st))) return b;
    d10->CopySubresourceRegion(st, 0, 0, 0, 0, t, level, NULL);
    if (SUCCEEDED(st->Map(0, D3D10_MAP_READ, 0, &m)))
    {
        for (UINT y = 0; y < d.Height; y++) b.insert(b.end(), (BYTE *)m.pData + y * m.RowPitch, (BYTE *)m.pData + y * m.RowPitch + d.Width * bpp);
        st->Unmap(0);
    }
    st->Release();
    return b;
}

/* both halves hold something, and not the same */
static bool filled(const Bytes &b) { size_t h = b.size() / 2; if (!h) return false; int o = 0; for (int i = 0; i < 8; i++) o |= b[i]; return o && memcmp(&b[0], &b[h], 8); }
static int bad(const Bytes &a, const Bytes &b, size_t from) { int n = a.size() != b.size() ? 1 << 20 : 0; for (size_t i = from; i < a.size() && i < b.size(); i++) n += a[i] != b[i]; return n; }

static void one(int maker, int opener, Kind k, const Fmt &f)
{
    HANDLE h = NULL; IDirect3DSurface9 *m9 = NULL, *o9 = NULL; ID3D11Texture2D *m11 = NULL, *o11 = NULL; ID3D10Texture2D *o10 = NULL; Bytes before, seen, after, corner;
    int lv = k == MIPTEX, w = W >> lv; RECT top = { 0, 0, w, w / 2 }, bottom = { 0, w / 2, w, w }, small = { 0, 0, 8, 8 }; char name[80];
    sprintf(name, "d3d%d>d3d%d %s %s", maker, opener, kinds[k], f.name);
    if (maker == 9 ? !(m9 = make9(0, k, f, &h)) : !(m11 = make11(0, k, f, &h))) { printf("%s=n/a (not made)\n", name); return; }
    if (maker == 9) { fill9(0, m9, &top, 0xffc86432); fill9(0, m9, &bottom, 0xff3264c8); idle9(n9[0]); before = read9(0, m9, f.bpp); }
    else { fill11(0, m11, lv, &top, 0x35, f.bpp); fill11(0, m11, lv, &bottom, 0x3a, f.bpp); c11[0]->Flush(); before = read11(0, m11, lv, f.bpp); }
    if (!h || !filled(before)) { printf("%s=n/a (the maker itself reads nothing)\n", name); goto done; }
    if (opener == 9) o9 = make9(1, k, f, &h);
    else if (opener == 11) d11[1]->OpenSharedResource(h, IID_ID3D11Texture2D, (void **)&o11);
    else d10->OpenSharedResource(h, IID_ID3D10Texture2D, (void **)&o10);
    if (!o9 && !o11 && !o10) { printf("%s=n/a (not opened)\n", name); goto done; }
    seen = o9 ? read9(1, o9, f.bpp) : o11 ? read11(1, o11, lv, f.bpp) : read10(o10, lv, f.bpp);
    if (seen.empty()) { printf("%s=n/a (the opener cannot read it)\n", name); goto done; }
    after = m9 ? read9(0, m9, f.bpp) : read11(0, m11, lv, f.bpp);
    if (o9) { fill9(1, o9, &small, 0xff0a141e); idle9(n9[1]); }
    else if (o11) { fill11(1, o11, lv, &small, 0x11, f.bpp); c11[1]->Flush(); }
    corner = m9 ? read9(0, m9, f.bpp) : read11(0, m11, lv, f.bpp);
    {
        int a = bad(before, seen, 0), b = bad(before, after, 0), c = o10 ? 0 : bad(before, corner, 8 * w * f.bpp), wrote = o10 || memcmp(&corner[0], &before[0], 8);
        printf("%s=%d (opener %d, maker %d, after a corner %d bytes wrong%s)\n", name, !a && !b && !c && wrote, a, b, c, wrote ? "" : ", corner not seen");
    }
done:
    if (o9) o9->Release(); if (o11) o11->Release(); if (o10) o10->Release(); if (m9) m9->Release(); if (m11) m11->Release();
}

/* memory that was just in use comes back in a new texture: it must read zero */
static void fresh(bool shared, bool nine, Kind k)
{
    int dirty = 0, unread = 0; RECT all = { 0, 0, W, W };
    for (int i = 0; i < 24; i++)
    {
        IDirect3DSurface9 *s[8] = { 0 }; ID3D11Texture2D *t[8] = { 0 }; HANDLE h[8] = { 0 };
        for (int pass = 0; pass < 2; pass++)
        {
            for (int j = 0; j < 8; j++)
            {
                h[j] = NULL;
                if (nine) s[j] = make9(0, k, fmts[0], shared ? &h[j] : NULL);
                else { D3D11_TEXTURE2D_DESC d = { W, W, 1, 1, DXGI_FORMAT_B8G8R8A8_UNORM, { 1, 0 }, D3D11_USAGE_DEFAULT, D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET, 0, shared ? (UINT)D3D11_RESOURCE_MISC_SHARED : 0u }; d11[0]->CreateTexture2D(&d, NULL, &t[j]); }
                if (pass) { Bytes b = nine ? (s[j] ? read9(0, s[j], 4) : Bytes()) : read11(0, t[j], 0, 4); int o = 0; for (BYTE x : b) o |= x; if (b.empty()) unread++; else if (o) dirty++; }
                else if (nine) { if (s[j]) fill9(0, s[j], &all, 0xffffffff); } else fill11(0, t[j], 0, &all, 0xff, 4);
            }
            if (nine) idle9(n9[0]); else { read11(0, t[0], 0, 4); }
            for (int j = 0; j < 8; j++) { if (s[j]) s[j]->Release(); if (t[j]) t[j]->Release(); s[j] = NULL; t[j] = NULL; }
            if (nine) idle9(n9[0]); else c11[0]->Flush();
        }
    }
    printf("new d3d%d %s %s=%d (%d of 192 not zero, %d not read)\n", nine ? 9 : 11, shared ? "shared" : "ordinary", kinds[k], !dirty && !unread, dirty, unread);
}

int main()
{
    setvbuf(stdout, NULL, _IONBF, 0);
    IDirect3D9Ex *d3d; D3DPRESENT_PARAMETERS pp = { 0 };
    pp.Windowed = TRUE; pp.SwapEffect = D3DSWAPEFFECT_DISCARD; pp.BackBufferWidth = pp.BackBufferHeight = 64; pp.BackBufferFormat = D3DFMT_X8R8G8B8; pp.hDeviceWindow = GetDesktopWindow();
    if (FAILED(Direct3DCreate9Ex(D3D_SDK_VERSION, &d3d))) return printf("FAIL device\n"), 1;
    for (int i = 0; i < 2; i++)
        if (FAILED(d3d->CreateDeviceEx(0, D3DDEVTYPE_HAL, pp.hDeviceWindow, D3DCREATE_HARDWARE_VERTEXPROCESSING, &pp, NULL, &n9[i]))
            || FAILED(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, D3D11_CREATE_DEVICE_BGRA_SUPPORT, NULL, 0, D3D11_SDK_VERSION, &d11[i], NULL, &c11[i]))) return printf("FAIL device\n"), 1;
    typedef HRESULT (WINAPI *create_t)(IDXGIAdapter *, D3D10_DRIVER_TYPE, HMODULE, UINT, D3D10_FEATURE_LEVEL1, UINT, ID3D10Device1 **);
    create_t create = (create_t)(void *)GetProcAddress(LoadLibraryA("d3d10_1.dll"), "D3D10CreateDevice1");
    if (create) create(NULL, D3D10_DRIVER_TYPE_HARDWARE, NULL, D3D10_CREATE_DEVICE_BGRA_SUPPORT, D3D10_FEATURE_LEVEL_10_0, D3D10_1_SDK_VERSION, &d10);

    for (int maker = 9; maker <= 11; maker += 2)
        for (int opener = 9; opener <= 11; opener++)
            for (int k = 0; k < KINDS; k++)
                for (const Fmt &f : fmts)
                {
                    if (maker == 11 && k >= RTSURF) continue;
                    if (opener == 10 && !d10) { printf("d3d%d>d3d10 %s %s=n/a (no Direct3D 10)\n", maker, kinds[k], f.name); continue; }
                    one(maker, opener, (Kind)k, f);
                }
    fresh(true, true, RTTEX); fresh(true, true, OFFSCREEN); fresh(false, true, RTTEX); fresh(true, false, RTTEX); fresh(false, false, RTTEX);
    printf("done=1\n");
    TerminateProcess(GetCurrentProcess(), 0);
}
