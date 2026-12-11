# Soundboard native player (Windows waveOut).
# Dipakai karena Electron/Chromium di mesin ini melaporkan setSinkId sukses
# tapi audio tetap keluar di device default.
#
# Protokol stdin (satu baris per perintah):
#   PLAY|<wavPath>|<deviceMatch>|<monitor 0/1>
#   WARM|<deviceMatch>|<monitor 0/1>      -> buka handle device lebih awal
#   STOP|<deviceMatch>|<monitor 0/1>
#   LIST
#   QUIT
#
# deviceMatch = potongan nama device waveOut (case-insensitive), mis. "CABLE In 16ch".
# Kosong = device default Windows.
# monitor=1 => suara juga diputar ke device default (supaya streamer ikut dengar).
#
# Model: satu worker thread per device (target & monitor). Bunyi baru / STOP
# menaikkan generation; worker yang sedang main melihat itu lalu me-reset
# handle-nya sendiri (tidak ada reset dari thread lain), jadi tidak ada race
# yang bisa memotong bunyi baru.

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

if (-not ('TloWave' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Collections.Generic;

public class TloWave {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
  public struct WAVEOUTCAPS {
    public ushort wMid;
    public ushort wPid;
    public uint vDriverVersion;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szPname;
    public uint dwFormats;
    public ushort wChannels;
    public ushort wReserved1;
    public uint dwSupport;
  }

  [StructLayout(LayoutKind.Sequential)]
  public struct WAVEFORMATEX {
    public ushort wFormatTag;
    public ushort nChannels;
    public uint nSamplesPerSec;
    public uint nAvgBytesPerSec;
    public ushort nBlockAlign;
    public ushort wBitsPerSample;
    public ushort cbSize;
  }

  [StructLayout(LayoutKind.Sequential)]
  public struct WAVEHDR {
    public IntPtr lpData;
    public uint dwBufferLength;
    public uint dwBytesRecorded;
    public IntPtr dwUser;
    public uint dwFlags;
    public uint dwLoops;
    public IntPtr lpNext;
    public IntPtr reserved;
  }

  const uint WHDR_DONE = 0x00000001;

  [DllImport("winmm.dll")] static extern int waveOutGetNumDevs();
  [DllImport("winmm.dll", CharSet = CharSet.Auto)] static extern int waveOutGetDevCaps(IntPtr uDeviceID, ref WAVEOUTCAPS pwoc, int cbwoc);
  [DllImport("winmm.dll")] static extern int waveOutOpen(out IntPtr hwo, uint uDeviceID, ref WAVEFORMATEX pwfx, IntPtr dwCallback, IntPtr dwInstance, uint fdwOpen);
  [DllImport("winmm.dll")] static extern int waveOutPrepareHeader(IntPtr hwo, IntPtr pwh, int cbwh);
  [DllImport("winmm.dll")] static extern int waveOutWrite(IntPtr hwo, IntPtr pwh, int cbwh);
  [DllImport("winmm.dll")] static extern int waveOutUnprepareHeader(IntPtr hwo, IntPtr pwh, int cbwh);
  [DllImport("winmm.dll")] static extern int waveOutReset(IntPtr hwo);
  [DllImport("winmm.dll")] static extern int waveOutClose(IntPtr hwo);

  static readonly object handleLock = new object();
  static readonly object engineLock = new object();
  static readonly Dictionary<int, IntPtr> handles = new Dictionary<int, IntPtr>();
  static int generation = 0;

  // --- job slot: 0 = target (device pilihan), 1 = monitor (device default) ---
  static readonly object jobsLock = new object();
  static string tPath, tMatch, mPath, mMatch;
  static int tGen, mGen;
  static bool tHas, mHas, quitFlag, workersStarted;

  static WAVEFORMATEX CanonicalFmt() {
    WAVEFORMATEX f = new WAVEFORMATEX();
    f.wFormatTag = 1;
    f.nChannels = 2;
    f.nSamplesPerSec = 48000;
    f.wBitsPerSample = 16;
    f.nBlockAlign = (ushort)(f.nChannels * f.wBitsPerSample / 8);
    f.nAvgBytesPerSec = f.nSamplesPerSec * f.nBlockAlign;
    f.cbSize = 0;
    return f;
  }

  public static List<string> DeviceNames() {
    var list = new List<string>();
    int n = waveOutGetNumDevs();
    for (int i = 0; i < n; i++) {
      WAVEOUTCAPS caps = new WAVEOUTCAPS();
      int r = waveOutGetDevCaps((IntPtr)i, ref caps, Marshal.SizeOf(typeof(WAVEOUTCAPS)));
      list.Add(r == 0 ? (caps.szPname ?? "") : "(err " + r + ")");
    }
    return list;
  }

  public static int FindDevice(string match) {
    if (string.IsNullOrEmpty(match)) return -1;
    List<string> names = DeviceNames();
    for (int i = 0; i < names.Count; i++) {
      if (names[i].IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0) return i;
    }
    return -2;
  }

  static IntPtr GetHandle(int deviceIndex, out int err) {
    err = 0;
    lock (handleLock) {
      IntPtr h;
      if (handles.TryGetValue(deviceIndex, out h) && h != IntPtr.Zero) return h;
      WAVEFORMATEX fmt = CanonicalFmt();
      uint uid = deviceIndex < 0 ? 0xFFFFFFFFu : (uint)deviceIndex;
      IntPtr hwo;
      int r = waveOutOpen(out hwo, uid, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
      if (r != 0) { err = r; return IntPtr.Zero; }
      handles[deviceIndex] = hwo;
      return hwo;
    }
  }

  static void DropHandle(int deviceIndex) {
    lock (handleLock) {
      IntPtr h;
      if (handles.TryGetValue(deviceIndex, out h)) {
        try { waveOutReset(h); } catch (Exception) {}
        try { waveOutClose(h); } catch (Exception) {}
        handles.Remove(deviceIndex);
      }
    }
  }

  static void ResetIfOpen(int deviceIndex) {
    lock (handleLock) {
      IntPtr h;
      if (handles.TryGetValue(deviceIndex, out h) && h != IntPtr.Zero) {
        try { waveOutReset(h); } catch (Exception) {}
      }
    }
  }

  public static void CloseAll() {
    lock (jobsLock) { quitFlag = true; tHas = false; mHas = false; }
    lock (handleLock) {
      foreach (KeyValuePair<int, IntPtr> kv in handles) {
        try { waveOutReset(kv.Value); } catch (Exception) {}
        try { waveOutClose(kv.Value); } catch (Exception) {}
      }
      handles.Clear();
    }
  }

  // Buka handle tanpa memutar apa pun (menghilangkan delay play pertama).
  // monitorMatch: null = tanpa monitor, '' = device default Windows, selain itu potongan nama device.
  public static string Warm(string deviceMatch, string monitorMatch) {
    var results = new List<string>();
    int idx = FindDevice(deviceMatch);
    if (idx == -2) return "deviceNotFound=" + deviceMatch;
    int err;
    IntPtr h = GetHandle(idx, out err);
    results.Add("target:" + (h == IntPtr.Zero ? "openErr=" + err : "ok idx=" + idx));
    if (monitorMatch != null) {
      int midx = FindDevice(monitorMatch);
      if (midx == -2) midx = -1;
      IntPtr h2 = GetHandle(midx, out err);
      results.Add("monitor:" + (h2 == IntPtr.Zero ? "openErr=" + err : "ok idx=" + midx));
    }
    return string.Join(" | ", results.ToArray());
  }

  static int ReadWav(string path, out WAVEFORMATEX fmt, out byte[] data) {
    fmt = new WAVEFORMATEX();
    data = null;
    byte[] all = File.ReadAllBytes(path);
    if (all.Length < 44) return -1;
    if (all[0] != (byte)'R' || all[1] != (byte)'I' || all[2] != (byte)'F' || all[3] != (byte)'F') return -2;
    int pos = 12;
    bool gotFmt = false;
    while (pos + 8 <= all.Length) {
      string id = "" + (char)all[pos] + (char)all[pos + 1] + (char)all[pos + 2] + (char)all[pos + 3];
      int size = BitConverter.ToInt32(all, pos + 4);
      int body = pos + 8;
      if (size < 0 || body + size > all.Length) return -3;
      if (id == "fmt ") {
        fmt.wFormatTag = BitConverter.ToUInt16(all, body);
        fmt.nChannels = BitConverter.ToUInt16(all, body + 2);
        fmt.nSamplesPerSec = BitConverter.ToUInt32(all, body + 4);
        fmt.nAvgBytesPerSec = BitConverter.ToUInt32(all, body + 8);
        fmt.nBlockAlign = BitConverter.ToUInt16(all, body + 12);
        fmt.wBitsPerSample = BitConverter.ToUInt16(all, body + 14);
        gotFmt = true;
      } else if (id == "data") {
        if (!gotFmt) return -4;
        data = new byte[size];
        Array.Copy(all, body, data, 0, size);
        return 0;
      }
      pos = body + size + (size & 1);
    }
    return -5;
  }

  static bool IsCanonical(WAVEFORMATEX f) {
    return f.wFormatTag == 1 && f.nChannels == 2 && f.nSamplesPerSec == 48000 && f.wBitsPerSample == 16;
  }

  static void PlayJob(int slot, string path, string match, int gen) {
    WAVEFORMATEX fmt;
    byte[] data;
    int rr = ReadWav(path, out fmt, out data);
    if (rr != 0) { Console.WriteLine("[play] wavErr=" + rr); return; }

    int idx = FindDevice(match);
    if (idx == -2 && slot == 1) idx = -1; // monitor: kalau device tak ketemu, pakai default
    if (idx == -2) { Console.WriteLine("[play] deviceNotFound=" + match); return; }
    if (gen != Volatile.Read(ref generation)) return;

    bool canonical = IsCanonical(fmt);
    IntPtr hwo = IntPtr.Zero;
    IntPtr pData = IntPtr.Zero;
    IntPtr pHdr = IntPtr.Zero;
    bool temporary = false;
    bool natural = false;

    try {
      lock (engineLock) {
        if (gen != Volatile.Read(ref generation)) return;
        ResetIfOpen(idx); // potong bunyi lama di device ini (hanya worker pemilik device)
        if (canonical) {
          int err;
          hwo = GetHandle(idx, out err);
          if (hwo == IntPtr.Zero) { Console.WriteLine("[play] openErr=" + err); return; }
        } else {
          uint uid = idx < 0 ? 0xFFFFFFFFu : (uint)idx;
          int r0 = waveOutOpen(out hwo, uid, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
          if (r0 != 0) { Console.WriteLine("[play] openErr=" + r0); return; }
          temporary = true;
        }

        pData = Marshal.AllocHGlobal(data.Length);
        Marshal.Copy(data, 0, pData, data.Length);
        WAVEHDR hdr = new WAVEHDR();
        hdr.lpData = pData;
        hdr.dwBufferLength = (uint)data.Length;
        pHdr = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(WAVEHDR)));
        Marshal.StructureToPtr(hdr, pHdr, false);

        int r = waveOutPrepareHeader(hwo, pHdr, Marshal.SizeOf(typeof(WAVEHDR)));
        if (r != 0) { Console.WriteLine("[play] prepareErr=" + r); return; }
        r = waveOutWrite(hwo, pHdr, Marshal.SizeOf(typeof(WAVEHDR)));
        if (r != 0) { Console.WriteLine("[play] writeErr=" + r); return; }
        Console.WriteLine("[play] start idx=" + idx + " " + DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
      }

      long limit = (long)(data.Length / (double)Math.Max(1, fmt.nAvgBytesPerSec) * 1000) + 4000;
      var sw = System.Diagnostics.Stopwatch.StartNew();
      while (sw.ElapsedMilliseconds < limit) {
        if (gen != Volatile.Read(ref generation)) break; // ada bunyi baru / STOP
        WAVEHDR cur = (WAVEHDR)Marshal.PtrToStructure(pHdr, typeof(WAVEHDR));
        if ((cur.dwFlags & WHDR_DONE) != 0) { natural = true; break; }
        Thread.Sleep(4);
      }
      Console.WriteLine("[play] " + (natural ? "done" : "cut") + " idx=" + idx + " " + DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    } finally {
      lock (engineLock) {
        if (hwo != IntPtr.Zero && pHdr != IntPtr.Zero) {
          try { waveOutReset(hwo); } catch (Exception) {}
          try { waveOutUnprepareHeader(hwo, pHdr, Marshal.SizeOf(typeof(WAVEHDR))); } catch (Exception) {}
        }
        if (pHdr != IntPtr.Zero) Marshal.FreeHGlobal(pHdr);
        if (pData != IntPtr.Zero) Marshal.FreeHGlobal(pData);
        if (temporary && hwo != IntPtr.Zero) {
          try { waveOutReset(hwo); } catch (Exception) {}
          try { waveOutClose(hwo); } catch (Exception) {}
        }
      }
    }
  }

  static void WorkerLoop(int slot) {
    while (true) {
      string path = null;
      string match = null;
      int gen = 0;
      lock (jobsLock) {
        if (quitFlag) return;
        if (slot == 0) {
          if (tHas) { path = tPath; match = tMatch; gen = tGen; tHas = false; }
        } else {
          if (mHas) { path = mPath; match = mMatch; gen = mGen; mHas = false; }
        }
      }
      if (path == null) { Thread.Sleep(4); continue; }
      try { PlayJob(slot, path, match, gen); }
      catch (Exception ex) { Console.WriteLine("[play] error " + ex.Message); }
    }
  }

  static void EnsureWorkers() {
    lock (jobsLock) {
      if (workersStarted) return;
      workersStarted = true;
      Thread a = new Thread(() => WorkerLoop(0)); a.IsBackground = true; a.Start();
      Thread b = new Thread(() => WorkerLoop(1)); b.IsBackground = true; b.Start();
    }
  }

  public static void PlayAsync(string path, string deviceMatch, string monitorMatch) {
    int gen = Interlocked.Increment(ref generation);
    Console.WriteLine("[play] recv " + DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    lock (jobsLock) {
      tPath = path;
      tMatch = deviceMatch;
      tGen = gen;
      tHas = true;
      if (monitorMatch != null) { mPath = path; mMatch = monitorMatch; mGen = gen; mHas = true; }
      else { mHas = false; }
    }
    EnsureWorkers();
  }

  public static void StopAsync(string deviceMatch, bool alsoDefault) {
    Interlocked.Increment(ref generation);
    lock (jobsLock) { tHas = false; mHas = false; }
    Console.WriteLine("[stop] recv " + DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    EnsureWorkers();
  }

  public static void ListDevices() {
    int i = 0;
    foreach (string n in DeviceNames()) { Console.WriteLine("[dev] " + i + " :: " + n); i++; }
  }
}
'@
}

Write-Output '[player] ready'
Write-Output ('[player] devices: ' + (([TloWave]::DeviceNames()) -join ' | '))

while ($true) {
  $line = $null
  try { $line = [Console]::In.ReadLine() } catch { $line = $null }
  if ($null -eq $line) { break }
  $line = $line.Trim()
  if ($line.Length -eq 0) { continue }
  if ($line -eq 'QUIT') { break }
  if ($line -eq 'LIST') { [TloWave]::ListDevices(); continue }

  $parts = $line.Split('|')
  $cmd = $parts[0]

  if ($cmd -eq 'WARM' -and $parts.Count -ge 2) {
    $target = $parts[1]
    $monitorOn = if ($parts.Count -ge 3) { $parts[2] -eq '1' } else { $false }
    $monitorMatch = if ($parts.Count -ge 4) { $parts[3] } else { '' }
    $mm = if ($monitorOn) { $monitorMatch } else { $null }
    Write-Output ('[warm] ' + [TloWave]::Warm($target, $mm))
    continue
  }

  if ($cmd -eq 'STOP') {
    $target = if ($parts.Count -ge 2) { $parts[1] } else { '' }
    $monitor = if ($parts.Count -ge 3) { $parts[2] -eq '1' } else { $true }
    [TloWave]::StopAsync($target, $monitor)
    continue
  }

  if ($cmd -ne 'PLAY' -or $parts.Count -lt 2) {
    Write-Output ('[player] unknown command: ' + $line)
    continue
  }

  $wavPath = $parts[1]
  $target = if ($parts.Count -ge 3) { $parts[2] } else { '' }
  $monitorOn = if ($parts.Count -ge 4) { $parts[3] -eq '1' } else { $false }
  $monitorMatch = if ($parts.Count -ge 5) { $parts[4] } else { '' }
  $mm = if ($monitorOn) { $monitorMatch } else { $null }

  if (-not (Test-Path -LiteralPath $wavPath)) {
    Write-Output ('[play] file tidak ada: ' + $wavPath)
    continue
  }
  [TloWave]::PlayAsync($wavPath, $target, $mm)
}

[TloWave]::CloseAll()
Write-Output '[player] bye'
