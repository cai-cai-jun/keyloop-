<#
    KeyLoop — 游戏按键循环小工具(带界面)

    双击 start.cmd 启动。游戏以管理员运行时，点窗口里的"以管理员重启"，或双击 start-admin.cmd。

    也可以在 PowerShell 里运行：
        powershell -NoProfile -ExecutionPolicy Bypass -File .\KeyLoop.ps1
        powershell -NoProfile -ExecutionPolicy Bypass -File .\KeyLoop.ps1 -Admin      # 以管理员身份启动
        powershell -NoProfile -ExecutionPolicy Bypass -File .\KeyLoop.ps1 -SelfTest  # 运行自检，不开窗口
#>
param(
    [switch]$Admin,
    [switch]$SelfTest
)

# ---- 以管理员身份重启(未提权时先弹 UAC，再退出当前进程) ----
if ($Admin) {
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Admin"
        exit
    }
}

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

# ================= 核心：按键检测 + 按键发送 + 徥作线程 =================
$src = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace KeyLoop
{
    public static class Native
    {
        [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
        [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint uCode, uint uMapType);
        [DllImport("user32.dll")] public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
        [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder text, int max);
        delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

        // 找到标题相同的窗口，显示出来并提到最前面。用于"KeyLoop 已经开着时又启动了一次"。
        public static bool BringToFront(string title)
        {
            IntPtr found = IntPtr.Zero;
            EnumWindows(delegate(IntPtr h, IntPtr l)
            {
                System.Text.StringBuilder sb = new System.Text.StringBuilder(256);
                GetWindowText(h, sb, 256);
                if (sb.ToString() == title) { found = h; return false; }
                return true;
            }, IntPtr.Zero);
            if (found == IntPtr.Zero) return false;
            ShowWindow(found, 9);   // SW_RESTORE：隐藏或最小化的窗口都会显示出来
            SetForegroundWindow(found);
            return true;
        }
        [DllImport("kernel32.dll")] static extern uint GetCurrentProcessId();
        [DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint uPeriod);
        [DllImport("winmm.dll")] public static extern uint timeEndPeriod(uint uPeriod);

        public static readonly uint ProcessId = GetCurrentProcessId();

        public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
        public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
        public struct HARDWAREINPUT { public uint uMsg; public ushort wParamL; public ushort wParamH; }
        [StructLayout(LayoutKind.Explicit)]
        public struct INPUTUNION
        {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
            [FieldOffset(0)] public HARDWAREINPUT hi;
        }
        [StructLayout(LayoutKind.Sequential)]
        public struct INPUT { public uint type; public INPUTUNION u; }

        public static bool BelongsToThisProcess(IntPtr h)
        {
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            return pid == ProcessId;
        }

        // 当前获得焦点的窗口是否属于本程序(即 KeyLoop 自己的窗口)
        public static bool IsSelfForeground()
        {
            IntPtr fg = GetForegroundWindow();
            return fg != IntPtr.Zero && BelongsToThisProcess(fg);
        }

        // 方向键、Home/End/PgUp/PgDn/Ins/Del 等属于"扩展键"，需要额外打标记
        public static bool IsExtended(int vk)
        {
            return (vk >= 0x21 && vk <= 0x2E) || vk == 0x5B || vk == 0x5C || vk == 0x6F;
        }

        public static void Press(int vk, int holdMs)
        {
            ushort scan = (ushort)MapVirtualKey((uint)vk, 0);
            uint ext = IsExtended(vk) ? 1u : 0u;   // KEYEVENTF_EXTENDEDKEY
            int size = Marshal.SizeOf(typeof(INPUT));

            INPUT[] two = new INPUT[2];
            for (int i = 0; i < 2; i++)
            {
                two[i].type = 1; // INPUT_KEYBOARD
                two[i].u.ki.wVk = (ushort)vk;
                two[i].u.ki.wScan = scan;
                two[i].u.ki.dwFlags = ext;
            }
            two[1].u.ki.dwFlags = ext | 2;         // KEYEVENTF_KEYUP

            if (holdMs <= 0)
            {
                SendInput(2, two, size);
            }
            else
            {
                SendInput(1, two, size);
                Thread.Sleep(holdMs);
                INPUT[] up = new INPUT[1];
                up[0] = two[1];
                SendInput(1, up, size);
            }
        }
    }

    // 键名 <-> 虚拟键码
    public static class KeyNames
    {
        static Dictionary<string, int> alias = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);

        static KeyNames()
        {
            for (int i = 0; i <= 9; i++) alias.Add(i.ToString(), 0x30 + i);
            alias.Add("ESC", 0x1B);   alias.Add("ESCAPE", 0x1B);
            alias.Add("ENTER", 0x0D); alias.Add("RETURN", 0x0D);
            alias.Add("SPACE", 0x20); alias.Add("TAB", 0x09);
            alias.Add("BACK", 0x08);  alias.Add("BACKSPACE", 0x08);
            alias.Add("CAPSLOCK", 0x14); alias.Add("NUMLOCK", 0x90);
            alias.Add("PAUSE", 0x13); alias.Add("SCROLL", 0x91);
            alias.Add("SHIFT", 0xA0); alias.Add("LSHIFT", 0xA0); alias.Add("RSHIFT", 0xA1);
            alias.Add("CTRL", 0xA2);  alias.Add("LCTRL", 0xA2);  alias.Add("RCTRL", 0xA3);
            alias.Add("ALT", 0xA4);   alias.Add("LALT", 0xA4);   alias.Add("RALT", 0xA5);
            alias.Add("WIN", 0x5B);   alias.Add("LWIN", 0x5B);   alias.Add("RWIN", 0x5C);
            alias.Add("UP", 0x26);    alias.Add("DOWN", 0x28);
            alias.Add("LEFT", 0x25);  alias.Add("RIGHT", 0x27);
            alias.Add("HOME", 0x24);  alias.Add("END", 0x23);
            alias.Add("PGUP", 0x21);  alias.Add("PAGEUP", 0x21);
            alias.Add("PGDN", 0x22);  alias.Add("PAGEDOWN", 0x22);
            alias.Add("INSERT", 0x2D); alias.Add("INS", 0x2D);
            alias.Add("DELETE", 0x2E); alias.Add("DEL", 0x2E);
            alias.Add("PRINTSCREEN", 0x2C);
            alias.Add("APPS", 0x5D);  alias.Add("MENU", 0x5D);
            for (int i = 0; i <= 9; i++) alias.Add("NUM" + i, 0x60 + i);
            alias.Add("COMMA", 0xBC);
            alias.Add("PERIOD", 0xBE);
            alias.Add("MINUS", 0xBD);
            alias.Add("EQUALS", 0xBB);
            alias.Add("SLASH", 0xBF);
            alias.Add("BACKSLASH", 0xDC);
            alias.Add("TILDE", 0xC0);
            alias.Add("SEMICOLON", 0xBA);
            alias.Add("QUOTE", 0xDE);
            alias.Add("LBRACKET", 0xDB);
            alias.Add("RBRACKET", 0xDD);
        }

        // 把玩家填的键名转成虚拟键码；不认识就抛异常
        public static int Parse(string name)
        {
            string n = (name ?? "").Trim().Replace(" ", "").ToUpperInvariant();
            if (n.Length == 0) throw new ArgumentException("键名不能为空");
            int vk;
            if (alias.TryGetValue(n, out vk)) return vk;
            Keys k;
            if (Enum.TryParse<Keys>(n, true, out k) && ((int)k & 0xFFFF0000) == 0 && k != Keys.None)
                return (int)k;
            throw new ArgumentException("无法识别的按键: " + n);
        }

        // 虚拟键码 -> 给玩家看的键名
        public static string ToName(int vk)
        {
            if (vk == 0) return "";
            if (vk >= 0x30 && vk <= 0x39) return ((char)('0' + vk - 0x30)).ToString();
            switch (vk)
            {
                case 0x1B: return "Esc";
                case 0x0D: return "Enter";
                case 0x20: return "Space";
                case 0x09: return "Tab";
                case 0x08: return "Backspace";
                case 0xA0: return "Shift";
                case 0xA2: return "Ctrl";
                case 0xA4: return "Alt";
                case 0x5B: return "Win";
                case 0xBC: return "Comma";
                case 0xBE: return "Period";
                case 0xBD: return "Minus";
                case 0xBB: return "Equals";
                case 0xBF: return "Slash";
                case 0xDC: return "Backslash";
                case 0xC0: return "Tilde";
                case 0xBA: return "Semicolon";
                case 0xDE: return "Quote";
                case 0xDB: return "LBracket";
                case 0xDD: return "RBracket";
            }
            return ((Keys)vk).ToString();
        }
    }

    // 工作线程：全局检测开始/停止键，并按设定节奏循环发键
    public static class Engine
    {
        // ---- 设置(界面线程写) ----
        public static int[] Sequence = new int[] { 0x31, 0x58 };  // 1, V
        public static int StartVk   = 0x47;   // G
        public static int StopVk    = 0x58;   // X
        public static int PanicVk   = 0x7B;   // F12
        public static int DelayMs   = 10;     // 每个键之间的间隔
        public static int HoldMs    = 0;      // 每个键按住多久，0 = 点按
        public static int StopHoldMs = 30;    // 停止时补按一次停止键，0 = 不补按
        public static volatile bool HotkeysPaused;   // 玩家正在输入框里打字时，暂不响应热键

        // ---- 状态(工作线程写，界面线程读) ----
        public static volatile bool Running;
        public static volatile bool StopRequest;   // 界面"停止"按钮
        public static volatile string StatusText = "未运行";
        public static int PressCount;
        public static int LoopCount;

        static Thread worker;
        static volatile bool quitting;

        public static void StartWorker()
        {
            if (worker != null && worker.IsAlive) return;
            quitting = false;
            worker = new Thread(WorkerLoop);
            worker.IsBackground = true;
            worker.Name = "KeyLoopWorker";
            worker.Start();
        }

        public static void Shutdown() { quitting = true; Running = false; }

        public static void RequestStart()
        {
            if (Running) return;
            PressCount = 0;
            LoopCount = 0;
            StopRequest = false;
            Running = true;
            SetStatus("运行中");
        }

        public static void RequestStop() { if (Running) StopRequest = true; }

        public static bool IsDown(int vk)
        {
            return vk != 0 && (Native.GetAsyncKeyState(vk) & 0x8000) != 0;
        }

        static void SetStatus(string s) { StatusText = s; }

        static void WaitRelease(int vk)
        {
            while (!quitting && IsDown(vk)) Thread.Sleep(2);
        }

        static void BeginRun()
        {
            PressCount = 0;
            LoopCount = 0;
            StopRequest = false;
            Running = true;
            SetStatus("运行中");
        }

        // 停止：先停循环；需要补按时，等玩家松开停止键，再由脚本补按一次
        static void DoStop(int stopVk)
        {
            Running = false;
            StopRequest = false;
            if (StopHoldMs > 0)
            {
                WaitRelease(stopVk);
                Native.Press(stopVk, StopHoldMs);
                SetStatus("已停止(已补按一次停止键)");
            }
            else
            {
                SetStatus("已停止");
            }
        }

        static bool AbortByPanic(int panicVk)
        {
            Running = false;
            StopRequest = false;
            SetStatus("已紧急停止");
            WaitRelease(panicVk);
            return true;
        }

        static void WorkerLoop()
        {
            Native.timeBeginPeriod(1);   // 让 Sleep(1) 真的接近 1ms
            try
            {
                while (!quitting)
                {
                    // 只有 KeyLoop 自己的窗口在前台时，"输入框打字"才需要屏蔽热键；
                    // 玩家切到别的程序以后，即使输入框还留着焦点，G/X 也必须照常生效
                    bool hk = !HotkeysPaused || !Native.IsSelfForeground();
                    int startVk = StartVk, stopVk = StopVk, panicVk = PanicVk;

                    // 1) 紧急停止优先级最高
                    if (hk && IsDown(panicVk))
                    {
                        if (Running) { AbortByPanic(panicVk); continue; }
                        WaitRelease(panicVk);
                        continue;
                    }

                    // 2) 未运行：等开始键
                    if (!Running)
                    {
                        StopRequest = false;
                        if (hk && IsDown(startVk)) { BeginRun(); WaitRelease(startVk); }
                        else Thread.Sleep(2);
                        continue;
                    }

                    // 3) 运行中：停止键 / 停止按钮
                    if (StopRequest || (hk && IsDown(stopVk))) { DoStop(stopVk); continue; }

                    // 4) 焦点在 KeyLoop 自己的窗口上时暂停，避免把 1/V 敲进自己的输入框
                    if (Native.IsSelfForeground())
                    {
                        SetStatus("已暂停(焦点在 KeyLoop 窗口)");
                        Thread.Sleep(30);
                        continue;
                    }

                    int[] seq = Sequence;
                    if (seq == null || seq.Length == 0) { Thread.Sleep(5); continue; }
                    int delay = DelayMs, hold = HoldMs;
                    bool stopped = false;

                    foreach (int vk in seq)
                    {
                        if (StopRequest || (hk && IsDown(stopVk))) { stopped = true; break; }
                        if (hk && IsDown(panicVk)) { AbortByPanic(panicVk); stopped = true; break; }

                        Native.Press(vk, hold);
                        Interlocked.Increment(ref PressCount);

                        int deadline = Environment.TickCount + delay;
                        while (true)
                        {
                            int left = deadline - Environment.TickCount;
                            if (left <= 0) break;
                            if (StopRequest || (hk && IsDown(stopVk))) { stopped = true; break; }
                            if (hk && IsDown(panicVk)) { AbortByPanic(panicVk); stopped = true; break; }
                            Thread.Sleep(1);
                        }
                        if (stopped) break;
                    }

                    if (stopped) { if (StopRequest || (hk && IsDown(stopVk))) DoStop(stopVk); }
                    else Interlocked.Increment(ref LoopCount);
                }
            }
            finally { Native.timeEndPeriod(1); }
        }
    }
}
'@
if (-not ('KeyLoop.Engine' -as [type])) {
    Add-Type -TypeDefinition $src -ReferencedAssemblies 'System.Windows.Forms'
}

