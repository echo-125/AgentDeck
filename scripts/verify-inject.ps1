# Proves the "no-trace caret injection" claim end to end against a real app.
#
# It starts a throwaway Notepad on a fresh workspace probe file, focuses it,
# then pushes a WAV through the AgentDeck TCP protocol from a background process
# so the terminal running this script never holds the foreground. Finally it
# reads Notepad's text back.
#
# Usage: pwsh -File scripts\verify-inject.ps1 [-Wav path] [-Port 7801]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Wav = "desktop-ime\tests\fixtures\zh-test.wav",

    [ValidateRange(1, 65535)]
    [int]$Port = 7801
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms

Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class Win {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int max);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int max);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, StringBuilder l);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="SendMessageW")]
    public static extern IntPtr SendMessageText(IntPtr h, uint msg, IntPtr w, string l);
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);

    public const uint WM_GETTEXT = 0x000D;
    public const uint WM_GETTEXTLENGTH = 0x000E;
    public const uint WM_SETTEXT = 0x000C;

    public static void ForceForeground(IntPtr hwnd) {
        IntPtr fg = GetForegroundWindow();
        uint fgThread = 0, me = GetCurrentThreadId();
        if (fg != IntPtr.Zero) { GetWindowThreadProcessId(fg, out fgThread); }
        bool attached = false;
        if (fgThread != 0 && fgThread != me) { attached = AttachThreadInput(fgThread, me, true); }
        SetForegroundWindow(hwnd);
        BringWindowToTop(hwnd);
        if (attached) { AttachThreadInput(fgThread, me, false); }
    }

    // Notepad on Win11 hosts its text area deeper than a direct child (the
    // store/WinUI window is wrapped in an ApplicationFrameWindow/CoreWindow),
    // and the text control is RichEditD2DPT there while classic builds use
    // Edit/RichEdit20W. EnumChildWindows walks every descendant, so search all
    // of them and prefer visible controls.
    private static readonly string[] EditClasses = {
        "RichEditD2DPT", "RichEditD2D", "RichEdit50W", "RichEdit20W", "Edit"
    };

    public static IntPtr FindEditControl(IntPtr root) {
        if (root == IntPtr.Zero) { return IntPtr.Zero; }
        var any = new Dictionary<string, IntPtr>();
        var visible = new Dictionary<string, IntPtr>();
        EnumChildWindows(root, (h, l) => {
            var sb = new StringBuilder(128);
            if (GetClassNameW(h, sb, sb.Capacity) > 0) {
                string cls = sb.ToString();
                if (Array.IndexOf(EditClasses, cls) >= 0) {
                    if (!any.ContainsKey(cls)) { any[cls] = h; }
                    if (IsWindowVisible(h) && !visible.ContainsKey(cls)) { visible[cls] = h; }
                }
            }
            return true;
        }, IntPtr.Zero);
        foreach (var cls in EditClasses) {
            if (visible.ContainsKey(cls)) { return visible[cls]; }
        }
        foreach (var cls in EditClasses) {
            if (any.ContainsKey(cls)) { return any[cls]; }
        }
        return IntPtr.Zero;
    }

    public static string ReadControlText(IntPtr edit) {
        if (edit == IntPtr.Zero) { return null; }
        int len = (int)SendMessage(edit, WM_GETTEXTLENGTH, IntPtr.Zero, IntPtr.Zero);
        if (len < 0) { return null; }
        var sb = new StringBuilder(len + 2);
        SendMessage(edit, WM_GETTEXT, (IntPtr)(len + 1), sb);
        return sb.ToString();
    }

    public static string ReadEditText(IntPtr root) {
        return ReadControlText(FindEditControl(root));
    }

    public static void ClearEditText(IntPtr root) {
        IntPtr edit = FindEditControl(root);
        if (edit != IntPtr.Zero) {
            SendMessageText(edit, WM_SETTEXT, IntPtr.Zero, "");
        }
    }

    // UWP-hosted Notepad windows belong to ApplicationFrameHost rather than
    // the launched notepad.exe, so Process.MainWindowHandle can be zero. The
    // probe file name is unique and shows up in the window title either way.
    public static IntPtr FindWindowByTitleToken(string token) {
        IntPtr hit = IntPtr.Zero;
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) { return true; }
            var title = new StringBuilder(512);
            GetWindowTextW(h, title, title.Capacity);
            if (title.ToString().IndexOf(token, StringComparison.OrdinalIgnoreCase) < 0) { return true; }
            if (FindEditControl(h) == IntPtr.Zero) { return true; }
            hit = h;
            return false;
        }, IntPtr.Zero);
        return hit;
    }
}
"@

function Focus-Hwnd([IntPtr]$h) {
    [Win]::ForceForeground($h)
    Start-Sleep -Milliseconds 250
}

