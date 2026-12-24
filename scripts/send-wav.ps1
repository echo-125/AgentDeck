# Sends a real WAV through the real TCP protocol to a running AgentDeck IME,
# then checks the RESULT that comes back.
#
# Usage: pwsh -File scripts/send-wav.ps1 -Wav <path> [-Port 7801] [-DeviceName "iPhone 4s"]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Wav,

    [ValidateRange(1, 65535)]
    [int]$Port = 7801,

    [ValidateNotNullOrEmpty()]
    [ValidateLength(1, 128)]
    [string]$DeviceName = "iPhone 4s",

    [ValidateNotNullOrEmpty()]
    [ValidateLength(1, 128)]
    [string]$Platform = "ios6",

    [ValidateSet("hold", "toggle", "touch", "unknown")]
    [string]$TriggerMode = "hold",

    [ValidateNotNullOrEmpty()]
    [ValidateLength(1, 255)]
    [string]$Host_ = "127.0.0.1"
)

$ErrorActionPreference = "Stop"

# Mirrors desktop-ime/src/protocol.rs and proto/voice-device-v2.md.
$MaxFramePayload = 4 * 1024 * 1024    # 4 MiB for any frame
$MaxHelloBytes = 4 * 1024             # HELLO is additionally capped at 4 KiB
$MaxRecordingBytes = 16 * 1024 * 1024 # 16 MiB accumulated PCM per recording
$MaxRecordingSeconds = 60
$MaxWavFileBytes = 64 * 1024 * 1024   # refuse absurd inputs before reading them

function Assert-PayloadLength([long]$length, [long]$max, [string]$what) {
    if ($length -lt 0 -or $length -gt $max) {
        throw ("{0} payload {1} bytes exceeds limit {2} bytes" -f $what, $length, $max)
    }
}

function Frame([byte]$type, [byte[]]$payload) {
    $len = 0
    if ($null -ne $payload) { $len = $payload.Length }
    Assert-PayloadLength $len $MaxFramePayload "frame"
    $buf = [byte[]]::new(5 + $len)
    $buf[0] = $type
    $buf[1] = [byte](($len -shr 24) -band 0xFF)
    $buf[2] = [byte](($len -shr 16) -band 0xFF)
    $buf[3] = [byte](($len -shr 8) -band 0xFF)
    $buf[4] = [byte]($len -band 0xFF)
    if ($len -gt 0) { [Array]::Copy($payload, 0, $buf, 5, $len) }
    # Leading comma keeps PowerShell from unrolling the byte[] into Object[].
    return ,$buf
}

function Read-Frame([System.Net.Sockets.NetworkStream]$s) {
    $hdr = [byte[]]::new(5)
    $read = 0
    while ($read -lt 5) {
        $n = $s.Read($hdr, $read, 5 - $read)
        if ($n -le 0) { return $null }
        $read += $n
    }
    [long]$len = ([long]$hdr[1] -shl 24) -bor ([long]$hdr[2] -shl 16) -bor ([long]$hdr[3] -shl 8) -bor [long]$hdr[4]
    # Reject an oversized frame before allocating its payload.
    if ($len -lt 0 -or $len -gt $MaxFramePayload) {
        throw ("frame type 0x{0:X2} declares {1} payload bytes, limit is {2}" -f $hdr[0], $len, $MaxFramePayload)
    }
    $payload = [byte[]]::new([int]$len)
    $got = 0
    while ($got -lt $len) {
        $n = $s.Read($payload, $got, [int]($len - $got))
        if ($n -le 0) { return $null }
        $got += $n
    }
    return @{ Type = [int]$hdr[0]; Payload = $payload }
}

