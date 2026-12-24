// sharedflush-probe: what a Direct3D device wrote to a texture shared without a keyed mutex is what
// another device reads after the writer's Flush (dxvk/patches/0017). Every round first queues slow
// work on a private texture, then writes the round's colour to the shared one, calls Flush and
// reads the shared texture through the other device at once. Prints "KEY=stale/rounds" per way of
// writing, and KEY=1/0 for the checks that a Flush does not wait when it must not.
//   sharedflush-probe.exe            all checks
//   sharedflush-probe.exe NAME       one way of writing
#define INITGUID
#include <windows.h>
#include <d3d11_4.h>
#include <d3d10_1.h>
#include <d3d9.h>
#include <dxgi1_2.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ROUNDS 24
#define SIZE 256
typedef ID3D11Texture2D Tex;

static const char shaders[] =
    "cbuffer c : register(b0) { float4 col; uint n; };\n"
    "RWTexture2D<unorm float4> u : register(u0);\n"
    "float4 vs(uint i : SV_VertexID) : SV_Position { return float4(i == 2 ? 3 : -1, i == 1 ? 3 : -1, 0, 1); }\n"
    "float4 slow(float4 p : SV_Position) : SV_Target { float x = p.x; [loop] for (uint i = 0; i < n; i++) x = sin(x) + p.y; return x; }\n"
    "float4 ps() : SV_Target { return col; }\n"
    "[numthreads(8, 8, 1)] void cs(uint3 id : SV_DispatchThreadID) { u[id.xy] = col; }\n";

struct Dev
{
    ID3D11Device *d; ID3D11Device1 *d1; ID3D11DeviceContext *c;
    ID3D11VertexShader *vs; ID3D11PixelShader *ps, *slow; ID3D11ComputeShader *cs;
    ID3D11Buffer *cb; Tex *priv, *staging; ID3D11RenderTargetView *rpriv;
};
static UINT slow_count = 20;
#define BIG 4096      /* a clear of it takes the GPU a while */
static UINT shared_size = SIZE;

static D3D11_TEXTURE2D_DESC desc(UINT bind, UINT misc)
{
    D3D11_TEXTURE2D_DESC d = { SIZE, SIZE, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, { 1, 0 }, D3D11_USAGE_DEFAULT, bind, 0, misc };
    return d;
}

static ID3DBlob *compile(const char *entry, const char *target)
{
    ID3DBlob *b = NULL, *e = NULL;
    if (FAILED(D3DCompile(shaders, sizeof(shaders) - 1, NULL, NULL, NULL, entry, target, 0, 0, &b, &e)))
        printf("FAIL compile %s: %s\n", entry, e ? (char *)e->GetBufferPointer() : "?");
    return b;
}

static bool open_device(Dev *v)
{
    if (FAILED(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0, D3D11_SDK_VERSION, &v->d, NULL, &v->c))) return false;
    v->d->QueryInterface(IID_ID3D11Device1, (void **)&v->d1);
    ID3DBlob *b;
    if (!(b = compile("vs", "vs_4_0"))) return false;
    v->d->CreateVertexShader(b->GetBufferPointer(), b->GetBufferSize(), NULL, &v->vs);
    if (!(b = compile("ps", "ps_4_0"))) return false;
    v->d->CreatePixelShader(b->GetBufferPointer(), b->GetBufferSize(), NULL, &v->ps);
    if (!(b = compile("slow", "ps_4_0"))) return false;
    v->d->CreatePixelShader(b->GetBufferPointer(), b->GetBufferSize(), NULL, &v->slow);
    if (!(b = compile("cs", "cs_5_0"))) return false;
    v->d->CreateComputeShader(b->GetBufferPointer(), b->GetBufferSize(), NULL, &v->cs);
    D3D11_BUFFER_DESC bd = { 32, D3D11_USAGE_DEFAULT, D3D11_BIND_CONSTANT_BUFFER, 0, 0, 0 };
    v->d->CreateBuffer(&bd, NULL, &v->cb);
    D3D11_TEXTURE2D_DESC td = desc(D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0);
    v->d->CreateTexture2D(&td, NULL, &v->priv);
    v->d->CreateRenderTargetView(v->priv, NULL, &v->rpriv);
    td.BindFlags = 0; td.Usage = D3D11_USAGE_STAGING; td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    v->d->CreateTexture2D(&td, NULL, &v->staging);
    return true;
}

static void constants(Dev *v, ID3D11DeviceContext *c, int value)
{
    struct { float col[4]; UINT n[4]; } k = { { value / 255.0f, 0, 0, 1 }, { slow_count } };
    c->UpdateSubresource(v->cb, 0, NULL, &k, 0, 0);
    c->PSSetConstantBuffers(0, 1, &v->cb);
    c->CSSetConstantBuffers(0, 1, &v->cb);
}

