# eScan — minimal eSCL scanner

A small, fast PyQt6 scanner app that talks directly to network scanners over **eSCL / AirScan** — no WIA/TWAIN, no HP Smart, no vendor driver.

## Run

```bash
uv run "C:\Users\A5IN\escan\main.py"
```

`uv` reads the inline PEP 723 dependencies (`PyQt6`, `requests`, `zeroconf`, `Pillow`, `PyMuPDF`) and installs them automatically.

## Usage

1. The app discovers scanners on the LAN via mDNS (`_uscan._tcp`).
2. **One card per printer** — duplicate `_uscan` / `_uscans` advertisements are merged.
3. Pick a printer, choose DPI + color mode, click **Scan**.
4. The PDF is previewed. Click **Save** to keep it.
5. If mDNS fails, add the printer manually: `http://192.168.x.x:8080` → **Add**.
6. **Printer info** shows the raw `ScannerCapabilities` XML; **Details** shows the app log.

Keyboard: `Ctrl+Enter` scan, `Ctrl+S` save.

## Why it works this way

- **eSCL over HTTP**, default port `8080` for HP Ink Tank printers.
- HP Ink Tank's `https://...:443` endpoint fails TLS (`SSLV3_ALERT_HANDSHAKE_FAILURE`), so the app normalizes HTTPS URLs to HTTP `:8080`.
- ScanSettings must be **compact XML** — the HP parser returns `409 Conflict` for the pretty-printed version.
- Length units are **1/300 inch**. A4 = `2481 x 3508`.
- `ContentRegionUnits = escl:ThreeHundredthsOfInches` is required.
- HP returns **PDF** by default; it's rendered for preview with PyMuPDF.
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
- One page per scan; no ADF/duplex handling yet (`InputSource` is hardcoded to `Platen`).
- Default scan area is A4; change `build_settings()` for Letter or custom sizes.
