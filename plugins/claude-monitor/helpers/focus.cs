// 切到某个 Claude 进程所在的终端标签。用法：cm_focus.exe PID
// 或 cm_focus.exe --seen PID...：不切换，返回 0x40000000 | 位图，第 n 位表示第 n 个会话正显示在前台。
// 退出码：0 已定位到标签或独立窗口，2 只找到所属窗口，1 没找到。
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Automation;

static class Focus {
  delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("kernel32", SetLastError = true)] static extern bool AttachConsole(uint pid);
  [DllImport("kernel32")] static extern bool FreeConsole();
  [DllImport("kernel32")] static extern IntPtr GetConsoleWindow();
  [DllImport("kernel32", CharSet = CharSet.Unicode)] static extern uint GetConsoleTitleW(StringBuilder s, uint n);
  [DllImport("kernel32", CharSet = CharSet.Unicode)] static extern bool SetConsoleTitleW(string s);
  [DllImport("user32")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32")] static extern bool IsIconic(IntPtr h);
  [DllImport("user32")] static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32")] static extern IntPtr GetWindow(IntPtr h, uint n);
  [DllImport("user32")] static extern int GetWindowTextLengthW(IntPtr h);
  [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct Entry { public uint size, usage, pid; public IntPtr heap; public uint module, threads, parent; public int pri; public uint flags;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string exe; }
  [DllImport("kernel32")] static extern IntPtr CreateToolhelp32Snapshot(uint f, uint p);
  [DllImport("kernel32", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr h, ref Entry e);
  [DllImport("kernel32", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr h, ref Entry e);
  [DllImport("kernel32")] static extern bool CloseHandle(IntPtr h);

  class Tab { public IntPtr window; public AutomationElement item; }

  static string Class(IntPtr h) { var s = new StringBuilder(128); GetClassNameW(h, s, 128); return s.ToString(); }
  static string Title() { var s = new StringBuilder(4096); GetConsoleTitleW(s, 4096); return s.ToString(); }

  // 去掉 Claude 放在标题开头、会不停变化的状态符号。
  static string Plain(string s) {
    int i = 0;
    while (i < s.Length && !char.IsLetterOrDigit(s[i]) && s[i] != '/' && s[i] != '\\') i++;
    return s.Substring(i).Trim();
  }

  static List<Tab> Tabs() {
    var tabs = new List<Tab>();
    var kind = new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.TabItem);
    EnumWindows((h, l) => {
      if (IsWindowVisible(h) && Class(h) == "CASCADIA_HOSTING_WINDOW_CLASS")
        try { foreach (AutomationElement e in AutomationElement.FromHandle(h).FindAll(TreeScope.Descendants, kind)) tabs.Add(new Tab { window = h, item = e }); }
        catch (ElementNotAvailableException) { }
      return true;
    }, IntPtr.Zero);
    return tabs;
  }

  static List<Tab> Match(List<Tab> tabs, Predicate<string> test) {
    return tabs.FindAll(t => { try { return test(t.item.Current.Name); } catch (ElementNotAvailableException) { return false; } });
  }

  static Tab Find(uint pid, out IntPtr own) {
    own = IntPtr.Zero;
    if (!AttachConsole(pid)) return null;
    try {
      own = GetConsoleWindow();
      if (own != IntPtr.Zero && !(IsWindowVisible(own) && Class(own) == "ConsoleWindowClass")) own = IntPtr.Zero;
      if (own != IntPtr.Zero) return null;
      var tabs = Tabs();
      if (tabs.Count == 0) return null;
      string title = Title(), plain = Plain(title);
      if (plain != "") {
        var same = Match(tabs, n => Plain(n) == plain);
        if (same.Count == 1) return same[0];
      }
      // 重名：短暂写入唯一标记，再还原。Claude 忙碌时会改写标题，所以重复写。
      string mark = "cm-" + Guid.NewGuid().ToString("N");
      try {
        for (int i = 0; i < 25; i++) {
          SetConsoleTitleW(mark);
          Thread.Sleep(20);
          var hit = Match(tabs, n => n.Contains(mark));
          if (hit.Count == 1) return hit[0];
        }
      } finally { SetConsoleTitleW(title); }
      return null;
    } finally { FreeConsole(); }
  }

  static void Raise(IntPtr h) {
    if (IsIconic(h)) ShowWindow(h, 9);
    for (int i = 0; i < 5 && GetForegroundWindow() != h; i++) { SetForegroundWindow(h); Thread.Sleep(30); }
  }

  // 其他终端或编辑器：沿父进程找到第一个有主窗口的程序。
  static IntPtr Owner(uint pid) {
    var parent = new Dictionary<uint, uint>();
    IntPtr snap = CreateToolhelp32Snapshot(2, 0);
    var e = new Entry(); e.size = (uint)Marshal.SizeOf(typeof(Entry));
    for (bool ok = Process32FirstW(snap, ref e); ok; ok = Process32NextW(snap, ref e)) {
      if (e.exe.Equals("explorer.exe", StringComparison.OrdinalIgnoreCase)) continue;
      parent[e.pid] = e.parent;
    }
    CloseHandle(snap);
    for (int n = 0; n < 12 && parent.ContainsKey(pid); n++, pid = parent[pid]) {
      IntPtr found = IntPtr.Zero;
      EnumWindows((h, l) => {
        uint p; GetWindowThreadProcessId(h, out p);
        if (p != pid || !IsWindowVisible(h) || GetWindow(h, 4) != IntPtr.Zero || GetWindowTextLengthW(h) == 0) return true;
        found = h; return false;
      }, IntPtr.Zero);
      if (found != IntPtr.Zero) return found;
    }
    return IntPtr.Zero;
  }

  static int Seen(string[] args) {
    int mask = 0;
    IntPtr front = GetForegroundWindow();
    for (int i = 1; i < args.Length && i <= 24; i++) {
      try {
        IntPtr own;
        var tab = Find(uint.Parse(args[i]), out own);
        bool seen = tab == null ? own != IntPtr.Zero && own == front
          : tab.window == front && ((SelectionItemPattern)tab.item.GetCurrentPattern(SelectionItemPattern.Pattern)).Current.IsSelected;
        if (seen) mask |= 1 << (i - 1);
      } catch (Exception) { }
    }
    return 0x40000000 | mask;
  }

  static int Main(string[] args) {
    if (args.Length > 1 && args[0] == "--seen") return Seen(args);
    uint pid;
    if (args.Length == 0 || !uint.TryParse(args[0], out pid)) return 1;
    IntPtr own;
    var tab = Find(pid, out own);
    if (tab != null) {
      Raise(tab.window);
      ((SelectionItemPattern)tab.item.GetCurrentPattern(SelectionItemPattern.Pattern)).Select();
      return 0;
    }
    if (own != IntPtr.Zero) { Raise(own); return 0; }
    own = Owner(pid);
    if (own == IntPtr.Zero) return 1;
    Raise(own);
    return 2;
  }
}
