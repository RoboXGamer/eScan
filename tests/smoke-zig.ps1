$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class Ui {
    private delegate bool EnumProc(IntPtr hwnd, IntPtr cookie);
    [DllImport("user32")] private static extern bool EnumWindows(EnumProc callback, IntPtr cookie);
    [DllImport("user32")] private static extern bool EnumChildWindows(IntPtr hwnd, EnumProc callback, IntPtr cookie);
    [DllImport("user32")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32", CharSet=CharSet.Unicode)] private static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int max);
    [DllImport("user32", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr w, IntPtr l);
    [DllImport("user32", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr w, string l);
    [DllImport("user32")] public static extern bool PostMessage(IntPtr hwnd, int msg, IntPtr w, IntPtr l);
    [DllImport("user32")] public static extern IntPtr GetDlgItem(IntPtr hwnd, int id);
    [DllImport("user32")] public static extern int GetDlgCtrlID(IntPtr hwnd);
    [DllImport("user32")] public static extern bool IsWindowEnabled(IntPtr hwnd);
    [DllImport("user32")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32", CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, StringBuilder text, int max);
    public struct COPYDATASTRUCT { public IntPtr dwData; public uint cbData; public IntPtr lpData; }
    [DllImport("user32", EntryPoint="SendMessageW", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, int msg, IntPtr w, ref COPYDATASTRUCT l);
    public static void SendCopyData(IntPtr hwnd, string text) {
        byte[] bytes = Encoding.UTF8.GetBytes(text);
        IntPtr mem = Marshal.AllocHGlobal(bytes.Length);
        Marshal.Copy(bytes, 0, mem, bytes.Length);
        var cds = new COPYDATASTRUCT { dwData = IntPtr.Zero, cbData = (uint)bytes.Length, lpData = mem };
        SendMessage(hwnd, 0x4a, IntPtr.Zero, ref cds);
        Marshal.FreeHGlobal(mem);
    }
    public static string Text(IntPtr hwnd) {
        var text = new StringBuilder(1024);
        if (SendMessage(hwnd, 14, IntPtr.Zero, IntPtr.Zero).ToInt64() > 0)
            SendMessageText(hwnd, 13, (IntPtr)text.Capacity, text);
        return text.ToString();
    }
    [DllImport("user32", EntryPoint="SendMessageW", CharSet=CharSet.Unicode)]
    private static extern IntPtr SendMessageText(IntPtr hwnd, int msg, IntPtr w, StringBuilder l);
    public static IntPtr Window(uint pid, string name) {
        IntPtr result = IntPtr.Zero;
        EnumWindows(delegate(IntPtr hwnd, IntPtr cookie) {
            uint found; GetWindowThreadProcessId(hwnd, out found);
            if (found != pid) return true;
            var title = new StringBuilder(256);
            GetWindowText(hwnd, title, title.Capacity);
            if (!title.ToString().StartsWith(name)) return true;
            result = hwnd;
            return false;
        }, IntPtr.Zero);
        return result;
    }
    public static IntPtr[] Children(IntPtr parent) {
        var result = new List<IntPtr>();
        EnumChildWindows(parent, delegate(IntPtr hwnd, IntPtr cookie) { result.Add(hwnd); return true; }, IntPtr.Zero);
        return result.ToArray();
    }
    public static string Class(IntPtr hwnd) {
        var result = new StringBuilder(256);
        GetClassName(hwnd, result, result.Capacity);
        return result.ToString();
    }
}
'@

function Wait-Until([scriptblock]$Condition, [string]$What) {
    for ($attempt = 0; $attempt -lt 100; $attempt++) {
        $result = & $Condition
        if ($result) { return $result }
        Start-Sleep -Milliseconds 100
    }
    throw "Timed out waiting for $What"
}

$build = Join-Path (Split-Path $PSScriptRoot) 'build'
New-Item -Path $build -ItemType Directory -Force | Out-Null
$work = Join-Path $build ('smoke-' + [Guid]::NewGuid().ToString('N'))
New-Item -Path $work -ItemType Directory | Out-Null
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
$bmp = New-Object System.Drawing.Bitmap 80, 120
$graphics = [Drawing.Graphics]::FromImage($bmp)
$graphics.Clear([Drawing.Color]::White)
$graphics.FillRectangle([Drawing.Brushes]::RoyalBlue, 2, 2, 55, 50)
$graphics.FillRectangle([Drawing.Brushes]::Crimson, 40, 65, 38, 50)
$bmp.Save((Join-Path $work 'fixture.jpg'), [Drawing.Imaging.ImageFormat]::Jpeg)
$graphics.Dispose()
$bmp.Dispose()
$port = Get-Random -Minimum 20000 -Maximum 40000
$job = Start-Job -ArgumentList $work,$port -ScriptBlock {
    param($work,$port)
    $listener = [Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$port/")
    $listener.Start()
    New-Item -Path (Join-Path $work 'ready') -ItemType File | Out-Null
    $scan = 0
    try {
        while ($listener.IsListening) {
            $context = $listener.GetContext()
            $request = $context.Request
            $response = $context.Response
            $path = $request.Url.AbsolutePath
            if ($path -eq '/shutdown') { $response.Close(); break }
            $body = [byte[]]@()
            [IO.File]::AppendAllText((Join-Path $work 'requests.log'), "$($request.HttpMethod) $path`n")
            switch -Regex ($path) {
                '/ScannerCapabilities$' {
                    $xml = '<s:ScannerCapabilities xmlns:s="urn:scan" xmlns:p="urn:pwg"><s:Platen><s:PlatenInputCaps><s:MaxWidth>80</s:MaxWidth><s:MaxHeight>120</s:MaxHeight><s:SettingProfile><s:ColorModes><s:ColorMode>RGB24</s:ColorMode><s:ColorMode>Grayscale8</s:ColorMode><s:ColorMode>BlackAndWhite1</s:ColorMode></s:ColorModes><s:DocumentFormats><p:DocumentFormat>image/jpeg</p:DocumentFormat><s:DocumentFormatExt>image/jpeg</s:DocumentFormatExt></s:DocumentFormats><s:SupportedResolutions><s:DiscreteResolutions><s:DiscreteResolution><s:XResolution>300</s:XResolution><s:YResolution>300</s:YResolution></s:DiscreteResolution></s:DiscreteResolutions></s:SupportedResolutions></s:SettingProfile></s:PlatenInputCaps></s:Platen></s:ScannerCapabilities>'
                    $response.ContentType = 'text/xml'
                    $body = [Text.Encoding]::UTF8.GetBytes($xml)
                }
                '/ScanJobs$' {
                    $reader = [IO.StreamReader]::new($request.InputStream)
                    $settings = $reader.ReadToEnd()
                    [IO.File]::AppendAllText((Join-Path $work 'requests.log'), "$settings`n")
                    $reader.Dispose()
                    if ($settings -notmatch '<pwg:Width>80</pwg:Width><pwg:Height>120</pwg:Height>') {
                        $response.StatusCode = 400
                    } else {
                        $scan++
                        $response.StatusCode = 201
                        $response.RedirectLocation = "/eSCL/ScanJobs/$scan"
                    }
                }
                '/NextDocument$' {
                    $pdf = Join-Path $work 'merged.pdf'
                    if ($scan -eq 3 -and (Test-Path -LiteralPath $pdf)) {
                        $response.ContentType = 'application/pdf'
                        $body = [IO.File]::ReadAllBytes($pdf)
                    } else {
                        $response.ContentType = 'image/jpeg'
                        $body = [IO.File]::ReadAllBytes((Join-Path $work 'fixture.jpg'))
                    }
                }
                default { $response.StatusCode = 404 }
            }
            $response.ContentLength64 = $body.Length
            if ($body.Length) { $response.OutputStream.Write($body, 0, $body.Length) }
            $response.Close()
        }
    } finally { $listener.Close() }
}

$AUTOMATION = 0x8014
function Get-State {
    [Ui]::SendMessage($main, $AUTOMATION, [IntPtr]::Zero, [IntPtr]::Zero).ToInt32()
}
function Invoke-Automation([int]$Cmd, [int]$Arg = 0) {
    [void][Ui]::PostMessage($main, $AUTOMATION, [IntPtr]$Cmd, [IntPtr]$Arg)
}
function Test-Flag([int]$Flag) { ((Get-State) -band $Flag) -ne 0 }
function Wait-Ready { Wait-Until { !(Test-Flag 8) } 'idle' | Out-Null }

function Save-Test([string]$Name, [int]$Format = 0, [string]$Expected = $Name) {
    Write-Host "Saving $Name"
    Invoke-Automation 4
    $dialog = Wait-Until { [Ui]::Window($proc.Id, 'Save document').ToInt64() } 'Save document dialog'
    $dialog = [IntPtr]$dialog
    $edit = Wait-Until {
        [Ui]::Children($dialog) | Where-Object { [Ui]::Class($_) -eq 'Edit' -and [Ui]::GetDlgCtrlID($_) -eq 1001 } | Select-Object -First 1
    } 'file name input'
    if ($Format) {
        Start-Sleep -Milliseconds 300
        $combo = [Ui]::Children($dialog) | Where-Object { [Ui]::Class($_) -eq 'ComboBox' -and [Ui]::Text($_) -like 'PDF document*' } | Select-Object -First 1
        if (!$combo) {
            [Ui]::Children($dialog) | ForEach-Object { Write-Host ("{0:X} {1} {2}" -f [Ui]::GetDlgCtrlID($_),[Ui]::Class($_),[Ui]::Text($_)) }
            throw 'Could not find file type dropdown'
        }
        $element = [Windows.Automation.AutomationElement]::FromHandle($combo)
        [void][Ui]::SetForegroundWindow($dialog)
        $element.SetFocus()
        [Windows.Forms.SendKeys]::SendWait('{F4}')
        $names = @('PDF document', 'PNG images', 'JPEG images')
        for ($i = 0; $i -lt 6; $i++) {
            $current = [Ui]::Text($combo).Split('(')[0].Trim()
            $index = [Array]::IndexOf($names, $current)
            if ($index -eq $Format) { break }
            $key = if ($index -gt $Format) { '{UP}' } else { '{DOWN}' }
            [Windows.Forms.SendKeys]::SendWait($key)
            Start-Sleep -Milliseconds 80
        }
        [Windows.Forms.SendKeys]::SendWait('{ENTER}')
        Start-Sleep -Milliseconds 100
        Write-Host ("Selected " + [Ui]::Text($combo))
    }
    [void][Ui]::SendMessage($edit, 0xC, [IntPtr]::Zero, (Join-Path $work $Name))
    [void][Ui]::PostMessage($dialog, 0x111, [IntPtr]1, [Ui]::GetDlgItem($dialog, 1))
    $path = Join-Path $work $Expected
    Wait-Until { (Test-Path -LiteralPath $path) -and !(Test-Flag 8) } "saved $Expected" | Out-Null
    return Get-Item -LiteralPath $path
}

$proc = $null
try {
    Wait-Until { Test-Path -LiteralPath (Join-Path $work 'ready') } 'mock scanner' | Out-Null
    $proc = Start-Process -FilePath (Resolve-Path (Join-Path $PSScriptRoot '../dist/eScan-zig.exe')) -PassThru
    $main = [IntPtr](Wait-Until { [Ui]::Window($proc.Id, 'eScan').ToInt64() } 'native eScan window')
    [Ui]::SendCopyData($main, "http://127.0.0.1:$port")
    Invoke-Automation 1
    Wait-Until { Test-Flag 1 } 'capability controls' | Out-Null
    Wait-Ready
    Invoke-Automation 2
    Wait-Until { Test-Flag 2 } 'first scan and preview' | Out-Null
    Wait-Ready
    Write-Host 'First scan complete'
    Invoke-Automation 3
    Wait-Until { Test-Flag 4 } 'second scan and navigation' | Out-Null
    Wait-Ready
    Write-Host 'Second scan complete'
    Invoke-Automation 5
    Save-Test 'merged.pdf'
    Save-Test 'export.png' 0 'export-002.png'
    Save-Test 'export.jpg' 0 'export-002.jpg'
    Invoke-Automation 2
    Wait-Until { (Test-Flag 1) -and !(Test-Flag 4) } 'PDF scan and rendered preview' | Out-Null
    Wait-Ready
    Save-Test 'source.pdf'
    if ((Get-FileHash (Join-Path $work 'merged.pdf')).Hash -ne (Get-FileHash (Join-Path $work 'source.pdf')).Hash) { throw 'Single PDF source was modified' }
    Save-Test 'pdf.png' 0 'pdf-002.png'
    Invoke-Automation 8 2
    Invoke-Automation 2
    Wait-Until { @(Get-Content (Join-Path $work 'requests.log') | Where-Object {$_ -match '/4/NextDocument'}).Count -ge 1 -and !(Test-Flag 8) } 'black and white scan' | Out-Null
    Wait-Ready
    $mono = Save-Test 'mono.png'
    $bytes = [IO.File]::ReadAllBytes($mono.FullName)
    if ($bytes[24] -ne 1 -or $bytes[25] -ne 0) { throw 'Expected 1-bit grayscale PNG' }
    if (!$proc.CloseMainWindow() -or !$proc.WaitForExit(5000) -or $proc.ExitCode -ne 0) { throw 'Native process did not close normally' }
    "PASSED: $work"
} finally {
    if ($proc -and !$proc.HasExited) { Stop-Process -Id $proc.Id }
    try { Invoke-WebRequest -UseBasicParsing -TimeoutSec 3 "http://127.0.0.1:$port/shutdown" | Out-Null } catch {}
    Wait-Job $job -Timeout 4 | Out-Null
    Receive-Job $job -ErrorAction Continue
    if ($job.State -ne 'Running') { Remove-Job $job }
}