static void state(Dev *v, ID3D11DeviceContext *c)
{
    D3D11_VIEWPORT vp = { 0, 0, SIZE, SIZE, 0, 1 };
    c->VSSetShader(v->vs, NULL, 0);
    c->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    c->RSSetViewports(1, &vp);
    c->OMSetBlendState(NULL, NULL, ~0u);
}

/* slow work the write queues behind */
static void busy(Dev *v)
{
    state(v, v->c); constants(v, v->c, 0);
    v->c->PSSetShader(v->slow, NULL, 0);
    v->c->OMSetRenderTargets(1, &v->rpriv, NULL);
    v->c->Draw(3, 0);
}

static void draw(Dev *v, ID3D11DeviceContext *c, ID3D11RenderTargetView *rt, int value)
{
    state(v, c); constants(v, c, value);
    c->PSSetShader(v->ps, NULL, 0);
    c->OMSetRenderTargets(1, &rt, NULL);
    c->Draw(3, 0);
}

static int read_px(Dev *v, Tex *t)
{
    D3D11_MAPPED_SUBRESOURCE m; int r;
    D3D11_TEXTURE2D_DESC d; t->GetDesc(&d);
    D3D11_BOX box = { d.Width - 20, d.Height - 20, 0, d.Width - 19, d.Height - 19, 1 };
    v->c->CopySubresourceRegion(v->staging, 0, 0, 0, 0, t, 0, &box);
    if (FAILED(v->c->Map(v->staging, 0, D3D11_MAP_READ, 0, &m))) return -1;
    r = ((BYTE *)m.pData)[0];
    v->c->Unmap(v->staging, 0);
    return r;
}

static HANDLE share(Tex *t)
{
    IDXGIResource1 *r; HANDLE h = NULL;
    SECURITY_ATTRIBUTES sa = { sizeof(sa), NULL, TRUE };
    if (FAILED(t->QueryInterface(IID_IDXGIResource1, (void **)&r))) return NULL;
    r->CreateSharedHandle(&sa, DXGI_SHARED_RESOURCE_READ | DXGI_SHARED_RESOURCE_WRITE, NULL, &h);
    r->Release();
    return h;
}

static double ms() { LARGE_INTEGER c, f; QueryPerformanceCounter(&c); QueryPerformanceFrequency(&f); return c.QuadPart * 1000.0 / f.QuadPart; }

static Dev A, B;

static bool make_shared(Dev *w, Dev *r, UINT misc, Tex **tw, Tex **tr)
{
    D3D11_TEXTURE2D_DESC d = desc(D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS, misc);
    d.Width = d.Height = shared_size;
    if (FAILED(w->d->CreateTexture2D(&d, NULL, tw))) return false;
    if (misc & D3D11_RESOURCE_MISC_SHARED_NTHANDLE)
        return SUCCEEDED(r->d1->OpenSharedResource1(share(*tw), IID_ID3D11Texture2D, (void **)tr));
    IDXGIResource *x; HANDLE h = NULL;
    (*tw)->QueryInterface(IID_IDXGIResource, (void **)&x);
    x->GetSharedHandle(&h); x->Release();
    return SUCCEEDED(r->d->OpenSharedResource(h, IID_ID3D11Texture2D, (void **)tr));
}

static const char *ways[] = { "clear", "draw", "copy", "copyregion", "update", "resolve", "compute", "clearuav", "clearview", "list",
                              "nested", "stillbound", "keptbound", "otherwork", "twoflushes", "flush1", "kmthandle", "opened", "query", "querydraw", "created", "d3d10", NULL };