# ================= 自检模式 =================
if ($SelfTest) {
    $fail = 0
    function Check([string]$label, $got, $want) {
        if ("$got" -cne "$want") { $script:fail++; Write-Host "FAIL  $label  得到=[$got] 应为=[$want]" -ForegroundColor Red }
        else { Write-Host "ok    $label" -ForegroundColor DarkGray }
    }
    Check '解析 G'          ([KeyLoop.KeyNames]::Parse(' g ')) 0x47
    Check '解析 1'          ([KeyLoop.KeyNames]::Parse('1'))   0x31
    Check '解析 Space'      ([KeyLoop.KeyNames]::Parse('Space')) 0x20
    Check '解析 Esc'        ([KeyLoop.KeyNames]::Parse('esc')) 0x1B
    Check '解析 方向上'     ([KeyLoop.KeyNames]::Parse('Up'))   0x26
    Check '解析 F12'        ([KeyLoop.KeyNames]::Parse('F12'))  0x7B
    Check '解析 逗号键'     ([KeyLoop.KeyNames]::Parse('Comma')) 0xBC
    Check '解析 小键盘5'   ([KeyLoop.KeyNames]::Parse('numpad5')) 0x65
    Check '显示 0x31'       ([KeyLoop.KeyNames]::ToName(0x31)) '1'
    Check '显示 0xBC'       ([KeyLoop.KeyNames]::ToName(0xBC)) 'Comma'
    Check '显示 0x25'       ([KeyLoop.KeyNames]::ToName(0x25)) 'Left'
    Check '显示 0x47'       ([KeyLoop.KeyNames]::ToName(0x47)) 'G'
    $threw = $false
    try { $null = [KeyLoop.KeyNames]::Parse('NoSuchKey') } catch { $threw = $true }
    Check '未知键名应报错'  $threw 'True'
    foreach ($n in 'G','X','F12','1','V','Space','Tab','Up','Down','Left','Right','Esc','Enter','Home','End','PgUp','PgDn','Insert','Delete','Comma','Period','Shift','NumPad5') {
        $v = [KeyLoop.KeyNames]::Parse($n)
        Check "往返 $n" ([KeyLoop.KeyNames]::Parse([KeyLoop.KeyNames]::ToName($v))) $v
    }
    $bad = $false
    try { $null = [KeyLoop.KeyNames]::Parse('') } catch { $bad = $true }
    Check '空键名应报错'    $bad 'True'
    Write-Host ''
    if ($fail -gt 0) { Write-Host "自检失败：$fail 项" -ForegroundColor Red } else { Write-Host "自检全部通过" -ForegroundColor Green }
    exit $fail
}

