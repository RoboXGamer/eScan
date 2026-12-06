$ErrorActionPreference = 'Stop'

Push-Location $PSScriptRoot
try {
    New-Item -ItemType Directory -Path dist -Force | Out-Null
    New-Item -ItemType Directory -Path build -Force | Out-Null
    $version = & zig version
    if ($LASTEXITCODE -ne 0) { throw 'Could not determine Zig version' }
    $bindingPath = Join-Path $PSScriptRoot "build/win32-$version.zig"
    if (!(Test-Path -LiteralPath $bindingPath) -or
        (Get-Item -LiteralPath native/win32.h).LastWriteTimeUtc -gt (Get-Item -LiteralPath $bindingPath).LastWriteTimeUtc) {
        $bindings = & zig translate-c -target x86_64-windows-gnu -lc native/win32.h
        if ($LASTEXITCODE -ne 0) { throw "Win32 header translation failed with exit code $LASTEXITCODE" }
        [IO.File]::WriteAllLines($bindingPath, $bindings)
    }
    $zigArgs = @(
        'build-exe', '-target', 'x86_64-windows-gnu',
        '-O', 'ReleaseSmall', '-fstrip', '-flto', '--build-id=none', '--subsystem', 'windows',
        '-lkernel32', '-luser32', '-lgdi32', '-lcomctl32', '-lcomdlg32', '-lwinhttp',
        '-ldnsapi', '-lws2_32', '-lshlwapi', '-lshcore', '-lgdiplus',
        '-lapi-ms-win-core-winrt-l1-1-0', '-lapi-ms-win-core-winrt-string-l1-1-0',
        '-femit-bin=dist/eScan-zig.exe',
        '--dep', 'win32', '-Mroot=native/main.zig', "-Mwin32=$bindingPath"
    )
    & zig @zigArgs
    if ($LASTEXITCODE -ne 0) { throw "Zig failed with exit code $LASTEXITCODE" }
    Get-Item -LiteralPath dist/eScan-zig.exe | Select-Object FullName, Length
} finally {
    Pop-Location
}