# --- read the WAV ------------------------------------------------------------
# Walk the chunk list instead of assuming a canonical 44-byte header: files
# exported by other tools carry LIST/fact chunks in between.
if (-not (Test-Path -LiteralPath $Wav -PathType Leaf)) {
    throw "WAV file not found or not a regular file: $Wav"
}
$wavPath = (Resolve-Path -LiteralPath $Wav).Path
if ((Get-Item -LiteralPath $wavPath).Length -gt $MaxWavFileBytes) {
    throw ("WAV file is larger than {0:N0} bytes: {1}" -f $MaxWavFileBytes, $wavPath)
}
$bytes = [System.IO.File]::ReadAllBytes($wavPath)
if ($bytes.Length -lt 12) {
    throw "not a RIFF/WAVE file (too short): $wavPath"
}
if ([System.Text.Encoding]::ASCII.GetString($bytes, 0, 4) -ne "RIFF" -or
    [System.Text.Encoding]::ASCII.GetString($bytes, 8, 4) -ne "WAVE") {
    throw "not a RIFF/WAVE file: $wavPath"
}

$audioFormat = -1; $channels = 0; $rate = 0; $bits = 0; $blockAlign = 0
$fmtFound = $false; $dataOff = -1; $dataLen = 0
$pos = 12
while ($pos + 8 -le $bytes.Length) {
    $id = [System.Text.Encoding]::ASCII.GetString($bytes, $pos, 4)
    $size = [BitConverter]::ToUInt32($bytes, $pos + 4)
    $body = $pos + 8
    if ($size -gt [uint32]($bytes.Length - $body)) {
        throw ("truncated '{0}' chunk: declares {1} bytes, only {2} available" -f $id, $size, ($bytes.Length - $body))
    }
    if ($id -eq "fmt ") {
        if ($size -lt 16) { throw "fmt chunk too small ($size bytes)" }
        $audioFormat = [BitConverter]::ToUInt16($bytes, $body)
        $channels = [BitConverter]::ToUInt16($bytes, $body + 2)
        $rate = [BitConverter]::ToUInt32($bytes, $body + 4)
        $blockAlign = [BitConverter]::ToUInt16($bytes, $body + 12)
        $bits = [BitConverter]::ToUInt16($bytes, $body + 14)
        $fmtFound = $true
    } elseif ($id -eq "data") {
        $dataOff = $body
        $dataLen = [int]$size
        break
    }
    $next = [long]$body + [long]$size
    if ($size % 2 -eq 1) { $next++ }
    if ($next -le $pos) { break }
    $pos = [int]$next
}
if (-not $fmtFound) { throw "no fmt chunk in $wavPath" }
if ($dataOff -lt 0) { throw "no data chunk in $wavPath" }
if ($audioFormat -ne 1) { throw "only uncompressed PCM (format 1) is supported, got format $audioFormat" }
if ($channels -lt 1 -or $channels -gt 2) { throw "only 1 or 2 channels are supported, got $channels" }
if ($rate -lt 8000 -or $rate -gt 48000) { throw "sample rate must be 8000-48000 Hz, got $rate" }
if ($bits -ne 16) { throw "only 16-bit PCM is supported, got $bits" }
if ($blockAlign -ne ($channels * 2)) { throw "blockAlign $blockAlign does not match $channels channel(s) of 16-bit PCM" }
if ($dataLen -le 0) { throw "data chunk is empty in $wavPath" }
$maxDataBytes = [Math]::Min([long]$MaxRecordingBytes, [long]$rate * $channels * 2 * $MaxRecordingSeconds)
if ($dataLen -gt $maxDataBytes) {
    throw ("data chunk {0:N0} bytes exceeds the {1:N0}-byte recording limit" -f $dataLen, $maxDataBytes)
}

$pcm = [byte[]]::new($dataLen)
[Array]::Copy($bytes, $dataOff, $pcm, 0, $dataLen)
Write-Host ("WAV: {0} Hz, {1} ch, {2}-bit, {3:N0} ms" -f $rate, $channels, $bits, ($dataLen / ($rate * $channels * 2) * 1000))

