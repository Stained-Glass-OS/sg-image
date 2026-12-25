// programmemory-probe: a Direct3D 9Ex system memory texture or surface made on memory of the program
// (its address where a shared handle would go) is that memory, as on Windows (dxvk/patches/0021):
// WPF reads D3DImage surfaces into its bitmaps this way, without ever locking the texture.
// Prints "NAME=1|0 (...)" per check.
#include <windows.h>
#include <d3d9.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define H 33
static IDirect3DDevice9Ex *d; static IDirect3DSurface9 *big[2];

struct Fmt { const char *name; D3DFORMAT f; int bpp, w; };
static const Fmt fmts[] = { { "a8r8g8b8", D3DFMT_A8R8G8B8, 4, 65 }, { "x8r8g8b8", D3DFMT_X8R8G8B8, 4, 300 }, { "a16b16g16r16f", D3DFMT_A16B16G16R16F, 8, 65 }, { "r5g6b5", D3DFMT_R5G6B5, 2, 64 } };

/* slow work the next command queues behind */
static void busy() { for (int k = 0; k < 24; k++) d->StretchRect(big[k & 1], NULL, big[!(k & 1)], NULL, D3DTEXF_NONE); }

static IDirect3DSurface9 *on_memory(bool texture, const Fmt &f, void *mem, IDirect3DTexture9 **t, HRESULT *hr)
{
    IDirect3DSurface9 *s = NULL; *t = NULL;
    if (texture) { *hr = d->CreateTexture(f.w, H, 1, 0, f.f, D3DPOOL_SYSTEMMEM, t, (HANDLE *)&mem); if (*t) (*t)->GetSurfaceLevel(0, &s); }
    else *hr = d->CreateOffscreenPlainSurface(f.w, H, f.f, D3DPOOL_SYSTEMMEM, &s, (HANDLE *)&mem);
    return s;
}

/* the pixels of a default pool surface, read the ordinary way */
static bool pixels(IDirect3DSurface9 *src, const Fmt &f, BYTE *out)
{
    IDirect3DSurface9 *s; D3DLOCKED_RECT lr; bool ok = false;
    if (FAILED(d->CreateOffscreenPlainSurface(f.w, H, f.f, D3DPOOL_SYSTEMMEM, &s, NULL))) return false;
    if (SUCCEEDED(d->GetRenderTargetData(src, s)) && SUCCEEDED(s->LockRect(&lr, NULL, D3DLOCK_READONLY)))
    { for (int y = 0; y < H; y++) memcpy(out + y * f.w * f.bpp, (BYTE *)lr.pBits + y * lr.Pitch, f.w * f.bpp); s->UnlockRect(); ok = true; }
    s->Release();
    return ok;
}

static void check(bool texture, const Fmt &f)
{
    const char *kind = texture ? "texture" : "surface"; int size = f.w * f.bpp * H, bad; HRESULT hr; IDirect3DTexture9 *t; D3DLOCKED_RECT lr;
    BYTE *raw = (BYTE *)malloc(size + 64), *m = raw + 20, *want = (BYTE *)malloc(size), *got = (BYTE *)malloc(size);
    memset(raw, 0xee, size + 64); for (int i = 0; i < size; i++) m[i] = (BYTE)(i * 7 + 1);
    IDirect3DSurface9 *s = on_memory(texture, f, m, &t, &hr), *rt;
    if (!s) { printf("%s %s made=0 (%08lx)\n", kind, f.name, hr); return; }
    hr = s->LockRect(&lr, NULL, 0); printf("%s %s lock=%d (%08lx, pitch %d of %d)\n", kind, f.name, hr == S_OK && lr.pBits == m && lr.Pitch == f.w * f.bpp && m[0] == 1, hr, lr.Pitch, f.w * f.bpp); s->UnlockRect();

    d->CreateRenderTarget(f.w, H, f.f, D3DMULTISAMPLE_NONE, 0, FALSE, &rt, NULL);
    bad = 0;
    for (int i = 0; i < 8; i++)
    {
        RECT top = { 0, 0, f.w, H / 2 };
        memset(m, 0x60 + i, size);      /* the program used its memory in between */
        busy(); d->ColorFill(rt, NULL, 0xff102030 + i * 0x181818); d->ColorFill(rt, &top, 0xffe0c0a0 - i * 0x101010);
        hr = d->GetRenderTargetData(rt, s); memcpy(got, m, size);          /* at once: no lock, no query */
        if (FAILED(hr) || !pixels(rt, f, want) || memcmp(got, want, size)) bad++;
    }
    printf("%s %s readback=%d (%d of 8 frames not in the program's memory)\n", kind, f.name, !bad, bad);

    /* the program writes its memory and uploads it, twice, without a lock */
    bad = 0;
    for (int i = 0; i < 2; i++)
    {
        IDirect3DTexture9 *dt = NULL; IDirect3DSurface9 *ds;
        for (int j = 0; j < size; j++) m[j] = (BYTE)(j * 3 + i * 40 + 1);
        if (f.f == D3DFMT_A16B16G16R16F) for (int j = 0; j < size / 2; j++) ((WORD *)m)[j] = 0x3000 + (j + i) % 0x800;
        memcpy(want, m, size);
        if (texture && !i) { d->CreateTexture(f.w, H, 1, D3DUSAGE_RENDERTARGET, f.f, D3DPOOL_DEFAULT, &dt, NULL); dt->GetSurfaceLevel(0, &ds); t->AddDirtyRect(NULL); hr = d->UpdateTexture(t, dt); }
        else { ds = rt; rt->AddRef(); hr = d->UpdateSurface(s, NULL, rt, NULL); }
        memset(m, 0x55, size);      /* the upload has taken it */
        if (FAILED(hr) || !pixels(ds, f, got)) bad++;
        else if (f.f == D3DFMT_X8R8G8B8) { for (int j = 0; j < size; j++) if ((j & 3) != 3 && got[j] != want[j]) { bad++; break; } }
        else if (memcmp(got, want, size)) bad++;
        ds->Release(); if (dt) dt->Release();
    }
    printf("%s %s upload=%d (%d of 2 wrong)\n", kind, f.name, !bad, bad);
    bad = 0; for (int i = 0; i < 20; i++) bad += raw[i] != 0xee; for (int i = size + 20; i < size + 64; i++) bad += raw[i] != 0xee;
    printf("%s %s bounds=%d (%d bytes outside written)\n", kind, f.name, !bad, bad);
    memset(raw, 0, size + 64); free(raw);       /* gone before the texture, which must not touch it */
    s->Release(); if (t) t->Release(); rt->Release(); free(want); free(got);
}

