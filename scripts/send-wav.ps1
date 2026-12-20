# Sends a real WAV through the real TCP protocol to a running AgentDeck IME,
# then checks the RESULT that comes back.
#
# Usage: pwsh -File scripts/send-wav.ps1 -Wav <path> [-Port 7801] [-DeviceName "iPhone 4s"]
param(
    [Parameter(Mandatory = $true)][string]$Wav,
    [int]$Port = 7801,
    [string]$DeviceName = "iPhone 4s",
    [string]$Platform = "ios6",
    [string]$TriggerMode = "hold",
    [string]$Host_ = "127.0.0.1"
)

$ErrorActionPreference = "Stop"

function Frame([byte]$type, [byte[]]$payload) {
    $len = 0
    if ($null -ne $payload) { $len = $payload.Length }
    $buf = New-Object byte[] (5 + $len)
    $buf[0] = $type
    $buf[1] = [byte](($len -shr 24) -band 0xFF)
    $buf[2] = [byte](($len -shr 16) -band 0xFF)
    $buf[3] = [byte](($len -shr 8) -band 0xFF)
    $buf[4] = [byte]($len -band 0xFF)
    if ($len -gt 0) { [Array]::Copy($payload, 0, $buf, 5, $len) }
    return $buf
}

function Read-Frame([System.Net.Sockets.NetworkStream]$s) {
    $hdr = New-Object byte[] 5
    $read = 0
    while ($read -lt 5) {
        $n = $s.Read($hdr, $read, 5 - $read)
        if ($n -le 0) { return $null }
        $read += $n
    }
    $len = ([int]$hdr[1] -shl 24) -bor ([int]$hdr[2] -shl 16) -bor ([int]$hdr[3] -shl 8) -bor [int]$hdr[4]
    $payload = New-Object byte[] $len
    $got = 0
    while ($got -lt $len) {
        $n = $s.Read($payload, $got, $len - $got)
        if ($n -le 0) { return $null }
        $got += $n
    }
    return @{ Type = [int]$hdr[0]; Payload = $payload }
}

# --- read the WAV ------------------------------------------------------------
# Walk the chunk list instead of assuming a canonical 44-byte header: files
# exported by other tools carry LIST/fact chunks in between.
$bytes = [System.IO.File]::ReadAllBytes((Resolve-Path $Wav))
if ([System.Text.Encoding]::ASCII.GetString($bytes, 0, 4) -ne "RIFF") {
    throw "not a RIFF/WAVE file: $Wav"
}
$channels = 0; $rate = 0; $bits = 0; $dataOff = -1; $dataLen = 0
$pos = 12
while ($pos + 8 -le $bytes.Length) {
    $id = [System.Text.Encoding]::ASCII.GetString($bytes, $pos, 4)
    $size = [BitConverter]::ToUInt32($bytes, $pos + 4)
    $body = $pos + 8
    if ($id -eq "fmt ") {
        $channels = [BitConverter]::ToUInt16($bytes, $body + 2)
        $rate = [BitConverter]::ToUInt32($bytes, $body + 4)
        $bits = [BitConverter]::ToUInt16($bytes, $body + 14)
    } elseif ($id -eq "data") {
        $dataOff = $body
        $dataLen = [Math]::Min([int]$size, $bytes.Length - $body)
        break
    }
    $next = $body + $size
    if ($size % 2 -eq 1) { $next++ }
    if ($next -le $pos) { break }
    $pos = $next
}
if ($dataOff -lt 0) { throw "no data chunk in $Wav" }
if ($bits -ne 16) { throw "only 16-bit PCM is supported, got $bits" }

$pcm = New-Object byte[] $dataLen
[Array]::Copy($bytes, $dataOff, $pcm, 0, $dataLen)
Write-Host ("WAV: {0} Hz, {1} ch, {2}-bit, {3:N0} ms" -f $rate, $channels, $bits, ($dataLen / ($rate * $channels * 2) * 1000))

# --- connect and handshake ---------------------------------------------------
$client = New-Object System.Net.Sockets.TcpClient
$client.Connect($Host_, $Port)
$stream = $client.GetStream()
$stream.ReadTimeout = 180000

$hello = @{
    device_id    = "cli-test"
    device_name  = $DeviceName
    platform     = $Platform
    trigger_mode = $TriggerMode
    sample_rate  = [int]$rate
    channels     = [int]$channels
    proto        = 2
    app_version  = "cli"
} | ConvertTo-Json -Compress
$stream.Write((Frame 0x07 ([System.Text.Encoding]::UTF8.GetBytes($hello))), 0, (5 + $hello.Length))
$stream.Flush()

$ack = Read-Frame $stream
if ($null -eq $ack) { throw "no HELLO_ACK" }
Write-Host ("HELLO_ACK: " + [System.Text.Encoding]::UTF8.GetString($ack.Payload))

# --- stream the audio --------------------------------------------------------
$meta = @{ rate = [int]$rate; ch = [int]$channels } | ConvertTo-Json -Compress
$metaBytes = [System.Text.Encoding]::UTF8.GetBytes($meta)
$stream.Write((Frame 0x01 $metaBytes), 0, 5 + $metaBytes.Length)

$chunk = 3200  # 100 ms at 16 kHz mono
for ($off = 0; $off -lt $pcm.Length; $off += $chunk) {
    $n = [Math]::Min($chunk, $pcm.Length - $off)
    $slice = New-Object byte[] $n
    [Array]::Copy($pcm, $off, $slice, 0, $n)
    $stream.Write((Frame 0x02 $slice), 0, 5 + $n)
}
$stream.Write((Frame 0x03 @()), 0, 5)
$stream.Flush()

# --- read the result ---------------------------------------------------------
$result = Read-Frame $stream
if ($null -eq $result) { throw "no RESULT" }
$json = [System.Text.Encoding]::UTF8.GetString($result.Payload)
Write-Host ("RESULT: " + $json)

$client.Close()

$parsed = $json | ConvertFrom-Json
if ($parsed.ok) {
    Write-Host ("TEXT: " + $parsed.text)
    exit 0
} else {
    Write-Host ("ERR: " + $parsed.err)
    exit 1
}