/* writes VALUE to T the given way; false: not supported here */
static void write_way(const char *way, Dev *v, Tex *t, int value)
{
    static Dev *kept; static ID3D11DeviceContext *def, *def2;
    float col[4] = { value / 255.0f, 0, 0, 1 };
    ID3D11RenderTargetView *rt = NULL; ID3D11UnorderedAccessView *ua = NULL; ID3D11DeviceContext1 *c1 = NULL;
    v->d->CreateRenderTargetView(t, NULL, &rt);
    busy(v);
    if (!strcmp(way, "draw") || !strcmp(way, "querydraw")) draw(v, v->c, rt, value);
    else if (!strcmp(way, "copy") || !strcmp(way, "copyregion"))
    {
        v->c->ClearRenderTargetView(v->rpriv, col);
        if (way[4]) v->c->CopySubresourceRegion(t, 0, 0, 0, 0, v->priv, 0, NULL); else v->c->CopyResource(t, v->priv);
    }
    else if (!strcmp(way, "update"))
    {
        static DWORD px[SIZE * SIZE];
        for (DWORD &p : px) p = 0xff000000 | value;
        v->c->UpdateSubresource(t, 0, NULL, px, SIZE * 4, 0);
    }
    else if (!strcmp(way, "resolve"))
    {
        D3D11_TEXTURE2D_DESC d = desc(D3D11_BIND_RENDER_TARGET, 0); Tex *ms_; ID3D11RenderTargetView *mr;
        d.SampleDesc.Count = 4;
        v->d->CreateTexture2D(&d, NULL, &ms_); v->d->CreateRenderTargetView(ms_, NULL, &mr);
        v->c->ClearRenderTargetView(mr, col);
        v->c->ResolveSubresource(t, 0, ms_, 0, DXGI_FORMAT_R8G8B8A8_UNORM);
        mr->Release(); ms_->Release();
    }
    else if (!strcmp(way, "compute") || !strcmp(way, "clearuav"))
    {
        v->d->CreateUnorderedAccessView(t, NULL, &ua);
        if (way[1] == 'l') v->c->ClearUnorderedAccessViewFloat(ua, col);
        else
        {
            ID3D11UnorderedAccessView *none = NULL;
            constants(v, v->c, value);
            v->c->CSSetShader(v->cs, NULL, 0);
            v->c->CSSetUnorderedAccessViews(0, 1, &ua, NULL);
            v->c->Dispatch(SIZE / 8, SIZE / 8, 1);
            v->c->CSSetUnorderedAccessViews(0, 1, &none, NULL);
        }
        ua->Release();
    }
    else if (!strcmp(way, "clearview"))
    {
        D3D11_RECT r = { 8, 8, SIZE - 8, SIZE - 8 };
        v->c->QueryInterface(IID_ID3D11DeviceContext1, (void **)&c1);
        c1->ClearView(rt, col, &r, 1); c1->Release();
    }
    else if (!strcmp(way, "list") || !strcmp(way, "nested"))
    {
        ID3D11CommandList *l, *l2;
        if (kept != v) { v->d->CreateDeferredContext(0, &def); v->d->CreateDeferredContext(0, &def2); kept = v; }
        draw(v, def, rt, value);
        def->FinishCommandList(FALSE, &l);
        if (way[0] == 'n') { def2->ExecuteCommandList(l, FALSE); def2->FinishCommandList(FALSE, &l2); l->Release(); l = l2; }
        v->c->ExecuteCommandList(l, FALSE); l->Release();
    }
    else if (!strcmp(way, "stillbound"))
    {
        /* drawn before and after a Flush with the target bound throughout */
        draw(v, v->c, rt, 251); v->c->Flush(); busy(v);
        draw(v, v->c, rt, 252); v->c->Flush();
        for (int i = 0; i < 3; i++) v->c->GenerateMips(NULL);
        constants(v, v->c, value); v->c->Draw(3, 0);
    }
    else if (!strcmp(way, "keptbound"))
    {
        /* many draws: the submission is split on the way */
        constants(v, v->c, value); draw(v, v->c, rt, value);
        for (int i = 0; i < 6000; i++) { v->c->RSSetState(NULL); v->c->OMSetBlendState(NULL, NULL, ~(UINT)(i & 1)); v->c->Draw(3, i & 1 ? 3 : 0); }
        constants(v, v->c, value); v->c->OMSetBlendState(NULL, NULL, ~0u); v->c->Draw(3, 0);
    }
    else if (!strcmp(way, "otherwork"))
    {
        /* the write, then submissions of other work before the Flush */
        ID3D11Query *q; D3D11_QUERY_DESC qd = { D3D11_QUERY_EVENT, 0 };
        v->c->ClearRenderTargetView(rt, col);
        v->d->CreateQuery(&qd, &q);
        v->c->End(q); v->c->GetData(q, NULL, 0, 0); v->c->GetData(q, NULL, 0, 0); q->Release();
        v->c->ClearRenderTargetView(v->rpriv, col);
    }
    else v->c->ClearRenderTargetView(rt, col);
    if (rt) rt->Release();
}