int main()
{
    setvbuf(stdout, NULL, _IONBF, 0);
    IDirect3D9Ex *d3d; D3DPRESENT_PARAMETERS pp = { 0 }; HRESULT hr;
    HWND w = CreateWindowA("static", "x", WS_POPUP | WS_VISIBLE, 40, 30, 64, 64, 0, 0, 0, 0);
    pp.Windowed = TRUE; pp.SwapEffect = D3DSWAPEFFECT_DISCARD; pp.BackBufferCount = 1; pp.BackBufferWidth = pp.BackBufferHeight = 64; pp.BackBufferFormat = D3DFMT_X8R8G8B8; pp.hDeviceWindow = w;
    if (FAILED(Direct3DCreate9Ex(D3D_SDK_VERSION, &d3d)) || FAILED(d3d->CreateDeviceEx(0, D3DDEVTYPE_HAL, w, D3DCREATE_HARDWARE_VERTEXPROCESSING, &pp, NULL, &d))) return printf("FAIL device\n"), 1;
    for (int i = 0; i < 2; i++) d->CreateRenderTarget(4096, 4096, D3DFMT_A8R8G8B8, D3DMULTISAMPLE_NONE, 0, FALSE, &big[i], NULL);
    for (const Fmt &f : fmts) { check(true, f); check(false, f); }

    /* GetFrontBufferData gives the window's picture at the window's place in a surface as large as the screen, or
     * larger: there it is the window's, twice, the program having used its memory in between; around it and
     * past the end the program's memory stays as it was. */
    for (int extra = 0; extra < 2; extra++)
    {
        int sw = GetSystemMetrics(SM_CXSCREEN) + extra * 61, sh = GetSystemMetrics(SM_CYSCREEN) + extra * 40, inside = 0, outside = 0, past = 0; size_t n = (size_t)sw * sh;
        DWORD *m = (DWORD *)malloc((n + 4096) * 4); void *p = m; IDirect3DSurface9 *a = NULL; hr = S_OK;
        for (size_t i = 0; i < n + 4096; i++) m[i] = 0xa5a5a5a5;
        d->CreateOffscreenPlainSurface(sw, sh, D3DFMT_A8R8G8B8, D3DPOOL_SYSTEMMEM, &a, (HANDLE *)&p);
        for (int round = 0; a && round < 2; round++)
        {
            DWORD c = round ? 0x3070b0 : 0xb07030;
            for (size_t i = 0; i < n; i++) m[i] = 0x01000193u * (DWORD)(i + round * 77);
            d->Clear(0, NULL, D3DCLEAR_TARGET, 0xff000000 | c, 1, 0); d->Present(NULL, NULL, NULL, NULL);
            HRESULT h = d->GetFrontBufferData(0, a); if (FAILED(h)) hr = h;
            for (int y = 0; y < sh; y++) for (int x = 0; x < sw; x++)
            {
                size_t i = (size_t)y * sw + x;
                if (x >= 40 && x < 104 && y >= 30 && y < 94) inside += (m[i] & 0xffffff) != c; else outside += m[i] != 0x01000193u * (DWORD)(i + round * 77);
            }
        }
        for (size_t i = n; i < n + 4096; i++) past += m[i] != 0xa5a5a5a5;
        const char *size = extra ? "larger than the screen" : "of the screen's size";
        printf("%s: front buffer=%d (%08lx, %d of 8192 pixels wrong)\n", size, a && SUCCEEDED(hr) && !inside, hr, inside);
        printf("%s: around it=%d (%d of the program's pixels changed)\n", size, a && !outside, outside);
        printf("%s: past the end=%d (%d pixels)\n", size, a && !past, past);
        if (a) a->Release();
        free(m);
    }
    {   /* without an address: an ordinary texture, zero */
        IDirect3DSurface9 *s = NULL; void *none = NULL; D3DLOCKED_RECT lr = { 0 }; int o = 0; hr = d->CreateOffscreenPlainSurface(64, 64, D3DFMT_A8R8G8B8, D3DPOOL_SYSTEMMEM, &s, (HANDLE *)&none);
        if (s && SUCCEEDED(s->LockRect(&lr, NULL, 0))) for (int i = 0; i < 64 * 64 * 4; i++) o |= ((BYTE *)lr.pBits)[i];
        printf("no address=%d (%08lx)\n", s && lr.pBits && !o, hr);
    }
    printf("done=1\n");
    TerminateProcess(GetCurrentProcess(), 0);
}
