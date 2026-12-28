//! WAV container helpers plus the energy gate that keeps whisper from being
//! called on silence.
//!
//! The thresholds and the trim/normalise policy are ported from the accepted
//! archived PoC (`legacy/desktop-asr/wav.go`) so transcripts stay comparable
//! across versions.

pub const WAV_HEADER_SIZE: usize = 44;

/// Wraps raw little-endian PCM in a canonical 44-byte RIFF header.
pub fn pcm_to_wav(pcm: &[u8], rate: u32, channels: u16, bits: u16) -> Vec<u8> {
    let rate = if rate == 0 { 16_000 } else { rate };
    let channels = if channels == 0 { 1 } else { channels };
    let bits = if bits == 0 { 16 } else { bits };
    let block_align = channels * bits / 8;
    let byte_rate = rate * block_align as u32;

    let mut out = vec![0u8; WAV_HEADER_SIZE + pcm.len()];
    out[0..4].copy_from_slice(b"RIFF");
    out[4..8].copy_from_slice(&(36 + pcm.len() as u32).to_le_bytes());
    out[8..12].copy_from_slice(b"WAVE");
    out[12..16].copy_from_slice(b"fmt ");
    out[16..20].copy_from_slice(&16u32.to_le_bytes());
    out[20..22].copy_from_slice(&1u16.to_le_bytes()); // PCM
    out[22..24].copy_from_slice(&channels.to_le_bytes());
    out[24..28].copy_from_slice(&rate.to_le_bytes());
    out[28..32].copy_from_slice(&byte_rate.to_le_bytes());
    out[32..34].copy_from_slice(&block_align.to_le_bytes());
    out[34..36].copy_from_slice(&bits.to_le_bytes());
    out[36..40].copy_from_slice(b"data");
    out[40..44].copy_from_slice(&(pcm.len() as u32).to_le_bytes());
    out[44..].copy_from_slice(pcm);
    out
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WavInfo {
    pub rate: u32,
    pub channels: u16,
    pub bits: u16,
    pub data_offset: usize,
    pub data_len: usize,
}

impl WavInfo {
    pub fn data<'a>(&self, wav: &'a [u8]) -> &'a [u8] {
        let end = (self.data_offset + self.data_len).min(wav.len());
        &wav[self.data_offset..end]
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct BadWav;

impl std::fmt::Display for BadWav {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("not a RIFF/WAVE file")
    }
}

impl std::error::Error for BadWav {}

/// Walks the chunk list instead of assuming a canonical 44-byte header, because
/// files exported by other tools carry `LIST`/`fact` chunks in between.
pub fn wav_info(wav: &[u8]) -> Result<WavInfo, BadWav> {
    if wav.len() < 12 || &wav[0..4] != b"RIFF" || &wav[8..12] != b"WAVE" {
        return Err(BadWav);
    }
    let mut rate = 0u32;
    let mut channels = 0u16;
    let mut bits = 0u16;
    let mut data_offset = 0usize;
    let mut data_len = 0usize;
    let mut saw_data = false;

    let mut pos = 12usize;
    while pos + 8 <= wav.len() {
        let id = &wav[pos..pos + 4];
        let size =
            u32::from_le_bytes([wav[pos + 4], wav[pos + 5], wav[pos + 6], wav[pos + 7]]) as usize;
        let body = pos + 8;
        if body > wav.len() {
            break;
        }
        match id {
            b"fmt " => {
                // A PCM `fmt ` chunk is at least 16 bytes (WAVEFORMATEX without
                // the optional cbSize word). Anything shorter cannot be trusted,
                // and a compressed/float format tag must not be decoded as PCM.
                if size < 16 || body + 16 > wav.len() {
                    return Err(BadWav);
                }
                if body.checked_add(size).map_or(true, |end| end > wav.len()) {
                    return Err(BadWav);
                }
                let format_tag = u16::from_le_bytes([wav[body], wav[body + 1]]);
                if format_tag != 1 {
                    return Err(BadWav);
                }
                channels = u16::from_le_bytes([wav[body + 2], wav[body + 3]]);
                rate = u32::from_le_bytes([
                    wav[body + 4],
                    wav[body + 5],
                    wav[body + 6],
                    wav[body + 7],
                ]);
                bits = u16::from_le_bytes([wav[body + 14], wav[body + 15]]);
            }
            b"data" => {
                data_offset = body;
                data_len = size.min(wav.len() - body);
                saw_data = true;
            }
            _ => {}
        }
        let mut next = body + size;
        if size % 2 == 1 {
            next += 1;
        }
        if next <= pos {
            break;
        }
        pos = next;
    }

    if rate == 0 || channels == 0 || bits == 0 || !saw_data {
        return Err(BadWav);
    }
    Ok(WavInfo {
        rate,
        channels,
        bits,
        data_offset,
        data_len,
    })
}

pub fn pcm_duration_ms(pcm_len: usize, rate: u32, channels: u16, bits: u16) -> i64 {
    let block = channels as u32 * bits as u32 / 8;
    if block == 0 || rate == 0 {
        return 0;
    }
    let frames = pcm_len as u64 / block as u64;
    (frames * 1000 / rate as u64) as i64
}

// -------------------------------------------------- resampling & IMA-ADPCM

/// Target format fed into VAD and ASR backends.
pub const TARGET_SAMPLE_RATE: u32 = 16_000;