static int stale_of(const char *way)
{
    Tex *w, *r; int stale = 0; Dev *wd = &A, *rd = &B;
    ID3D11DeviceContext3 *c3 = NULL;
    UINT misc = D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE;
    if (!strcmp(way, "kmthandle")) misc = D3D11_RESOURCE_MISC_SHARED;
    shared_size = !strcmp(way, "query") ? BIG : SIZE;
    if (!make_shared(wd, rd, misc, &w, &r)) return -1;
    shared_size = SIZE;
    if (!strcmp(way, "opened")) { Tex *t = w; w = r; r = t; wd = &B; rd = &A; }
    if (!strcmp(way, "flush1")) wd->c->QueryInterface(IID_ID3D11DeviceContext3, (void **)&c3);
    for (int i = 1; i <= ROUNDS; i++)
    {
        write_way(way, wd, w, i * 10);
        if (!strncmp(way, "query", 5))
        {
            /* no Flush: an event query says when the GPU is done */
            ID3D11Query *q; D3D11_QUERY_DESC qd = { D3D11_QUERY_EVENT, 0 };
            wd->d->CreateQuery(&qd, &q); wd->c->End(q);
            while (wd->c->GetData(q, NULL, 0, 0) == S_FALSE) Sleep(0);
            q->Release();
        }
        else if (c3) c3->Flush1(D3D11_CONTEXT_TYPE_ALL, NULL); else wd->c->Flush();
        if (!strcmp(way, "twoflushes")) wd->c->Flush();
        if (read_px(rd, r) != i * 10) stale++;
    }
    w->Release(); r->Release();
    return stale;
}

/* A creates the texture while it has much queued, B opens and draws it at once: A's initial
 * clear must not come after B's drawing */
static int stale_created()
{
    int stale = 0;
    for (int i = 1; i <= ROUNDS; i++)
    {
        Tex *w, *r; ID3D11RenderTargetView *rt; float col[4] = { i * 10 / 255.0f, 0, 0, 1 };
        busy(&A); A.c->PSSetShader(A.ps, NULL, 0);
        for (int k = 0; k < 3000; k++) { A.c->OMSetBlendState(NULL, NULL, ~(UINT)(k & 1)); A.c->Draw(3, 3); }
        if (!make_shared(&A, &B, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE, &w, &r)) return -1;
        B.d->CreateRenderTargetView(r, NULL, &rt);
        B.c->ClearRenderTargetView(rt, col); B.c->Flush();
        Sleep(20);      /* the drawing itself is not in question here */
        if (read_px(&A, w) != i * 10) stale++;
        rt->Release(); w->Release(); r->Release();
    }
    return stale;
}

static int stale_d3d10()
{
    ID3D10Device1 *d; ID3D10Texture2D *t; ID3D10RenderTargetView *rt; IDXGIResource *x; Tex *r; HANDLE h; int stale = 0;
    D3D10_TEXTURE2D_DESC td = { SIZE, SIZE, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, { 1, 0 }, D3D10_USAGE_DEFAULT, D3D10_BIND_RENDER_TARGET | D3D10_BIND_SHADER_RESOURCE, 0, D3D10_RESOURCE_MISC_SHARED }, big = td;
    ID3D10Texture2D *bt[2]; ID3D10RenderTargetView *br;
    typedef HRESULT (WINAPI *create_t)(IDXGIAdapter *, D3D10_DRIVER_TYPE, HMODULE, UINT, D3D10_FEATURE_LEVEL1, UINT, ID3D10Device1 **);
    create_t create = (create_t)(void *)GetProcAddress(LoadLibraryA("d3d10_1.dll"), "D3D10CreateDevice1");
    if (!create || FAILED(create(NULL, D3D10_DRIVER_TYPE_HARDWARE, NULL, 0, D3D10_FEATURE_LEVEL_10_0, D3D10_1_SDK_VERSION, &d))) return -1;
    if (FAILED(d->CreateTexture2D(&td, NULL, &t))) return -1;
    big.Width = big.Height = 4096; big.MiscFlags = 0;
    d->CreateTexture2D(&big, NULL, &bt[0]); d->CreateTexture2D(&big, NULL, &bt[1]); d->CreateRenderTargetView(bt[0], NULL, &br);
    d->CreateRenderTargetView(t, NULL, &rt);
    t->QueryInterface(IID_IDXGIResource, (void **)&x); x->GetSharedHandle(&h);
    if (FAILED(B.d->OpenSharedResource(h, IID_ID3D11Texture2D, (void **)&r))) return -1;
    for (int i = 1; i <= ROUNDS; i++)
    {
        float col[4] = { i * 10 / 255.0f, 0, 0, 1 };
        d->ClearRenderTargetView(br, col); for (int k = 0; k < 4; k++) d->CopyResource(bt[k & 1 ? 0 : 1], bt[k & 1]);
        d->ClearRenderTargetView(rt, col);
        d->Flush();
        if (read_px(&B, r) != i * 10) stale++;
    }
    return stale;
}