# ================= 同一时间只开一个窗口 =================
# 已经有一个 KeyLoop 在运行时，把它显示出来并提到前面，然后退出，避免两个实例同时发键
$script:instanceMutex = $null
$createdNew = $true
try {
    $script:instanceMutex = New-Object -TypeName System.Threading.Mutex -ArgumentList $true, 'Local\KeyLoop.SingleInstance', ([ref]$createdNew)
} catch { $script:instanceMutex = $null }
if (-not $createdNew) {
    $null = [KeyLoop.Native]::BringToFront('KeyLoop 按键循环')
    exit 0
}

# ================= 界面 =================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$settingsPath = Join-Path $PSScriptRoot 'settings.json'
$script:extHwnd = [IntPtr]::Zero   # 上一个获得焦点的"别的程序"窗口，用于点"开始"后切回游戏

function ConvertTo-Vk([string]$text, [string]$what) {
    $t = $text.Trim()
    if ($t -eq '' -or $t -eq '无' -or $t -ieq 'none') { return 0 }   # 0 = 不启用这个热键
    try { return [KeyLoop.KeyNames]::Parse($t) }
    catch { throw "「$what」无法识别的按键: $t" }
}

function Read-Number($box, [string]$what, [int]$min, [int]$max) {
    $v = 0
    if (-not [int]::TryParse($box.Text.Trim(), [ref]$v)) { throw "「$what」需要填 $min ~ $max 的数字" }
    if ($v -lt $min -or $v -gt $max) { throw "「$what」需要填 $min ~ $max 的数字" }
    return $v
}

