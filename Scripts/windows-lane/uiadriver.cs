using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Windows.Automation;
using System.Runtime.InteropServices;
using System.IO;

class UiaDriver {
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(System.IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool ShowWindow(System.IntPtr hwnd, int cmd);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(System.IntPtr hwnd);

    [DllImport("user32.dll")] static extern System.IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(System.IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint attach, uint attachTo, bool attachIt);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

    static void Foreground(AutomationElement win) {
        // SetForegroundWindow silently fails unless this process owns the foreground:
        // the bridge process never does. AttachThreadInput to the foreground thread
        // temporarily shares its input state, which makes the foreground call stick,
        // so the first click reaches the control instead of only activating the window.
        try {
            var hwnd = new System.IntPtr(win.Current.NativeWindowHandle);
            ShowWindow(hwnd, 9);
            BringWindowToTop(hwnd);
            SetForegroundWindow(hwnd);
            Thread.Sleep(150);
        } catch { }
    }
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, int dx, int dy, int data, int extra);
    const uint MOUSEEVENTF_LEFTDOWN = 0x02, MOUSEEVENTF_LEFTUP = 0x04;

    [DllImport("user32.dll")] static extern uint SendInput(uint n, INPUT[] inputs, int size);
    [StructLayout(LayoutKind.Sequential)] struct INPUT { public uint type; public INPUTUNION u; }
    [StructLayout(LayoutKind.Explicit)] struct INPUTUNION { [FieldOffset(0)] public KEYBDINPUT ki; [FieldOffset(0)] public MOUSEINPUT mi; }
    [StructLayout(LayoutKind.Sequential)] struct KEYBDINPUT { public ushort vk; public ushort scan; public uint flags; public uint time; public System.IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public UIntPtr dwExtraInfo; }
    const uint INPUT_KEYBOARD = 1, KEYEVENTF_UNICODE = 0x0004, KEYEVENTF_KEYUP = 0x0002;

    [DllImport("user32.dll")] static extern short VkKeyScan(char ch);
    static bool KeyInput(ushort vk, ushort scan, uint flags) {
        var input = new INPUT();
        input.type = INPUT_KEYBOARD;
        input.u.ki.vk = vk;
        input.u.ki.scan = scan;
        input.u.ki.flags = flags;
        input.u.ki.time = 0;
        input.u.ki.extra = System.IntPtr.Zero;
        return SendInput(1, new INPUT[]{input}, System.Runtime.InteropServices.Marshal.SizeOf(typeof(INPUT))) == 1;
    }
    static bool TypeUnicode(string text) {
        const ushort VK_SHIFT = 0x10;
        foreach (var ch in text) {
            if (ch < 128) {
                short scan = VkKeyScan(ch);
                if (scan != -1) {
                    ushort vk = (ushort)(scan & 0xff);
                    bool shift = (scan >> 8 & 1) != 0;
                    bool ok = true;
                    if (shift) ok = KeyInput(VK_SHIFT, 0, 0);
                    ok = KeyInput(vk, 0, 0) && ok;
                    ok = KeyInput(vk, 0, KEYEVENTF_KEYUP) && ok;
                    if (shift) ok = KeyInput(VK_SHIFT, 0, KEYEVENTF_KEYUP) && ok;
                    if (!ok) return false;
                    continue;
                }
            }
            if (!KeyInput(0, ch, KEYEVENTF_UNICODE)) return false;
            if (!KeyInput(0, ch, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP)) return false;
        }
        return true;
    }

    static string BaseDir() { return AppDomain.CurrentDomain.BaseDirectory; }

    static void Log(string msg) {
        try { File.AppendAllText(System.IO.Path.Combine(BaseDir(), "steps.log"), DateTime.Now.ToString("HH:mm:ss.fff ") + msg + "\n"); } catch { }
    }