$repo = Split-Path -Parent $PSScriptRoot
$token = "ad-inject-" + [Guid]::NewGuid().ToString("N").Substring(0, 12)
$work = Join-Path $repo ("verify.inject." + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$probeFile = Join-Path $work ($token + ".txt")
[System.IO.File]::WriteAllText($probeFile, "")

$np = $null
$sender = $null
$exitCode = 1
Push-Location $repo
try {
    # Open a fresh workspace probe file so a restored Notepad session cannot
    # pre-fill the text we are about to assert on.
    $npInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $npInfo.FileName = "notepad.exe"
    $npInfo.ArgumentList.Add($probeFile)
    $npInfo.WorkingDirectory = $repo
    $npInfo.UseShellExecute = $false
    $np = [System.Diagnostics.Process]::Start($npInfo)

    $npHwnd = [IntPtr]::Zero
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 250
        $np.Refresh()
        if ($np.MainWindowHandle -ne [IntPtr]::Zero -and [Win]::FindEditControl($np.MainWindowHandle) -ne [IntPtr]::Zero) {
            $npHwnd = $np.MainWindowHandle
            break
        }
        $byTitle = [Win]::FindWindowByTitleToken($token)
        if ($byTitle -ne [IntPtr]::Zero) {
            $npHwnd = $byTitle
            break
        }
    }
    if ($npHwnd -eq [IntPtr]::Zero) { throw "Notepad window/edit control never appeared" }
    Write-Host ("Notepad hwnd: {0}" -f $npHwnd)

    Focus-Hwnd $npHwnd
    [Win]::ClearEditText($npHwnd)
    Start-Sleep -Milliseconds 150

    $fg = [Win]::GetForegroundWindow()
    if ($fg -ne $npHwnd) { Write-Host "WARN: could not take the foreground; the injection check may be skipped" }

    # Send from a separate hidden process so this terminal never becomes the
    # foreground target. ArgumentList quotes every argument correctly, including
    # the workspace path and a WAV path that contains spaces.
    $senderInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $senderInfo.FileName = (Get-Process -Id $PID).Path
    foreach ($arg in @(
        "-NoProfile", "-NonInteractive", "-File", (Join-Path $repo "scripts\send-wav.ps1"),
        "-Wav", $Wav, "-Port", [string]$Port
    )) {
        $senderInfo.ArgumentList.Add($arg)
    }
    $senderInfo.WorkingDirectory = $repo
    $senderInfo.UseShellExecute = $false
    $senderInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $senderInfo.RedirectStandardOutput = $true
    $senderInfo.RedirectStandardError = $true
    $sender = [System.Diagnostics.Process]::Start($senderInfo)
    $stdoutTask = $sender.StandardOutput.ReadToEndAsync()
    $stderrTask = $sender.StandardError.ReadToEndAsync()

    # Keep Notepad in front while the audio is transcribed.
    for ($i = 0; $i -lt 120; $i++) {
        if ($sender.HasExited) { break }
        Focus-Hwnd $npHwnd
        Start-Sleep -Milliseconds 250
    }
    if (-not $sender.WaitForExit(30000)) {
        try { $sender.Kill($true) } catch { }
        Write-Host "WARN: send-wav.ps1 did not finish within the wait budget"
    }
    $senderOut = $stdoutTask.GetAwaiter().GetResult()
    $senderErr = $stderrTask.GetAwaiter().GetResult()
    Focus-Hwnd $npHwnd
    Start-Sleep -Milliseconds 600

    Write-Host "--- sender output ---"
    if ($senderOut) { $senderOut.TrimEnd() -split "\r?\n" | ForEach-Object { Write-Host $_ } }
    if ($senderErr) {
        Write-Host "--- sender stderr ---"
        $senderErr.TrimEnd() -split "\r?\n" | ForEach-Object { Write-Host $_ }
    }

    $text = [Win]::ReadEditText($npHwnd)
    Write-Host "--- notepad text ---"
    Write-Host ("[{0}]" -f $text)

    try {
        $clip = Get-Clipboard -Raw -ErrorAction Stop
        Write-Host ("--- clipboard ---`n[{0}]" -f $clip)
    }
    catch {
        Write-Host ("--- clipboard unreadable: {0}" -f $_.Exception.Message)
    }

    if ($null -eq $text) {
        Write-Host "RESULT: NOT INJECTED (Notepad edit control not found)"
        $exitCode = 1
    }
    elseif ([string]::IsNullOrWhiteSpace($text)) {
        Write-Host "RESULT: NOT INJECTED"
        $exitCode = 1
    }
    else {
        Write-Host "RESULT: INJECTED"
        $exitCode = 0
    }
}
finally {
    if ($null -ne $sender) {
        if (-not $sender.HasExited) {
            try { $sender.Kill($true) } catch { }
        }
        $sender.Dispose()
    }
    if ($null -ne $np -and -not $np.HasExited) {
        try { $np.CloseMainWindow() | Out-Null } catch { }
        Start-Sleep -Milliseconds 400
    }
    if ($null -ne $np) {
        if (-not $np.HasExited) {
            try { $np.Kill() } catch { }
        }
        $np.Dispose()
    }
    Pop-Location
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode
