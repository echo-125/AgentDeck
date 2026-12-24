# Builds AgentDeck desktop release, portable folder (dist/AgentDeck/),
# and standalone installer (dist/AgentDeck-Setup.exe).
$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent $PSScriptRoot
$Crate = Join-Path $Root "desktop-ime"
$Dist = Join-Path $Root "dist"
$Portable = Join-Path $Dist "AgentDeck"
$Csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"

if (-not (Test-Path $Csc)) {
    throw "csc.exe not found at $Csc"
}

Write-Host "==> Building agentdeck-ime release binary..."
Stop-Process -Name AgentDeck, agentdeck-ime -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
Push-Location $Crate
try {
    cargo build --release --offline
    if ($LASTEXITCODE -ne 0) { throw "cargo build failed" }
} finally {
    Pop-Location
}

$ReleaseExe = Join-Path $Crate "target\release\agentdeck-ime.exe"
$ReleaseCfg = Join-Path $Crate "target\release\config.toml"
$IconPath = Join-Path $Crate "app.ico"
$SetupCs = Join-Path $Root "scripts\installer\AgentDeckSetup.cs"
$SetupExe = Join-Path $Dist "AgentDeck-Setup.exe"

if (Test-Path $Portable) {
    Remove-Item -Recurse -Force $Portable
}
New-Item -ItemType Directory -Force -Path $Portable | Out-Null

$PortableExe = Join-Path $Portable "AgentDeck.exe"
Copy-Item -Force $ReleaseExe $PortableExe
if (Test-Path $ReleaseCfg) {
    Copy-Item -Force $ReleaseCfg (Join-Path $Portable "config.toml")
}

Write-Host "==> Compiling standalone installer dist\AgentDeck-Setup.exe..."
$CscArgs = @(
    "/nologo",
    "/target:winexe",
    "/optimize+",
    "/platform:anycpu",
    "/win32icon:$IconPath",
    "/out:$SetupExe",
    "/r:System.dll",
    "/r:System.Drawing.dll",
    "/r:System.Windows.Forms.dll",
    "/resource:$PortableExe,AgentDeck.exe"
)
if (Test-Path (Join-Path $Portable "config.toml")) {
    $CscArgs += "/resource:$(Join-Path $Portable "config.toml"),config.toml"
}
$CscArgs += $SetupCs

& $Csc @CscArgs
if ($LASTEXITCODE -ne 0) { throw "csc.exe failed" }

Write-Host ""
Write-Host "Packaged successfully:"
Get-Item $PortableExe, $SetupExe | Format-Table Name, Length, LastWriteTime
