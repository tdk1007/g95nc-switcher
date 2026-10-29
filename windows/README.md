# Windows probe scripts (experimental)

**These are research tools, not part of the switcher.** They were used to see which DDC/CI codes the
monitor answers from a Windows PC. They read and write raw VCP codes, so use them only if you know what
the codes do. Nothing here is needed to use the Mac switcher.

They use Windows' built-in monitor-control API (`dxva2.dll`) from PowerShell and talk to the **first**
monitor Windows lists. With more than one monitor, edit `Get-SamsungHandle` in `ddc_probe_lib.ps1`.

| Script | What it does |
|---|---|
| `ddc_probe_lib.ps1` | shared code: finds the monitor handle, wraps the DDC calls |
| `ddc_scan.ps1 -Out scan.txt` | reads every VCP code 0x00–0xFF and saves the ones that answer |
| `ddc_try.ps1 -Code 96 -Value 15 -Restore 6` | writes a value (here: input `0x60` = 96 → DisplayPort `0x0F` = 15), waits, then writes the restore value back (HDMI 2) |

Run them from a PowerShell window in this folder, for example:

```powershell
powershell -ExecutionPolicy Bypass -File .\ddc_scan.ps1 -Out .\my_scan.txt
```

## What was found

- **DisplayPort 2.1:** no DDC reply at all from the PC.
- **DisplayPort 1.4:** reads and writes work, but the PC is limited to 120 Hz. `0x60=0x0F` and `0x05`/`0x06`
  switched inputs. On firmware 1008.2 the split-screen codes (`E2`/`E3`/`E8`) got no reply.
- `scans/` holds two full scans over DisplayPort 1.4 on firmware 1008.2 (one with split screen on, one
  with it off). They contain only VCP values, no serial numbers.

Still open: DDC over DisplayPort 2.1 on firmware 1009.2, and NVIDIA's I2C API as another route. Pull
requests welcome.
