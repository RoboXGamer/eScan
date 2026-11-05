# eScan

A minimal Windows app for scanning documents from network scanners that support eSCL / AirScan. No vendor software or scanner driver required.

## Run from source

Install [uv](https://docs.astral.sh/uv/), then run:

```powershell
git clone https://github.com/RoboXGamer/eScan.git
cd eScan
uv run main.py
```

To build a standalone Windows executable, run `./build.ps1`. The result is `dist/eScan.exe`.

## Usage

1. Select a discovered scanner, or add its network address manually.
2. Choose the scan area, output and resolution, then select **Scan**.
3. Use **+** to add pages and **Save** to export a PDF, PNG or JPEG.

`Ctrl+Enter` scans or adds a page; `Ctrl+S` saves. Multi-page image exports create one file per page.

Network scanners only. Scanning uses the flatbed; document feeders and duplex scanning are not yet supported.