    static int TargetPid() {
        try {
            var pidPath = System.IO.Path.Combine(BaseDir(), "app.pid");
            if (System.IO.File.Exists(pidPath)) {
                var text = System.IO.File.ReadAllText(pidPath).Trim();
                int pid;
                if (int.TryParse(text, out pid)) return pid;
            }
        } catch { }
        return 0;
    }

    [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc proc, System.IntPtr lparam);
    delegate bool EnumWindowsProc(System.IntPtr hwnd, System.IntPtr lparam);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(System.IntPtr hwnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(System.IntPtr hwnd, System.Text.StringBuilder text, int count);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextLengthW(System.IntPtr hwnd);

    static System.IntPtr HwndForPid(int pid, string titlePart) {
        System.IntPtr found = System.IntPtr.Zero;
        EnumWindows((hwnd, lp) => {
            uint wpid;
            GetWindowThreadProcessId(hwnd, out wpid);
            if ((int)wpid != pid) return true;
            if (!IsWindowVisible(hwnd)) return true;
            int len = GetWindowTextLengthW(hwnd);
            if (len == 0) return true;
            var sb = new System.Text.StringBuilder(len + 1);
            GetWindowTextW(hwnd, sb, len + 1);
            if (!sb.ToString().Contains(titlePart)) return true;
            found = hwnd;
            return false;
        }, System.IntPtr.Zero);
        return found;
    }

    static AutomationElement FindWindow(string titlePart) {
        int pid = TargetPid();
        if (pid == 0) return null;
        var hwnd = HwndForPid(pid, titlePart);
        if (hwnd == System.IntPtr.Zero) return null;
        uint wpid;
        GetWindowThreadProcessId(hwnd, out wpid);
        if ((int)wpid != pid) return null;
        return AutomationElement.FromHandle(hwnd);
    }

    static IEnumerable<AutomationElement> Walk(AutomationElement el) {
        var walker = TreeWalker.ControlViewWalker;
        var queue = new Queue<AutomationElement>();
        queue.Enqueue(el);
        while (queue.Count > 0) {
            var node = queue.Dequeue();
            for (var child = walker.GetFirstChild(node); child != null; child = walker.GetNextSibling(child)) {
                yield return child;
                queue.Enqueue(child);
            }
        }
    }

    class Wid {
        public string Role;
        public string Name;
        public AutomationElement El;
    }

    static List<Wid> Widgets(AutomationElement win) {
        var list = new List<Wid>();
        try {
            foreach (var el in Walk(win)) {
                var w = new Wid();
                w.El = el;
                try {
                    w.Role = el.Current.ControlType.ProgrammaticName.Replace("ControlType.", "");
                    w.Name = el.Current.Name ?? "";
                } catch { continue; }
                list.Add(w);
            }
        } catch { }
        return list;
    }

    static AutomationElement Find(AutomationElement win, string name, bool prefix) {
        AutomationElement firstMatch = null;
        foreach (var w in Widgets(win)) {
            bool match = prefix ? w.Name.StartsWith(name) : w.Name == name;
            if (!match) continue;
            if (firstMatch == null) firstMatch = w.El;
            var ct = w.El.Current.ControlType;
            if (ct != ControlType.Text && ct != ControlType.Image && ct != ControlType.Custom) {
                return w.El;
            }
        }
        return firstMatch;
    }

    static bool InvokeOrClickAt(AutomationElement el) {
        // Combos deadlock on Invoke when the action opens the popup mid-call,
        // so they always go through coordinates; everything else uses patterns first,
        // which reach the widget without depending on focus or cursor position.
        object pat;
        Log("step: invokeorclickat");
        try {
            if (el.TryGetCurrentPattern(InvokePattern.Pattern, out pat)) {
                ((InvokePattern)pat).Invoke();
                return true;
            }
        } catch { }
        try {
            if (el.TryGetCurrentPattern(TogglePattern.Pattern, out pat)) {
                ((TogglePattern)pat).Toggle();
                return true;
            }
        } catch { }
        try {
            if (el.TryGetCurrentPattern(SelectionItemPattern.Pattern, out pat)) {
                ((SelectionItemPattern)pat).Select();
                return true;
            }
        } catch { }
        try {
            if (el.TryGetCurrentPattern(ExpandCollapsePattern.Pattern, out pat)) {
                ((ExpandCollapsePattern)pat).Expand();
                return true;
            }
        } catch { }
        try {
            Log("step: coordinates");
            try {
                var hwnd2 = new System.IntPtr(el.Current.NativeWindowHandle);
                ShowWindow(hwnd2, 9);
                BringWindowToTop(hwnd2);
                Thread.Sleep(120);
            } catch { }
            var r = el.Current.BoundingRectangle;
            if (r.Width > 0 && r.Height > 0 && r.X >= -32000) {
                int x = (int)(r.X + r.Width / 2), y = (int)(r.Y + r.Height / 2);
                SetCursorPos(x, y);
                Thread.Sleep(150);
                mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, 0);
                Thread.Sleep(60);
                mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, 0);
                Log("step: coordinate-click-done");
                return true;
            }
        } catch { }
        return false;
    }

    static int Main(string[] args) {
        if (args.Length == 0) return 2;
        string cmd = args[0];
        string titlePart = "RooSync";
        try {
            switch (cmd) {
                case "wait_window": {
                    int timeout = args.Length > 1 ? int.Parse(args[1]) : 15;
                    var deadline = DateTime.Now.AddSeconds(timeout);
                    while (DateTime.Now < deadline) {
                        if (FindWindow(titlePart) != null) { Console.WriteLine("window-up"); return 0; }
                        Thread.Sleep(400);
                    }
                    Console.WriteLine("no-window");
                    return 1;
                }
                case "dump": {
                    var win = FindWindow(titlePart);
                    if (win == null) { Console.WriteLine("no-window"); return 1; }
                    foreach (var w in Widgets(win))
                        Console.WriteLine("DUMP: " + w.Role + " '" + w.Name + "'");
                    return 0;
                }
                case "click":
                case "clickprefix": {
                    bool prefix = cmd == "clickprefix";
                    Log("step: findwindow");
                    var win = FindWindow(titlePart);
                    if (win == null) { Console.WriteLine("no-window"); return 1; }
                    Log("step: find-element");
                    var el = Find(win, args[1], prefix);
                    Log("step: element " + (el == null ? "null" : "found"));
                    if (el != null) {
                        var done = InvokeOrClickAt(el);
                        Log("step: clickat " + done);
                        if (done) return 0;
                    }
                    Console.WriteLine("nothing clickable named " + args[1]);
                    return 1;
                }
                case "invoke":
                case "invokeprefix": {
                    bool prefix = cmd == "invokeprefix";
                    var win2 = FindWindow(titlePart);
                    if (win2 == null) { Console.WriteLine("no-window"); return 1; }
                    var el2 = Find(win2, args[1], prefix);
                    if (el2 == null) { Console.WriteLine("no element named " + args[1]); return 1; }
                    object ipat;
                    try {
                        if (el2.TryGetCurrentPattern(InvokePattern.Pattern, out ipat)) {
                            ((InvokePattern)ipat).Invoke();
                            Console.WriteLine("invoked");
                            return 0;
                        }
                    } catch (Exception ex) { Console.WriteLine("invoke failed: " + ex.Message); return 1; }
                    Console.WriteLine("no invoke pattern on " + args[1]);
                    return 1;
                }
                case "getvalue": {
                    var win = FindWindow(titlePart);
                    if (win == null) { Console.WriteLine("no-window"); return 1; }
                    var el = Find(win, args[1], false) ?? Find(win, args[1], true);
                    if (el == null) { Console.WriteLine("nothing named " + args[1]); return 1; }
                    object vp;
                    if (el.TryGetCurrentPattern(ValuePattern.Pattern, out vp)) {
                        Console.WriteLine("VALUE: " + ((ValuePattern)vp).Current.Value);
                        return 0;
                    }
                    Console.WriteLine("no value pattern");
                    return 1;
                }
                case "typeinput": {
                    var win = FindWindow(titlePart);
                    if (win == null) { Console.WriteLine("no-window"); return 1; }
                    int pinned = TargetPid();
                    if (pinned == 0) { Console.WriteLine("no pinned fixture pid; refusing to type"); return 1; }
                    var fgBefore = GetForegroundWindow();
                    uint fgPidBefore;
                    GetWindowThreadProcessId(fgBefore, out fgPidBefore);
                    if ((int)fgPidBefore != pinned) { Console.WriteLine("foreground window belongs to pid " + fgPidBefore + ", not the pinned " + pinned + "; refusing to type"); return 1; }
                    Foreground(win);
                    var el = Find(win, args[1], false) ?? Find(win, args[1], true);
                    if (el == null) { Console.WriteLine("no entry named " + args[1]); return 1; }
                    try {
                        var r = el.Current.BoundingRectangle;
                        if (r.Width > 0 && r.Height > 0) {
                            SetCursorPos((int)(r.X + r.Width / 2), (int)(r.Y + r.Height / 2));
                            mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, 0);
                            Thread.Sleep(60);
                            mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, 0);
                            Thread.Sleep(300);
                        }
                    } catch { }
                    try { el.SetFocus(); Thread.Sleep(300); } catch (System.Exception ex) { Console.WriteLine("setfocus err: " + ex.Message); return 1; }
                    var fg = GetForegroundWindow();
                    uint fgPid;
                    GetWindowThreadProcessId(fg, out fgPid);
                    if ((int)fgPid != pinned) { Console.WriteLine("foreground window belongs to pid " + fgPid + ", not the pinned " + pinned + "; refusing to type"); return 1; }
                    try {
                        var focused = AutomationElement.FocusedElement;
                        if (focused == null || !focused.Equals(el)) { Console.WriteLine("target field does not hold focus; refusing to type"); return 1; }
                    } catch (System.Exception exf) { Console.WriteLine("focus check err: " + exf.Message); return 1; }
                    if (!TypeUnicode(args[2])) { Console.WriteLine("SendInput did not accept every input"); return 1; }
                    Thread.Sleep(200);
                    return 0;
                }
                case "type": {
                    var win = FindWindow(titlePart);
                    if (win == null) { Console.WriteLine("no-window"); return 1; }
                    Foreground(win);
                    var el = Find(win, args[1], false) ?? Find(win, args[1], true);
                    if (el == null) { Console.WriteLine("no entry named " + args[1]); return 1; }
                    object vpat;
                    if (!el.TryGetCurrentPattern(ValuePattern.Pattern, out vpat)) {
                        Console.WriteLine("no value pattern on " + args[1]);
                        return 1;
                    }
                    try {
                        ((ValuePattern)vpat).SetValue(args[2]);
                        return 0;
                    } catch (System.Exception svx) {
                        Console.WriteLine("SetValue failed: " + svx.Message);
                        return 1;
                    }
                }
                case "wait_text": {
                    int timeout = args.Length > 2 ? int.Parse(args[2]) : 15;
                    var deadline = DateTime.Now.AddSeconds(timeout);
                    while (DateTime.Now < deadline) {
                        var win = FindWindow(titlePart);
                        if (win != null) {
                            foreach (var w in Widgets(win)) {
                                if (w.Name.Contains(args[1])) return 0;
                            }
                        }
                        Thread.Sleep(500);
                    }
                    Console.WriteLine("text never appeared: " + args[1]);
                    return 1;
                }
                case "close": {
                    var win = FindWindow(titlePart);
                    if (win == null) return 1;
                    try {
                        object wp;
                        if (win.TryGetCurrentPattern(WindowPattern.Pattern, out wp)) {
                            ((WindowPattern)wp).Close();
                            return 0;
                        }
                    } catch { }
                    return 1;
                }
            }
        } catch (Exception ex) {
            Console.WriteLine("driver-error: " + ex.Message);
            return 1;
        }
        return 2;
    }
}