function Get-UiConfig {
    $names = @($ui.seq.Text -split '[,\s]+' | Where-Object { $_.Trim() })
    if ($names.Count -eq 0) { throw '循环按键不能为空' }
    $seqVk = [int[]]@($names | ForEach-Object { ConvertTo-Vk $_ '循环按键' })
    $start = ConvertTo-Vk $ui.start.Text '开始键'
    $stop  = ConvertTo-Vk $ui.stop.Text  '停止键'
    $panic = ConvertTo-Vk $ui.panic.Text '紧急停止键'
    $cfg = [ordered]@{
        Sequence   = $seqVk
        StartVk    = $start
        StopVk     = $stop
        PanicVk    = $panic
        DelayMs    = Read-Number $ui.delay '每键间隔' 0 5000
        HoldMs     = Read-Number $ui.hold  '按键按住' 0 1000
        StopHoldMs = Read-Number $ui.stopHold '停止后补按' 0 5000
    }
    foreach ($p in @(@('开始键', $start), @('停止键', $stop), @('紧急停止键', $panic))) {
        if ($p[1] -ne 0 -and $seqVk -contains $p[1]) { throw "循环按键里不能包含「$($p[0])」" }
    }
    if ($start -eq 0 -and $stop -eq 0) { throw '开始键和停止键不能都设为"无"' }
    return $cfg
}

