# eScan

A minimal Windows app for scanning documents from network scanners that support eSCL / AirScan. No vendor software or scanner driver required.

## Build the Zig version

On x64 Windows 10 or later, use Zig 0.17.0.

```powershell
./build-zig.ps1
./dist/eScan-zig.exe
```

The build translates Windows SDK declarations to Zig. The executable uses Windows for the UI, DNS-SD discovery, HTTP, image decoding, and PDF rendering. It ships as one executable with no bundled runtime, about 154 KiB on disk.

When you save a document containing several scans, incoming PDF pages are rasterized at 300 dpi for the combined PDF. Saving a single scan returned as a PDF preserves that PDF byte for byte.

The smoke test drives the built executable against a loopback eSCL scanner and checks scanning, paging, and every export format:

```powershell
./tests/smoke-zig.ps1
```

## Python reference version

Install [uv](https://docs.astral.sh/uv/), then run:

```powershell
git clone https://github.com/RoboXGamer/eScan.git
cd eScan
uv run main.py
```

To build the Python package for comparison, run `./build.ps1`. The result is `dist/eScan.exe`.

## Usage

1. Select a discovered scanner, or add its network address manually.
2. Choose the scan area, output and resolution, then select **Scan**.
3. Use **+** to add pages and **Save** to export a PDF, PNG or JPEG.

`Ctrl+Enter` scans or adds a page; `Ctrl+S` saves. Multi-page image exports create one file per page.

Network scanners only. Scanning uses the flatbed; document feeders and duplex scanning are not yet supported.