/// Converts 16-bit little-endian PCM from `rate` (`8000..=48000 Hz`) and
/// `channels` (`1` or `2`) into `16 kHz / 16-bit / mono` little-endian PCM.
///
/// * Stereo is averaged down to mono.
/// * Upsampling uses linear interpolation.
/// * Downsampling uses a triangular (tent) low-pass kernel of half-width
///   `rate / 16000` to suppress aliasing above 8 kHz with zero dependencies.
pub fn to_mono_16k(pcm: &[u8], rate: u32, channels: u16) -> Vec<u8> {
    if pcm.len() < 2 || rate == 0 || channels == 0 {
        return Vec::new();
    }
    if channels == 1 && rate == TARGET_SAMPLE_RATE {
        let even = pcm.len() & !1;
        return pcm[..even].to_vec();
    }

    let ch = channels.max(1) as usize;
    let total_samples = pcm.len() / 2;
    let in_frames = total_samples / ch;
    if in_frames == 0 {
        return Vec::new();
    }

    let mut mono = Vec::with_capacity(in_frames);
    for f in 0..in_frames {
        let base = f * ch * 2;
        if ch == 1 {
            mono.push(i16::from_le_bytes([pcm[base], pcm[base + 1]]));
        } else {
            let mut sum = 0i32;
            for c in 0..ch {
                let off = base + c * 2;
                sum += i16::from_le_bytes([pcm[off], pcm[off + 1]]) as i32;
            }
            mono.push((sum / ch as i32).clamp(-32768, 32767) as i16);
        }
    }

    if rate == TARGET_SAMPLE_RATE {
        return samples_to_pcm(&mono);
    }

    let out_frames = ((in_frames as u64) * (TARGET_SAMPLE_RATE as u64) / (rate as u64)) as usize;
    if out_frames == 0 {
        return Vec::new();
    }

    let ratio = rate as f64 / TARGET_SAMPLE_RATE as f64;
    let mut out = Vec::with_capacity(out_frames);
    if ratio <= 1.0 {
        // Upsampling: linear interpolation.
        let last = (mono.len() - 1) as f64;
        for i in 0..out_frames {
            let pos = (i as f64 * ratio).min(last);
            let idx = pos.floor() as usize;
            let frac = pos - idx as f64;
            let s0 = mono[idx] as f64;
            let s1 = mono[(idx + 1).min(mono.len() - 1)] as f64;
            let v = (s0 + (s1 - s0) * frac).round().clamp(-32768.0, 32767.0) as i16;
            out.push(v);
        }
    } else {
        // Downsampling: triangular anti-aliasing filter spanning [-ratio, +ratio].
        let half = ratio;
        let len_i = mono.len() as isize;
        for i in 0..out_frames {
            let center = i as f64 * ratio;
            let lo = (center - half).ceil().max(0.0) as isize;
            let hi = (center + half).floor().min((len_i - 1) as f64) as isize;
            let mut acc = 0.0f64;
            let mut wsum = 0.0f64;
            for j in lo..=hi {
                let d = (j as f64 - center).abs();
                let w = (1.0 - d / half).max(0.0);
                if w > 0.0 {
                    acc += mono[j as usize] as f64 * w;
                    wsum += w;
                }
            }
            let sample = if wsum > 0.0 { acc / wsum } else { 0.0 };
            out.push(sample.round().clamp(-32768.0, 32767.0) as i16);
        }
    }

    samples_to_pcm(&out)
}

/// Optional self-contained header size for framed IMA-ADPCM packets:
/// `[predictor: i16 LE][step_index: u8][reserved: u8]`.
pub const IMA_ADPCM_HEADER_BYTES: usize = 4;

const IMA_INDEX_TABLE: [i32; 16] = [
    -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8,
];

const IMA_STEP_TABLE: [i32; 89] = [
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66,
    73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408,
    449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
    2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630,
    9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794,
    32767,
];

/// Standard 4-bit Intel/DVI/IMA-ADPCM streaming decoder (low nibble first).
#[derive(Debug, Clone, Copy, Default)]
pub struct ImaAdpcmDecoder {
    predictor: i32,
    step_index: i32,
}

impl ImaAdpcmDecoder {
    pub fn new(predictor: i16, step_index: u8) -> Self {
        ImaAdpcmDecoder {
            predictor: predictor as i32,
            step_index: (step_index as i32).clamp(0, 88),
        }
    }

    pub fn state(&self) -> (i16, u8) {
        (
            self.predictor.clamp(-32768, 32767) as i16,
            self.step_index.clamp(0, 88) as u8,
        )
    }

    pub fn decode_nibble(&mut self, nibble: u8) -> i16 {
        let step = IMA_STEP_TABLE[self.step_index as usize];
        let mut diff = step >> 3;
        if nibble & 4 != 0 {
            diff += step;
        }
        if nibble & 2 != 0 {
            diff += step >> 1;
        }
        if nibble & 1 != 0 {
            diff += step >> 2;
        }
        if nibble & 8 != 0 {
            self.predictor -= diff;
        } else {
            self.predictor += diff;
        }
        self.predictor = self.predictor.clamp(-32768, 32767);
        self.step_index = (self.step_index + IMA_INDEX_TABLE[(nibble & 0x0F) as usize]).clamp(0, 88);
        self.predictor as i16
    }

    /// Decodes packed 4-bit IMA-ADPCM bytes into 16-bit LE mono PCM, updating
    /// internal predictor and step index for continuous streaming.
    pub fn decode_stream_into(&mut self, data: &[u8], out: &mut Vec<u8>) {
        out.reserve(data.len() * 4);
        for &byte in data {
            let s0 = self.decode_nibble(byte & 0x0F);
            out.extend_from_slice(&s0.to_le_bytes());
            let s1 = self.decode_nibble((byte >> 4) & 0x0F);
            out.extend_from_slice(&s1.to_le_bytes());
        }
    }