function Apply-Config($cfg) {
    $e = [KeyLoop.Engine]
    $e::Sequence   = $cfg.Sequence
    $e::StartVk    = $cfg.StartVk
    $e::StopVk     = $cfg.StopVk
    $e::PanicVk    = $cfg.PanicVk
    $e::DelayMs    = $cfg.DelayMs
    $e::HoldMs     = $cfg.HoldMs
    $e::StopHoldMs = $cfg.StopHoldMs
}

function Save-Settings {
    try {
        $null = Get-UiConfig   # 只有设置合法时才保存
        $o = [ordered]@{
            sequence   = $ui.seq.Text
            startKey   = $ui.start.Text
            stopKey    = $ui.stop.Text
            panicKey   = $ui.panic.Text
            delayMs    = [int]$ui.delay.Text
            holdMs     = [int]$ui.hold.Text
            stopHoldMs = [int]$ui.stopHold.Text
            topmost    = [bool]$ui.topmost.Checked
        }
        $o | ConvertTo-Json | Out-File -FilePath $settingsPath -Encoding UTF8
    } catch { }
}

function Load-Settings {
    if (-not (Test-Path $settingsPath)) { return }
    try {
        $o = Get-Content -Raw -Encoding UTF8 $settingsPath | ConvertFrom-Json
        $names = $o.PSObject.Properties.Name
        if ($names -contains 'sequence')   { $ui.seq.Text     = [string]$o.sequence }
        if ($names -contains 'startKey')   { $ui.start.Text   = [string]$o.startKey }
        if ($names -contains 'stopKey')    { $ui.stop.Text    = [string]$o.stopKey }
        if ($names -contains 'panicKey')   { $ui.panic.Text   = [string]$o.panicKey }
        if ($names -contains 'delayMs')    { $ui.delay.Text   = [string]$o.delayMs }
        if ($names -contains 'holdMs')     { $ui.hold.Text    = [string]$o.holdMs }
        if ($names -contains 'stopHoldMs') { $ui.stopHold.Text = [string]$o.stopHoldMs }
        if ($names -contains 'topmost')    { $ui.topmost.Checked = [bool]$o.topmost }
    } catch { }
}

