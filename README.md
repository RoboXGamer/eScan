# eScan — minimal eSCL scanner

Version: **0.1.0-alpha.1**

A small, fast PyQt6 scanner app that talks directly to network scanners over **eSCL / AirScan** — no WIA/TWAIN, no HP Smart, no vendor driver.

## Run

```bash
uv run "C:\Users\A5IN\escan\main.py"
```

`uv` reads the inline PEP 723 dependencies (`PyQt6`, `requests`, `zeroconf`, `Pillow`, `PyMuPDF`) and installs them automatically.

To build the Windows executable, install `uv` and run `./build.ps1` in PowerShell. The executable is written to `dist/eScan.exe`; build output is not tracked by Git.

## Usage

1. The app discovers scanners on the LAN via mDNS (`_uscan._tcp`).
   It uses the network address returned by discovery, avoiding a second `.local` hostname lookup.
2. The first discovered scanner is selected automatically. Use the scanner button in the header to select another or add one manually.
3. Choose the scan area, output mode, and resolution, then click **Scan**. The output and resolution choices are read from the scanner's supported settings.
4. The scanned page is previewed. Click **+** to add another page to the same document, then **Save** as PDF, PNG, or JPEG. Image export writes one numbered image per page for multi-page documents. **Start new document** begins a separate scan and warns before replacing an unsaved document.
5. If discovery fails, open the scanner selector and add its address, for example `http://192.168.x.x:8080`.
6. **Scanner info**, **Details**, and **Retry settings** are available in the scanner selector. Settings requests retry temporary connection failures automatically.

Keyboard: `Ctrl+Enter` scans the first page or adds another page, `Ctrl+S` saves.

## Why it works this way

- **eSCL over HTTP**, default port `8080` for HP Ink Tank printers.
- HP Ink Tank's `https://...:443` endpoint can fail TLS (`SSLV3_ALERT_HANDSHAKE_FAILURE`); for HP scanners only, the app retries HTTP on port `8080` after a TLS failure.
- Scan settings use compact XML and the eSCL field order; some scanners accept a malformed request while silently using defaults.
- Length units are **1/300 inch**. A4 = `2481 x 3508`.
- `ContentRegionUnits = escl:ThreeHundredthsOfInches` is required.
- JPEG is requested when supported for progressive preview; PDF responses are rendered with PyMuPDF.
- `GET /eSCL/ScanJobs/{id}` returns `405`; the app fetches `/NextDocument` directly and retries while the page scans.

## Useful endpoints

| Endpoint | Purpose |
|---|---|
| `GET /eSCL/ScannerCapabilities` | resolutions, color modes, max area |
| `GET /eSCL/ScannerStatus` | Idle / Processing / job history |
| `POST /eSCL/ScanJobs` | create scan job (201 + Location) |
| `GET /eSCL/ScanJobs/{id}/NextDocument` | fetch scanned page (PDF/JPEG) |

## Notes / limits

- Network scanners only. USB-only printers need WIA/TWAIN.
- One page per scan; use **+** to combine multiple scans. No ADF/duplex handling yet (`InputSource` is hardcoded to `Platen`).
- Available area choices and resolutions depend on the selected flatbed's reported capabilities. If capability discovery fails, the app offers basic A4, 300 dpi defaults and reports the fallback.
- When a scanner supports grayscale at the chosen resolution, black-and-white scans use grayscale capture followed by a binary conversion; PNG and PDF preserve the resulting black and white pixels. JPEG uses lossy compression.
- Raster scan dimensions are checked against the selected area and resolution; an incompatible result is rejected instead of saved silently.
- When the scanner supports JPEG and streams a sequential JPEG, the preview reveals received image data as it arrives. Other formats use an indeterminate scan line and reveal the page after transfer.
- PDF pages exported as images are rendered at 300 dpi.
- Feeder, duplex, and other advanced capabilities are not yet implemented.