/* Direct3D 9Ex has no Flush: its documentation orders a shared surface with an event query */
static int stale_d3d9()
{
    IDirect3D9Ex *d3d; IDirect3DDevice9Ex *d; IDirect3DTexture9 *t, *bt; IDirect3DSurface9 *s, *bs; IDirect3DQuery9 *q; Tex *r; HANDLE h = NULL; int stale = 0;
    D3DPRESENT_PARAMETERS pp = { 0 };
    pp.Windowed = TRUE; pp.SwapEffect = D3DSWAPEFFECT_DISCARD; pp.BackBufferWidth = pp.BackBufferHeight = 64; pp.BackBufferFormat = D3DFMT_X8R8G8B8;
    pp.hDeviceWindow = GetDesktopWindow();
    if (FAILED(Direct3DCreate9Ex(D3D_SDK_VERSION, &d3d))) return -1;
    if (FAILED(d3d->CreateDeviceEx(0, D3DDEVTYPE_HAL, pp.hDeviceWindow, D3DCREATE_HARDWARE_VERTEXPROCESSING, &pp, NULL, &d))) return -1;
    if (FAILED(d->CreateTexture(BIG, BIG, 1, D3DUSAGE_RENDERTARGET, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &t, &h))) return -1;
    d->CreateTexture(BIG, BIG, 1, D3DUSAGE_RENDERTARGET, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &bt, NULL);
    t->GetSurfaceLevel(0, &s); bt->GetSurfaceLevel(0, &bs);
    d->CreateQuery(D3DQUERYTYPE_EVENT, &q);
    if (FAILED(B.d->OpenSharedResource(h, IID_ID3D11Texture2D, (void **)&r))) return -1;
    D3D11_TEXTURE2D_DESC sd; r->GetDesc(&sd); sd.Width = sd.Height = 1; sd.BindFlags = 0; sd.MiscFlags = 0; sd.Usage = D3D11_USAGE_STAGING; sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    Tex *st; B.d->CreateTexture2D(&sd, NULL, &st);
    for (int i = 1; i <= ROUNDS; i++)
    {
        D3D11_MAPPED_SUBRESOURCE m;
        for (int k = 0; k < 6; k++) { RECT rc = { k, 0, BIG, BIG }; d->ColorFill(bs, &rc, D3DCOLOR_ARGB(255, k, i, 0)); }
        d->ColorFill(s, NULL, D3DCOLOR_ARGB(255, i * 10, 0, 0));
        q->Issue(D3DISSUE_END);
        while (q->GetData(NULL, 0, D3DGETDATA_FLUSH) == S_FALSE) Sleep(0);
        D3D11_BOX box = { BIG - 20, BIG - 20, 0, BIG - 19, BIG - 19, 1 };
        B.c->CopySubresourceRegion(st, 0, 0, 0, 0, r, 0, &box);
        if (FAILED(B.c->Map(st, 0, D3D11_MAP_READ, 0, &m))) return -1;
        if (((BYTE *)m.pData)[2] != i * 10) stale++;
        B.c->Unmap(st, 0);
    }
    return stale;
}

/* Direct3D 9Ex creates the texture while it has much queued, B draws it at once: the drawing stays.
 * And creating an ordinary texture waits for nothing (*early of 6). */