try {
    $font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $smallFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.25)
    $boldFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    $gray = [System.Drawing.Color]::Gray

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'KeyLoop 按键循环'
    $form.ClientSize = New-Object System.Drawing.Size(430, 316)
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.StartPosition = 'CenterScreen'
    $form.Font = $font

    $ui = @{}
    function New-Label([string]$text, [int]$x, [int]$y, [int]$w) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y)
        $l.Size = New-Object System.Drawing.Size($w, 23); $l.TextAlign = 'MiddleLeft'
        $form.Controls.Add($l); return $l
    }
    function New-Box([int]$x, [int]$y, [int]$w) {
        $t = New-Object System.Windows.Forms.TextBox
        $t.Location = New-Object System.Drawing.Point($x, $y)
        $t.Size = New-Object System.Drawing.Size($w, 23)
        $form.Controls.Add($t); return $t
    }
    function New-Button([string]$text, [int]$x, [int]$w) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $text; $b.Location = New-Object System.Drawing.Point($x, 212)
        $b.Size = New-Object System.Drawing.Size($w, 32)
        $form.Controls.Add($b); return $b
    }

    $null = New-Label '循环按键'      15  18 78
    $ui.seq = New-Box 95 18 190
    $h = New-Label '多个键用逗号隔开' 292 18 125
    $h.ForeColor = $gray; $h.Font = $smallFont

    $null = New-Label '开始键' 15 55 78
    $ui.start = New-Box 95 55 70
    $null = New-Label '停止键' 180 55 58
    $ui.stop = New-Box 243 55 70

    $null = New-Label '紧急停止键' 15 92 78
    $ui.panic = New-Box 95 92 70
    $h = New-Label '按下立刻停，不补按' 175 92 245
    $h.ForeColor = $gray; $h.Font = $smallFont

    $null = New-Label '每键间隔' 15 129 78
    $ui.delay = New-Box 95 129 60
    $h = New-Label '毫秒' 160 129 36; $h.Font = $smallFont
    $null = New-Label '按键按住' 200 129 70
    $ui.hold = New-Box 272 129 60
    $h = New-Label '毫秒' 336 129 40; $h.Font = $smallFont

    $null = New-Label '停止后补按' 15 166 78
    $ui.stopHold = New-Box 95 166 60
    $h = New-Label '毫秒(0 表示不补按)' 160 166 250; $h.ForeColor = $gray; $h.Font = $smallFont

    $ui.apply   = New-Button '应用设置' 15 92
    $ui.startBtn = New-Button '开始' 117 92
    $ui.stopBtn  = New-Button '停止' 219 92
    $ui.adminBtn = New-Button '以管理员重启' 321 94

    $ui.status = New-Object System.Windows.Forms.Label
    $ui.status.Location = New-Object System.Drawing.Point(15, 256)
    $ui.status.Size = New-Object System.Drawing.Size(400, 22)
    $ui.status.TextAlign = 'MiddleLeft'
    $ui.status.Font = $boldFont
    $ui.status.ForeColor = [System.Drawing.Color]::DimGray
    $form.Controls.Add($ui.status)

    $ui.topmost = New-Object System.Windows.Forms.CheckBox
    $ui.topmost.Text = '窗口置顶'
    $ui.topmost.Location = New-Object System.Drawing.Point(15, 283)
    $ui.topmost.AutoSize = $true
    $ui.topmost.Checked = $true
    $form.Controls.Add($ui.topmost)

    $h = New-Label '点键位输入框后直接按键盘，即可填入该键' 150 283 265
    $h.ForeColor = $gray; $h.Font = $smallFont; $h.TextAlign = 'MiddleRight'

    # ---- 默认值 ----
    $ui.seq.Text = '1,V'
    $ui.start.Text = 'G'
    $ui.stop.Text = 'X'
    $ui.panic.Text = 'F12'
    $ui.delay.Text = '10'
    $ui.hold.Text = '0'
    $ui.stopHold.Text = '30'

    # ---- 事件 ----
    # 键位输入框：按哪个键就填哪个键
    $keyCapture = {
        param($s, $e)
        $e.SuppressKeyPress = $true
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::None) { return }
        $s.Text = [KeyLoop.KeyNames]::ToName([int]$e.KeyCode)
    }
    foreach ($b in $ui.start, $ui.stop, $ui.panic) { $b.Add_KeyDown($keyCapture) }

    # 在输入框里打字时，暂不响应热键(免得打 G 就开始循环)
    $pauseOn = { [KeyLoop.Engine]::HotkeysPaused = $true }
    $pauseOff = { [KeyLoop.Engine]::HotkeysPaused = $false }
    foreach ($b in $ui.start, $ui.stop, $ui.panic, $ui.seq) {
        $b.Add_Enter($pauseOn); $b.Add_Leave($pauseOff)
    }

    # 数字框只允许输入数字
    $digitsOnly = {
        param($s, $e)
        $e.Handled = -not ([char]::IsControl($e.KeyChar) -or [char]::IsDigit($e.KeyChar))
    }
    foreach ($b in $ui.delay, $ui.hold, $ui.stopHold) { $b.Add_KeyPress($digitsOnly) }

    $ui.topmost.Add_CheckedChanged({ $this.FindForm().TopMost = $this.Checked })

    $ui.apply.Add_Click({
        try {
            Apply-Config (Get-UiConfig)
            Save-Settings
            if (-not [KeyLoop.Engine]::Running) { [KeyLoop.Engine]::StatusText = '设置已应用' }
        } catch {
            [System.Windows.Forms.MessageBox]::Show($this.FindForm(), "设置没有生效：`n`n" + $_.Exception.Message, 'KeyLoop', 'OK', 'Warning') | Out-Null
        }
    })

    # 点"开始"：先把焦点切回上一个窗口(通常是游戏)，再开始循环
    $ui.startBtn.Add_Click({
        if ([KeyLoop.Engine]::Running) { return }
        if ($script:extHwnd -ne [IntPtr]::Zero) {
            $null = [KeyLoop.Native]::SetForegroundWindow($script:extHwnd)
            $until = (Get-Date).AddMilliseconds(400)
            while ((Get-Date) -lt $until -and [KeyLoop.Native]::IsSelfForeground()) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 20
            }
        }
        if ([KeyLoop.Native]::IsSelfForeground()) {
            [KeyLoop.Engine]::StatusText = '请先点一下游戏窗口，再按开始键'
        } else {
            [KeyLoop.Engine]::RequestStart()
        }
    })

    $ui.stopBtn.Add_Click({ [KeyLoop.Engine]::RequestStop() })

    $ui.adminBtn.Add_Click({
        try {
            # 先放开"只开一个"的占用，否则新进程会以为自己重复启动而直接退出
            if ($script:instanceMutex) { try { $script:instanceMutex.ReleaseMutex() } catch { } }
            Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Admin"
            $this.FindForm().Close()
        } catch {
            # 玩家取消了 UAC 弹窗：把占用拿回来，本窗口继续用
            if ($script:instanceMutex) { try { $null = $script:instanceMutex.WaitOne(0) } catch { } }
        }
    })

    # 界面定时器：刷新状态文字；记住上一个获得焦点的别的程序窗口
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 150
    $timer.Add_Tick({
        $native = [KeyLoop.Native]
        $fg = $native::GetForegroundWindow()
        if ($fg -ne [IntPtr]::Zero -and -not $native::BelongsToThisProcess($fg)) { $script:extHwnd = $fg }

        $eng = [KeyLoop.Engine]
        if ($eng::Running -and $eng::StatusText -like '已暂停*') {
            $t = "‖ " + $eng::StatusText
            $c = [System.Drawing.Color]::DarkOrange
        } elseif ($eng::Running) {
            $t = "● 运行中 · 已发送 $($eng::PressCount) 次按键"
            $c = [System.Drawing.Color]::Green
        } else {
            $t = "○ " + $eng::StatusText
            $c = [System.Drawing.Color]::DimGray
        }
        if ($ui.status.Text -ne $t) { $ui.status.Text = $t }
        if ($ui.status.ForeColor -ne $c) { $ui.status.ForeColor = $c }
    })

    $form.Add_FormClosing({ [KeyLoop.Engine]::Shutdown(); Save-Settings })

    # ---- 启动 ----
    Load-Settings
    $form.TopMost = $ui.topmost.Checked
    try { Apply-Config (Get-UiConfig) } catch { }   # 存档不合法时沿用内置默认值
    [KeyLoop.Engine]::StartWorker()
    $timer.Start()
    $form.Add_Shown({
        # 用"以管理员重启"启动时，窗口会被系统的启动参数隐藏起来(进程还在跑，但看不到窗口)。
        # 这里再显示一次，把这种情况纠正过来。
        $null = [KeyLoop.Native]::ShowWindow($this.Handle, 5)   # SW_SHOW
        $this.Activate()
        # 焦点放在"开始"按钮上而不是输入框里，这样一打开就能用 G 键
        $this.ActiveControl = $ui.startBtn
    })
    [System.Windows.Forms.Application]::Run($form)
    # 窗口关闭后直接结束进程，不在后台留下 powershell.exe
    [Environment]::Exit(0)
}
catch {
    [System.Windows.Forms.MessageBox]::Show("KeyLoop 启动失败：`n`n" + $_.Exception.Message, 'KeyLoop', 'OK', 'Error') | Out-Null
}
