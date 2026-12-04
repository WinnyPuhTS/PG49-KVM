# kvm-switch.ps1 - PG49WCD: switch video input AND USB hub (KVM) together via DDC/CI.
# Usage:
#   kvm-switch.ps1 notebook                 # input USB-C, USB to USB-C
#   kvm-switch.ps1 pc [-PcInput dp|hdmi]    # input DP (default) or HDMI, USB to USB-B
#   kvm-switch.ps1 status                   # prints notebook / pc-dp / pc-hdmi / unknown
# Dot-sourced without a target it only defines the functions (used by kvm-tray.ps1).
# Firmware MCM107 applies the KVM mode (VCP 0xF3) only on the next input change,
# so: write F3 first, then change the input (VCP 0x60).
param(
  [ValidateSet('notebook', 'pc', 'status', '')][string]$Target = '',
  [ValidateSet('dp', 'hdmi')][string]$PcInput = 'dp'
)

if (-not ('KvmSw' -as [type])) {
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class KvmSw {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] public struct PM { public IntPtr h; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string d; }
  public delegate bool EnumProc(IntPtr hMon, IntPtr hdc, IntPtr r, IntPtr p);
  [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, EnumProc cb, IntPtr p);
  [DllImport("dxva2.dll")] static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr h, out uint n);
  [DllImport("dxva2.dll")] static extern bool GetPhysicalMonitorsFromHMONITOR(IntPtr h, uint n, [Out] PM[] a);
  [DllImport("dxva2.dll")] static extern bool DestroyPhysicalMonitors(uint n, PM[] a);
  [DllImport("dxva2.dll")] static extern bool GetVCPFeatureAndVCPFeatureReply(IntPtr h, byte code, IntPtr t, out uint cur, out uint max);
  [DllImport("dxva2.dll")] static extern bool SetVCPFeature(IntPtr h, byte code, uint v);
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct MI { public int cb; public int l1, t1, r1, b1, l2, t2, r2, b2; public uint f; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dev; }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct DD { public int cb; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string name; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string str; public uint flags; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string id; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string key; }
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool GetMonitorInfo(IntPtr h, ref MI mi);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool EnumDisplayDevices(string dev, uint i, ref DD dd, uint flags);
  // True if a monitor on this HMONITOR has the PG49WCD EDID id (AUS4921). Needed when
  // Windows uses "Generic PnP Monitor", so the physical monitor name lacks "PG49".
  static bool HasPg49Edid(IntPtr hm) {
    var mi = new MI(); mi.cb = Marshal.SizeOf(mi);
    if (!GetMonitorInfo(hm, ref mi)) return false;
    var dd = new DD(); dd.cb = Marshal.SizeOf(dd);
    for (uint i = 0; EnumDisplayDevices(mi.dev, i, ref dd, 0); i++)
      if (dd.id != null && dd.id.ToUpperInvariant().Contains("\\AUS4921\\")) return true;
    return false;
  }
  // Runs f on the PG49 physical monitor. Handle 0 is valid, so no zero check.
  static void OnPg49(Action<IntPtr> f) {
    EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (hm,a,b,c) => {
      uint n; GetNumberOfPhysicalMonitorsFromHMONITOR(hm, out n); var arr = new PM[n];
      if (GetPhysicalMonitorsFromHMONITOR(hm, n, arr)) {
        bool edid = n == 1 && HasPg49Edid(hm);   // only unambiguous without a name match
        foreach (var m in arr) if (m.d.Contains("PG49") || edid) f(m.h);
        DestroyPhysicalMonitors(n, arr);
      }
      return true; }, IntPtr.Zero);
  }
  // -1 = monitor not found or no reply (e.g. while the OSD is open).
  public static int Get(byte code) {
    int r = -1;
    OnPg49(h => { uint cur, max; if (GetVCPFeatureAndVCPFeatureReply(h, code, IntPtr.Zero, out cur, out max)) r = (int)cur; });
    return r;
  }
  public static bool SetAndVerify(byte code, uint v) {
    bool ok = false;
    OnPg49(h => { uint cur, max; ok = SetVCPFeature(h, code, v) && GetVCPFeatureAndVCPFeatureReply(h, code, IntPtr.Zero, out cur, out max) && cur == v; });
    return ok;
  }
}
'@
}

$KvmInputs = @{ dp = 0x0F; hdmi = 0x11; usbc = 0x1A }

function Set-Vcp([byte]$code, [uint32]$v) {
  for ($i = 1; $i -le 15; $i++) { if ([KvmSw]::SetAndVerify($code, $v)) { return }; Start-Sleep 2 }
  throw ("VCP 0x{0:X2}=0x{1:X2} failed" -f $code, $v)
}

# F3 always stays on the side that has the picture: the firmware also applies F3 when
# the active input loses and regains its signal (display off), so a pre-set F3 for the
# other side moved the USB hub away. Rewriting the same input does not apply F3, so if
# the picture is already there but the hub is not, change via the other input.
function Switch-Kvm([string]$To, [string]$PcIn = 'dp') {
  if ($To -eq 'notebook') { $kvm = 3; $in = $KvmInputs.usbc; $via = $KvmInputs[$PcIn] }   # KVM USB-C
  else                    { $kvm = 2; $in = $KvmInputs[$PcIn]; $via = $KvmInputs.usbc }   # KVM USB-B
  $sameInput = [KvmSw]::Get(0x60) -eq $in
  if ($sameInput -and [KvmSw]::Get(0xF3) -eq $kvm) { return }   # already there
  Set-Vcp 0xF3 $kvm; Start-Sleep 2
  if ($sameInput) { Set-Vcp 0x60 $via; Start-Sleep 4 }
  Set-Vcp 0x60 $in
}

function Get-KvmStatus {
  switch ([KvmSw]::Get(0x60)) {
    0x1A    { 'notebook' }
    0x0F    { 'pc-dp' }
    0x11    { 'pc-hdmi' }
    default { 'unknown' }
  }
}

switch ($Target) {
  'status' { Get-KvmStatus }
  ''       { }
  default  { Switch-Kvm $Target $PcInput }
}
