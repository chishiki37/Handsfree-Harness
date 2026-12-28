//! One request spoken into this computer's microphone, for clients that have
//! no talk keys to hold.
//!
//! The microphone opens only when the user asks for it, for one request, and
//! closes when they stop talking. Until then the sound stays in this process:
//! a small speech detector (Silero 6.3, MIT: src/handsfree/audio/
//! silero_vad_LICENSE.txt) decides whether someone is speaking, and a run
//! without a voice sends nothing. It is the detector the engine uses
//! (audio/hearing.py), written out here so that it needs nothing installed.

use std::time::Duration;

/// What the engine takes, and what a [`Microphone`] gives.
pub const RATE: usize = 24_000;
const PIECE: usize = RATE / 25; // 40 ms
const WINDOW: usize = 512;
const CONTEXT: usize = 64;
static WEIGHTS: &[u8] = include_bytes!("../../../src/handsfree/audio/silero_vad_16k.safetensors");

const ON: f32 = 0.5;
const OFF: f32 = 0.35;
/// This many of the last five pieces must hold a voice: gaps between syllables do not count.
const VOICED: u32 = 3;
const SILENCE: usize = 20; // pieces, 800 ms: nothing says that the talk keys were let go
const LEAD: usize = 12;
/// No voice for this long: nobody wanted to say anything.
pub const WAIT: usize = 10 * 25;
/// As long as the engine transcribes at a time.
pub const MOST: usize = 60 * 25;

/// The sound of a microphone, mono at [`RATE`].
pub trait Microphone {
    fn start(&mut self) -> Result<(), String>;
    /// What came in since the last read; empty when nothing did.
    fn read(&mut self) -> Result<Vec<i16>, String>;
    fn stop(&mut self);
}

/// How far away a voice may be: the quietest level (RMS over full scale) that counts.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Reach {
    Near,
    Normal,
    Far,
}

impl Reach {
    pub fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "near" => Reach::Near,
            "normal" => Reach::Normal,
            "far" => Reach::Far,
            _ => return None,
        })
    }

    /// audio/hearing.py LEVELS.
    pub fn level(self) -> f32 {
        match self {
            Reach::Near => 0.01,
            Reach::Normal => 0.004,
            Reach::Far => 0.0015,
        }
    }
}

struct Conv {
    weight: Vec<f32>, // out x in x 3
    bias: Vec<f32>,
    inputs: usize,
    stride: usize,
}

/// How likely each 32 ms of sound at 16 kHz is speech.
pub struct Detector {
    stft: Vec<f32>, // 258 x 256
    convs: Vec<Conv>,
    ih: Vec<f32>, // 512 x 128
    hh: Vec<f32>,
    gate_bias: Vec<f32>,
    out: Vec<f32>,
    out_bias: f32,
    h: [f32; 128],
    c: [f32; 128],
    context: [f32; CONTEXT],
    rest: Vec<f32>,
}

fn tensor(header: &serde_json::Value, body: usize, name: &str) -> Vec<f32> {
    let at = |i: usize| {
        header[name]["data_offsets"][i]
            .as_u64()
            .expect("the weights are built in") as usize
            + body
    };
    WEIGHTS[at(0)..at(1)]
        .chunks_exact(4)
        .map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]]))
        .collect()
}

fn dot(a: &[f32], b: &[f32]) -> f32 {
    a.iter().zip(b).map(|(x, y)| x * y).sum()
}

fn sigmoid(x: f32) -> f32 {
    1.0 / (1.0 + (-x).exp())
}

