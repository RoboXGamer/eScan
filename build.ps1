$ErrorActionPreference = 'Stop'

Push-Location $PSScriptRoot
try {
    uv run --no-project --with pyinstaller --with PyQt6 --with requests --with zeroconf --with Pillow --with PyMuPDF python -m PyInstaller `
        --noconfirm --noupx --onefile --windowed --name eScan --additional-hooks-dir build_hooks `
        --exclude-module numpy --exclude-module setuptools --exclude-module scipy --exclude-module matplotlib `
        --exclude-module PIL.AvifImagePlugin --exclude-module PIL.Jpeg2KImagePlugin --exclude-module PIL.WebPImagePlugin `
        --distpath dist --workpath build/pyinstaller --specpath build packaged_entry.py
    if ($LASTEXITCODE -ne 0) { throw "PyInstaller failed with exit code $LASTEXITCODE" }
    Write-Host "Built $PSScriptRoot\dist\eScan.exe"
} finally {
    Pop-Location
}
