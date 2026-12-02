using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Windows.Automation;
using System.Runtime.InteropServices;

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
            var fg = GetForegroundWindow();
            uint fgPid;
            uint fgThread = GetWindowThreadProcessId(fg, out fgPid);
            uint self = GetCurrentThreadId();
            bool attached = false;
            if (fgThread != 0 && fgThread != self) attached = AttachThreadInput(self, fgThread, true);
            BringWindowToTop(hwnd);
            SetForegroundWindow(hwnd);
            if (attached) AttachThreadInput(self, fgThread, false);
            Thread.Sleep(250);
        } catch { }
    }
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, int dx, int dy, int data, int extra);
    const uint MOUSEEVENTF_LEFTDOWN = 0x02, MOUSEEVENTF_LEFTUP = 0x04;

    static int TargetPid() {
        try {
            if (System.IO.File.Exists("C:\\lane\\app.pid")) {
                var text = System.IO.File.ReadAllText("C:\\lane\\app.pid").Trim();
                int pid;
                if (int.TryParse(text, out pid)) return pid;
            }
        } catch { }
        return 0;
    }

    static AutomationElement FindWindow(string titlePart) {
        int pid = TargetPid();
        var root = AutomationElement.RootElement;
        AutomationElement titleMatch = null;
        foreach (AutomationElement win in root.FindAll(TreeScope.Children, Condition.TrueCondition)) {
            try {
                if (!win.Current.Name.Contains(titlePart)) continue;
                if (pid != 0) {
                    if (win.Current.ProcessId == pid) return win;
                } else if (titleMatch == null) {
                    titleMatch = win;
                }
            } catch { }
        }
        return titleMatch;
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
        foreach (var w in Widgets(win)) {
            bool match = prefix ? w.Name.StartsWith(name) : w.Name == name;
            if (match) return w.El;
        }
        return null;
    }

    static bool InvokeOrClickAt(AutomationElement el) {
        // Patterns first: Invoke/Toggle/Select reach the widget without depending on
        // window focus or cursor position, which coordinate clicks cannot survive.
        object pat;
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
            var r = el.Current.BoundingRectangle;
            if (r.Width > 0 && r.Height > 0 && r.X >= -32000) {
                int x = (int)(r.X + r.Width / 2), y = (int)(r.Y + r.Height / 2);
                SetCursorPos(x, y);
                Thread.Sleep(150);
                mouse_event(MOUSEEVENTF_LEFTDOWN, 0, 0, 0, 0);
                Thread.Sleep(60);
                mouse_event(MOUSEEVENTF_LEFTUP, 0, 0, 0, 0);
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
                    var win = FindWindow(titlePart);
                    if (win == null) { Console.WriteLine("no-window"); return 1; }
                    Foreground(win);
                    var el = Find(win, args[1], prefix);
                    if (el != null && InvokeOrClickAt(el)) return 0;
                    Console.WriteLine("nothing clickable named " + args[1]);
                    return 1;
                }
                case "type": {
                    var win = FindWindow(titlePart);
                    if (win == null) { Console.WriteLine("no-window"); return 1; }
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
                    object vpat;
                    if (el.TryGetCurrentPattern(ValuePattern.Pattern, out vpat)) {
                        try {
                            ((ValuePattern)vpat).SetValue(args[2]);
                            return 0;
                        } catch { }
                    }
                    System.Windows.Forms.SendKeys.SendWait("^(a)");
                    Thread.Sleep(100);
                    var sb = new System.Text.StringBuilder();
                    foreach (var ch in args[2]) {
                        if ("+^%~(){}[]".IndexOf(ch) >= 0) sb.Append('{').Append(ch).Append('}');
                        else sb.Append(ch);
                    }
                    System.Windows.Forms.SendKeys.SendWait(sb.ToString());
                    Thread.Sleep(200);
                    return 0;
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