impl Default for Detector {
    fn default() -> Self {
        let size = u64::from_le_bytes(WEIGHTS[..8].try_into().expect("eight bytes")) as usize;
        let header: serde_json::Value =
            serde_json::from_slice(&WEIGHTS[8..8 + size]).expect("the weights are built in");
        let get = |name: &str| tensor(&header, 8 + size, name);
        let conv = |i: usize, inputs: usize, stride: usize| Conv {
            weight: get(&format!("conv{i}.weight")),
            bias: get(&format!("conv{i}.bias")),
            inputs,
            stride,
        };
        Detector {
            stft: get("stft_conv.weight"),
            convs: vec![conv(1, 129, 1), conv(2, 128, 2), conv(3, 64, 2), conv(4, 64, 1)],
            ih: get("lstm_cell.weight_ih"),
            hh: get("lstm_cell.weight_hh"),
            gate_bias: get("lstm_cell.bias_ih")
                .iter()
                .zip(get("lstm_cell.bias_hh"))
                .map(|(a, b)| a + b)
                .collect(),
            out: get("final_conv.weight"),
            out_bias: get("final_conv.bias")[0],
            h: [0.0; 128],
            c: [0.0; 128],
            context: [0.0; CONTEXT],
            rest: Vec::new(),
        }
    }
}

impl Detector {
    /// `sound` at 16 kHz, -1 to 1. One number for each window it completes.
    pub fn feed(&mut self, sound: &[f32]) -> Vec<f32> {
        self.rest.extend_from_slice(sound);
        let mut out = Vec::new();
        while self.rest.len() >= WINDOW {
            let window: Vec<f32> = self.rest.drain(..WINDOW).collect();
            out.push(self.window(&window));
        }
        out
    }

    fn window(&mut self, window: &[f32]) -> f32 {
        let mut x: Vec<f32> = self.context.iter().chain(window).copied().collect();
        self.context.copy_from_slice(&x[x.len() - CONTEXT..]);
        let n = x.len();
        for i in 0..CONTEXT {
            x.push(x[n - 2 - i]); // mirrored at the end
        }
        // Columns of the picture the network reads: one per 128 samples.
        let mut columns: Vec<Vec<f32>> = (0..=(x.len() - 256) / 128)
            .map(|t| {
                let part = &x[t * 128..t * 128 + 256];
                let bin = |k: usize| dot(&self.stft[k * 256..(k + 1) * 256], part);
                (0..129).map(|k| bin(k).hypot(bin(k + 129))).collect()
            })
            .collect();
        for conv in &self.convs {
            let zero = vec![0.0; conv.inputs];
            let read = |t: usize| {
                if t == 0 || t > columns.len() {
                    &zero
                } else {
                    &columns[t - 1]
                }
            };
            columns = (0..columns.len())
                .step_by(conv.stride)
                .map(|t| {
                    let near = [read(t), read(t + 1), read(t + 2)];
                    conv.weight
                        .chunks_exact(conv.inputs * 3)
                        .zip(&conv.bias)
                        .map(|(w, b)| {
                            let sum: f32 = w
                                .chunks_exact(3)
                                .enumerate()
                                .map(|(i, k)| k[0] * near[0][i] + k[1] * near[1][i] + k[2] * near[2][i])
                                .sum();
                            (sum + b).max(0.0)
                        })
                        .collect()
                })
                .collect();
        }
        let gates: Vec<f32> = (0..512)
            .map(|k| {
                dot(&self.ih[k * 128..(k + 1) * 128], &columns[0])
                    + dot(&self.hh[k * 128..(k + 1) * 128], &self.h)
                    + self.gate_bias[k]
            })
            .collect();
        for k in 0..128 {
            self.c[k] = sigmoid(gates[k + 128]) * self.c[k] + sigmoid(gates[k]) * gates[k + 256].tanh();
            self.h[k] = sigmoid(gates[k + 384]) * self.c[k].tanh();
        }
        let sum: f32 = self.h.iter().zip(&self.out).map(|(h, w)| h.max(0.0) * w).sum();
        sigmoid(sum + self.out_bias)
    }
}

