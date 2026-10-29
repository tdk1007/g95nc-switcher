param([string]$Out)
. "$PSScriptRoot\ddc_probe_lib.ps1"
$h = Get-SamsungHandle
$rows = foreach ($code in 0..255) {
  $t=0;$c=0;$x=0
  if ([Ddc]::GetVCPFeatureAndVCPFeatureReply($h, [byte]$code, [ref]$t, [ref]$c, [ref]$x)) { "{0:X2} cur={1} max={2}" -f $code,$c,$x }
}
$rows | Set-Content -Encoding utf8 $Out
$rows
