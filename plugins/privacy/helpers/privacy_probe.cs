using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;

// privacy_probe.exe <state-file> <stop-file> <parent-pid> [interval-ms]
//
// 采集当前正在占用麦克风 / 摄像头的应用，写入一个简单的行文本状态文件：
//   cam_active=1
//   cam=<应用名>
//   mic=<应用名>
//
// 用法只服务于 NodeLane Island 的「隐私指示」插件：
// 宿主在 26H2 上不再为桌面应用写入 ConsentStore 的 LastUsedTimeStart/Stop，
// 因此由本程序直接检查 Core Audio 采集会话和摄像头的 CapabilityAccessManager 状态。
public static class PrivacyProbe {
  // ---------------------------------------------------------------------
  // Win32 / NT helpers
  // ---------------------------------------------------------------------
  [DllImport("ntdll.dll")]
  static extern int NtQueryWnfStateData(ref ulong StateName, IntPtr TypeId, IntPtr ExplicitScope,
                                        out uint ChangeStamp, IntPtr Buffer, ref uint BufferSize);
  [DllImport("ntdll.dll")]
  static extern uint NtQuerySystemInformation(int cls, IntPtr buf, int len, out int retLen);
  [DllImport("ntdll.dll")]
  static extern uint NtQueryObject(IntPtr handle, int cls, IntPtr buf, int len, out int retLen);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr templ);
  [DllImport("kernel32.dll")]
  static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("kernel32.dll")]
  static extern bool DuplicateHandle(IntPtr srcProc, IntPtr srcHandle, IntPtr dstProc, out IntPtr dstHandle,
                                     uint access, bool inherit, uint opts);
  [DllImport("kernel32.dll")]
  static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll")]
  static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")]
  static extern uint GetFileType(IntPtr h);
  [DllImport("kernel32.dll")]
  static extern bool GetConsoleMode(IntPtr h, out uint mode);

  const uint PROCESS_DUP_HANDLE = 0x0040;
  const uint DUPLICATE_SAME_ACCESS = 0x0002;
  static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

  // ---------------------------------------------------------------------
  // Core Audio COM interfaces（只用于枚举“正在采集”的音频会话）
  // ---------------------------------------------------------------------
  [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorCom {}

  [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
    int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
    int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    int RegisterEndpointNotificationCallback(IntPtr cb);
    int UnregisterEndpointNotificationCallback(IntPtr cb);
  }
  [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDeviceCollection {
    int GetCount(out int count);
    int Item(int index, out IMMDevice device);
  }
  [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IMMDevice {
    int Activate(ref Guid iid, int clsCtx, IntPtr activationParams,
                 [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    int OpenPropertyStore(int access, out IntPtr props);
    int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetState(out int state);
  }
  [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionManager2 {
    int GetAudioSessionControl(IntPtr sessionGuid, int flags, out IntPtr control);
    int GetSimpleAudioVolume(IntPtr sessionGuid, int flags, out IntPtr vol);
    int GetSessionEnumerator(out IAudioSessionEnumerator e);
    int RegisterSessionNotification(IntPtr n);
    int UnregisterSessionNotification(IntPtr n);
    int RegisterDuckNotification([MarshalAs(UnmanagedType.LPWStr)] string id, IntPtr n);
    int UnregisterDuckNotification(IntPtr n);
  }
  [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionEnumerator {
    int GetCount(out int count);
    int GetSession(int index, [MarshalAs(UnmanagedType.IUnknown)] out object session);
  }
  [ComImport, Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IAudioSessionControl2 {
    int GetState(out int state);
    int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string name);
    int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string name, ref Guid ctx);
    int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string path);
    int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string path, ref Guid ctx);
    int GetGroupingParam(out Guid g);
    int SetGroupingParam(ref Guid g, ref Guid ctx);
    int RegisterAudioSessionNotification(IntPtr n);
    int UnregisterAudioSessionNotification(IntPtr n);
    int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string iid);
    int GetProcessId(out uint pid);
    int IsSystemSoundsSession();
    int SetDuckingPreference(bool opt);
  }

  // ---------------------------------------------------------------------
  // 友好显示名：更接近 Windows 任务栏 / 设置里看到的应用名
  // ---------------------------------------------------------------------
  static readonly Dictionary<string, string> Friendly = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase) {
    { "WindowsCamera", "相机" },
    { "SoundRecorder", "录音机" },
    { "ScreenSketch", "截图工具" },
    { "WeChat", "微信" },
    { "Weixin", "微信" },
    { "WeChatAppEx", "微信" },
    { "QQ", "QQ" },
    { "TIM", "TIM" },
    { "wxwork", "企业微信" },
    { "DingTalk", "钉钉" },
    { "Feishu", "飞书" },
    { "Lark", "飞书" },
    { "TencentMeeting", "腾讯会议" },
    { "wemeetapp", "腾讯会议" },
    { "Zoom", "Zoom" },
    { "Teams", "Teams" },
    { "ms-teams", "Teams" },
    { "chrome", "Chrome" },
    { "msedge", "Edge" },
    { "firefox", "Firefox" },
    { "brave", "Brave" },
    { "opera", "Opera" },
    { "Douyin", "抖音" },
    { "obs64", "OBS" },
    { "obs32", "OBS" },
    { "Telegram", "Telegram" },
    { "Discord", "Discord" },
    { "Skype", "Skype" }
  };

  static string DisplayName(int pid) {
    try {
      Process p = Process.GetProcessById(pid);
      string n = p.ProcessName;
      string f;
      if (Friendly.TryGetValue(n, out f)) return f;
      return n;
    } catch { return null; }
  }

  // ---------------------------------------------------------------------
  // 麦克风：枚举所有“活动的捕获音频会话”，state == 1 表示正在采集
  // ---------------------------------------------------------------------
  static void CollectMic(HashSet<string> names, int selfPid) {
    IMMDeviceEnumerator en = null;
    try { en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom(); } catch { return; }
    IMMDeviceCollection coll;
    if (en.EnumAudioEndpoints(1 /*eCapture*/, 1 /*DEVICE_STATE_ACTIVE*/, out coll) != 0 || coll == null) return;
    int n;
    if (coll.GetCount(out n) != 0) return;
    for (int i = 0; i < n; i++) {
      IMMDevice dev;
      if (coll.Item(i, out dev) != 0 || dev == null) continue;
      try {
        Guid g = typeof(IAudioSessionManager2).GUID;
        object o;
        if (dev.Activate(ref g, 23 /*CLSCTX_ALL*/, IntPtr.Zero, out o) != 0 || o == null) continue;
        var mgr = (IAudioSessionManager2)o;
        IAudioSessionEnumerator se;
        if (mgr.GetSessionEnumerator(out se) != 0 || se == null) continue;
        int cnt;
        if (se.GetCount(out cnt) != 0) continue;
        for (int j = 0; j < cnt; j++) {
          object so;
          if (se.GetSession(j, out so) != 0 || so == null) continue;
          try {
            var c = (IAudioSessionControl2)so;
            int state;
            if (c.GetState(out state) != 0 || state != 1) continue; // 1 = AudioSessionStateActive
            uint pid;
            if (c.GetProcessId(out pid) != 0) continue;
            if (pid == 0 || pid == 4 || (int)pid == selfPid) continue;
            string name = DisplayName((int)pid);
            if (!string.IsNullOrEmpty(name)) names.Add(name);
          } catch { }
        }
      } catch { }
    }
  }

  // ---------------------------------------------------------------------
  // 摄像头：读取 CapabilityAccessManager 的 UsageChangeWnf 变更戳。
  // 26H2 起不再为桌面应用写 ConsentStore 的 LastUsedTimeStart/Stop，
  // 但每次“开始/结束使用摄像头”仍会让这个 WNF 状态 +1：
  // 空闲为偶数，使用中为奇数。
  // ---------------------------------------------------------------------
  static ulong ReadWebcamWnfName() {
    try {
      object v = Registry.GetValue(
        @"HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\Capabilities\webcam",
        "UsageChangeWnf", null);
      if (v != null) return unchecked((ulong)Convert.ToInt64(v));
    } catch { }
    return 0;
  }

  static uint WnfStamp(ulong name) {
    if (name == 0) return 0;
    uint stamp = 0, size = 0;
    try {
      NtQueryWnfStateData(ref name, IntPtr.Zero, IntPtr.Zero, out stamp, IntPtr.Zero, ref size);
      // 无论返回成功还是 STATUS_BUFFER_TOO_SMALL，变更戳都会写回
    } catch { }
    return stamp;
  }

  // ---------------------------------------------------------------------
  // 摄像头占用者：DirectShow / KS 方式的桌面程序会持有 \Device\KSENUM#... 句柄。
  // 通过系统句柄表找出这类进程（仅同用户、可打开的进程）。
  // ---------------------------------------------------------------------
  static int fileTypeIndex = -1;
  static IntPtr selfProc = GetCurrentProcess();

  static int FindFileTypeIndex(string probePath) {
    IntPtr h = CreateFileW(probePath, 0x40000000 /*GENERIC_WRITE*/, 7, IntPtr.Zero, 4 /*OPEN_ALWAYS*/, 0x80, IntPtr.Zero);
    if (h == INVALID_HANDLE_VALUE || h == IntPtr.Zero) {
      h = CreateFileW(probePath, 0x80000000 /*GENERIC_READ*/, 7, IntPtr.Zero, 3 /*OPEN_EXISTING*/, 0x80, IntPtr.Zero);
    }
    if (h == INVALID_HANDLE_VALUE || h == IntPtr.Zero) return -1;
    try {
      long myPid = Process.GetCurrentProcess().Id;
      long myHandle = h.ToInt64();
      int len = 8 * 1024 * 1024;
      IntPtr buf = Marshal.AllocHGlobal(len);
      try {
        int ret;
        uint st = NtQuerySystemInformation(64, buf, len, out ret);
        if (st != 0) return -1;
        long count = Marshal.ReadInt64(buf, 0);
        int off = 16;
        for (long i = 0; i < count; i++, off += 40) {
          long pid = Marshal.ReadInt64(buf, off + 8);
          long hv = Marshal.ReadInt64(buf, off + 16);
          if (pid == myPid && hv == myHandle) return Marshal.ReadInt16(buf, off + 30) & 0xFFFF;
        }
      } finally { Marshal.FreeHGlobal(buf); }
    } finally { CloseHandle(h); }
    return -1;
  }

  static List<int> ScanKsHolders(int selfPid) {
    List<int> pids = new List<int>();
    if (fileTypeIndex < 0) return pids;
    int len = 16 * 1024 * 1024;
    IntPtr buf = IntPtr.Zero;
    try {
      int ret;
      uint st;
      for (int attempt = 0; attempt < 3; attempt++) {
        buf = Marshal.AllocHGlobal(len);
        st = NtQuerySystemInformation(64, buf, len, out ret);
        if (st == 0) break;
        Marshal.FreeHGlobal(buf); buf = IntPtr.Zero;
        if (ret > 0) len = ret + 1024 * 1024; else return pids;
      }
      if (buf == IntPtr.Zero) return pids;

      long count = Marshal.ReadInt64(buf, 0);
      // 按 pid 聚合候选句柄：只处理 File 类型、非本进程
      Dictionary<int, List<long>> byPid = new Dictionary<int, List<long>>();
      int off = 16;
      for (long i = 0; i < count; i++, off += 40) {
        int type = Marshal.ReadInt16(buf, off + 30) & 0xFFFF;
        if (type != fileTypeIndex) continue;
        int pid = (int)Marshal.ReadInt64(buf, off + 8);
        if (pid == 0 || pid == 4 || pid == selfPid) continue;
        long hv = Marshal.ReadInt64(buf, off + 16);
        List<long> list;
        if (!byPid.TryGetValue(pid, out list)) { list = new List<long>(); byPid[pid] = list; }
        if (list.Count < 256) list.Add(hv);
      }

      IntPtr nameBuf = Marshal.AllocHGlobal(4096);
      try {
        foreach (KeyValuePair<int, List<long>> kv in byPid) {
          IntPtr hp = OpenProcess(PROCESS_DUP_HANDLE, false, kv.Key);
          if (hp == IntPtr.Zero) continue;
          try {
            bool found = false;
            foreach (long hv in kv.Value) {
              IntPtr dup;
              if (!DuplicateHandle(hp, new IntPtr(hv), selfProc, out dup, 0, false, DUPLICATE_SAME_ACCESS)) continue;
              try {
                // 跳过管道/磁盘/控制台句柄：NtQueryObject 查询管道名在同步句柄上可能永久阻塞
                uint ft = GetFileType(dup);
                if (ft == 1 || ft == 3) continue;
                uint cm;
                if (GetConsoleMode(dup, out cm)) continue;
                int rl;
                if (NtQueryObject(dup, 1 /*ObjectNameInformation*/, nameBuf, 4096, out rl) == 0 && rl > 8) {
                  int l = Marshal.ReadInt16(nameBuf, 0);
                  IntPtr p = Marshal.ReadIntPtr(nameBuf, 8);
                  if (l > 0 && p != IntPtr.Zero) {
                    string name = Marshal.PtrToStringUni(p, l / 2);
                    if (name != null && name.IndexOf("KSENUM#", StringComparison.OrdinalIgnoreCase) >= 0) {
                      found = true; break;
                    }
                  }
                }
              } catch { }
              finally { CloseHandle(dup); }
            }
            if (found) pids.Add(kv.Key);
          } finally { CloseHandle(hp); }
        }
      } finally { Marshal.FreeHGlobal(nameBuf); }
    } catch { }
    finally { if (buf != IntPtr.Zero) Marshal.FreeHGlobal(buf); }
    return pids;
  }

  static bool HasProcess(string name) {
    try {
      Process[] ps = Process.GetProcessesByName(name);
      return ps != null && ps.Length > 0;
    } catch { return false; }
  }

  static void CollectCam(HashSet<string> names, int selfPid) {
    foreach (int pid in ScanKsHolders(selfPid)) {
      string n = DisplayName(pid);
      if (!string.IsNullOrEmpty(n)) names.Add(n);
    }
    // 相机（UWP）走 FrameServer，不持有 KS 句柄；没有其他占用者时以它作为应用名。
    if (names.Count == 0 && HasProcess("WindowsCamera")) names.Add("相机");
  }

  // ---------------------------------------------------------------------
  static bool FileExists(string path) {
    try { return File.Exists(path); } catch { return false; }
  }

  static void WriteState(string statePath, bool camActive, List<string> cams, List<string> mics) {
    StringBuilder sb = new StringBuilder();
    sb.Append("cam_active=").Append(camActive ? "1" : "0").Append('\n');
    foreach (string s in cams) sb.Append("cam=").Append(s).Append('\n');
    foreach (string s in mics) sb.Append("mic=").Append(s).Append('\n');
    string text = sb.ToString();
    try {
      string tmp = statePath + ".tmp";
      File.WriteAllText(tmp, text, new UTF8Encoding(false));
      try {
        if (File.Exists(statePath)) File.Replace(tmp, statePath, null);
        else File.Move(tmp, statePath);
      } catch {
        try { File.Copy(tmp, statePath, true); File.Delete(tmp); } catch { }
      }
    } catch { }
  }

  public static int Main(string[] args) {
    try {
      return Run(args);
    } catch {
      return 1;
    }
  }

  static int Run(string[] args) {
    if (args.Length < 3) return 2;
    string statePath = args[0];
    string stopPath = args[1];
    int parentPid;
    if (!int.TryParse(args[2], out parentPid)) parentPid = 0;
    int interval = 350;
    if (args.Length >= 4) { int.TryParse(args[3], out interval); }
    if (interval < 150) interval = 150;

    int selfPid = Process.GetCurrentProcess().Id;
    fileTypeIndex = FindFileTypeIndex(statePath);

    ulong wnfName = ReadWebcamWnfName();
    string lastText = null;
    bool lastCamActive = false;
    List<string> camNames = new List<string>();
    DateTime lastScanRequest = DateTime.MinValue;

    long requestedSeq = 0;   // 主线程请求的扫描序号
    long handledSeq = 0;     // 后台线程已完成的扫描序号
    long adoptedSeq = 0;     // 主线程已采纳的扫描序号
    object scanLock = new object();
    List<string> scanResult = new List<string>();

    // 摄像头占用者扫描需要遍历系统句柄，放到后台线程，避免个别句柄拖慢核心状态刷新
    Thread scanner = new Thread(delegate() {
      long handled = 0;
      while (!FileExists(stopPath)) {
        long seq = Interlocked.Read(ref requestedSeq);
        if (seq != handled) {
          handled = seq;
          HashSet<string> cams = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
          try { CollectCam(cams, selfPid); } catch { }
          lock (scanLock) {
            scanResult = new List<string>(cams);
            Interlocked.Exchange(ref handledSeq, seq);
          }
        }
        Thread.Sleep(100);
      }
    });
    scanner.IsBackground = true;
    scanner.Start();

    Process parent = null;
    try { if (parentPid > 0) parent = Process.GetProcessById(parentPid); } catch { }
    uint stamp = WnfStamp(wnfName);

    while (true) {
      if (FileExists(stopPath)) break;
      if (parent != null) {
        try { if (parent.HasExited) break; } catch { break; }
      }

      // 麦克风
      HashSet<string> mics = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
      try { CollectMic(mics, selfPid); } catch { }

      // 摄像头占用状态：WNF 变更戳奇数=使用中，偶数=空闲
      stamp = WnfStamp(wnfName);
      bool camActive = (stamp & 1) == 1;

      if (!camActive) {
        camNames = new List<string>();
        lastScanRequest = DateTime.MinValue;
        lock (scanLock) { adoptedSeq = Interlocked.Read(ref requestedSeq); }
      } else {
        if (!lastCamActive) {
          // 刚进入占用：先不沿用上一次会话的占用者
          camNames = new List<string>();
          lastScanRequest = DateTime.MinValue;
          lock (scanLock) { adoptedSeq = Interlocked.Read(ref requestedSeq); }
        }
        lock (scanLock) {
          long handled = Interlocked.Read(ref handledSeq);
          if (handled > adoptedSeq) {
            camNames = new List<string>(scanResult);
            adoptedSeq = handled;
          }
        }
      }

      // 立即写出占用/结束状态（应用名随后补齐，不阻塞核心检测）
      List<string> micList = new List<string>(mics);
      List<string> camList = camActive ? new List<string>(camNames) : new List<string>();
      string keyText = BuildKey(camActive, camList, micList);
      if (keyText != lastText) {
        WriteState(statePath, camActive, camList, micList);
        lastText = keyText;
      }

      // 占用中：请求后台扫描占用者（进入时立刻一次，之后约每秒刷新一次）
      if (camActive) {
        long req = Interlocked.Read(ref requestedSeq);
        long done = Interlocked.Read(ref handledSeq);
        double elapsed = (DateTime.UtcNow - lastScanRequest).TotalMilliseconds;
        if (req == done && (lastScanRequest == DateTime.MinValue || elapsed >= 1200)) {
          lastScanRequest = DateTime.UtcNow;
          Interlocked.Increment(ref requestedSeq);
        }
      }

      lastCamActive = camActive;
      Thread.Sleep(interval);
    }

    try { if (File.Exists(statePath)) File.Delete(statePath); } catch { }
    return 0;
  }

  static string BuildKey(bool camActive, List<string> camList, List<string> micList) {
    StringBuilder key = new StringBuilder();
    key.Append(camActive ? "1" : "0").Append('|');
    foreach (string s in camList) key.Append("c:").Append(s).Append('|');
    foreach (string s in micList) key.Append("m:").Append(s).Append('|');
    return key.ToString();
  }
}
