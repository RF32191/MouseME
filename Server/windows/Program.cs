using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using QRCoder;

namespace MouseMeHelper;

static class Program
{
    [STAThread]
    static void Main()
    {
        ApplicationConfiguration.Initialize();
        Application.Run(new ReceiverForm());
    }
}

sealed class ReceiverForm : Form
{
    const int Port = 8237;
    readonly Label _status = new();
    readonly Label _detail = new();
    readonly PictureBox _qr = new();
    TcpListener? _listener;
    CancellationTokenSource? _cts;

    public ReceiverForm()
    {
        Text = "MouseMe Helper";
        StartPosition = FormStartPosition.CenterScreen;
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        ClientSize = new Size(420, 560);
        BackColor = Color.FromArgb(18, 22, 28);
        ForeColor = Color.White;
        Font = new Font("Segoe UI", 10);

        _status.AutoSize = false;
        _status.SetBounds(20, 20, 380, 32);
        _status.Font = new Font("Segoe UI", 16, FontStyle.Bold);
        _status.Text = "Waiting for iPhone…";

        _detail.AutoSize = false;
        _detail.SetBounds(20, 60, 380, 72);
        _detail.ForeColor = Color.FromArgb(200, 210, 220);

        _qr.SetBounds(85, 150, 250, 250);
        _qr.SizeMode = PictureBoxSizeMode.Zoom;
        _qr.BackColor = Color.White;

        var hint = new Label
        {
            AutoSize = false,
            Bounds = new Rectangle(20, 420, 380, 120),
            ForeColor = Color.FromArgb(160, 175, 190),
            Text = "Keep this window open.\nOn iPhone: MouseMe → Connect → scan this QR, or type the IP shown above.\nIf Windows SmartScreen appears: More info → Run anyway.",
        };

        Controls.Add(_status);
        Controls.Add(_detail);
        Controls.Add(_qr);
        Controls.Add(hint);

        Load += (_, _) => Start();
        FormClosed += (_, _) => Stop();
    }

    static void QuitRivalMouseMe()
    {
        var me = Environment.ProcessId;
        foreach (var p in Process.GetProcesses())
        {
            try
            {
                if (p.Id == me) continue;
                var n = p.ProcessName;
                if (n.Contains("MouseMe", StringComparison.OrdinalIgnoreCase))
                    p.Kill(entireProcessTree: true);
            }
            catch
            {
                /* already exiting */
            }
        }
        Thread.Sleep(700);
    }

    void Start()
    {
        _status.Text = "Taking over…";
        _detail.Text = "Closing other MouseMe copies so this Drop Dollar helper can receive.";
        QuitRivalMouseMe();
        _cts = new CancellationTokenSource();
        int bound = Port;
        SocketException? last = null;
        for (int p = Port; p <= Port + 62; p++)
        {
            try
            {
                var listener = new TcpListener(IPAddress.Any, p);
                listener.Start();
                _listener = listener;
                bound = p;
                last = null;
                break;
            }
            catch (SocketException ex) when (ex.SocketErrorCode == SocketError.AddressAlreadyInUse)
            {
                last = ex;
            }
        }
        if (_listener == null)
        {
            _status.Text = "Port was busy — close extra copies";
            _detail.Text = "Another MouseMe Helper is already receiving. Quit extra windows and reopen this app.\n\n"
                + (last?.Message ?? "Address already in use");
            return;
        }

        var ip = LocalIp();
        var host = Environment.MachineName;
        var url = $"mouseme://connect?host={ip}&port={bound}&name={Uri.EscapeDataString(host)}";
        _status.Text = "Waiting for iPhone…";
        _detail.Text = (bound == Port ? "" : $"Port {Port} was busy, so this helper is on {bound}.\n")
            + $"Listening on {ip}:{bound}\nPairing URL:\n{url}";
        _qr.Image = QrBitmap(url);
        _ = AcceptLoop(_cts.Token);
    }

    void Stop()
    {
        try { _cts?.Cancel(); } catch { /* ignore */ }
        try { _listener?.Stop(); } catch { /* ignore */ }
    }

    async Task AcceptLoop(CancellationToken token)
    {
        while (!token.IsCancellationRequested && _listener != null)
        {
            TcpClient client;
            try { client = await _listener.AcceptTcpClientAsync(token); }
            catch (OperationCanceledException) { return; }
            catch { continue; }
            _ = HandleClient(client, token);
        }
    }

