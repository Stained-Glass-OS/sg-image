using System; using System.IO; using System.Runtime.InteropServices; using System.Windows; using System.Windows.Controls; using System.Windows.Interop; using System.Windows.Media; using System.Windows.Media.Imaging; using System.Windows.Threading;
// wpf-d3dimage-probe: a WPF window with a D3DImage fed by feed.dll (wpf-d3dimage-feed.cpp): a Direct3D 9Ex
// surface ("nine"), or a Direct3D 11 texture opened by Direct3D 9Ex ("eleven"). Draws orange, blue, green and
// logs to C:\wpf.txt the surface's pixel and the one WPF itself has (RenderTargetBitmap).
class P {
  [DllImport("feed.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr Start(IntPtr w, int size);
  [DllImport("feed.dll", CallingConvention=CallingConvention.Cdecl)] static extern void Draw11(float r, float g, float b);
  [DllImport("feed.dll", CallingConvention=CallingConvention.Cdecl)] static extern uint Pixel9();
  [DllImport("feed.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr Start9(IntPtr w, int size);
  [DllImport("feed.dll", CallingConvention=CallingConvention.Cdecl)] static extern void Draw9(uint c);
  static StreamWriter log = new StreamWriter("C:\\wpf.txt") { AutoFlush = true };
  static void Log(string s) { log.WriteLine(s); }
  static void Dirty(D3DImage i) { i.Lock(); i.AddDirtyRect(new Int32Rect(0, 0, i.PixelWidth, i.PixelHeight)); i.Unlock(); }
  static string Rtb(Visual v, int x, int y) { var b = new RenderTargetBitmap(440, 460, 96, 96, PixelFormats.Pbgra32); b.Render(v); var p = new byte[4]; b.CopyPixels(new Int32Rect(x, y, 1, 1), p, 4, 0); return BitConverter.ToUInt32(p, 0).ToString("x8"); }
  [STAThread] static void Main(string[] av) {
    Func<string, bool> has = a => Array.IndexOf(av, a) >= 0; bool nine = has("nine");
    try {
      if (has("soft")) RenderOptions.ProcessRenderMode = RenderMode.SoftwareOnly;
      var img = new D3DImage(); var win = new Window { Title = "D3DImage", Left = 50, Top = 50, Width = 440, Height = 460, Background = Brushes.White };
      var sp = new StackPanel(); var bar = new Border { Background = Brushes.Blue, Height = 40 }; sp.Children.Add(bar); sp.Children.Add(new Image { Source = img, Width = 320, Height = 320, Stretch = Stretch.Fill }); win.Content = sp;
      img.IsFrontBufferAvailableChanged += (o, e) => Log("front buffer available: " + img.IsFrontBufferAvailable);
      win.Loaded += (o, e) => {
        IntPtr w = new WindowInteropHelper(win).Handle, s = nine ? Start9(w, 320) : Start(w, 320);
        Log("surface " + (s != IntPtr.Zero) + " tier " + (RenderCapability.Tier >> 16) + " mode " + RenderOptions.ProcessRenderMode + "/" + HwndSource.FromHwnd(w).CompositionTarget.RenderMode);
        img.Lock(); img.SetBackBuffer(D3DResourceType.IDirect3DSurface9, s, !has("nofallback")); img.Unlock(); Dirty(img); Log("frame 0 surface " + Pixel9().ToString("x8"));
        int n = 0; var t = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1.5) };
        t.Tick += (a, b) => { n++; Log("frame " + (n - 1) + " wpf reads " + Rtb(sp, 220, 200) + " bar " + Rtb(sp, 220, 20));
          if (n == 3) { win.Close(); return; }
          if (nine) Draw9(n == 1 ? 0xff0080ff : 0xff00c040); else if (n == 1) Draw11(0, 0.5f, 1); else Draw11(0, 0.75f, 0.25f);
          bar.Background = n == 1 ? Brushes.Red : Brushes.Lime; Dirty(img); Log("frame " + n + " surface " + Pixel9().ToString("x8")); }; t.Start();
      };
      new Application().Run(win);
    } catch (Exception x) { Log(x.ToString()); }
    Log("end");
  }
}
