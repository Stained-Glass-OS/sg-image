// contextlock-probe: with ID3D11Multithread protection on, a call on the immediate context waits while another
// thread holds the context with Enter (dxvk/patches/0022: SwapDeviceContextState did not, and broke the state
// the other thread was using, as Direct2D programs like Paint.NET draw from several threads).
// Prints "waits CALL=1|0", "free CALL=1|0" (without protection it must not wait), and a stress run's result.
#define INITGUID
#include <windows.h>
#include <d3d11_4.h>
#include <stdio.h>
static ID3D11Device *dev; static ID3D11Device1 *dev1; static ID3D11DeviceContext *c; static ID3D11DeviceContext1 *c1; static ID3D11Multithread *mt;
static ID3D11Texture2D *ta, *tb, *st; static ID3D11RenderTargetView *ra, *rb; static ID3D11ShaderResourceView *sv; static ID3D11Buffer *cb; static ID3D11Query *q;
static ID3DDeviceContextState *sa, *sb; static ID3D11DeviceContext *def; static ID3D11CommandList *cl; static ID3D11VertexShader *vs;

static void swap_state() { ID3DDeviceContextState *old = NULL; c1->SwapDeviceContextState(sb, &old); if (old) old->Release(); c1->SwapDeviceContextState(sa, NULL); }
static void clear() { float f[4] = { 0, 1, 0, 1 }; c->ClearRenderTargetView(ra, f); }
static void clear_view() { float f[4] = { 0, 1, 0, 1 }; c1->ClearView(ra, f, NULL, 0); }
static void targets() { c->OMSetRenderTargets(1, &ra, NULL); }
static void get_targets() { ID3D11RenderTargetView *v = NULL; c->OMGetRenderTargets(1, &v, NULL); if (v) v->Release(); }
static void draw() { c->Draw(3, 0); }
static void copy() { c->CopyResource(tb, ta); }
static void copy_region() { c->CopySubresourceRegion(tb, 0, 0, 0, 0, ta, 0, NULL); }
static void copy_region1() { c1->CopySubresourceRegion1(tb, 0, 0, 0, 0, ta, 0, NULL, 0); }
static void update() { static DWORD px[64 * 64]; c->UpdateSubresource(ta, 0, NULL, px, 256, 0); }
static void update1() { static DWORD px[64 * 64]; c1->UpdateSubresource1(ta, 0, NULL, px, 256, 0, 0); }
static void discard() { c1->DiscardResource(tb); }
static void discard_view() { c1->DiscardView(rb); }
static void discard_view1() { c1->DiscardView1(rb, NULL, 0); }
static void map() { D3D11_MAPPED_SUBRESOURCE m; if (SUCCEEDED(c->Map(st, 0, D3D11_MAP_READ, 0, &m))) c->Unmap(st, 0); }
static void constants() { c->VSSetConstantBuffers(0, 1, &cb); }
static void constants1() { UINT o = 0, n = 16; c1->VSSetConstantBuffers1(0, 1, &cb, &o, &n); }
static void resources() { c->PSSetShaderResources(0, 1, &sv); }
static void mips() { c->GenerateMips(sv); }
static void resolve() { c->ResolveSubresource(tb, 0, ta, 0, DXGI_FORMAT_R8G8B8A8_UNORM); }
static void query() { c->End(q); c->GetData(q, NULL, 0, 0); }
static void list() { c->ExecuteCommandList(cl, TRUE); }
static void clear_state() { c->ClearState(); }
static void flush() { c->Flush(); }

static const struct { const char *name; void (*f)(); } calls[] = {
    { "SwapDeviceContextState", swap_state }, { "ClearRenderTargetView", clear }, { "ClearView", clear_view }, { "OMSetRenderTargets", targets }, { "OMGetRenderTargets", get_targets },
    { "Draw", draw }, { "CopyResource", copy }, { "CopySubresourceRegion", copy_region }, { "CopySubresourceRegion1", copy_region1 }, { "UpdateSubresource", update },
    { "UpdateSubresource1", update1 }, { "DiscardResource", discard }, { "DiscardView", discard_view }, { "DiscardView1", discard_view1 }, { "Map", map },
    { "VSSetConstantBuffers", constants }, { "VSSetConstantBuffers1", constants1 }, { "PSSetShaderResources", resources }, { "GenerateMips", mips }, { "ResolveSubresource", resolve },
    { "End", query }, { "ExecuteCommandList", list }, { "ClearState", clear_state }, { "Flush", flush },
};
static HANDLE started;
static DWORD WINAPI call(void *f) { SetEvent(started); ((void (*)())f)(); return 0; }

/* a call by another thread while this one holds the context: does it wait, and end afterwards? */
static bool waits(void (*f)(), bool *ended)
{
    mt->Enter();
    HANDLE t = CreateThread(NULL, 0, call, (void *)f, 0, NULL);
    WaitForSingleObject(started, 10000);
    bool w = WaitForSingleObject(t, 150) == WAIT_TIMEOUT;
    mt->Leave();
    *ended = WaitForSingleObject(t, 10000) == WAIT_OBJECT_0;
    CloseHandle(t);
    return w;
}