static int stale_d3d9_created(int *early)
{
    IDirect3D9Ex *d3d; IDirect3DDevice9Ex *d; IDirect3DTexture9 *big[2], *t; IDirect3DSurface9 *bs[2]; IDirect3DQuery9 *q; int stale = 0;
    D3DPRESENT_PARAMETERS pp = { 0 };
    pp.Windowed = TRUE; pp.SwapEffect = D3DSWAPEFFECT_DISCARD; pp.BackBufferWidth = pp.BackBufferHeight = 64; pp.BackBufferFormat = D3DFMT_X8R8G8B8;
    pp.hDeviceWindow = GetDesktopWindow(); *early = 0;
    if (FAILED(Direct3DCreate9Ex(D3D_SDK_VERSION, &d3d))) return -1;
    if (FAILED(d3d->CreateDeviceEx(0, D3DDEVTYPE_HAL, pp.hDeviceWindow, D3DCREATE_HARDWARE_VERTEXPROCESSING, &pp, NULL, &d))) return -1;
    for (int i = 0; i < 2; i++) { d->CreateTexture(BIG, BIG, 1, D3DUSAGE_RENDERTARGET, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &big[i], NULL); big[i]->GetSurfaceLevel(0, &bs[i]); }
    for (int i = 1; i <= ROUNDS; i++)
    {
        HANDLE h = NULL; Tex *r; ID3D11RenderTargetView *rt; float col[4] = { 0, 0, i * 10 / 255.0f, 1 };     /* blue: the first byte of A8R8G8B8 */
        for (int k = 0; k < 2000; k++) { RECT rc = { k & 255, 0, (k & 255) + 32, 32 }; d->ColorFill(bs[0], &rc, D3DCOLOR_ARGB(255, k & 255, i, 0)); }
        if (FAILED(d->CreateTexture(SIZE, SIZE, 1, D3DUSAGE_RENDERTARGET, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &t, &h))) return -1;
        if (FAILED(B.d->OpenSharedResource(h, IID_ID3D11Texture2D, (void **)&r))) return -1;
        B.d->CreateRenderTargetView(r, NULL, &rt); B.c->ClearRenderTargetView(rt, col); B.c->Flush();
        Sleep(40);      /* the drawing itself is not in question here */
        D3D11_TEXTURE2D_DESC sd; r->GetDesc(&sd); sd.BindFlags = 0; sd.MiscFlags = 0; sd.Usage = D3D11_USAGE_STAGING; sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        Tex *st; D3D11_MAPPED_SUBRESOURCE m; B.d->CreateTexture2D(&sd, NULL, &st); B.c->CopyResource(st, r);
        if (FAILED(B.c->Map(st, 0, D3D11_MAP_READ, 0, &m))) return -1;
        if (((BYTE *)m.pData)[100 * m.RowPitch + 400] != i * 10) stale++;
        B.c->Unmap(st, 0); st->Release(); rt->Release(); r->Release(); t->Release();
    }
    d->CreateQuery(D3DQUERYTYPE_EVENT, &q);
    for (int i = 0; i < 6; i++)
    {
        for (int k = 0; k < 40; k++) d->StretchRect(bs[k & 1], NULL, bs[!(k & 1)], NULL, D3DTEXF_NONE);
        q->Issue(D3DISSUE_END); q->GetData(NULL, 0, D3DGETDATA_FLUSH);
        d->CreateTexture(SIZE, SIZE, 1, D3DUSAGE_RENDERTARGET, D3DFMT_A8R8G8B8, D3DPOOL_DEFAULT, &t, NULL);
        if (q->GetData(NULL, 0, 0) == S_FALSE) (*early)++;
        t->Release();
        while (q->GetData(NULL, 0, D3DGETDATA_FLUSH) == S_FALSE) Sleep(1);
    }
    return stale;
}

/* A signals a shared fence after the write, B waits for it: no Flush needed */
static int stale_fence()
{
    ID3D11Device5 *a5, *b5; ID3D11DeviceContext4 *a4, *b4; ID3D11Fence *fa, *fb; HANDLE h; Tex *w, *r; int stale = 0; ID3D11RenderTargetView *rt;
    if (FAILED(A.d->QueryInterface(IID_ID3D11Device5, (void **)&a5)) || FAILED(B.d->QueryInterface(IID_ID3D11Device5, (void **)&b5))) return -1;
    A.c->QueryInterface(IID_ID3D11DeviceContext4, (void **)&a4); B.c->QueryInterface(IID_ID3D11DeviceContext4, (void **)&b4);
    if (FAILED(a5->CreateFence(0, D3D11_FENCE_FLAG_SHARED, IID_ID3D11Fence, (void **)&fa))) return -1;
    if (FAILED(fa->CreateSharedHandle(NULL, GENERIC_ALL, NULL, &h)) || FAILED(b5->OpenSharedFence(h, IID_ID3D11Fence, (void **)&fb))) return -1;
    if (!make_shared(&A, &B, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE, &w, &r)) return -1;
    A.d->CreateRenderTargetView(w, NULL, &rt);
    for (int i = 1; i <= ROUNDS; i++)
    {
        busy(&A); draw(&A, A.c, rt, i * 10);
        if (FAILED(a4->Signal(fa, i)) || FAILED(b4->Wait(fb, i))) return -1;
        if (read_px(&B, r) != i * 10) stale++;
    }
    return stale;
}

/* A waits on its queue for a fence that is signaled only after A's Flush returned: the Flush must return */
static DWORD WINAPI behind_fence(void *arg)
{
    ID3D11Device5 *a5; ID3D11DeviceContext4 *a4; ID3D11Fence *f; Tex *w, *r; ID3D11RenderTargetView *rt;
    Dev *v = (Dev *)arg;
    v->d->QueryInterface(IID_ID3D11Device5, (void **)&a5); v->c->QueryInterface(IID_ID3D11DeviceContext4, (void **)&a4);
    if (FAILED(a5->CreateFence(0, D3D11_FENCE_FLAG_NONE, IID_ID3D11Fence, (void **)&f))) return 2;
    if (!make_shared(v, &B, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE, &w, &r)) return 2;
    v->d->CreateRenderTargetView(w, NULL, &rt);
    a4->Wait(f, 1); draw(v, v->c, rt, 77); v->c->Flush();
    return 0;
}

