$src = @'
using System;
using System.Runtime.InteropServices;
public static class Ddc {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct PHYSICAL_MONITOR { public IntPtr h; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string desc; }
  public delegate bool MonEnum(IntPtr hMon, IntPtr hdc, IntPtr rect, IntPtr data);
  [DllImport("user32.dll")] public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonEnum cb, IntPtr data);
  [DllImport("dxva2.dll")] public static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr h, out uint n);
  [DllImport("dxva2.dll")] public static extern bool GetPhysicalMonitorsFromHMONITOR(IntPtr h, uint n, [Out] PHYSICAL_MONITOR[] a);
  [DllImport("dxva2.dll")] public static extern bool GetVCPFeatureAndVCPFeatureReply(IntPtr h, byte code, out uint type, out uint cur, out uint max);
  [DllImport("dxva2.dll")] public static extern bool SetVCPFeature(IntPtr h, byte code, uint val);
}
'@
if (-not ([System.Management.Automation.PSTypeName]'Ddc').Type) { Add-Type -TypeDefinition $src }
function Get-SamsungHandle {
  $mons = New-Object System.Collections.ArrayList
  [Ddc]::EnumDisplayMonitors([IntPtr]::Zero, [IntPtr]::Zero, { param($h,$a,$b,$c) [void]$mons.Add($h); $true }, [IntPtr]::Zero) | Out-Null
  $n = 0; [Ddc]::GetNumberOfPhysicalMonitorsFromHMONITOR($mons[0], [ref]$n) | Out-Null
  $arr = New-Object Ddc+PHYSICAL_MONITOR[] $n
  [Ddc]::GetPhysicalMonitorsFromHMONITOR($mons[0], $n, $arr) | Out-Null
  $arr[0].h
}