    /// Decodes a framed packet starting with a 4-byte
    /// `[predictor: i16 LE][step_index: u8][reserved: u8]` header.
    /// Emits the initial `predictor` sample followed by the unpacked nibbles.
    pub fn decode_framed_packet(&mut self, packet: &[u8], out: &mut Vec<u8>) -> Result<(), &'static str> {
        if packet.len() < IMA_ADPCM_HEADER_BYTES {
            return Err("IMA-ADPCM 分帧头不足 4 字节");
        }
        let predictor = i16::from_le_bytes([packet[0], packet[1]]);
        let step_index = packet[2];
        if step_index > 88 {
            return Err("IMA-ADPCM step_index 越界");
        }
        *self = ImaAdpcmDecoder::new(predictor, step_index);
        let has_pad = (packet[3] & 1) != 0;
        let body = &packet[IMA_ADPCM_HEADER_BYTES..];
        let start_len = out.len();
        out.reserve(2 + body.len() * 4);
        out.extend_from_slice(&predictor.to_le_bytes());
        self.decode_stream_into(body, out);
        if has_pad && !body.is_empty() && out.len() >= start_len + 2 {
            out.truncate(out.len() - 2);
        }
        Ok(())
    }
}

/// Standard 4-bit IMA-ADPCM encoder (used by tests and diagnostics).
#[derive(Debug, Clone, Copy, Default)]
pub struct ImaAdpcmEncoder {
    predictor: i32,
    step_index: i32,
}

impl ImaAdpcmEncoder {
    pub fn new(predictor: i16, step_index: u8) -> Self {
        ImaAdpcmEncoder {
            predictor: predictor as i32,
            step_index: (step_index as i32).clamp(0, 88),
        }
    }

    pub fn encode_sample(&mut self, sample: i16) -> u8 {
        let step = IMA_STEP_TABLE[self.step_index as usize];
        let mut diff = sample as i32 - self.predictor;
        let mut code = 0u8;
        if diff < 0 {
            code = 8;
            diff = -diff;
        }
        let mut delta = step >> 3;
        if diff >= step {
            code |= 4;
            diff -= step;
            delta += step;
        }
        if diff >= (step >> 1) {
            code |= 2;
            diff -= step >> 1;
            delta += step >> 1;
        }
        if diff >= (step >> 2) {
            code |= 1;
            delta += step >> 2;
        }
        if code & 8 != 0 {
            self.predictor -= delta;
        } else {
            self.predictor += delta;
        }
        self.predictor = self.predictor.clamp(-32768, 32767);
        self.step_index = (self.step_index + IMA_INDEX_TABLE[(code & 0x0F) as usize]).clamp(0, 88);
        code & 0x0F
    }

    /// Encodes 16-bit LE mono PCM into continuous packed IMA-ADPCM bytes.
    pub fn encode_stream(&mut self, pcm: &[u8]) -> Vec<u8> {
        let sample_count = pcm.len() / 2;
        let mut out = Vec::with_capacity(sample_count.div_ceil(2));
        let mut i = 0;
        while i < sample_count {
            let s0 = i16::from_le_bytes([pcm[i * 2], pcm[i * 2 + 1]]);
            let n0 = self.encode_sample(s0);
            let n1 = if i + 1 < sample_count {
                let s1 = i16::from_le_bytes([pcm[(i + 1) * 2], pcm[(i + 1) * 2 + 1]]);
                self.encode_sample(s1)
            } else {
                0
            };
            out.push(n0 | (n1 << 4));
            i += 2;
        }
        out
    }

    /// Encodes 16-bit LE mono PCM into a self-contained framed packet with a
    /// 4-byte `[predictor: i16 LE][step_index: u8][0]` header.
    pub fn encode_framed_packet(pcm: &[u8]) -> Vec<u8> {
        if pcm.len() < 2 {
            return vec![0, 0, 0, 0];
        }
        let first = i16::from_le_bytes([pcm[0], pcm[1]]);
        let remaining_samples = (pcm.len() / 2).saturating_sub(1);
        let has_pad = remaining_samples % 2 == 1;
        let mut enc = ImaAdpcmEncoder::new(first, 0);
        let body = enc.encode_stream(&pcm[2..]);
        let mut out = Vec::with_capacity(IMA_ADPCM_HEADER_BYTES + body.len());
        out.extend_from_slice(&first.to_le_bytes());
        out.push(0); // initial step_index
        out.push(if has_pad { 1 } else { 0 }); // bit 0: trailing pad nibble
        out.extend_from_slice(&body);
        out
    }
}

// ---------------------------------------------------------------- preprocessing

/// Per-frame gate, about -46 dBFS.
///
/// The old 0.012 (-38 dBFS) was tuned for the PoC's close-talk phone position.
/// Measured on an iPhone 4s lying flat on a desk, normal speech peaks around
/// 0.15 RMS, so the old gate rejected real speech as "silence". 0.0045 still
/// sits above room noise (a quiet room measures 0.0005-0.002) and below any
/// actual utterance.
pub const SILENCE_RMS: f32 = 0.0045;
/// Shortest non-silent span worth transcribing.
pub const MIN_VOICE_SECONDS: f32 = 0.40;
/// Silence kept around the detected voice region so phonemes are not clipped.
pub const TRIM_PAD_MS: u32 = 150;
/// Analysis window for the energy gate.
pub const FRAME_MS: u32 = 20;

/// Smoothed VAD window timings, matching Handy's measured defaults so quiet
/// word onsets and trailing syllables survive trimming while clicks do not.
pub const VAD_PREFILL_MS: u32 = 450;
pub const VAD_ONSET_MS: u32 = 60;
pub const VAD_HANGOVER_MS: u32 = 450;

/// Minimal per-frame VAD contract so future backends (Earshot / Silero) can
/// drop in without changing [`SmoothedVad`] or [`preprocess`].
pub trait VadDetector {
    fn is_speech(&mut self, frame_rms: f32) -> bool;
}