/* the same queue, and shared textures are created on it: that must return as well */
static DWORD WINAPI create_behind_fence(void *arg)
{
    static const UINT misc[] = { D3D11_RESOURCE_MISC_SHARED, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE,
                                 D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX, D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX | D3D11_RESOURCE_MISC_SHARED_NTHANDLE };
    ID3D11Device5 *a5; ID3D11DeviceContext4 *a4; ID3D11Fence *f; Tex *t; IDXGIKeyedMutex *km;
    Dev *v = (Dev *)arg;
    v->d->QueryInterface(IID_ID3D11Device5, (void **)&a5); v->c->QueryInterface(IID_ID3D11DeviceContext4, (void **)&a4);
    if (FAILED(a5->CreateFence(0, D3D11_FENCE_FLAG_NONE, IID_ID3D11Fence, (void **)&f))) return 2;
    a4->Wait(f, 1); busy(v); v->c->Flush();
    for (UINT m : misc)
    {
        D3D11_TEXTURE2D_DESC d = desc(D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, m);
        if (FAILED(v->d->CreateTexture2D(&d, NULL, &t))) return 3;
        /* its keyed mutex is ready to be taken with key 0 */
        if ((m & D3D11_RESOURCE_MISC_SHARED_KEYEDMUTEX) && (FAILED(t->QueryInterface(IID_IDXGIKeyedMutex, (void **)&km)) || km->AcquireSync(0, 1000) != S_OK)) return 4;
    }
    return 0;
}

