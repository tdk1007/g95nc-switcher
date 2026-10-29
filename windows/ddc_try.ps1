param([int]$Code, [int]$Value, [int]$Restore, [int]$HoldSeconds = 6)
. "$PSScriptRoot\ddc_probe_lib.ps1"
function Read-Vcp($c) { $h = Get-SamsungHandle; $t=0;$v=0;$x=0; if ([Ddc]::GetVCPFeatureAndVCPFeatureReply($h,[byte]$c,[ref]$t,[ref]$v,[ref]$x)) { $v } else { 'noreply' } }
function Snap { "60={0} FE={1} 2E={2} 2C={3}" -f (Read-Vcp 0x60),(Read-Vcp 0xFE),(Read-Vcp 0x2E),(Read-Vcp 0x2C) }
"{0:HH:mm:ss} before: {1}" -f (Get-Date), (Snap)
$h = Get-SamsungHandle
"{0:HH:mm:ss} write 0x{1:X2}={2} ok={3}" -f (Get-Date), $Code, $Value, [Ddc]::SetVCPFeature($h, [byte]$Code, [uint32]$Value)
Start-Sleep $HoldSeconds
"{0:HH:mm:ss} during: {1}" -f (Get-Date), (Snap)
$ok = $false
for ($i = 0; $i -lt 8 -and -not $ok; $i++) { $h = Get-SamsungHandle; $ok = [Ddc]::SetVCPFeature($h, [byte]$Code, [uint32]$Restore); if (-not $ok) { Start-Sleep 1 } }
"{0:HH:mm:ss} restore 0x{1:X2}={2} ok={3}" -f (Get-Date), $Code, $Restore, $ok
Start-Sleep 3
"{0:HH:mm:ss} after: {1}" -f (Get-Date), (Snap)