/// 24 kHz to 16 kHz, as the engine does it (live/base.py resample_pcm16).
fn to_16k(sound: &[i16]) -> Vec<f32> {
    (0..sound.len() * 2 / 3)
        .map(|i| {
            let x = i as f32 * 1.5;
            let j = x as usize;
            let (a, b) = (sound[j] as f32, sound.get(j + 1).copied().unwrap_or(sound[j]) as f32);
            (a + (b - a) * (x - j as f32)) / 32768.0
        })
        .collect()
}

pub fn loudness(sound: &[i16]) -> f32 {
    if sound.is_empty() {
        return 0.0;
    }
    let sum: f64 = sound.iter().map(|&v| (v as f64 / 32768.0).powi(2)).sum();
    (sum / sound.len() as f64).sqrt() as f32
}

/// Hears pieces of 40 ms, and keeps one thing said.
pub struct Ear {
    detector: Detector,
    reach: Reach,
    rest: Vec<i16>,
    likely: f32,
    recent: u32, // one bit for each of the last pieces
    lead: std::collections::VecDeque<Vec<i16>>,
    said: Vec<i16>,
    quiet: usize,
    /// Pieces heard so far.
    pub pieces: usize,
    /// Of the last piece.
    pub level: f32,
    pub voice: bool,
}

impl Ear {
    pub fn new(reach: Reach) -> Self {
        Ear {
            detector: Detector::default(),
            reach,
            rest: Vec::new(),
            likely: 0.0,
            recent: 0,
            lead: Default::default(),
            said: Vec::new(),
            quiet: 0,
            pieces: 0,
            level: 0.0,
            voice: false,
        }
    }

    pub fn speaking(&self) -> bool {
        !self.said.is_empty()
    }

    /// What was said, once it is over.
    pub fn feed(&mut self, sound: &[i16]) -> Option<Vec<i16>> {
        self.rest.extend_from_slice(sound);
        while self.rest.len() >= PIECE {
            let piece: Vec<i16> = self.rest.drain(..PIECE).collect();
            if self.piece(piece) {
                self.recent = 0;
                self.lead.clear();
                return Some(std::mem::take(&mut self.said));
            }
        }
        None
    }

    /// How loud it is, and whether that is a voice near enough.
    fn judge(&mut self, piece: &[i16]) {
        self.pieces += 1;
        self.level = loudness(piece);
        if let Some(p) = self.detector.feed(&to_16k(piece)).into_iter().reduce(f32::max) {
            self.likely = p;
        }
        self.voice = self.near() && self.likely > ON;
    }

    fn near(&self) -> bool {
        self.level > self.reach.level()
    }

    /// Nobody spoke before this piece: does someone now? `lead` has its start.
    fn begins(&mut self, piece: Vec<i16>) -> bool {
        self.recent = (self.recent << 1 | self.voice as u32) & 0b11111;
        self.lead.push_back(piece);
        if self.lead.len() > LEAD {
            self.lead.pop_front();
        }
        self.voice && self.recent.count_ones() >= VOICED
    }

    /// Someone spoke before this piece: has it been quiet long enough since?
    fn goes_quiet(&mut self) -> bool {
        self.quiet = if self.near() && self.likely > OFF {
            0
        } else {
            self.quiet + 1
        };
        self.quiet >= SILENCE
    }

    fn piece(&mut self, piece: Vec<i16>) -> bool {
        self.judge(&piece);
        if self.said.is_empty() {
            if self.begins(piece) {
                self.said = self.lead.drain(..).flatten().collect();
                self.quiet = 0;
            }
            return false;
        }
        self.said.extend(piece);
        self.goes_quiet() || self.said.len() >= MOST * PIECE
    }
}

/// For Live, where the microphone stays open: the sound of a voice near
/// enough passes, everything else becomes silence before it leaves this
/// process. The engine always gets as much sound as was recorded, so its own
/// sense of time holds.
pub struct Gate {
    ear: Ear,
    open: bool,
}