struct Pair { Dev *d; Tex *mine, *other; int bad; };
static DWORD WINAPI both(void *arg)
{
    Pair *p = (Pair *)arg; ID3D11RenderTargetView *rt;
    p->d->d->CreateRenderTargetView(p->mine, NULL, &rt);
    for (int i = 0; i < 300; i++)
    {
        draw(p->d, p->d->c, rt, i % 200);
        p->d->c->CopyResource(p->d->priv, p->other);
        p->d->c->Flush();
    }
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc > 2 && !strcmp(argv[1], "child"))
    {
        /* reads the texture each time the parent says so; its exit code is the number of stale reads */
        HANDLE h = (HANDLE)(ULONG_PTR)strtoull(argv[2], NULL, 16), go = (HANDLE)(ULONG_PTR)strtoull(argv[3], NULL, 16), done = (HANDLE)(ULONG_PTR)strtoull(argv[4], NULL, 16);
        Tex *t; int stale = 0;
        if (!open_device(&B) || FAILED(B.d1->OpenSharedResource1(h, IID_ID3D11Texture2D, (void **)&t))) return 200;
        SetEvent(done);
        for (int i = 1; i <= ROUNDS; i++)
        {
            if (WaitForSingleObject(go, 30000)) return 201;
            if (read_px(&B, t) != i * 10) stale++;
            SetEvent(done);
        }
        ExitProcess(stale);
    }
    if (!open_device(&A) || !open_device(&B)) { printf("FAIL device\n"); return 1; }

    /* slow work of 15 ms or more, whatever the device (the fastest of three: other load slows some) */
    busy(&A); read_px(&A, A.priv);
    for (slow_count = 64; slow_count < 40000000; slow_count *= 2)
    {
        double best = 1e9;
        for (int i = 0; i < 3; i++)
        {
            double t = ms(); busy(&A); read_px(&A, A.priv);
            if (ms() - t < best) best = ms() - t;
        }
        if (best > 15) break;
    }
    printf("INFO slow work: %u loops\n", slow_count);

    for (int i = 0; ways[i]; i++)
    {
        if (argc > 1 && strcmp(argv[1], ways[i])) continue;
        int s = !strcmp(ways[i], "d3d10") ? stale_d3d10() : !strcmp(ways[i], "created") ? stale_created() : stale_of(ways[i]);
        printf("%s=%d/%d\n", ways[i], s, ROUNDS);
    }
    if (argc > 1) TerminateProcess(GetCurrentProcess(), 0);

    printf("d3d9=%d/%d\n", stale_d3d9(), ROUNDS);
    { int early, s = stale_d3d9_created(&early); printf("d3d9created=%d/%d\nINFO D3D9: %d of 6 creations returned before the GPU was done\nnowait_create9=%d\n", s, ROUNDS, early, early >= 2); }
    printf("fence=%d/%d\n", stale_fence(), ROUNDS);

    {   /* another process reads */
        SECURITY_ATTRIBUTES sa = { sizeof(sa), NULL, TRUE }; STARTUPINFOA si = { sizeof(si) }; PROCESS_INFORMATION pi; char cmd[700]; DWORD code = 255;
        HANDLE go = CreateEventA(&sa, FALSE, FALSE, NULL), done = CreateEventA(&sa, FALSE, FALSE, NULL);
        D3D11_TEXTURE2D_DESC d = desc(D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE);
        Tex *t; A.d->CreateTexture2D(&d, NULL, &t);
        sprintf(cmd, "\"%s\" child %Ix %Ix %Ix", argv[0], (ULONG_PTR)share(t), (ULONG_PTR)go, (ULONG_PTR)done);
        if (CreateProcessA(NULL, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi) && !WaitForSingleObject(done, 60000))
        {
            for (int i = 1; i <= ROUNDS; i++) { write_way("clear", &A, t, i * 10); A.c->Flush(); SetEvent(go); if (WaitForSingleObject(done, 30000)) break; }
            WaitForSingleObject(pi.hProcess, 30000); GetExitCodeProcess(pi.hProcess, &code);
        }
        printf("process=%d/%d\n", (int)code, ROUNDS);
    }

    /* (a Flush that waits is never early; a loaded machine may make others late) */
    {   /* shared textures exist, one is bound, none is written: the Flush leaves the slow work running */
        Tex *w, *r; ID3D11RenderTargetView *rt; ID3D11Query *q; D3D11_QUERY_DESC qd = { D3D11_QUERY_EVENT, 0 }; int early = 0;
        make_shared(&A, &B, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE, &w, &r);
        A.d->CreateRenderTargetView(w, NULL, &rt); A.d->CreateQuery(&qd, &q);
        for (int i = 0; i < 10; i++)
        {
            busy(&A); A.c->End(q); A.c->OMSetRenderTargets(1, &rt, NULL); A.c->Flush();
            if (A.c->GetData(q, NULL, 0, D3D11_ASYNC_GETDATA_DONOTFLUSH) == S_FALSE) early++;
            while (A.c->GetData(q, NULL, 0, 0) == S_FALSE) Sleep(1);
        }
        printf("INFO unwritten: %d of 10 Flushes returned before the GPU was done\nnowait_unwritten=%d\n", early, early >= 3);
        early = 0;
        /* the wait covers the write, not work submitted after it */
        write_way("clear", &A, w, 9); A.c->Flush();
        for (int i = 0; i < 10; i++)
        {
            busy(&A); A.c->End(q); A.c->Flush();
            if (A.c->GetData(q, NULL, 0, D3D11_ASYNC_GETDATA_DONOTFLUSH) == S_FALSE) early++;
            while (A.c->GetData(q, NULL, 0, 0) == S_FALSE) Sleep(1);
        }
        printf("nowait_after=%d\n", early >= 3);
        early = 0;
        /* creating an ordinary texture waits for nothing */
        for (int i = 0; i < 10; i++)
        {
            D3D11_TEXTURE2D_DESC d = desc(D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0); Tex *t;
            busy(&A); A.c->End(q); A.c->Flush();
            A.d->CreateTexture2D(&d, NULL, &t);
            if (A.c->GetData(q, NULL, 0, D3D11_ASYNC_GETDATA_DONOTFLUSH) == S_FALSE) early++;
            t->Release();
            while (A.c->GetData(q, NULL, 0, 0) == S_FALSE) Sleep(1);
        }
        printf("nowait_create=%d\n", early >= 3);
    }

    {   /* two devices, two threads: each writes its own shared texture, reads the other's, flushes */
        Pair p[2] = { { &A }, { &B } }; HANDLE th[2]; Tex *a1, *b1, *a2, *b2;
        make_shared(&A, &B, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE, &a1, &b1);
        make_shared(&B, &A, D3D11_RESOURCE_MISC_SHARED | D3D11_RESOURCE_MISC_SHARED_NTHANDLE, &b2, &a2);
        p[0].mine = a1; p[0].other = a2; p[1].mine = b2; p[1].other = b1;
        for (int i = 0; i < 2; i++) th[i] = CreateThread(NULL, 0, both, &p[i], 0, NULL);
        printf("both=%d\n", WaitForMultipleObjects(2, th, TRUE, 60000) == WAIT_OBJECT_0);
    }

    for (int i = 0; i < 2; i++)
    {   /* last: a hang here keeps the thread */
        static Dev C[2]; open_device(&C[i]);
        HANDLE th = CreateThread(NULL, 0, i ? create_behind_fence : behind_fence, &C[i], 0, NULL); DWORD code = 9;
        if (!WaitForSingleObject(th, 10000)) GetExitCodeThread(th, &code);
        printf("INFO behind a fence: %s %lu\n", i ? "create" : "flush", code);
        printf("%s=%s\n", i ? "create_behind_fence" : "behind_fence", code == 2 ? "SKIP" : code ? "0" : "1");
    }
    printf("done=1\n");
    TerminateProcess(GetCurrentProcess(), 0);
}