    async Task HandleClient(TcpClient client, CancellationToken token)
    {
        BeginInvoke(() => _status.Text = "Phone connected");
        using var stream = client.GetStream();
        var buf = new byte[64 * 1024];
        var pending = new List<byte>();
        try
        {
            while (!token.IsCancellationRequested)
            {
                var n = await stream.ReadAsync(buf.AsMemory(0, buf.Length), token);
                if (n == 0) break;
                pending.AddRange(buf.AsSpan(0, n).ToArray());
                int idx;
                while ((idx = pending.IndexOf(10)) >= 0)
                {
                    var line = Encoding.UTF8.GetString(pending.GetRange(0, idx).ToArray()).Trim();
                    pending.RemoveRange(0, idx + 1);
                    await HandleLine(line, stream, token);
                }
            }
        }
        catch (OperationCanceledException) { }
        catch { /* disconnect */ }
        finally
        {
            client.Close();
            BeginInvoke(() =>
            {
                if (_status.Text.StartsWith("Connected", StringComparison.Ordinal)
                    || _status.Text == "Phone connected")
                    _status.Text = "Waiting for iPhone…";
            });
        }
    }

    async Task HandleLine(string line, NetworkStream stream, CancellationToken token)
    {
        if (string.IsNullOrWhiteSpace(line)) return;
        JsonElement obj;
        try { obj = JsonDocument.Parse(line).RootElement; }
        catch { return; }
        if (!obj.TryGetProperty("t", out var tEl)) return;
        var t = tEl.GetString();
        switch (t)
        {
            case "ping":
                var id = obj.TryGetProperty("id", out var idEl) ? idEl.GetRawText() : "null";
                var pong = Encoding.UTF8.GetBytes("{\"t\":\"pong\",\"id\":" + id + "}\n");
                await stream.WriteAsync(pong, token);
                break;
            case "hello":
                var name = obj.TryGetProperty("name", out var nEl) ? nEl.GetString() : "iPhone";
                BeginInvoke(() => _status.Text = "Connected: " + name);
                break;
            default:
                Injector.Apply(obj);
                break;
        }
    }

    static string LocalIp()
    {
        try
        {
            using var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, 0);
            s.Connect("8.8.8.8", 80);
            return s.LocalEndPoint is IPEndPoint ep ? ep.Address.ToString() : "127.0.0.1";
        }
        catch { return "127.0.0.1"; }
    }

    static Bitmap QrBitmap(string text)
    {
        using var gen = new QRCodeGenerator();
        using var data = gen.CreateQrCode(text, QRCodeGenerator.ECCLevel.M);
        using var qr = new QRCode(data);
        return qr.GetGraphic(8, Color.Black, Color.White, true);
    }
}

static class Injector
{
    const uint INPUT_MOUSE = 0;
    const uint INPUT_KEYBOARD = 1;
    const uint MOUSEEVENTF_MOVE = 0x0001;
    const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    const uint MOUSEEVENTF_LEFTUP = 0x0004;
    const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
    const uint MOUSEEVENTF_RIGHTUP = 0x0010;
    const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
    const uint MOUSEEVENTF_WHEEL = 0x0800;
    const uint MOUSEEVENTF_HWHEEL = 0x1000;
    const uint KEYEVENTF_KEYUP = 0x0002;
    const uint KEYEVENTF_UNICODE = 0x0004;
    const uint KEYEVENTF_SCANCODE = 0x0008;

    public static void Apply(JsonElement evt)
    {
        var t = evt.TryGetProperty("t", out var tEl) ? tEl.GetString() : "";
        switch (t)
        {
            case "move":
                Move(Num(evt, "dx"), Num(evt, "dy"));
                break;
            case "click":
                Click(Str(evt, "button", "left"), Str(evt, "action", "click"));
                break;
            case "scroll":
                Scroll(Num(evt, "dx"), Num(evt, "dy"));
                break;
            case "key":
                Key(Str(evt, "key", ""), Mods(evt));
                break;
            case "text":
                Text(Str(evt, "text", ""));
                break;
            case "media":
                Media(Str(evt, "cmd", ""));
                break;
            case "jiggle":
                foreach (var (dx, dy) in new (int, int)[] { (40, 0), (-80, 0), (80, 0), (-40, 0), (0, 40), (0, -80), (0, 80), (0, -40) })
                {
                    Move(dx, dy);
                    Thread.Sleep(20);
                }
                break;
        }
    }

    static void Move(double dx, double dy)
    {
        if (dx == 0 && dy == 0) return;
        SendMouse(MOUSEEVENTF_MOVE, (int)Math.Round(dx), (int)Math.Round(dy), 0);
    }

