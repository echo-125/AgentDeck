# Proves the "no-trace caret injection" claim end to end against a real app.
#
# It starts a throwaway Notepad, focuses it, then pushes a WAV through the
# AgentDeck TCP protocol from a background process so the terminal running this
# script never holds the foreground. Finally it reads Notepad's text back.
#
# Usage: pwsh -File scripts\verify-inject.ps1 [-Wav path] [-Port 7801]
param(
    [string]$Wav = "desktop-asr\zh-test.wav",
    [int]$Port = 7801
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Windows.Forms

Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class Win {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr p, IntPtr c, string cls, string title);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int max);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, StringBuilder l);
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);

    public const uint WM_GETTEXT = 0x000D;
    public const uint WM_GETTEXTLENGTH = 0x000E;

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

    // Notepad on Win11 hosts a RichEditD2DPT child; older builds use Edit.
    public static string ReadEditText(IntPtr hwnd) {
        string[] classes = { "RichEditD2DPT", "Edit", "RichEdit20W" };
        foreach (var cls in classes) {
            IntPtr edit = FindWindowEx(hwnd, IntPtr.Zero, cls, null);
            if (edit == IntPtr.Zero) { continue; }
            int len = (int)SendMessage(edit, WM_GETTEXTLENGTH, IntPtr.Zero, IntPtr.Zero);
            var sb = new StringBuilder(len + 2);
            SendMessage(edit, WM_GETTEXT, (IntPtr)(len + 1), sb);
            return sb.ToString();
        }
        return null;
    }
}
"@

function Focus-Hwnd([IntPtr]$h) {
    [Win]::ForceForeground($h)
    Start-Sleep -Milliseconds 250
}

$repo = Split-Path -Parent $PSScriptRoot
Push-Location $repo
try {
    $np = Start-Process notepad -PassThru
    Start-Sleep -Seconds 2
    $np.Refresh()
    $npHwnd = $np.MainWindowHandle
    if ($npHwnd -eq [IntPtr]::Zero) { throw "Notepad window never appeared" }
    Write-Host ("Notepad hwnd: {0}" -f $npHwnd)

    Focus-Hwnd $npHwnd
    $fg = [Win]::GetForegroundWindow()
    if ($fg -ne $npHwnd) { Write-Host "WARN: could not take the foreground; the injection check may be skipped" }

    # Send from a separate hidden process so this terminal never becomes the
    # foreground target.
    $out = Join-Path $env:TEMP "agentdeck-send-$(Get-Random).log"
    $sender = Start-Process pwsh -ArgumentList @(
        "-NoProfile", "-NonInteractive", "-File", (Join-Path $repo "scripts\send-wav.ps1"),
        "-Wav", $Wav, "-Port", $Port
    ) -WindowStyle Hidden -PassThru -RedirectStandardOutput $out

    # Keep Notepad in front while the audio is transcribed.
    for ($i = 0; $i -lt 40; $i++) {
        if ($sender.HasExited) { break }
        Focus-Hwnd $npHwnd
        Start-Sleep -Milliseconds 250
    }
    $sender.WaitForExit(10000) | Out-Null
    Focus-Hwnd $npHwnd
    Start-Sleep -Milliseconds 600

    Write-Host "--- sender output ---"
    Get-Content $out -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
    Remove-Item $out -ErrorAction SilentlyContinue

    $text = [Win]::ReadEditText($npHwnd)
    Write-Host "--- notepad text ---"
    Write-Host ("[{0}]" -f $text)

    $clip = Get-Clipboard -Raw
    Write-Host ("--- clipboard ---`n[{0}]" -f $clip)

    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Host "RESULT: NOT INJECTED"
        exit 1
    }
    Write-Host "RESULT: INJECTED"
    exit 0
}
finally {
    if ($np -and -not $np.HasExited) { $np.CloseMainWindow() | Out-Null; Start-Sleep -Milliseconds 400 }
    if ($np -and -not $np.HasExited) { $np.Kill() }
    Pop-Location
}