# --- connect and handshake ---------------------------------------------------
$client = $null
$stream = $null
$exitCode = 1
try {
    $client = [System.Net.Sockets.TcpClient]::new()
    $client.Connect($Host_, $Port)
    $stream = $client.GetStream()
    $stream.ReadTimeout = 180000
    $stream.WriteTimeout = 180000

    $hello = [ordered]@{
        device_id    = "cli-test"
        device_name  = $DeviceName
        platform     = $Platform
        trigger_mode = $TriggerMode
        sample_rate  = [int]$rate
        channels     = [int]$channels
        proto        = 2
        app_version  = "cli"
    } | ConvertTo-Json -Compress
    # Frame length is the UTF-8 byte count, not the UTF-16 string length.
    $helloBytes = [System.Text.Encoding]::UTF8.GetBytes($hello)
    if ($helloBytes.Length -gt $MaxHelloBytes) {
        throw ("HELLO payload {0} bytes exceeds the {1}-byte limit" -f $helloBytes.Length, $MaxHelloBytes)
    }
    $helloFrame = Frame 0x07 $helloBytes
    $stream.Write($helloFrame, 0, $helloFrame.Length)
    $stream.Flush()

    $ack = Read-Frame $stream
    if ($null -eq $ack) { throw "no HELLO_ACK" }
    if ($ack.Type -ne 0x08) { throw ("expected HELLO_ACK (0x08), got frame type 0x{0:X2}" -f $ack.Type) }
    $ackJson = [System.Text.Encoding]::UTF8.GetString($ack.Payload)
    Write-Host ("HELLO_ACK: " + $ackJson)
    $ackParsed = $ackJson | ConvertFrom-Json
    if ($null -ne $ackParsed -and ($ackParsed.PSObject.Properties.Name -contains "ok") -and -not $ackParsed.ok) {
        throw ("server rejected HELLO: " + $ackParsed.err)
    }

    # --- stream the audio ----------------------------------------------------
    $meta = [ordered]@{ rate = [int]$rate; ch = [int]$channels } | ConvertTo-Json -Compress
    $metaBytes = [System.Text.Encoding]::UTF8.GetBytes($meta)
    $startFrame = Frame 0x01 $metaBytes
    $stream.Write($startFrame, 0, $startFrame.Length)

    # 100 ms worth of PCM per AUDIO_PCM frame, aligned to the sample block.
    $blockSize = $channels * 2
    $chunk = [int]([Math]::Floor(($rate * $blockSize / 10) / $blockSize) * $blockSize)
    if ($chunk -lt $blockSize) { $chunk = $blockSize }
    for ($off = 0; $off -lt $pcm.Length; $off += $chunk) {
        $n = [Math]::Min($chunk, $pcm.Length - $off)
        $slice = [byte[]]::new($n)
        [Array]::Copy($pcm, $off, $slice, 0, $n)
        $pcmFrame = Frame 0x02 $slice
        $stream.Write($pcmFrame, 0, $pcmFrame.Length)
    }
    $stopFrame = Frame 0x03 ([byte[]]@())
    $stream.Write($stopFrame, 0, $stopFrame.Length)
    $stream.Flush()

    # --- read the result -----------------------------------------------------
    $result = $null
    for ($i = 0; $i -lt 16; $i++) {
        $frame = Read-Frame $stream
        if ($null -eq $frame) { break }
        if ($frame.Type -eq 0x04) { $result = $frame; break }
        if ($frame.Type -eq 0x05) {
            # Answer a server PING instead of mistaking it for a RESULT.
            $pong = Frame 0x06 $frame.Payload
            $stream.Write($pong, 0, $pong.Length)
            $stream.Flush()
            continue
        }
        # Ignore unknown frames, as the protocol requires.
    }
    if ($null -eq $result) { throw "no RESULT" }
    $json = [System.Text.Encoding]::UTF8.GetString($result.Payload)
    Write-Host ("RESULT: " + $json)

    $parsed = $json | ConvertFrom-Json
    if ($parsed.ok) {
        Write-Host ("TEXT: " + $parsed.text)
        $exitCode = 0
    } else {
        Write-Host ("ERR: " + $parsed.err)
        $exitCode = 1
    }
}
finally {
    if ($null -ne $stream) { $stream.Dispose() }
    if ($null -ne $client) { $client.Dispose() }
}
exit $exitCode