    static void Click(string button, string action)
    {
        uint down, up;
        switch (button)
        {
            case "right": down = MOUSEEVENTF_RIGHTDOWN; up = MOUSEEVENTF_RIGHTUP; break;
            case "middle": down = MOUSEEVENTF_MIDDLEDOWN; up = MOUSEEVENTF_MIDDLEUP; break;
            default: down = MOUSEEVENTF_LEFTDOWN; up = MOUSEEVENTF_LEFTUP; break;
        }
        if (action != "up") SendMouse(down, 0, 0, 0);
        if (action != "down") SendMouse(up, 0, 0, 0);
    }

    static void Scroll(double dx, double dy)
    {
        if (dy != 0) SendMouse(MOUSEEVENTF_WHEEL, 0, 0, (int)Math.Round(dy * 120));
        if (dx != 0) SendMouse(MOUSEEVENTF_HWHEEL, 0, 0, (int)Math.Round(dx * 120));
    }

    static void Text(string s)
    {
        foreach (var ch in s)
        {
            SendUnicode(ch, false);
            SendUnicode(ch, true);
        }
    }

    static void Key(string name, List<string> mods)
    {
        var vk = Vk(name);
        var modVks = new List<ushort>();
        foreach (var m in mods)
        {
            switch (m.ToLowerInvariant())
            {
                case "cmd":
                case "win":
                case "super": modVks.Add(0x5B); break;
                case "ctrl":
                case "control": modVks.Add(0x11); break;
                case "alt":
                case "option": modVks.Add(0x12); break;
                case "shift": modVks.Add(0x10); break;
            }
        }
        foreach (var m in modVks) SendVk(m, false);
        if (vk != 0) { SendVk(vk, false); SendVk(vk, true); }
        else if (name.Length == 1) Text(name);
        for (var i = modVks.Count - 1; i >= 0; i--) SendVk(modVks[i], true);
    }

    static void Media(string cmd)
    {
        ushort vk = cmd switch
        {
            "volume_up" => 0xAF,
            "volume_down" => 0xAE,
            "mute" => 0xAD,
            "play_pause" => 0xB3,
            "next" => 0xB0,
            "prev" => 0xB1,
            _ => 0
        };
        if (vk == 0) return;
        SendVk(vk, false);
        SendVk(vk, true);
    }

    static ushort Vk(string name) => name.ToLowerInvariant() switch
    {
        "return" or "enter" => 0x0D,
        "tab" => 0x09,
        "space" => 0x20,
        "delete" or "backspace" => 0x08,
        "escape" or "esc" => 0x1B,
        "left" => 0x25,
        "up" => 0x26,
        "right" => 0x27,
        "down" => 0x28,
        _ when name.Length == 1 && char.IsLetterOrDigit(name[0]) => (ushort)char.ToUpperInvariant(name[0]),
        _ => 0
    };

    static double Num(JsonElement evt, string key) =>
        evt.TryGetProperty(key, out var el) && el.TryGetDouble(out var d) ? d : 0;

    static string Str(JsonElement evt, string key, string fallback) =>
        evt.TryGetProperty(key, out var el) ? el.GetString() ?? fallback : fallback;

    static List<string> Mods(JsonElement evt)
    {
        var list = new List<string>();
        if (!evt.TryGetProperty("mods", out var el) || el.ValueKind != JsonValueKind.Array) return list;
        foreach (var m in el.EnumerateArray())
        {
            var s = m.GetString();
            if (!string.IsNullOrEmpty(s)) list.Add(s);
        }
        return list;
    }

    static void SendMouse(uint flags, int dx, int dy, int data)
    {
        var input = new INPUT
        {
            type = INPUT_MOUSE,
            U = new InputUnion
            {
                mi = new MOUSEINPUT { dx = dx, dy = dy, mouseData = (uint)data, dwFlags = flags }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    static void SendVk(ushort vk, bool up)
    {
        var input = new INPUT
        {
            type = INPUT_KEYBOARD,
            U = new InputUnion
            {
                ki = new KEYBDINPUT { wVk = vk, dwFlags = up ? KEYEVENTF_KEYUP : 0 }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    static void SendUnicode(char ch, bool up)
    {
        var input = new INPUT
        {
            type = INPUT_KEYBOARD,
            U = new InputUnion
            {
                ki = new KEYBDINPUT
                {
                    wScan = ch,
                    dwFlags = KEYEVENTF_UNICODE | (up ? KEYEVENTF_KEYUP : 0)
                }
            }
        };
        SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
    }

    [DllImport("user32.dll", SetLastError = true)]
    static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [StructLayout(LayoutKind.Sequential)]
    struct INPUT
    {
        public uint type;
        public InputUnion U;
    }

    [StructLayout(LayoutKind.Explicit)]
    struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public nint dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public nint dwExtraInfo;
    }
}
