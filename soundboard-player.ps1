# Soundboard native player (Windows waveOut).
# Dipakai karena Electron/Chromium di mesin ini melaporkan setSinkId sukses
# tapi audio tetap keluar di device default.
#
# Protokol stdin (satu baris per perintah):
#   PLAY|<wavPath>|<deviceMatch>|<monitor 0/1>
#   QUIT
#
# deviceMatch = potongan nama device waveOut (case-insensitive), mis. "CABLE In 16ch".
# Kosong = device default Windows.
# monitor=1 => suara juga diputar ke device default (supaya streamer ikut dengar).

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

  static readonly object mapLock = new object();
  static readonly Dictionary<string, object> deviceLocks = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);

  static object LockFor(string key) {
    lock (mapLock) {
      object l;
      if (!deviceLocks.TryGetValue(key, out l)) { l = new object(); deviceLocks[key] = l; }
      return l;
    }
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

  static string PlayOnDevice(int deviceIndex, WAVEFORMATEX fmt, byte[] data) {
    IntPtr hwo;
    uint uid = deviceIndex < 0 ? 0xFFFFFFFFu : (uint)deviceIndex;
    int r = waveOutOpen(out hwo, uid, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
    if (r != 0) return "openErr=" + r;
    try {
      IntPtr pData = Marshal.AllocHGlobal(data.Length);
      try {
        Marshal.Copy(data, 0, pData, data.Length);
        WAVEHDR hdr = new WAVEHDR();
        hdr.lpData = pData;
        hdr.dwBufferLength = (uint)data.Length;
        IntPtr pHdr = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(WAVEHDR)));
        try {
          Marshal.StructureToPtr(hdr, pHdr, false);
          r = waveOutPrepareHeader(hwo, pHdr, Marshal.SizeOf(typeof(WAVEHDR)));
          if (r != 0) return "prepareErr=" + r;
          r = waveOutWrite(hwo, pHdr, Marshal.SizeOf(typeof(WAVEHDR)));
          if (r != 0) return "writeErr=" + r;
          long limit = (long)(data.Length / (double)Math.Max(1, fmt.nAvgBytesPerSec) * 1000) + 4000;
          var sw = System.Diagnostics.Stopwatch.StartNew();
          while (sw.ElapsedMilliseconds < limit) {
            WAVEHDR cur = (WAVEHDR)Marshal.PtrToStructure(pHdr, typeof(WAVEHDR));
            if ((cur.dwFlags & WHDR_DONE) != 0) break;
            Thread.Sleep(15);
          }
          waveOutUnprepareHeader(hwo, pHdr, Marshal.SizeOf(typeof(WAVEHDR)));
          return "ok idx=" + deviceIndex;
        } finally {
          Marshal.FreeHGlobal(pHdr);
        }
      } finally {
        Marshal.FreeHGlobal(pData);
      }
    } finally {
      waveOutReset(hwo);
      waveOutClose(hwo);
    }
  }

  public static string Play(string path, string deviceMatch, bool alsoDefault) {
    WAVEFORMATEX fmt;
    byte[] data;
    int rr = ReadWav(path, out fmt, out data);
    if (rr != 0) return "wavErr=" + rr;

    int idx = FindDevice(deviceMatch);
    if (idx == -2) return "deviceNotFound=" + deviceMatch;

    var results = new List<string>();
    results.Add("target:" + PlayOnDevice(idx, fmt, data));
    if (alsoDefault && idx != -1) results.Add("monitor:" + PlayOnDevice(-1, fmt, data));
    return string.Join(" | ", results.ToArray());
  }

  public static void PlayAsync(string path, string deviceMatch, bool alsoDefault) {
    string key = string.IsNullOrEmpty(deviceMatch) ? "DEFAULT" : deviceMatch.Trim().ToLowerInvariant();
    var t = new Thread(() => {
      try {
        lock (LockFor(key)) {
          string res = Play(path, deviceMatch, alsoDefault);
          Console.WriteLine("[play] " + res + " :: " + System.IO.Path.GetFileName(path));
        }
      } catch (Exception ex) {
        Console.WriteLine("[play] error: " + ex.Message);
      }
    });
    t.IsBackground = true;
    t.Start();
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
  if ($parts[0] -ne 'PLAY' -or $parts.Count -lt 2) {
    Write-Output ('[player] unknown command: ' + $line)
    continue
  }
  $wavPath = $parts[1]
  $target = if ($parts.Count -ge 3) { $parts[2] } else { '' }
  $monitor = if ($parts.Count -ge 4) { $parts[3] -eq '1' } else { $false }

  if (-not (Test-Path -LiteralPath $wavPath)) {
    Write-Output ('[play] file tidak ada: ' + $wavPath)
    continue
  }
  [TloWave]::PlayAsync($wavPath, $target, $monitor)
}

Write-Output '[player] bye'