impl Gate {
    pub fn new(reach: Reach) -> Self {
        Gate {
            ear: Ear::new(reach),
            open: false,
        }
    }

    /// Someone is speaking now.
    pub fn open(&self) -> bool {
        self.open
    }

    /// What may leave: whole pieces, voices as they are and silence for the rest.
    pub fn pass(&mut self, sound: &[i16]) -> Vec<i16> {
        let mut out = Vec::new();
        self.ear.rest.extend_from_slice(sound);
        while self.ear.rest.len() >= PIECE {
            let piece: Vec<i16> = self.ear.rest.drain(..PIECE).collect();
            self.ear.judge(&piece);
            if self.open {
                out.extend(piece);
                if self.ear.goes_quiet() {
                    self.open = false;
                    self.ear.recent = 0;
                }
            } else if self.ear.begins(piece) {
                self.open = true;
                self.ear.quiet = 0;
                out.extend(self.ear.lead.drain(..).flatten());
            } else {
                out.resize(out.len() + PIECE, 0);
            }
        }
        out
    }
}

/// Listen for one request. `None`: nobody spoke, or `stopped` said to end.
/// The microphone is closed again however this ends.
pub fn listen(
    mic: &mut dyn Microphone,
    reach: Reach,
    mut stopped: impl FnMut() -> Result<bool, String>,
) -> Result<Option<Vec<i16>>, String> {
    let mut ear = Ear::new(reach);
    mic.start()?;
    let result = loop {
        match stopped() {
            Err(e) => break Err(e),
            Ok(true) => break Ok(None),
            Ok(false) => {}
        }
        match mic.read() {
            Err(e) => break Err(e),
            Ok(sound) if sound.is_empty() => std::thread::sleep(Duration::from_millis(10)),
            Ok(sound) => {
                if let Some(said) = ear.feed(&sound) {
                    break Ok(Some(said));
                }
                if !ear.speaking() && ear.pieces >= WAIT {
                    break Ok(None);
                }
            }
        }
    };
    mic.stop();
    result
}