static volatile LONG stop, looks, foreign, swaps;
static LONG WINAPI crash(EXCEPTION_POINTERS *e) { printf("stress=0 (crash %08lx after %ld swaps)\n", e->ExceptionRecord->ExceptionCode, swaps); fflush(stdout); TerminateProcess(GetCurrentProcess(), 3); return 0; }
static DWORD WINAPI swapper(void *) { while (!stop) { swap_state(); InterlockedIncrement(&swaps); } return 0; }
static DWORD WINAPI holder(void *)
{
    while (!stop)
    {
        ID3D11RenderTargetView *v = NULL;
        mt->Enter();
        c->OMSetRenderTargets(1, &rb, NULL);
        for (int i = 0; i < 20; i++) c->Draw(3, 0);
        c->OMGetRenderTargets(1, &v, NULL);
        if (v != rb) InterlockedIncrement(&foreign);
        if (v) v->Release();
        mt->Leave();
        InterlockedIncrement(&looks);
        if (!(looks % 64)) c->Flush();
    }
    return 0;
}

int main()
{
    setvbuf(stdout, NULL, _IONBF, 0);
    D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
    if (FAILED(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0, D3D11_SDK_VERSION, &dev, NULL, &c))) return printf("FAIL device\n"), 1;
    if (FAILED(dev->QueryInterface(IID_ID3D11Device1, (void **)&dev1)) || FAILED(c->QueryInterface(IID_ID3D11DeviceContext1, (void **)&c1)) || FAILED(c->QueryInterface(IID_ID3D11Multithread, (void **)&mt))) return printf("FAIL interfaces\n"), 1;
    D3D11_TEXTURE2D_DESC d = { 64, 64, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, { 1, 0 }, D3D11_USAGE_DEFAULT, D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE, 0, D3D11_RESOURCE_MISC_GENERATE_MIPS };
    dev->CreateTexture2D(&d, NULL, &ta); dev->CreateTexture2D(&d, NULL, &tb); dev->CreateRenderTargetView(ta, NULL, &ra); dev->CreateRenderTargetView(tb, NULL, &rb); dev->CreateShaderResourceView(ta, NULL, &sv);
    d.BindFlags = d.MiscFlags = 0; d.Usage = D3D11_USAGE_STAGING; d.CPUAccessFlags = D3D11_CPU_ACCESS_READ; dev->CreateTexture2D(&d, NULL, &st);
    D3D11_BUFFER_DESC bd = { 256, D3D11_USAGE_DEFAULT, D3D11_BIND_CONSTANT_BUFFER, 0, 0, 0 }; dev->CreateBuffer(&bd, NULL, &cb);
    D3D11_QUERY_DESC qd = { D3D11_QUERY_EVENT, 0 }; dev->CreateQuery(&qd, &q);
    dev->CreateDeferredContext(0, &def); float f[4] = { 0 }; def->ClearRenderTargetView(tb ? rb : ra, f); def->FinishCommandList(FALSE, &cl);
    if (FAILED(dev1->CreateDeviceContextState(0, &fl, 1, D3D11_SDK_VERSION, IID_ID3D11Device1, NULL, &sa)) || FAILED(dev1->CreateDeviceContextState(0, &fl, 1, D3D11_SDK_VERSION, IID_ID3D11Device1, NULL, &sb))) return printf("FAIL context state\n"), 1;
    started = CreateEventA(NULL, FALSE, FALSE, NULL);

    for (int prot = 1; prot >= 0; prot--)
    {
        mt->SetMultithreadProtected(prot);
        for (auto &k : calls)
        {
            bool ended, w = waits(k.f, &ended);
            if (prot) printf("waits %s=%d%s\n", k.name, w && ended, ended ? "" : " (never returned)");
            else if (&k == calls) printf("free %s=%d\n", k.name, !w && ended);
        }
    }

    /* one thread swaps states all the time; what another has set while it holds the context stays */
    mt->SetMultithreadProtected(TRUE);
    SetUnhandledExceptionFilter(crash);
    HANDLE t[2] = { CreateThread(NULL, 0, swapper, NULL, 0, NULL), CreateThread(NULL, 0, holder, NULL, 0, NULL) };
    Sleep(5000); stop = 1;
    bool end = WaitForMultipleObjects(2, t, TRUE, 20000) != WAIT_TIMEOUT;
    printf("stress=%d (%ld of %ld looks saw another state, %ld swaps%s)\n", end && !foreign && looks > 100 && swaps > 100, foreign, looks, swaps, end ? "" : ", stuck");
    printf("done=1\n");
    TerminateProcess(GetCurrentProcess(), 0);
}