/// Zero-dependency adaptive dual-threshold energy detector with hysteresis.
/// Uses the lower-20% frame RMS median as the noise floor so steady fan noise
/// raises the gate automatically without swallowing quiet far-field speech.
#[derive(Debug, Clone, Copy)]
pub struct AdaptiveEnergyVad {
    enter_rms: f32,
    keep_rms: f32,
    in_speech: bool,
}

impl AdaptiveEnergyVad {
    pub fn from_energies(energies: &[f32], base_rms: f32) -> Self {
        let noise_floor = estimate_noise_floor(energies);
        let enter_rms = (noise_floor * 3.0).max(base_rms);
        let keep_rms = (noise_floor * 2.0).max(base_rms * 0.65).min(enter_rms);
        AdaptiveEnergyVad {
            enter_rms,
            keep_rms,
            in_speech: false,
        }
    }

    pub fn thresholds(&self) -> (f32, f32) {
        (self.enter_rms, self.keep_rms)
    }
}

impl VadDetector for AdaptiveEnergyVad {
    fn is_speech(&mut self, rms: f32) -> bool {
        let hit = if self.in_speech {
            rms >= self.keep_rms
        } else {
            rms >= self.enter_rms
        };
        self.in_speech = hit;
        hit
    }
}

fn estimate_noise_floor(energies: &[f32]) -> f32 {
    if energies.len() < 10 {
        return 0.0;
    }
    let mut sorted: Vec<f32> = energies.iter().copied().filter(|v| v.is_finite()).collect();
    if sorted.is_empty() {
        return 0.0;
    }
    sorted.sort_by(|a, b| a.total_cmp(b));
    let low_idx = (sorted.len() / 5).max(1) / 2;
    let high_idx = (sorted.len() * 4 / 5).min(sorted.len() - 1);
    let low = sorted[low_idx];
    let high = sorted[high_idx];
    // If the entire clip is uniformly loud (e.g. continuous speech with no
    // quiet gap), treat the noise floor as unknown rather than mistaking the
    // speech itself for background noise.
    if high <= 0.0 || low > high * 0.4 {
        return 0.0;
    }
    low
}

/// Onset + prefill + hangover smoother over any [`VadDetector`].
#[derive(Debug, Clone)]
pub struct SmoothedVad {
    pub prefill_frames: usize,
    pub onset_frames: usize,
    pub hangover_frames: usize,
    onset_run: usize,
    hangover_left: usize,
    in_speech: bool,
}

impl SmoothedVad {
    pub fn new(frame_ms: u32) -> Self {
        let fm = frame_ms.max(1);
        SmoothedVad {
            prefill_frames: VAD_PREFILL_MS.div_ceil(fm) as usize,
            onset_frames: VAD_ONSET_MS.div_ceil(fm) as usize,
            hangover_frames: VAD_HANGOVER_MS.div_ceil(fm) as usize,
            onset_run: 0,
            hangover_left: 0,
            in_speech: false,
        }
    }

    /// Returns `(keep_frame, confirmed_speech_indices)` where `keep_frame`
    /// indicates the frame belongs in the trimmed clip (including hangover).
    pub fn step(&mut self, frame_index: usize, raw_speech: bool) -> (bool, Vec<usize>) {
        let mut confirmed = Vec::new();
        if !self.in_speech {
            if raw_speech {
                self.onset_run += 1;
                if self.onset_run >= self.onset_frames {
                    self.in_speech = true;
                    self.hangover_left = self.hangover_frames;
                    let start = frame_index + 1 - self.onset_run;
                    confirmed.extend(start..=frame_index);
                    return (true, confirmed);
                }
            } else {
                self.onset_run = 0;
            }
            (false, confirmed)
        } else if raw_speech {
            self.hangover_left = self.hangover_frames;
            confirmed.push(frame_index);
            (true, confirmed)
        } else if self.hangover_left > 0 {
            self.hangover_left -= 1;
            (true, confirmed)
        } else {
            self.in_speech = false;
            self.onset_run = 0;
            (false, confirmed)
        }
    }
}
/// Peak aimed for when normalising quiet far-field input.
pub const NORMALIZE_TARGET: f32 = 0.75;
/// Only boost when the peak is below this fraction.
pub const NORMALIZE_TRIGGER: f32 = 0.40;
/// Cap on the boost so pure noise is never amplified into "speech".
///
/// Raised from 6.0: far-field capture at 0.05 peak needs about 15x to reach the
/// 0.75 target, and 8.0 covers the useful part of that range without turning
/// hiss into something whisper will transcribe.
pub const MAX_GAIN: f32 = 8.0;

/// Tunables the GUI exposes; defaults match the accepted PoC.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GateConfig {
    pub silence_rms: f32,
    pub min_voice_seconds: f32,
    pub normalize: bool,
    pub max_gain: f32,
}