/// How loud you are from where you sit, and whether that is heard. Nothing is
/// kept or sent: this does not even connect to the engine.
pub fn check(
    mic: &mut dyn Microphone,
    reach: Reach,
    seconds: usize,
    output: &mut dyn FnMut(String),
) -> Result<(), String> {
    let mut ear = Ear::new(reach);
    mic.start()?;
    output(format!(
        "Speak from where you usually sit, for {seconds} seconds. Nothing is kept or sent. A voice counts from level {:.4}.",
        reach.level()
    ));
    let (mut loudest, mut voice, mut heard, mut shown) = (0.0f32, false, 0, 0);
    let result = loop {
        match mic.read() {
            Err(e) => break Err(e),
            Ok(sound) if sound.is_empty() => std::thread::sleep(Duration::from_millis(10)),
            Ok(sound) => {
                for part in sound.chunks(PIECE) {
                    let was = ear.speaking();
                    let _ = ear.feed(part);
                    heard += (!was && ear.speaking()) as usize;
                    loudest = loudest.max(ear.level);
                    voice |= ear.voice || ear.speaking();
                    if ear.pieces >= shown + 25 {
                        shown = ear.pieces;
                        let bar =
                            "#".repeat(((20.0 * loudest.max(1e-5).log10() + 60.0) / 2.0).clamp(0.0, 30.0) as usize);
                        output(format!("{loudest:.4} {bar:30} {}", if voice { "heard" } else { "" }));
                        (loudest, voice) = (0.0, false);
                    }
                }
                if ear.pieces >= seconds * 25 {
                    break Ok(());
                }
            }
        }
    };
    mic.stop();
    result?;
    output(if heard == 0 {
        "No voice was heard. Come closer, pick another microphone in Windows Settings > Sound, or try --reach far."
            .into()
    } else {
        format!("Heard you {heard} time{}.", if heard == 1 { "" } else { "s" })
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A recording from tests/fixtures/voice (16 kHz mono).
    fn clip(name: &str, loud: f32) -> Vec<f32> {
        let path = format!("{}/../../tests/fixtures/voice/{name}", env!("CARGO_MANIFEST_DIR"));
        let b = std::fs::read(path).unwrap();
        let data = b.windows(4).position(|w| w == b"data").unwrap() + 8;
        b[data..]
            .chunks_exact(2)
            .map(|s| i16::from_le_bytes([s[0], s[1]]) as f32 / 32768.0 * loud)
            .collect()
    }

    fn at_24k(sound: &[f32]) -> Vec<i16> {
        (0..sound.len() * 3 / 2)
            .map(|i| {
                let x = i as f32 / 1.5;
                let j = x as usize;
                let b = sound.get(j + 1).copied().unwrap_or(sound[j]);
                ((sound[j] + (b - sound[j]) * (x - j as f32)) * 32767.0).round() as i16
            })
            .collect()
    }

    fn still(ms: usize) -> Vec<i16> {
        vec![0; RATE * ms / 1000]
    }

    /// A fan: steady, mostly low.
    fn fan(ms: usize, level: f32) -> Vec<i16> {
        let (mut seed, mut y) = (7u32, 0.0f32);
        let raw: Vec<f32> = (0..RATE * ms / 1000)
            .map(|_| {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                y = 0.97 * y + (seed >> 8) as f32 / 8_388_608.0 - 1.0;
                y
            })
            .collect();
        let rms = (raw.iter().map(|v| v * v).sum::<f32>() / raw.len() as f32).sqrt();
        raw.iter().map(|v| (v / rms * level * 32767.0) as i16).collect()
    }

    fn join(parts: &[Vec<i16>]) -> Vec<i16> {
        parts.concat()
    }

    struct Tape {
        sound: Vec<i16>,
        log: std::rc::Rc<std::cell::RefCell<Vec<&'static str>>>,
    }

    impl Microphone for Tape {
        fn start(&mut self) -> Result<(), String> {
            self.log.borrow_mut().push("open");
            Ok(())
        }
        fn read(&mut self) -> Result<Vec<i16>, String> {
            if self.sound.is_empty() {
                return Err("unplugged".into());
            }
            let n = self.sound.len().min(700);
            Ok(self.sound.drain(..n).collect())
        }
        fn stop(&mut self) {
            self.log.borrow_mut().push("closed");
        }
    }

    fn hear(sound: Vec<i16>, reach: Reach) -> Result<Option<Vec<i16>>, String> {
        let log = std::rc::Rc::default();
        let mut mic = Tape {
            sound,
            log: std::rc::Rc::clone(&log),
        };
        let got = listen(&mut mic, reach, || Ok(false));
        assert_eq!(*log.borrow(), ["open", "closed"], "however it ends");
        got
    }

    #[test]
    fn it_gives_the_numbers_of_the_original_model() {
        // As tests/test_quiet_speech.py: from Silero 6.3's own ONNX model.
        let want = [
            0.775, 0.882, 0.871, 0.942, 0.978, 0.999, 1.0, 1.0, 1.0, 1.0, 0.999, 0.999, 0.999, 0.998, 0.994, 0.887,
        ];
        let got = Detector::default().feed(&clip("en_stop.wav", 1.0));
        assert_eq!(got.len(), want.len());
        for (g, w) in got.iter().zip(want) {
            assert!((g - w).abs() < 0.001, "{got:?}");
        }
    }

    #[test]
    fn stop_is_heard_at_full_volume_8_and_5_percent() {
        for name in ["en_stop.wav", "fr_stop.wav", "ar_stop.wav"] {
            for loud in [1.0, 0.08, 0.05] {
                let word = at_24k(&clip(name, loud));
                let got = hear(join(&[still(1000), word.clone(), still(1500)]), Reach::Normal).unwrap();
                assert!(got.is_some_and(|g| g.len() >= word.len()), "{name} at {loud}");
            }
        }
    }

    #[test]
    fn near_hears_a_voice_nearby_and_not_a_faint_one() {
        let at = |loud| join(&[still(500), at_24k(&clip("en_open_type.wav", loud)), still(10_000)]);
        assert!(hear(at(1.0), Reach::Near).unwrap().is_some());
        assert!(hear(at(0.03), Reach::Near).unwrap().is_none());
        assert!(hear(at(0.03), Reach::Normal).unwrap().is_some());
        assert!(hear(at(0.012), Reach::Normal).unwrap().is_none());
        assert!(hear(at(0.012), Reach::Far).unwrap().is_some());
    }

    #[test]
    fn a_brief_gap_does_not_end_or_lose_it() {
        let word = at_24k(&clip("en_open_type.wav", 0.05));
        let (a, b) = word.split_at(word.len() / 3);
        for gap in [40, 160, 500] {
            let got = hear(
                join(&[still(1000), a.to_vec(), still(gap), b.to_vec(), still(1500)]),
                Reach::Normal,
            )
            .unwrap()
            .expect("heard");
            assert!(got.len() >= word.len(), "a gap of {gap} ms");
        }
    }

    #[test]
    fn silence_fans_and_coughs_send_nothing() {
        let cough = at_24k(&clip("cough.wav", 1.0));
        for sound in [
            still(11_000),
            fan(11_000, 0.004),
            fan(11_000, 0.03),
            join(&[still(1000), cough.clone(), still(1000), cough, still(9000)]),
        ] {
            assert_eq!(hear(sound, Reach::Far), Ok(None));
        }
    }

    #[test]
    fn a_stop_or_a_lost_microphone_ends_it() {
        let mut mic = Tape {
            sound: still(5000),
            log: Default::default(),
        };
        assert_eq!(listen(&mut mic, Reach::Near, || Ok(true)), Ok(None));
        assert_eq!(hear(still(100), Reach::Near), Err("unplugged".into()));
    }

    #[test]
    fn the_check_says_how_loud_and_whether_it_heard() {
        let mut lines = Vec::new();
        let mut mic = Tape {
            sound: join(&[still(1000), at_24k(&clip("en_open_type.wav", 0.05)), still(4000)]),
            log: Default::default(),
        };
        check(&mut mic, Reach::Normal, 5, &mut |l| lines.push(l)).unwrap();
        assert!(lines[0].contains("Nothing is kept or sent"));
        assert!(lines.iter().any(|l| l.ends_with("heard")), "{lines:?}");
        assert_eq!(lines.last().unwrap(), "Heard you 1 time.");
    }

    #[test]
    fn live_lets_a_voice_through_and_turns_everything_else_into_silence() {
        let loud = |s: &[i16]| s.iter().any(|&v| v != 0);
        for (name, level, voice) in [
            ("en_open_type.wav", 0.3, true),
            ("en_open_type.wav", 0.05, true),
            ("cough.wav", 1.0, false),
        ] {
            let mut gate = Gate::new(Reach::Normal);
            let sound = at_24k(&clip(name, level));
            let mut out = gate.pass(&vec![0; RATE]);
            assert!(!loud(&out) && out.len() == RATE);
            for part in sound.chunks(700) {
                out.extend(gate.pass(part));
            }
            assert_eq!(loud(&out), voice, "{name} at {level}");
            // It closes again, and stays closed.
            gate.pass(&vec![0; RATE * 2]);
            assert!(!gate.open());
            assert!(!loud(&gate.pass(&vec![3; RATE])), "a hum");
        }
    }

    #[test]
    fn live_near_does_not_take_a_voice_across_the_room() {
        let mut gate = Gate::new(Reach::Near);
        let out = gate.pass(&at_24k(&clip("en_open_type.wav", 0.02)));
        assert!(out.iter().all(|&v| v == 0));
    }
}