impl Default for GateConfig {
    fn default() -> Self {
        GateConfig {
            silence_rms: SILENCE_RMS,
            min_voice_seconds: MIN_VOICE_SECONDS,
            normalize: true,
            max_gain: MAX_GAIN,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct AudioStats {
    pub input_ms: i64,
    pub voice_ms: i64,
    pub trimmed_ms: i64,
    pub rms: f32,
    pub peak: f32,
    pub gain: f32,
}

#[derive(Debug, Clone)]
pub struct Preprocessed {
    pub pcm: Vec<u8>,
    pub stats: AudioStats,
    pub skipped: bool,
    pub reason: &'static str,
}

pub const REASON_SILENT: &str = "静音或过短已忽略";

fn samples(pcm: &[u8]) -> Vec<i16> {
    pcm.chunks_exact(2)
        .map(|c| i16::from_le_bytes([c[0], c[1]]))
        .collect()
}

fn samples_to_pcm(s: &[i16]) -> Vec<u8> {
    let mut out = Vec::with_capacity(s.len() * 2);
    for v in s {
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

fn frame_rms(s: &[i16], from: usize, to: usize) -> f32 {
    if to <= from {
        return 0.0;
    }
    let sum: f64 = s[from..to]
        .iter()
        .map(|&v| {
            let f = v as f64 / 32768.0;
            f * f
        })
        .sum();
    (sum / (to - from) as f64).sqrt() as f32
}

fn peak_abs(s: &[i16]) -> f32 {
    s.iter()
        .map(|&v| (v as f32 / 32768.0).abs())
        .fold(0.0, f32::max)
}

/// Trims leading/trailing silence, rejects near-silent or very short clips, and
/// optionally applies gentle peak normalisation.
pub fn preprocess(
    pcm: &[u8],
    rate: u32,
    channels: u16,
    bits: u16,
    cfg: GateConfig,
) -> Preprocessed {
    let fallback = Preprocessed {
        pcm: pcm.to_vec(),
        stats: AudioStats::default(),
        skipped: false,
        reason: "",
    };
    if rate == 0 || channels == 0 || bits != 16 || pcm.len() < 2 {
        return fallback;
    }

    let s = samples(pcm);
    let frame_samples = ((rate as f32 * FRAME_MS as f32 / 1000.0) as usize) * channels as usize;
    let frame_samples = frame_samples.max(channels as usize);
    let frames = s.len() / frame_samples;
    if frames == 0 {
        return Preprocessed {
            pcm: pcm.to_vec(),
            stats: AudioStats::default(),
            skipped: true,
            reason: REASON_SILENT,
        };
    }

    let mut energies = Vec::with_capacity(frames);
    for f in 0..frames {
        let from = f * frame_samples;
        energies.push(frame_rms(&s, from, from + frame_samples));
    }

    let mut vad = AdaptiveEnergyVad::from_energies(&energies, cfg.silence_rms);
    let mut smoother = SmoothedVad::new(FRAME_MS);
    let mut first_voice: Option<usize> = None;
    let mut last_voice = 0usize;
    let mut voice_frames = 0usize;
    let mut voice_energy = 0.0f64;

    for (f, &rms) in energies.iter().enumerate() {
        let raw_speech = vad.is_speech(rms);
        let (_keep, confirmed) = smoother.step(f, raw_speech);
        for idx in confirmed {
            first_voice.get_or_insert(idx);
            last_voice = idx;
            voice_frames += 1;
            let e = energies[idx] as f64;
            voice_energy += e * e;
        }
    }
    // Only frames that passed onset + hysteresis count as voice: internal
    // pauses must not inflate `voice_ms`, and silence must not dilute the RMS.
    let voice_rms = if voice_frames > 0 {
        (voice_energy / voice_frames as f64).sqrt() as f32
    } else {
        0.0
    };
    let voice_ms = (voice_frames as u64 * FRAME_MS as u64) as i64;

    let mut stats = AudioStats {
        input_ms: pcm_duration_ms(pcm.len(), rate, channels, bits),
        voice_ms,
        trimmed_ms: 0,
        rms: voice_rms,
        peak: peak_abs(&s),
        gain: 1.0,
    };

    let min_voice_ms = (cfg.min_voice_seconds * 1000.0) as i64;
    let Some(first_voice) = first_voice else {
        return Preprocessed {
            pcm: Vec::new(),
            stats,
            skipped: true,
            reason: REASON_SILENT,
        };
    };
    if voice_rms < cfg.silence_rms || voice_ms < min_voice_ms {
        return Preprocessed {
            pcm: Vec::new(),
            stats,
            skipped: true,
            reason: REASON_SILENT,
        };
    }

    // `frame_samples` counts interleaved samples (frames * channels), so the
    // pad sample count must include the channel count as well. Without this a
    // stereo clip got only half the intended padding.
    let pad_sample_frames = ((rate as u64 * TRIM_PAD_MS as u64 / 1000) * channels as u64) as usize;
    let pad_frames = (pad_sample_frames / frame_samples).max(1);
    let start_frame = first_voice.saturating_sub(pad_frames);
    let end_frame = (last_voice + 1 + pad_frames).min(frames);
    let mut trimmed: Vec<i16> = s[start_frame * frame_samples..end_frame * frame_samples].to_vec();
    stats.trimmed_ms = pcm_duration_ms(trimmed.len() * 2, rate, channels, bits);

    if cfg.normalize {
        let peak = peak_abs(&trimmed);
        stats.peak = peak;
        if peak > 0.001 && peak < NORMALIZE_TRIGGER {
            let gain = (NORMALIZE_TARGET / peak).min(cfg.max_gain);
            if gain > 1.0 {
                for v in trimmed.iter_mut() {
                    let scaled = (*v as f32) * gain;
                    *v = scaled.clamp(-32768.0, 32767.0) as i16;
                }
                stats.gain = gain;
                stats.peak = peak_abs(&trimmed);
            }
        }
    }

    Preprocessed {
        pcm: samples_to_pcm(&trimmed),
        stats,
        skipped: false,
        reason: "",
    }
}

/// Renders a duration as `12.3s` for the history list.
pub fn format_duration(ms: i64) -> String {
    if ms < 1000 {
        format!("{ms}ms")
    } else {
        format!("{:.1}s", ms as f64 / 1000.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(rate: u32, ms: u32, amplitude: f32) -> Vec<u8> {
        let n = (rate as u64 * ms as u64 / 1000) as usize;
        let mut out = Vec::with_capacity(n * 2);
        for i in 0..n {
            let phase = (i as f32) * 2.0 * std::f32::consts::PI * 220.0 / rate as f32;
            let v = (phase.sin() * amplitude * 32767.0) as i16;
            out.extend_from_slice(&v.to_le_bytes());
        }
        out
    }

    fn silence(rate: u32, ms: u32) -> Vec<u8> {
        vec![0u8; (rate as usize * ms as usize / 1000) * 2]
    }

    fn tone_stereo(rate: u32, ms: u32, amplitude: f32, channels: u16) -> Vec<u8> {
        let n = (rate as u64 * ms as u64 / 1000) as usize;
        let mut out = Vec::with_capacity(n * channels as usize * 2);
        for i in 0..n {
            let phase = (i as f32) * 2.0 * std::f32::consts::PI * 220.0 / rate as f32;
            let v = (phase.sin() * amplitude * 32767.0) as i16;
            for _ in 0..channels {
                out.extend_from_slice(&v.to_le_bytes());
            }
        }
        out
    }

    fn silence_channels(rate: u32, ms: u32, channels: u16) -> Vec<u8> {
        vec![0u8; (rate as usize * ms as usize / 1000) * channels as usize * 2]
    }

    fn concat(parts: &[&[u8]]) -> Vec<u8> {
        parts.iter().flat_map(|p| p.iter().copied()).collect()
    }

    #[test]
    fn wav_header_is_canonical() {
        let pcm = vec![0u8; 320];
        let wav = pcm_to_wav(&pcm, 16_000, 1, 16);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(&wav[8..12], b"WAVE");
        assert_eq!(wav.len(), WAV_HEADER_SIZE + pcm.len());
        assert_eq!(
            u32::from_le_bytes(wav[4..8].try_into().unwrap()) as usize,
            36 + pcm.len()
        );
        assert_eq!(
            u32::from_le_bytes(wav[40..44].try_into().unwrap()) as usize,
            pcm.len()
        );
    }

    #[test]
    fn wav_info_round_trips_the_header_we_wrote() {
        let pcm = vec![0u8; 640];
        let wav = pcm_to_wav(&pcm, 22_050, 2, 16);
        let info = wav_info(&wav).unwrap();
        assert_eq!(info.rate, 22_050);
        assert_eq!(info.channels, 2);
        assert_eq!(info.bits, 16);
        assert_eq!(info.data(&wav).len(), 640);
    }

    #[test]
    fn wav_info_rejects_non_riff() {
        assert_eq!(wav_info(b"not a wav at all"), Err(BadWav));
        assert_eq!(wav_info(&[]), Err(BadWav));
    }

    #[test]
    fn wav_info_rejects_non_pcm_format_tags() {
        // IEEE float (format tag 3) is not PCM and must not be fed to whisper
        // as if it were 16-bit integer samples.
        let pcm = vec![0u8; 64];
        let mut wav = pcm_to_wav(&pcm, 16_000, 1, 16);
        wav[20..22].copy_from_slice(&3u16.to_le_bytes());
        assert_eq!(wav_info(&wav), Err(BadWav));
    }

    #[test]
    fn wav_info_rejects_a_fmt_chunk_shorter_than_sixteen_bytes() {
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(4u32 + 8 + 14 + 8 + 4 + 1).to_le_bytes());
        wav.extend_from_slice(b"WAVE");
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&14u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes()); // PCM
        wav.extend_from_slice(&1u16.to_le_bytes()); // mono
        wav.extend_from_slice(&16_000u32.to_le_bytes());
        wav.extend_from_slice(&32_000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&4u32.to_le_bytes());
        wav.extend_from_slice(&[0u8; 4]);
        assert_eq!(wav_info(&wav), Err(BadWav));
    }

    #[test]
    fn wav_info_skips_extra_chunks() {
        // RIFF/WAVE + a LIST chunk before fmt/data.
        let pcm = vec![0x11u8; 100];
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(4 + 8 + 4 + 8 + 16 + 8 + pcm.len() as u32).to_le_bytes());
        wav.extend_from_slice(b"WAVE");
        wav.extend_from_slice(b"LIST");
        wav.extend_from_slice(&4u32.to_le_bytes());
        wav.extend_from_slice(b"INFO");
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&16_000u32.to_le_bytes());
        wav.extend_from_slice(&32_000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&(pcm.len() as u32).to_le_bytes());
        wav.extend_from_slice(&pcm);

        let info = wav_info(&wav).unwrap();
        assert_eq!(info.rate, 16_000);
        assert_eq!(info.data(&wav), &pcm[..]);
    }

    #[test]
    fn duration_is_computed_from_frames_not_bytes() {
        // 16 kHz mono 16-bit: 32000 bytes is exactly 1 s.
        assert_eq!(pcm_duration_ms(32_000, 16_000, 1, 16), 1000);
        // Stereo halves the frame count for the same byte count.
        assert_eq!(pcm_duration_ms(32_000, 16_000, 2, 16), 500);
    }

    #[test]
    fn pure_silence_is_skipped() {
        let pcm = silence(16_000, 800);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(out.skipped);
        assert_eq!(out.reason, REASON_SILENT);
        assert!(out.pcm.is_empty());
    }

    #[test]
    fn too_short_speech_is_skipped() {
        // 200 ms of tone is below the 400 ms floor.
        let pcm = tone(16_000, 200, 0.5);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(out.skipped);
    }

    #[test]
    fn speech_with_silent_padding_is_trimmed_to_the_voice() {
        let pcm = concat(&[
            &silence(16_000, 400),
            &tone(16_000, 900, 0.5),
            &silence(16_000, 400),
        ]);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(!out.skipped);
        assert!(out.stats.voice_ms >= 800, "voice_ms={}", out.stats.voice_ms);
        // Trimmed output must be shorter than the input but keep the voice plus pad.
        assert!(out.stats.trimmed_ms < out.stats.input_ms);
        assert!(out.stats.trimmed_ms >= out.stats.voice_ms);
    }

    #[test]
    fn quiet_speech_is_normalised_upward_with_a_capped_gain() {
        let pcm = tone(16_000, 800, 0.05);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(!out.skipped);
        assert!(out.stats.gain > 1.0);
        assert!(out.stats.gain <= MAX_GAIN);
        assert!(out.stats.peak > 0.05);
    }

    #[test]
    fn normalisation_can_be_disabled() {
        let pcm = tone(16_000, 800, 0.05);
        let cfg = GateConfig {
            normalize: false,
            ..GateConfig::default()
        };
        let out = preprocess(&pcm, 16_000, 1, 16, cfg);
        assert!(!out.skipped);
        assert_eq!(out.stats.gain, 1.0);
    }

    #[test]
    fn loud_input_is_never_boosted() {
        let pcm = tone(16_000, 800, 0.9);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(!out.skipped);
        assert_eq!(out.stats.gain, 1.0);
    }

    #[test]
    fn far_field_speech_at_015_peak_is_not_mistaken_for_silence() {
        // Measured on an iPhone 4s lying flat on a desk: normal speech sits
        // around 0.15 peak. The old 0.012 gate passed it, but only barely, and
        // real recordings were being rejected; this pins the far-field case.
        let pcm = tone(16_000, 900, 0.15);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(!out.skipped, "far-field speech must not be gated out");
        assert!(
            out.stats.gain > 1.0,
            "quiet far-field input should be boosted"
        );
        assert!(
            out.stats.gain <= MAX_GAIN,
            "gain {} exceeded the cap",
            out.stats.gain
        );
    }

    #[test]
    fn room_noise_below_the_new_gate_is_still_rejected() {
        // A quiet room measures 0.0005-0.002 RMS; the gate must stay above it
        // even after being lowered for far-field speech.
        let pcm = tone(16_000, 900, 0.0015);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(out.skipped, "room noise must not reach whisper");
    }

    #[test]
    fn the_shortest_utterance_guard_still_applies_at_the_new_gate() {
        // 200 ms is below the 0.40 s floor regardless of how loud it is.
        let pcm = tone(16_000, 200, 0.5);
        assert!(preprocess(&pcm, 16_000, 1, 16, GateConfig::default()).skipped);
    }

    #[test]
    fn a_raised_gate_turns_speech_into_silence() {
        let pcm = tone(16_000, 800, 0.2);
        let cfg = GateConfig {
            silence_rms: 0.9,
            ..GateConfig::default()
        };
        assert!(preprocess(&pcm, 16_000, 1, 16, cfg).skipped);
    }

    #[test]
    fn non_16_bit_input_passes_through_untouched() {
        let pcm = vec![1u8, 2, 3, 4];
        let out = preprocess(&pcm, 16_000, 1, 8, GateConfig::default());
        assert!(!out.skipped);
        assert_eq!(out.pcm, pcm);
    }

    #[test]
    fn duration_formatting_is_compact() {
        assert_eq!(format_duration(250), "250ms");
        assert_eq!(format_duration(1234), "1.2s");
    }

    #[test]
    fn stereo_padding_uses_the_full_channel_count() {
        // 900 ms stereo voice inside 400 ms of stereo silence, 20 ms frames.
        // 45 voice frames + 7 pad frames on each side = 59 frames = 1180 ms.
        // The old code forgot the channel multiplier and only padded 3 frames.
        let pcm = concat(&[
            &silence_channels(16_000, 400, 2),
            &tone_stereo(16_000, 900, 0.5, 2),
            &silence_channels(16_000, 400, 2),
        ]);
        let out = preprocess(&pcm, 16_000, 2, 16, GateConfig::default());
        assert!(!out.skipped);
        assert_eq!(out.stats.voice_ms, 900);
        assert_eq!(
            out.stats.trimmed_ms, 1180,
            "stereo pad must be 150 ms per side"
        );
        assert_eq!(out.pcm.len(), 1180 * 16 * 2 * 2);
    }

    #[test]
    fn voice_frames_exclude_internal_silence() {
        // 300 ms voice, 300 ms pause, 300 ms voice: only 600 ms is voiced.
        let pcm = concat(&[
            &tone(16_000, 300, 0.5),
            &silence(16_000, 300),
            &tone(16_000, 300, 0.5),
        ]);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(!out.skipped);
        assert_eq!(
            out.stats.voice_ms, 600,
            "internal silence must not count as voice"
        );
        assert!(out.stats.trimmed_ms >= 600);
    }

    #[test]
    fn rms_and_gate_are_based_on_voiced_frames_not_silent_padding() {
        // Long silent padding used to dilute the whole-clip RMS below the gate.
        let pcm = concat(&[
            &silence(16_000, 2000),
            &tone(16_000, 600, 0.5),
            &silence(16_000, 2000),
        ]);
        let cfg = GateConfig {
            silence_rms: 0.2,
            min_voice_seconds: 0.4,
            normalize: false,
            max_gain: MAX_GAIN,
        };
        let out = preprocess(&pcm, 16_000, 1, 16, cfg);
        assert!(
            !out.skipped,
            "voiced frames pass the gate even with long padding"
        );
        // A full-scale sine of amplitude 0.5 has RMS ~0.3536; silence must not
        // pull the reported RMS down towards ~0.089.
        assert!(
            (out.stats.rms - 0.3536).abs() < 0.02,
            "voice rms was diluted: {}",
            out.stats.rms
        );
        assert_eq!(out.stats.voice_ms, 600);
    }

    #[test]
    fn smoothed_vad_rejects_short_click_and_keeps_prefill() {
        let mut s = SmoothedVad::new(FRAME_MS);
        // A single-frame click (< 60 ms onset) must not trigger speech.
        let (keep, conf) = s.step(0, true);
        assert!(!keep && conf.is_empty());
        let (keep, conf) = s.step(1, false);
        assert!(!keep && conf.is_empty());

        // Three consecutive speech frames confirm onset and backfill 0..=2.
        assert!(s.step(10, true).1.is_empty());
        assert!(s.step(11, true).1.is_empty());
        let (keep, conf) = s.step(12, true);
        assert!(keep);
        assert_eq!(conf, vec![10, 11, 12]);
        // Brief dip keeps the trimmed clip open via hangover.
        let (keep, conf) = s.step(13, false);
        assert!(keep);
        assert!(conf.is_empty());
    }

    #[test]
    fn adaptive_vad_raises_gate_above_steady_noise_floor() {
        let mut energies = vec![0.02f32; 50];
        energies.extend(std::iter::repeat_n(0.08f32, 20));
        let mut vad = AdaptiveEnergyVad::from_energies(&energies, 0.0045);
        let (enter, keep) = vad.thresholds();
        assert!(enter >= 0.059, "enter={enter}");
        assert!(keep < enter && keep >= 0.039, "keep={keep}");
        assert!(!vad.is_speech(0.02));
        assert!(vad.is_speech(0.08));
        // Hysteresis keeps speech alive slightly below enter.
        assert!(vad.is_speech(0.05));
    }

    #[test]
    fn keyboard_click_bursts_do_not_pass_onset_gate() {
        // Scattered 20 ms clicks separated by silence must be rejected even if
        // their peak energy is far above the gate.
        let pcm = concat(&[
            &silence(16_000, 200),
            &tone(16_000, 20, 0.5),
            &silence(16_000, 200),
            &tone(16_000, 20, 0.5),
            &silence(16_000, 200),
        ]);
        let out = preprocess(&pcm, 16_000, 1, 16, GateConfig::default());
        assert!(out.skipped, "isolated 20 ms clicks should be rejected");
    }

    #[test]
    fn to_mono_16k_resamples_48k_stereo_and_8k_mono_accurately() {
        // 500 ms of 440 Hz stereo @ 48 kHz -> 500 ms mono @ 16 kHz (16000 bytes).
        let mut stereo48 = Vec::with_capacity(24_000 * 4);
        for i in 0..24_000 {
            let v = ((i as f32 * 2.0 * std::f32::consts::PI * 440.0 / 48_000.0).sin() * 0.5 * 32767.0)
                as i16;
            stereo48.extend_from_slice(&v.to_le_bytes());
            stereo48.extend_from_slice(&v.to_le_bytes());
        }
        let mono16 = to_mono_16k(&stereo48, 48_000, 2);
        assert_eq!(mono16.len(), 8_000 * 2);
        let rms = frame_rms(&samples(&mono16), 0, 8_000);
        assert!((rms - 0.3536).abs() < 0.04, "unexpected 48k->16k rms={rms}");

        // Anti-phase stereo cancels out to near-zero when averaged to mono.
        let mut antiphase = Vec::with_capacity(1000 * 4);
        for _ in 0..1000 {
            antiphase.extend_from_slice(&10000i16.to_le_bytes());
            antiphase.extend_from_slice(&(-10000i16).to_le_bytes());
        }
        let cancelled = to_mono_16k(&antiphase, 16_000, 2);
        assert!(cancelled.iter().all(|&b| b == 0));

        // 8 kHz mono -> 16 kHz mono doubles sample count.
        let mono8 = tone(8_000, 250, 0.5);
        let up16 = to_mono_16k(&mono8, 8_000, 1);
        assert_eq!(up16.len(), 4_000 * 2);
    }

    #[test]
    fn ima_adpcm_stream_and_framed_round_trip_preserve_waveform() {
        let orig = tone(16_000, 100, 0.5); // 1600 samples = 3200 bytes
        let mut enc = ImaAdpcmEncoder::default();
        let packed = enc.encode_stream(&orig);
        assert_eq!(packed.len(), 800, "4:1 compression expected");

        let mut dec = ImaAdpcmDecoder::default();
        let mut decoded = Vec::new();
        // Split across arbitrary chunk boundaries to verify streaming state.
        dec.decode_stream_into(&packed[..333], &mut decoded);
        dec.decode_stream_into(&packed[333..], &mut decoded);
        assert_eq!(decoded.len(), orig.len());

        let orig_s = samples(&orig);
        let dec_s = samples(&decoded);
        let mut mse = 0.0f64;
        let mut sig = 0.0f64;
        for (&a, &b) in orig_s.iter().zip(dec_s.iter()) {
            let err = a as f64 - b as f64;
            mse += err * err;
            sig += (a as f64) * (a as f64);
        }
        let snr_db = 10.0 * (sig / mse.max(1.0)).log10();
        assert!(snr_db > 25.0, "IMA-ADPCM stream SNR too low: {snr_db:.1} dB");

        // Framed packet mode carries its own header.
        let pkt = ImaAdpcmEncoder::encode_framed_packet(&orig);
        let mut framed_out = Vec::new();
        let mut framed_dec = ImaAdpcmDecoder::default();
        framed_dec.decode_framed_packet(&pkt, &mut framed_out).unwrap();
        assert_eq!(framed_out.len(), orig.len());
        assert_eq!(
            &framed_out[..2],
            &orig[..2],
            "first sample must match header predictor"
        );
        assert!(framed_dec.decode_framed_packet(&[0, 0], &mut framed_out).is_err());
    }
}
