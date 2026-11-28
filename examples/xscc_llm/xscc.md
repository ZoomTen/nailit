# XSCC

This project is a port of the [GXSCC](https://gashisoft.web.fc2.com/P/GsorigE.htm) synthesizer, written in Rust.

The project was first created by an LLM, then the `/nailit` skill was invoked on it to generate this explanation. It was then edited by a human. It demonstrates a potential use for literate programming tools to help understand LLM-generated code.

"SCC" is the name of a Konami sound chip for the MSX computer. That chip plays short waveforms of 32 signed bytes in a loop ([SCC sound cartridge notes](https://unpkg.com/@nataliapc/mcp-openmsx@1.2.13/resources/audio/sound_cartridge_scc.md)). The synthesizer in this book uses the same idea: every melody note plays a [wave of 32 samples](#storethewaveposition).

## From a file to a WAV file

A song is a list of MIDI messages with times. The player sends each message to the synthesizer at its time, and takes audio samples back. The program writes the samples to a WAV file.

.. raw:: html

   <figure><img src="img/flow.svg" alt="Data flow. A MIDI file goes through smf::parse into a Song. The Player reads the Song, sends messages to the Synth and receives samples. render_song and wav_bytes write a WAV file."><figcaption>Figure 1. The path of the audio.</figcaption></figure>

## Build and run

```sh
nailit tangle xscc.md out/
cd out
cargo run --release -- --render song.mid song.wav
```

## The entry point

### Two ways to start

`--render` writes a WAV file. `--help`, or a command line without `--render`, prints the options. The program reads its own arguments and uses no option parser: the help text is the whole interface. A render error goes to standard error with exit code 1, so a script can see the failure.

```rust function main()
fn main() {
  let args: Vec<String> = std::env::args().skip(1).collect();
  if args.iter().any(|arg| arg == "--help") || !args.iter().any(|arg| arg == "--render") {
    println!(
      "xscc --render <in.mid> <out.wav> [--rate N (default 48000)] \
       [--set 0-7] [--mono] [--linear] [--detune none|8|14]"
    );
    return;
  }
  if let Err(e) = cli_render(&args) {
    eprintln!("{e}");
    std::process::exit(1);
  }
}
```

### Options with a value

An option such as `--rate 44100` takes the argument after it. This small function finds it.

```rust function arg_val(args, name)
fn arg_val(args: &[String], name: &str) -> Option<String> {
  args.iter()
    .position(|arg| arg == name)
    .and_then(|i| args.get(i + 1))
    .cloned()
}
```

### Rendering from the command line

The render needs no thread and no audio device.

The input and output names follow `--render`. The `unwrap` is safe because [the entry point](#functionmain()) calls this function only when `--render` is present. An option with a value that does not parse is ignored, and the default stays. The render adds a tail of 2 seconds after the last event, so the last notes can fade (see [render a whole song offline](#functionrendersong(song,synth,tail))).

```rust function cli_render(args)
fn cli_render(args: &[String]) -> Result<(), String> {
  let i = args.iter().position(|arg| arg == "--render").unwrap();
  let (inp, out) = (
    args.get(i + 1)
      .ok_or("usage: --render <in.mid> <out.wav>")?,
    args.get(i + 2).ok_or("missing output file")?,
  );
  let song = smf::parse(&std::fs::read(inp).map_err(|e| e.to_string())?)?;
  let rate: u32 = arg_val(args, "--rate")
    .and_then(|value| value.parse().ok())
    .unwrap_or(48000);
  let mut synth = Synth::new(rate);
  if let Some(value) = arg_val(args, "--set").and_then(|value| value.parse().ok()) {
    synth.set_instrument_set(value);
  }
  if args.iter().any(|arg| arg == "--mono") {
    synth.set_mono(true);
  }
  if args.iter().any(|arg| arg == "--linear") {
    synth.linear_volume = true;
  }
  match arg_val(args, "--detune").as_deref() {
    Some("none") => synth.detune = Detune::None,
    Some("8") => synth.detune = Detune::Max8,
    Some("14") => synth.detune = Detune::Max14,
    _ => {}
  }
  let pcm = smf::render_song(&song, &mut synth, 2.0);
  std::fs::write(out, xscc::wav_bytes(&pcm, rate)).map_err(|e| e.to_string())?;
  println!(
    "wrote {out}: {:.1} s at {rate} Hz",
    pcm.len() as f64 / 2.0 / rate as f64
  );
  Ok(())
}
```

## Reading a MIDI file

This file has two jobs: it reads a Standard MIDI File, and it plays the result into a `Synth` with sample accuracy.

### The song model

A message is either a short channel message or a System Exclusive (SysEx) message. `port` selects one of the two banks of 16 channels. Each timed message keeps both its tick and its time in seconds.

```rust declare a timed message
#[derive(Clone, Debug)]
pub enum Msg {
  Short {
    port: u8,
    status: u8,
    data1: u8,
    data2: u8,
  },
  Sysex(Vec<u8>),
}

#[derive(Clone, Debug)]
pub struct TimedMsg {
  pub time: f64, // seconds at the exact tempo
  pub tick: u64,
  pub msg: Msg,
}
```

The song keeps the tempo map, because the player [computes its own times](#functionsong::timesforrate(rate)) for each sample rate.

```rust declare a song
#[derive(Clone, Debug)]
pub struct Song {
  pub events: Vec<TimedMsg>,
  pub ticks_per_beat: u32,
  pub tempos: Vec<(u64, f64)>, // tick, microseconds per beat
}
```

### Numbers in the file

Numbers in a MIDI file have the most significant byte first.

```rust function be16(bytes)
fn be16(bytes: &[u8]) -> usize {
  ((bytes[0] as usize) << 8) | bytes[1] as usize
}
```

```rust function be32(bytes)
fn be32(bytes: &[u8]) -> usize {
  ((bytes[0] as usize) << 24)
    | ((bytes[1] as usize) << 16)
    | ((bytes[2] as usize) << 8)
    | bytes[3] as usize
}
```

Times between events use a variable-length quantity: 7 bits in each byte, and the top bit means "more bytes follow" ([MIDI file structure](https://ccrma.stanford.edu/~craig/14q/midifile/MidiFileFormat.html)). `vlq` reads at most 4 bytes, and returns `None` for a longer or cut value, so bad input cannot loop.

```rust function vlq(data, pos)
fn vlq(data: &[u8], pos: &mut usize) -> Option<u64> {
  let mut value = 0u64;
  for _ in 0..4 {
    let b = *data.get(*pos)?;
    *pos += 1;
    value = (value << 7) | (b & 0x7f) as u64;
    if b & 0x80 == 0 {
      return Some(value);
    }
  }
  None
}
```

### The parser

The parser accepts a `.mid` or `.smf` file. It also accepts an RMI file (wrapped in RIFF) and a file with a MacBinary prefix, because it searches for the `MThd` header and does not expect it at byte 0.

The default tempo is 500000 microseconds per beat, which is 120 beats per minute ([MIDI file specification](https://foldoc.org/pub/misc/midi_file_spec)). `order` numbers the events as they appear in the file. All tracks go into one list. The sort key is the tick and then the file order, so events at the same tick keep their order.

```rust function parse(data)
pub fn parse(data: &[u8]) -> Result<Song, String> {
  @{find the header and read it into `midi`, `ntrk` and `tpb`}
  let mut offset = 8 + be32(&midi[4..]);
  let mut raw: Vec<(u64, usize, Msg)> = vec![]; // tick, order, msg
  let mut tempos: Vec<(u64, f64)> = vec![(0, 500000.0)];
  let mut order = 0;
  for _ in 0..ntrk {
    @{skip chunks that are not tracks and find `end`}
    @{read the events of one track into `raw` and `tempos`}
    offset = end;
  }
  raw.sort_by_key(|entry| (entry.0, entry.1));
  tempos.sort_by_key(|tempo| tempo.0);
  @{define `secs` to turn ticks into seconds}
  let events: Vec<TimedMsg> = raw
    .into_iter()
    .map(|(tick, _, msg)| TimedMsg {
      time: secs(tick),
      tick,
      msg,
    })
    .collect();
  Ok(Song {
    events,
    ticks_per_beat: tpb,
    tempos,
  })
}
```

The header gives the number of tracks and the time division. If the top bit of the division is set, the file uses SMPTE time ([MIDI file format](https://www.personal.kent.edu/~sbirch/Music_Production/MP-II/MIDI/midi_file_format.htm)). The parser does not support that form, and uses 480 ticks per beat.

```rust find the header and read it into `midi`, `ntrk` and `tpb`
let start = data
  .windows(4)
  .position(|window| window == b"MThd")
  .ok_or("not a MIDI file (no MThd)")?;
let midi = &data[start..];
if midi.len() < 14 {
  return Err("truncated header".into());
}
let ntrk = be16(&midi[10..]);
let div = be16(&midi[12..]);
let tpb = if div & 0x8000 != 0 { 480 } else { div.max(1) } as u32;
```

A reader must skip chunk types that it does not know ([MIDI file specification](https://foldoc.org/pub/misc/midi_file_spec)). The `min` keeps a wrong length from reading past the data.

```rust skip chunks that are not tracks and find `end`
if offset + 8 > midi.len() {
  break;
}
let len = be32(&midi[offset + 4..]);
let id = &midi[offset..offset + 4];
let end = (offset + 8 + len).min(midi.len());
if id != b"MTrk" {
  offset = end;
  continue;
}
```

The tick, the running status and the port start again in each track.

```rust read the events of one track into `raw` and `tempos`
let mut cursor = offset + 8;
let (mut tick, mut running, mut port) = (0u64, 0u8, 0u8);
while cursor < end {
  @{read the delta time and the `status` byte}
  match status {
    @{read a meta event into `tempos` and `port`}
    @{read a system exclusive event into `raw`}
    @{read a channel message into `raw`}
    _ => break,
  }
}
```

A MIDI stream can omit a status byte that equals the one before. This is "running status" ([MIDI file format](https://www.personal.kent.edu/~sbirch/Music_Production/MP-II/MIDI/midi_file_format.htm)). A byte with the top bit clear is then the first data byte.

The same source says that a meta event or SysEx event cancels running status. This parser keeps it. A correct file gives the same result either way.

```rust read the delta time and the `status` byte
let Some(delta) = vlq(midi, &mut cursor) else {
  break;
};
tick += delta;
let Some(&b) = midi.get(cursor) else { break };
let status = if b & 0x80 != 0 {
  cursor += 1;
  b
} else {
  running
};
order += 1;
```

The parser uses three meta events. `FF 51 03` sets the tempo and `FF 2F 00` ends the track ([MIDI file format](https://www.personal.kent.edu/~sbirch/Music_Production/MP-II/MIDI/midi_file_format.htm)). `FF 21 01` selects a port for the track, so that a file can use more than 16 channels ([multi-port files](https://spessasus.github.io/spessasynth_core/extra/about-multi-port)). The older reference above does not list this event.

```rust read a meta event into `tempos` and `port`
0xff => {
  let Some(&kind) = midi.get(cursor) else { break };
  cursor += 1;
  let Some(size) = vlq(midi, &mut cursor) else {
    break;
  };
  let length = size as usize;
  if cursor + length > end {
    break;
  }
  let body = &midi[cursor..cursor + length];
  if kind == 0x51 && length == 3 {
    tempos.push((
      tick,
      ((body[0] as f64) * 65536.0
        + (body[1] as f64) * 256.0
        + body[2] as f64)
        .max(1.0),
    ));
  }
  if kind == 0x21 && length == 1 {
    port = body[0] & 1;
  }
  cursor += length;
  if kind == 0x2f {
    break;
  }
}
```

The parser keeps `F0` SysEx events, and puts the `F0` back in front of the data. It skips `F7` escape events.

```rust read a system exclusive event into `raw`
0xf0 | 0xf7 => {
  let Some(size) = vlq(midi, &mut cursor) else {
    break;
  };
  let length = size as usize;
  if cursor + length > end {
    break;
  }
  if status == 0xf0 {
    let mut bytes = vec![0xf0];
    bytes.extend_from_slice(&midi[cursor..cursor + length]);
    raw.push((tick, order, Msg::Sysex(bytes)));
  }
  cursor += length;
}
```

Program change (`C0`) and channel pressure (`D0`) have one data byte. All other channel messages have two. Any other status byte ends the track.

```rust read a channel message into `raw`
0x80..=0xef => {
  running = status;
  let count = if matches!(status & 0xf0, 0xc0 | 0xd0) {
    1
  } else {
    2
  };
  if cursor + count > end {
    break;
  }
  let (data1, data2) =
    (midi[cursor], if count == 2 { midi[cursor + 1] } else { 0 });
  cursor += count;
  raw.push((
    tick,
    order,
    Msg::Short {
      port,
      status,
      data1: data1 & 0x7f,
      data2: data2 & 0x7f,
    },
  ));
}
```

To turn a tick into seconds, the closure walks the tempo map and adds each piece. A later tempo at the same tick wins.

```rust define `secs` to turn ticks into seconds
let secs = |tick: u64| -> f64 {
  let (mut time, mut last, mut micros) = (0.0, 0u64, 500000.0);
  for &(change, tempo) in &tempos {
    if change > tick {
      break;
    }
    time += (change - last) as f64 * micros / 1e6 / tpb as f64;
    last = change;
    micros = tempo;
  }
  time + (tick - last) as f64 * micros / 1e6 / tpb as f64
};
```

This is a small complete file, with format 0, one track, 96 ticks per beat and one note of one beat:

```txt
00000000: 4d54 6864 0000 0006 0000 0001 0060 4d54  MThd.........`MT
00000010: 726b 0000 0013 00ff 5103 07a1 2000 903c  rk......Q... ..<
00000020: 6460 803c 0000 ff2f 00           d`.<.../.
```

And this is what `parse` returns for it. The tempo map has two entries at tick 0: the default and the one from the file.

```txt
ticks_per_beat = 96
tempos = [(0, 500000.0), (0, 500000.0)]
TimedMsg { time: 0.0, tick: 0, msg: Short { port: 0, status: 144, data1: 60, data2: 100 } }
TimedMsg { time: 0.5, tick: 96, msg: Short { port: 0, status: 128, data1: 60, data2: 0 } }
```

## Playing a song

### One message

```rust function apply(synth, msg)
fn apply(synth: &mut Synth, msg: &Msg) {
  match msg {
    Msg::Short {
      port,
      status,
      data1,
      data2,
    } => synth.short_msg(*port as usize, *status, *data1, *data2),
    Msg::Sysex(bytes) => synth.sysex(bytes),
  }
}
```

### The player

`pos` is the next event to send. `time` is in song seconds. `times` holds the event times for the rate `times_rate`.

```rust declare the player
pub struct Player {
  pub song: Song,
  times: Vec<f64>,
  times_rate: u32,
  pos: usize,
  pub time: f64, // song seconds
  pub playing: bool,
}
```

```rust implement the player
impl Player {
  @{function Player::new(song)}
  @{function Player::ensure_times(rate)}
  @{function Player::finished()}
  @{function Player::render(synth, out)}
}
```

A new player does not play. The [offline render](#functionrendersong(song,synth,tail)) sets `playing`.

```rust function Player::new(song)
pub fn new(song: Song) -> Self {
  Player {
    song,
    times: vec![],
    times_rate: 0,
    pos: 0,
    time: 0.0,
    playing: false,
  }
}
```

The times depend on the rate, so the player computes them again after a rate change.

```rust function Player::ensure_times(rate)
fn ensure_times(&mut self, rate: u32) {
  if self.times_rate != rate || self.times.len() != self.song.events.len() {
    self.times = self.song.times_for_rate(rate);
    self.times_rate = rate;
  }
}
```

A song is over one second after its last event.

```rust function Player::finished()
pub fn finished(&self) -> bool {
  self.time >= self.times.last().copied().unwrap_or(0.0) + 1.0
}
```

### Sequencer timing

The player does not use exact time. It gives each MIDI tick a whole number of output samples: the rate times the tempo, divided by the ticks per beat, and cut to an integer. So at some rates a song runs a little fast.

The effect depends on the rate. At 480 ticks per beat and 120 beats per minute, 48000 Hz gives exactly 50 samples per tick. 44100 Hz gives 45.94, cut to 45.

The walk starts at tick 0 with the default tempo of 500000 microseconds per beat. `samples` counts the output samples up to `last`, the tick of the last tempo change. `cur` is the samples per tick since then, and `index` is the next tempo change to apply.

```rust function Song::times_for_rate(rate)
impl Song {
  pub fn times_for_rate(&self, rate: u32) -> Vec<f64> {
    let tpb = self.ticks_per_beat.max(1) as f64;
    let spt = |micros: f64| (rate as f64 * micros / 1e6 / tpb).floor().max(1.0);
    let mut out = Vec::with_capacity(self.events.len());
    let (mut samples, mut last, mut index, mut cur) =
      (0.0f64, 0u64, 0usize, spt(500000.0));
    for event in &self.events {
      @{apply the tempo changes that come before the event}
      @{push the time of the event}
    }
    out
  }
}
```

Before an event, the walk applies every tempo change at or before its tick. It adds the samples of the stretch that just ended, then switches to the new tempo.

```rust apply the tempo changes that come before the event
while index < self.tempos.len() && self.tempos[index].0 <= event.tick {
  samples += (self.tempos[index].0 - last) as f64 * cur;
  last = self.tempos[index].0;
  cur = spt(self.tempos[index].1);
  index += 1;
}
```

The event time is the samples so far, plus the ticks since the last tempo change at the current rate, divided by the sample rate.

```rust push the time of the event
out.push((samples + (event.tick - last) as f64 * cur) / rate as f64);
```

### Filling a buffer

The caller asks for a block of any length. Events can fall inside the block. So the player renders up to the next event, sends it, and continues.

When the player does not play, it sends no events, but it still renders the synthesizer. So release tails can finish after [the offline render](#functionrendersong(song,synth,tail)) stops the player. The `fill(0.0)` and the empty `for` loop have no effect, because `render` writes the whole buffer.

```rust function Player::render(synth, out)
pub fn render(&mut self, synth: &mut Synth, out: &mut [f32]) {
  if !self.playing {
    out.fill(0.0);
    for _ in 0..0 {}
    synth.render(out);
    return;
  }
  let rate = synth.sample_rate() as f64;
  self.ensure_times(synth.sample_rate());
  let mut done = 0usize; // frames
  let total = out.len() / 2;
  while done < total {
    @{render one span of frames up to the next event}
  }
}
```

The distance to the next event in seconds gives the number of frames. At least one frame renders, so the loop always moves forward.

```rust render one span of frames up to the next event
while self.pos < self.song.events.len() && self.times[self.pos] <= self.time {
  let event = self.song.events[self.pos].msg.clone();
  apply(synth, &event);
  self.pos += 1;
}
let mut span = total - done;
if self.pos < self.song.events.len() {
  let gap = self.times[self.pos] - self.time;
  span = span.min(((gap * rate).ceil() as usize).max(1));
}
synth.render(&mut out[done * 2..(done + span) * 2]);
done += span;
self.time += span as f64 / rate;
if self.finished() && self.pos >= self.song.events.len() {
  self.playing = false;
}
```

### Rendering a whole song

The offline render runs the player and stops after the last event plus a tail. It renders in blocks of 1024 frames and cuts the extra samples at the end.

```rust function render_song(song, synth, tail)
pub fn render_song(song: &Song, synth: &mut Synth, tail: f64) -> Vec<i16> {
  let mut player = Player::new(song.clone());
  player.playing = true;
  synth.reset();
  let frames = ((song
    .times_for_rate(synth.sample_rate())
    .last()
    .copied()
    .unwrap_or(0.0)
    + tail)
    * synth.sample_rate() as f64) as usize;
  let mut out = Vec::with_capacity(frames * 2);
  let mut buf = vec![0f32; 2048];
  while out.len() < frames * 2 {
    player.render(synth, &mut buf);
    out.extend(
      buf.iter()
        .map(|sample| (sample * 32768.0).clamp(-32768.0, 32767.0) as i16),
    );
  }
  out.truncate(frames * 2);
  out
}
```

## The synthesizer

The engine uses no external library. You send it MIDI messages, and you pull interleaved stereo `f32` samples from it.

### The constants

`ENV_MAX` is the peak of the envelope. `OCT_FIRST` is the first entry of the octave table. `VIB_PER_STEP` turns the modulation controller into cents. 

```rust set the engine constants
const BASE_HZ: f32 = 261.63;
const SEMI: [f32; 12] = [
  1.000000, // c
  1.059463, // c#
  1.122462, // d
  1.189207, // d#
  1.259921, // e
  1.334840, // f
  1.414214, // f#
  1.498307, // g
  1.587401, // g#
  1.681793, // a
  1.781797, // a#
  1.887749, // b
];
const ENV_MAX: i32 = 536862720;
const OCT_FIRST: f32 = 0.00390625; // 2^-8, first entry of the octave table
const VIB_PER_STEP: f32 = 0.0558; // cents per CC1 step (0.07874 * 0.70866)
const VEL_SCALE: f32 = 0.007874016; // 1/127
pub const VOICES: usize = 64; // loop count 0x40 in the mixer
pub const CHANNELS: usize = 32; // 2 ports x 16
const SCC_WAVE_GAIN: i32 = 100; // estimated
```

### A voice

A voice is one sounding note, or one part of a drum hit. The engine has 64 of them. A voice is a wave voice or a noise voice. A melody note moves through the envelope states.

```rust declare the voice kinds and the envelope states
#[derive(Clone, Copy, PartialEq)]
enum Kind {
  Wave,  // 32-sample wavetable voice
  Noise, // held random value (drums)
}

#[derive(Clone, PartialEq)]
enum EnvState {
  Attack,
  Decay,
  Decay2,
  Release,
  Done,
}
```

```rust declare a voice
#[derive(Clone)]
struct Voice {
  @{name the note that owns the voice}
  @{store the wave position}
  @{store the pitch effects and the lifetime}
  @{store the level and the pan}
  @{store the envelope}
  @{store the note flags and pending changes}
}
```

`live` says that the mixer must process the voice. `channel` and `key` let a note off find it.

```rust name the note that owns the voice
live: bool,
channel: usize,
key: i32,
kind: Kind,
```

`idx` is the position in the 32 samples. `cur` is the value that sounds now, and `remain` is how many output samples it still lasts. `period` is the length of one wave cycle in output samples.

```rust store the wave position
wave: [i32; 32],
octave: i32,
idx: i32,
remain: f32,
cur: f32,
period: f32,
freq: f32,
drum: bool,
```

Glide and life serve the drums. Vibrato and detune change the pitch of melody notes.

```rust store the pitch effects and the lifetime
glide: f32,  // cents per output sample
gl_acc: f32, // accumulated glide in cents
life: u32,   // samples until the voice is cut, 0 = unlimited
age: u32,
vib_depth: f32,
vib_start: i64,
detune: f32,
```

The volume has 16 integer bits and 16 fraction bits (16.16), so a drum can fade by less than one step per sample.

```rust store the level and the pan
vol: i32,   // 16.16
fade: i32,  // per sample, drums
expr: i32,  // 0..127
pan_l: i32, // 127 - pan
pan_r: i32,
```

The envelope level counts from 0 to `ENV_MAX`. Each step value is added or subtracted once per output sample.

```rust store the envelope
has_env: bool,
env_state: EnvState, // 0 attack 1 decay 2 second decay 3 release 4 done
level: i32,
step_a: i32,
step_d: i32,
sustain: i32,
step_d2: i32,
step_r: i32,
rel_samples: u32,
```

`gate` is true while the key is down. `seq` is the age order of notes, for [voice stealing](#functionsynth::alloc()).

```rust store the note flags and pending changes
gate: bool,
pedal: bool,      // release uses the pedal rate
delay: u32,       // attack delay in samples
pend_expr: Option<i32>, // applied when the wave wraps
pend_pan: Option<i32>,
seq: u64,
```

```rust function Voice::idle()
impl Voice {
  fn idle() -> Self {
    Voice {
      live: false,
      channel: 0,
      key: 0,
      kind: Kind::Wave,
      wave: [0; 32],
      octave: 0,
      idx: -1,
      remain: 0.0,
      cur: 0.0,
      period: 1.0,
      freq: 440.0,
      drum: false,
      glide: 0.0,
      gl_acc: 0.0,
      life: 0,
      age: 0,
      vib_depth: 0.0,
      vib_start: -1,
      detune: 0.0,
      vol: 0,
      fade: 0,
      expr: 0,
      pan_l: 0,
      pan_r: 0,
      has_env: false,
      env_state: EnvState::Attack,
      level: 0,
      step_a: 0,
      step_d: 0,
      sustain: 0,
      step_d2: 0,
      step_r: 0,
      rel_samples: 0,
      gate: false,
      pedal: false,
      delay: 0,
      pend_expr: None,
      pend_pan: None,
      seq: 0,
    }
  }
}
```

### A channel

A new channel has volume 100, expression 127, pan 64, bend range 2 semitones and RPN 127/127. Bend 8192 is the centre of the 14-bit range, which means no bend ([MIDI messages](https://midi.org/summary-of-midi-1-0-messages)).

```rust declare a MIDI channel
#[derive(Clone)]
struct Chan {
  program: u8,
  volume: i32,
  expr: i32,
  pan: i32,
  modulation: i32,
  bend: i32, // 0..16383
  bend_range: f32,
  hold: bool,
  rpn: (u8, u8),
}

impl Chan {
  fn new() -> Self {
    Chan {
      program: 0,
      volume: 100,
      expr: 127,
      pan: 64,
      modulation: 0,
      bend: 8192,
      bend_range: 2.0,
      hold: false,
      rpn: (127, 127),
    }
  }
}
```

```rust declare the auto detune choices
#[derive(Clone, Copy, PartialEq)]
pub enum Detune {
  None,
  Max8,
  Max14,
}
```

### The state of the synthesizer

`linear_volume` replaces the logarithmic volume curve with a linear one. SCC mode always [uses a linear volume](#usetheuserwaveofsccmodein`voice`).

```rust declare the synth
pub struct Synth {
  rate: u32,
  voices: Vec<Voice>,
  chans: Vec<Chan>,
  curve: [i32; 128],
  set: usize,
  pub detune: Detune,
  pub linear_volume: bool,
  mono: bool,
  master: i32,
  seq: u64,
  rng: Twister,
  next_voice: usize,
  delay_counter: u32, // rolling attack delay
  scc_mode: bool,
  user_waves: Vec<Option<[i32; 32]>>,
}
```

All methods of the synthesizer are in one `impl` block. The sections below explain each part.

```rust implement the synthesizer
impl Synth {
  @{function Synth::new(rate)}
  @{function Synth::sample_rate()}
  @{function Synth::set_instrument_set(set)}
  @{function Synth::set_mono(mono)}
  @{function Synth::reset()}
  @{function Synth::rand()}
  @{function Synth::detune_cents(channel)}
  @{function Synth::short_msg(port, status, data1, data2)}
  @{function Synth::control(channel, controller, value)}
  @{function Synth::all_notes_off(channel)}
  @{function Synth::bend_cents(channel)}
  @{function Synth::next_delay()}
  @{function Synth::alloc()}
  @{function Synth::note_on(channel, key, vel)}
  @{function Synth::drum_voices(channel, key, vel)}
  @{function Synth::drum_voice(channel, noise, note, life, glide, fade, vol)}
  @{function Synth::note_off(channel, key)}
  @{function Synth::release(slot)}
  @{function Synth::sysex(data)}
  @{function Synth::advance(slot, draw)}
  @{function Synth::gen_sample(slot)}
  @{function Synth::tick()}
  @{function Synth::render(out)}
}
```

The default detune is "Max 14cent" and the default set is 0.

```rust function Synth::new(rate)
pub fn new(rate: u32) -> Self {
  let mut synth = Synth {
    rate,
    voices: vec![Voice::idle(); VOICES],
    chans: vec![Chan::new(); CHANNELS],
    curve: volume_curve(),
    set: 0,
    detune: Detune::Max14,
    linear_volume: false,
    mono: false,
    master: 127,
    seq: 0,
    rng: Twister::new(),
    next_voice: 0,
    delay_counter: 0,
    scc_mode: false,
    user_waves: vec![None; 128],
  };
  synth.reset();
  synth
}
```

These methods read the rate or change one setting. `set_instrument_set` accepts any number and keeps it in range.

```rust function Synth::sample_rate()
pub fn sample_rate(&self) -> u32 {
  self.rate
}
```

```rust function Synth::set_instrument_set(set)
pub fn set_instrument_set(&mut self, set: usize) {
  self.set = set.min(7);
}
```

```rust function Synth::set_mono(mono)
pub fn set_mono(&mut self, mono: bool) {
  self.mono = mono;
}
```

A reset silences all voices and returns each channel to its defaults.

It does not change `scc_mode` or the user waves. A caller that renders two songs on one synthesizer keeps SCC mode from the first song to the second. The notes then use the old user waves, and a program without a user wave is silent.

```rust function Synth::reset()
pub fn reset(&mut self) {
  for voice in &mut self.voices {
    voice.live = false;
  }
  for chan in &mut self.chans {
    *chan = Chan::new();
  }
}
```

## MIDI messages

### Short messages

A channel number is the port times 16 plus the low four bits of the status byte. A note on with velocity 0 means note off ([MIDI specification notes](https://www.cs.cmu.edu/~music/cmp/archives/cmsip/readings/davids-midi-spec.htm)). The drum channel ignores pitch bend.

```rust function Synth::short_msg(port, status, data1, data2)
pub fn short_msg(&mut self, port: usize, status: u8, data1: u8, data2: u8) {
  let channel = (port & 1) * 16 + (status & 15) as usize;
  match status & 0xf0 {
    0x80 => self.note_off(channel, data1),
    0x90 => {
      if data2 == 0 {
        self.note_off(channel, data1)
      } else {
        self.note_on(channel, data1, data2)
      }
    }
    0xb0 => self.control(channel, data1, data2),
    0xc0 => self.chans[channel].program = data1 & 0x7f,
    0xe0 => {
      if channel % 16 != 9 {
        self.chans[channel].bend = data1 as i32 | ((data2 as i32) << 7);
      }
    }
    _ => {}
  }
}
```

### Controllers

The cases are controller numbers of the MIDI standard ([control change list](https://www.personal.kent.edu/~sbirch/Music_Production/MP-II/MIDI/midi_control_change_messages.htm)). The code ignores all other controllers.

```rust function Synth::control(channel, controller, value)
fn control(&mut self, channel: usize, controller: u8, value: u8) {
  let chan = &mut self.chans[channel];
  match controller {
    @{set the vibrato depth}
    @{set volume and pan and expression}
    @{mark the sustain pedal}
    @{select the pitch bend range}
    @{silence or reset the channel}
    _ => {}
  }
}
```

Controller 1 is modulation. The value 0 turns vibrato off and forgets when it started. Any other value sets a depth of 0.0558 cents per step. So the full value gives about 7 cents.

```rust set the vibrato depth
1 => {
  chan.modulation = value as i32;
  for voice in self
    .voices
    .iter_mut()
    .filter(|voice| voice.live && voice.channel == channel)
  {
    if value == 0 {
      voice.vib_start = -1;
      voice.vib_depth = 0.0;
    } else {
      if voice.vib_start < 0 {
        voice.vib_start = voice.age as i64;
      }
      voice.vib_depth = value as f32 * VIB_PER_STEP;
    }
  }
}
```

Volume (7) changes only the channel. Notes that already sound keep their volume. Pan (10) and expression (11) go to the sounding voices too, but they wait until [the wave starts again](#functionsynth::advance(slot,draw)).

```rust set volume and pan and expression
7 => chan.volume = value as i32,
10 => {
  chan.pan = value as i32;
  for voice in self
    .voices
    .iter_mut()
    .filter(|voice| voice.live && voice.channel == channel)
  {
    voice.pend_pan = Some(value as i32);
  }
}
11 => {
  chan.expr = value as i32;
  for voice in self
    .voices
    .iter_mut()
    .filter(|voice| voice.live && voice.channel == channel)
  {
    voice.pend_expr = Some(value as i32);
  }
}
```

Controller 64 does not hold notes here. It marks the voices of the channel, and a marked voice [releases more slowly](#functionsynth::release(slot)).

```rust mark the sustain pedal
64 => {
  chan.hold = value != 0;
  for voice in self
    .voices
    .iter_mut()
    .filter(|voice| voice.live && voice.channel == channel)
  {
    voice.pedal = value != 0;
  }
}
```

A Registered Parameter Number (RPN) selects what Data Entry (6) changes. RPN 0 is the pitch bend range ([MIDI messages](https://midi.org/summary-of-midi-1-0-messages)). The port supports only that one, with a maximum of 24 semitones, and has no RPN fine tune. A non-registered number (98, 99) clears the selection: it sets the RPN to 127/127.

```rust select the pitch bend range
100 => chan.rpn.1 = value,
101 => chan.rpn.0 = value,
98 | 99 => chan.rpn = (127, 127),
6 => {
  if chan.rpn == (0, 0) {
    chan.bend_range = (value as f32).min(24.0);
  }
}
```

Controller 120 stops all voices of the channel at once. Controller 121 resets only expression, bend, pedal and modulation; volume, pan and program stay. Controller 123 releases all notes.

```rust silence or reset the channel
120 => {
  for voice in self
    .voices
    .iter_mut()
    .filter(|voice| voice.channel == channel)
  {
    voice.live = false;
  }
}
121 => {
  chan.expr = 127;
  chan.bend = 8192;
  chan.hold = false;
  chan.modulation = 0;
  for voice in self
    .voices
    .iter_mut()
    .filter(|voice| voice.live && voice.channel == channel)
  {
    voice.pend_expr = Some(127);
  }
}
123 => self.all_notes_off(channel),
```

Drum voices have a fixed life, so "all notes off" skips them.

```rust function Synth::all_notes_off(channel)
pub fn all_notes_off(&mut self, channel: usize) {
  for i in 0..self.voices.len() {
    let voice = &self.voices[i];
    if !voice.live || voice.drum || voice.channel != channel || !voice.gate {
      continue;
    }
    self.voices[i].gate = false;
    self.release(i);
  }
}
```

The bend range is in semitones. The factor 0.0001220703125 is 1/8192, so a full bend gives the full range. The result is cut to whole cents.

```rust function Synth::bend_cents(channel)
fn bend_cents(&self, channel: usize) -> f32 {
  let chan = &self.chans[channel];
  ((chan.bend - 8192) as f64 * (chan.bend_range as f64 * 100.0) * 0.0001220703125)
    .trunc() as f32
}
```

### SCC mode

SysEx messages switch the engine into "SCC mode 1" and load user waves. These are the only SysEx messages that the port knows. The format is `F0 7D 77 57 33`, then the function, the data, a checksum and `F7`. The checksum makes the 7-bit sum of function, data and checksum equal zero. The method accepts the message with or without `F0` and `F7`.

This message turns SCC mode on:

```txt
F0 7D 77 57 33 00 01 7F F7   -> scc_mode = true
```

The length test comes first, so the slices that follow cannot fail. Both mode changes reset the engine. Entering SCC mode also erases all user waves. A MIDI data byte has only 7 bits, so an 8-bit wave sample arrives as two nibbles, high first. The 4-bit form sends one nibble for each sample, and the low four bits are zero.

```rust function Synth::sysex(data)
pub fn sysex(&mut self, data: &[u8]) {
  let payload: Vec<u8> = data
    .iter()
    .copied()
    .filter(|&b| b != 0xf0 && b != 0xf7)
    .collect();
  if payload.len() < 7 || payload[..4] != [0x7d, 0x77, 0x57, 0x33] {
    return;
  }
  if payload[4..].iter().fold(0u32, |a, &b| a + b as u32) & 0x7f != 0 {
    return;
  } // checksum
  let (command, body) = (payload[4], &payload[5..payload.len() - 1]);
  match (command, body) {
    (0, [0]) => {
      self.scc_mode = false;
      self.reset();
    }
    (0, [1]) => {
      self.scc_mode = true;
      self.reset();
      self.user_waves = vec![None; 128];
    }
    (0x01, bytes) if bytes.len() == 65 && bytes[0] < 128 => {
      let mut wave = [0i32; 32];
      for k in 0..32 {
        let sample = ((bytes[1 + 2 * k] & 15) << 4 | (bytes[2 + 2 * k] & 15)) as i8;
        wave[k] = sample as i32 * SCC_WAVE_GAIN;
      }
      self.user_waves[bytes[0] as usize] = Some(wave);
    }
    (0x11, bytes) if bytes.len() == 33 && bytes[0] < 128 => {
      let mut wave = [0i32; 32];
      for k in 0..32 {
        let sample = ((bytes[1 + k] & 15) << 4) as i8;
        wave[k] = sample as i32 * SCC_WAVE_GAIN;
      }
      self.user_waves[bytes[0] as usize] = Some(wave);
    }
    _ => {}
  }
}
```

## Starting and stopping notes

### The start delay

The engine delays the start of each new voice by a few samples. A rolling counter gives 0, 8, 16 and so on, and drops by 60 when it goes above 60. [SCC mode has no delay](#functionsynth::noteon(channel,key,vel)).

```txt
[0, 8, 16, 24, 32, 40, 48, 56, 4, 12, 20, 28, 36, 44, 52, 60, 8, 16]
```

```rust function Synth::next_delay()
fn next_delay(&mut self) -> u32 {
  let delay = self.delay_counter;
  self.delay_counter += 8;
  if self.delay_counter > 60 {
    self.delay_counter -= 60;
  }
  delay
}
```

### Finding a voice

```rust function Synth::alloc()
fn alloc(&mut self) -> usize {
  @{take the next free voice after the pointer}
  @{steal the voice with the lowest rank}
}
```

The engine keeps a rotating pointer and takes the next free voice after it.

```rust take the next free voice after the pointer
for k in 1..=VOICES {
  let i = (self.next_voice + k) % VOICES;
  if !self.voices[i].live {
    self.next_voice = i;
    return i;
  }
}
```

When all 64 voices are busy, the code gives each voice a rank, and the voice with the lowest rank goes. A released voice ranks by its envelope `level` shifted right by 8, so the quietest one goes first. A held voice ranks by `1 << 40` plus its `seq`, so if all keys are still down, the oldest voice goes. The large number puts every held voice behind every released one.

```rust steal the voice with the lowest rank
let mut best = 0;
let mut score = i64::MAX;
for (i, voice) in self.voices.iter().enumerate() {
  let rank = if !voice.gate {
    voice.level as i64 >> 8
  } else {
    (1 << 40) + voice.seq as i64
  };
  if rank < score {
    score = rank;
    best = i;
  }
}
self.next_voice = best;
best
```

### Note on

The note volume is channel volume times velocity, divided by 127.

```rust function Synth::note_on(channel, key, vel)
pub fn note_on(&mut self, channel: usize, key: u8, vel: u8) {
  let drum = channel % 16 == 9 && !self.scc_mode;
  self.seq += 1;
  let chan = self.chans[channel].clone();
  @{start drum voices on channel 10}
  let slot = self.alloc();
  let mut voice = Voice::idle();
  @{set up the voice in `voice`}
  let loudness = ((chan.volume as f32 * VEL_SCALE * vel as f32) as i32).clamp(0, 127);
  if self.scc_mode {
    @{use the user wave of SCC mode in `voice`}
  } else {
    @{load the wave with its volume and detune into `voice`}
    @{turn the envelope `env` into steps in `voice`}
    @{skip an instant attack in `voice`}
  }
  if voice.live {
    let cents = self.bend_cents(channel) + voice.detune;
    voice.freq = cents_freq(key as i32, cents, voice.octave);
    voice.period = self.rate as f32 / voice.freq;
  }
  self.voices[slot] = voice;
}
```

Channel 10 plays drums, except in SCC mode. A drum hit can make two voices. Each one gets its own delay and its own slot.

```rust start drum voices on channel 10
if drum {
  for mut voice in self.drum_voices(channel, key as i32, vel as i32) {
    voice.seq = self.seq;
    voice.delay = self.next_delay();
    let slot = self.alloc();
    self.voices[slot] = voice;
  }
  return;
}
```

The voice takes its channel, key and modulation from the note. Expression and pan start as pending values, so the first wave cycle applies them.

```rust set up the voice in `voice`
voice.live = true;
voice.channel = channel;
voice.key = key as i32;
voice.gate = true;
voice.seq = self.seq;
voice.pedal = chan.hold;
voice.delay = if self.scc_mode { 0 } else { self.next_delay() };
voice.pend_expr = Some(chan.expr);
voice.pend_pan = Some(chan.pan);
voice.vib_depth = chan.modulation as f32 * VIB_PER_STEP;
voice.vib_start = if chan.modulation > 0 { 0 } else { -1 };
```

In SCC mode the volume is linear, with no envelope and no detune. A program without a user wave gives a voice that is not live, so it makes no sound.

```rust use the user wave of SCC mode in `voice`
voice.vol = loudness << 16; // linear in SCC mode
match self.user_waves[chan.program as usize] {
  Some(wave) => voice.wave = wave,
  None => voice.live = false,
}
voice.has_env = false;
voice.detune = 0.0;
```

The instrument set gives the wave for the program. The engine multiplies each sample by the gain of the wave once, here, so the mixer does not need to.

```rust load the wave with its volume and detune into `voice`
let widx = SETS[self.set][chan.program as usize] as usize;
let wave = &WAVES[widx];
for k in 0..32 {
  voice.wave[k] = wave.data[k] as i32 * wave.gain;
}
voice.octave = wave.octave;
voice.vol = if self.linear_volume {
  loudness << 16
} else {
  self.curve[loudness as usize]
};
voice.detune = self.detune_cents(channel);
```

The envelope table holds times in samples at 44100 Hz. The voice does not keep the times. It keeps a step: how far the level moves in one sample. A step is the distance to travel, divided by the time to travel it. A time of 0 gives a step of 0, so a stage with no time never moves.

The sustain value in the table has 16 bits, and a shift of 13 puts it on the level scale, which is `ENV_MAX` at the top. The decay needs this value as a distance, so the code keeps it in `sustain`.

The distance is different in each stage. The attack goes from 0 up to `ENV_MAX`. The first decay goes from `ENV_MAX` down to the sustain level. The second decay goes from the sustain level down to 0.

The release has no step here. Its distance is the level at the moment of the note off, which the engine does not know yet. So the voice keeps only the time, and [move a voice into its release](#functionsynth::release(slot)) works out the step later.

```rust turn the envelope `env` into steps in `voice`
let env = ENVS[chan.program as usize];
voice.has_env = true;
@{define `step` for a stage}
let sustain = (env[2] as i64) << 13;
voice.sustain = sustain as i32;
voice.step_a = step(ENV_MAX as i64, env[0]);
voice.step_d = if env[1] == 0 {
  0
} else {
  step(ENV_MAX as i64 - sustain, env[1])
};
voice.step_d2 = step(sustain, env[3]);
voice.rel_samples = env[4];
```

The times count samples at 44100 Hz, but the engine can run at another rate. At 48000 Hz there are 1.0884 times as many samples in a second, so each step must be 1.0884 times smaller for the stage to last the same time. So `step` divides its result by the ratio of the rate to 44100. For example, program 16 has an attack of 882 samples. `ENV_MAX / 882` is 608687. Divided by the ratio, it is 559231, which is the `step_a` in the table at the end of this section.

`step` cuts its result twice: once in the integer division of distance by time, and once when it converts the result back to `i32` after the ratio. The cuts can change a step by a small amount, and the table shows the results after them.

```rust define `step` for a stage
let ratio = self.rate as f64 / 44100.0;
let step = |num: i64, den: u32| -> i32 {
  if den == 0 {
    0
  } else {
    ((num / den as i64) as f64 / ratio) as i32
  }
};
```

These are the steps for a few programs at a rate of 48000 Hz.

```txt
program  step_a    step_d  sustain  step_d2  release (samples @44.1k)
    0       0   51333  332980224   2311  2205
   16    559231     0  536862720    0  1764
   80       0     0  536862720    0  65
   96       0  1436  529588224    0  1985
```

An attack time of 0 means that the note starts at the peak. If there is no first decay either, it starts at the sustain level.

```rust skip an instant attack in `voice`
if env[0] == 0 {
  voice.env_state = EnvState::Decay;
  voice.level = ENV_MAX;
  if voice.step_d == 0 {
    voice.env_state = EnvState::Decay2;
    voice.level = voice.sustain;
  }
}
```

### The envelope

A melody note has four moving states: attack, decay, second decay and release. The second decay goes from the sustain level down to zero. If its time is 0, the note holds. In the table, 85 of the 128 programs have no second decay (see [list the envelope of each program](#listtheenvelopeofeachprogram)).

.. raw:: html

   <figure><img src="img/envelope.svg" alt="Envelope level over two seconds for three programs with note off at 1.5 seconds. Program 0 starts at the peak, drops fast to 0.62, then falls slowly and releases. Program 16 rises fast to the peak, holds until note off and releases. Program 46 falls in two slopes to zero before 0.5 seconds."><figcaption>Figure 2. Envelope levels that the engine produced for programs 0, 16 and 46 at 44100 Hz.</figcaption></figure>

### Drum voices

Channel 10 has no envelope table. Each drum is a short noise voice or square voice with a fixed life, a linear fade and sometimes a pitch glide.

Program 50 on the drum channel is a kick and snare kit: keys below 60 play the kick, and all other keys play the snare.

Each row gives: noise or not, the pitch key, the life in samples at 44100 Hz, the glide in cents per sample, the fade per sample, and a volume factor `scale`. The last row is for all other keys.

The volume is channel volume / 127, times `scale`, times 1.2, times velocity. The snare has a second voice: a square tone at key 63 for 1200 samples, with a glide of -0.6 and no fade.

```rust function Synth::drum_voices(channel, key, vel)
fn drum_voices(&mut self, channel: usize, key: i32, vel: i32) -> Vec<Voice> {
  let chan = self.chans[channel].clone();
  let kit_key = if chan.program == 50 {
    if key < 60 { 35 } else { 38 }
  } else {
    key
  };
  let (noise, note, life, glide, fade, scale): (bool, i32, f64, f64, f64, f64) =
    match kit_key {
      35 | 36 => (false, 38, 540.0, 0.0, -0.004, 1.1), // !! KICK
      41 | 43 => (false, 50, 1200.0, -0.6, -0.005, 0.75),
      45 | 47 => (false, 58, 1200.0, -0.6, -0.005, 0.7),
      48 | 50 => (false, 66, 1200.0, -0.6, -0.005, 0.7),
      42 | 44 | 54 => (true, 150, 700.0, 0.0, -0.005, 0.4),
      46 => (true, 167, 2500.0, 0.0, -0.01, 0.4),
      49 => (true, 167, 25000.0, 0.0, -0.0035, 0.6),
      51 => (true, 120, 1200.0, 0.0, -0.005, 0.45),
      38 | 40 => (true, 140, 1600.0, 0.8, -0.005, 0.43), // !! SNARE
      _ => (true, 150, 500.0, 0.0, -0.005, 0.3),
    };
  let vol = (chan.volume as f32 * VEL_SCALE * (scale * 1.2) as f32 * vel as f32) as i32;
  let mut out = vec![self.drum_voice(channel, noise, note, life, glide, fade, vol)];
  if kit_key == 38 || kit_key == 40 {
    let vol2 = (chan.volume as f32 * VEL_SCALE * vel as f32 * 0.6) as i32;
    out.push(self.drum_voice(channel, false, 63, 1200.0, -0.6, 0.0, vol2));
  }
  out
}
```

`drum_voice` builds one voice from a row of the table. A drum wave is a square of +32000 and -32000. All drums use the centre pan. Life, glide and fade scale with the sample rate. The expression comes from the channel.

```rust function Synth::drum_voice(channel, noise, note, life, glide, fade, vol)
fn drum_voice(
  &self,
  channel: usize,
  noise: bool,
  note: i32,
  life: f64,
  glide: f64,
  fade: f64,
  vol: i32,
) -> Voice {
  let ratio = self.rate as f64 / 44100.0;
  let mut voice = Voice::idle();
  voice.live = true;
  voice.drum = true;
  voice.gate = true;
  voice.channel = channel;
  voice.key = note;
  voice.kind = if noise { Kind::Noise } else { Kind::Wave };
  if !noise {
    for k in 0..32 {
      voice.wave[k] = if k < 16 { 32000 } else { -32000 };
    }
  }
  voice.life = (ratio * life) as u32;
  voice.glide = (glide / ratio) as f32;
  voice.vol = if self.linear_volume {
    vol.clamp(0, 127) << 16
  } else {
    self.curve[vol.clamp(0, 127) as usize]
  };
  voice.fade = ((fade / ratio) * 65536.0) as i32;
  voice.pend_expr = Some(self.chans[channel].expr);
  voice.pend_pan = Some(0x40);
  voice.freq = key_freq(note, 0);
  voice.period = self.rate as f32 / voice.freq;
  voice
}
```

The voices that this makes at 44100 Hz, for velocity 100:

```txt
key  noise  note  life  glide  fade/sample  volume>>16  freq Hz
 36  false  38   540    0     -262      72  73.4
 38   true   140  1600  0.8     -327      18  26580.0
 38  false  63  1200   -0.6      0      22  311.1
 42   true   150   700    0     -327      16  47360.1
 46   true   167  2500    0     -655      16  126436.3
 49   true   167  25000    0     -229      27  126436.3
```

### Note off

A note off releases every held voice with that channel and key.

```rust function Synth::note_off(channel, key)
pub fn note_off(&mut self, channel: usize, key: u8) {
  for i in 0..self.voices.len() {
    let voice = &mut self.voices[i];
    if voice.live
      && !voice.drum
      && voice.channel == channel
      && voice.key == key as i32
      && voice.gate
    {
      voice.gate = false;
      self.release(i);
    }
  }
}
```

A voice without an envelope, or one that already releases, ends at once. The release step is the current level divided by the release time, so every release takes the same time from any level. With the pedal mark, the step is 0.00004 of the current level per sample.

```rust function Synth::release(slot)
fn release(&mut self, slot: usize) {
  let ratio = self.rate as f64 / 44100.0;
  let voice = &mut self.voices[slot];
  if !voice.has_env {
    voice.live = false;
    return;
  }
  if voice.env_state == EnvState::Release {
    voice.live = false;
    return;
  }
  voice.env_state = EnvState::Release;
  if voice.rel_samples == 0 {
    voice.env_state = EnvState::Done;
  } else if voice.pedal {
    voice.step_r = ((voice.level as f64 * 0.00004) / ratio) as i32;
  } else {
    voice.step_r =
      ((voice.level as i64 / voice.rel_samples as i64) as f64 / ratio) as i32;
  }
}
```

## Pitch

### The key table

A frequency is a base frequency times a power of two for the octave, times a factor for the semitone. The code clamps the key and the octave, so any number gives a valid frequency. Drum keys above 127 are valid and give very high noise rates.

```rust function key_freq(note, oct)
fn key_freq(note: i32, oct: i32) -> f32 {
  let key = note.max(0);
  let exponent = ((key + 36) / 12 + oct).clamp(0, 29);
  OCT_FIRST * 2f32.powi(exponent) * BASE_HZ * SEMI[(key % 12) as usize]
}
```

### Cents

For a pitch offset in cents (1/100 semitone), the code moves by whole semitones and then interpolates in hertz between two neighbour semitones. This is not the exact exponential curve.

```txt
key_freq(60, 0) = 261.63 Hz
key_freq(69, 0) = 440.01 Hz
key_freq(72, 0) = 523.26 Hz
key_freq(140, 0) = 26579.95 Hz
cents_freq(60,   0, 0) = 261.630 Hz
cents_freq(60,  50, 0) = 269.409 Hz
cents_freq(60,   -50, 0) = 254.288 Hz
cents_freq(60,   150, 0) = 285.429 Hz
```

```rust function cents_freq(note, cents, oct)
fn cents_freq(note: i32, cents: f32, oct: i32) -> f32 {
  if cents == 0.0 {
    return key_freq(note, oct);
  }
  let semis = (cents / 100.0).trunc() as i32;
  let frac = cents - semis as f32 * 100.0;
  let near = key_freq(note + semis, oct);
  let far = key_freq(note + semis + if frac >= 0.0 { 1 } else { -1 }, oct);
  near + (far - near) * frac.abs() * 0.01
}
```

### Auto detune

Auto detune gives each channel a small fixed offset. All offsets are zero or negative:

```txt
channel   0   1   2   3   4   5   6   7   8   9  10  11  12  13  14  15
Max8     -8  -5  -2  -7  -4  -1  -6  -3   0  -8  -5  -2  -7  -4  -1  -6
Max14   -14 -11  -8  -5 -13 -10  -7  -4 -12  -9  -6  -3 -11  -8  -5  -2
```

```rust function Synth::detune_cents(channel)
fn detune_cents(&self, channel: usize) -> f32 {
  let channel = channel as i32;
  match self.detune {
    Detune::None => 0.0,
    Detune::Max8 => (3 * (channel % 3) + (channel / 3) % 3 - 8) as f32,
    Detune::Max14 => ((channel / 4) % 4 + 3 * (channel % 4) - 14) as f32,
  }
}
```

## Making samples

### The mixer

For every output sample, the mixer visits the voices and adds their values. It walks the voice list from the last voice to the first. Most of the arithmetic is integer arithmetic with shifts.

.. raw:: html

   <figure><img src="img/mixer.svg" alt="Signal chain for each voice: wave, box filter, volume, expression, envelope, pan; then the sum over all voices, master and mono, gain 0.85, and clipping."><figcaption>Figure 3. The path of one sample through the mixer.</figcaption></figure>

```rust function Synth::tick()
fn tick(&mut self) -> (i32, i32) {
  let (mut left, mut right) = (0i32, 0i32);
  for slot in (0..self.voices.len()).rev() {
    @{skip a voice that is off or still in its start delay}
    @{advance the envelope and the drum effects}
    @{add the sample of the voice to `left` and `right`}
  }
  @{apply the master volume and the mono mix}
  @{apply the gain and clip the sum}
}
```

A voice in its start delay only counts down.

```rust skip a voice that is off or still in its start delay
if !self.voices[slot].live {
  continue;
}
if self.voices[slot].delay > 0 {
  self.voices[slot].delay -= 1;
  continue;
}
```

The envelope comes first, then the drum volume ramp, the glide and the life countdown. The braces end the mutable borrow of the voice before the code calls another method.

```rust advance the envelope and the drum effects
{
  let voice = &mut self.voices[slot];
  voice.age += 1;
  @{step the envelope of `voice`}
  if voice.drum {
    @{ramp the volume of the drum voice}
    voice.gl_acc += voice.glide;
    @{count down the life of the drum voice}
  }
}
```

A finished envelope frees the voice.

```rust step the envelope of `voice`
if voice.has_env {
  match voice.env_state {
    EnvState::Attack => {
      voice.level = voice.level.saturating_add(voice.step_a);
      if voice.level > ENV_MAX {
        voice.level = ENV_MAX;
        voice.env_state = EnvState::Decay;
      }
    }
    EnvState::Decay => {
      voice.level -= voice.step_d;
      if !(voice.level >= voice.sustain && voice.step_d != 0) {
        voice.level = voice.sustain;
        voice.env_state = EnvState::Decay2;
      }
    }
    EnvState::Decay2 => {
      voice.level -= voice.step_d2;
      if voice.level < 0 {
        voice.level = 0;
        voice.env_state = EnvState::Done;
      }
    }
    EnvState::Release => {
      voice.level -= voice.step_r;
      if voice.level <= 0 {
        voice.level = 0;
        voice.env_state = EnvState::Done;
      }
    }
    EnvState::Done => { /* needs to cut the loop below */ }
  }
  if voice.env_state == EnvState::Done {
    voice.live = false;
    continue;
  }
}
```

The fade is added to the volume at each sample. A volume below 0 is set to 0, and a voice that has a fade is then cut.

```rust ramp the volume of the drum voice
voice.vol += voice.fade;
if voice.vol < 0 {
  voice.vol = 0;
  if voice.fade != 0 {
    voice.live = false;
    continue;
  }
}
```

The life is the number of samples until the voice is cut, and 0 means unlimited. Each sample takes one off, and the voice is cut when none are left.

```rust count down the life of the drum voice
if voice.life > 0 {
  voice.life -= 1;
  if voice.life < 1 {
    voice.live = false;
    continue;
  }
}
```

The sample gets the volume, the expression, the envelope and the pan.

```rust add the sample of the voice to `left` and `right`
let acc = self.gen_sample(slot);
let voice = &self.voices[slot];
let mut amp = acc as i64;
amp = (amp * (voice.vol >> 16) as i64) >> 7;
amp = (amp * voice.expr as i64) >> 7;
if voice.has_env {
  amp = (((voice.level >> 13) as i64) * amp) >> 16;
}
let (lshare, rshare) = (
  (voice.pan_l as i64 * amp) >> 7,
  (voice.pan_r as i64 * amp) >> 7,
);
left += lshare as i32;
right += rshare as i32;
```

The sum gets the master volume (127, shifted by 8) and the optional mono mix.

```rust apply the master volume and the mono mix
left = (left * self.master) >> 8;
right = (right * self.master) >> 8;
if self.mono {
  let mid = (left + right) >> 1;
  left = mid;
  right = mid;
}
```

Then it gets a gain of 0.85. The result is clipped to ±32767.

```rust apply the gain and clip the sum
let out = [(left as f64 * 0.85).trunc(), (right as f64 * 0.85).trunc()];
(
  out[0].clamp(-32767.0, 32767.0) as i32,
  out[1].clamp(-32767.0, 32767.0) as i32,
)
```

### Rendering blocks

The `f32` output is in the range -1 to 1, and `out` must have an even length.

```rust function Synth::render(out)
pub fn render(&mut self, out: &mut [f32]) {
  for frame in out.chunks_exact_mut(2) {
    let (left, right) = self.tick();
    frame[0] = left as f32 / 32768.0;
    frame[1] = right as f32 / 32768.0;
  }
}
```

### The oscillator

A wave has 32 samples. The oscillator holds each sample for 1/32 of the wave period. For high notes, one output sample covers more than one wave step. The code then [takes the average](#functionsynth::gensample(slot)) over the time of the output sample, which is a box filter.

.. raw:: html

   <figure><img src="img/boxfilter.svg" alt="Twelve output samples over a stepped wave whose steps are 0.717 samples long. Each output value is the average of the steps inside its sample window."><figcaption>Figure 4. Area averaging: wave 7 at key 96 and 48000 Hz, computed by the engine.</figcaption></figure>

A step to the next wave sample also applies the changes that wait for the start of a wave cycle. The index wraps at 32 because a wave has 32 samples. A new voice starts at -1 so that its first step is index 0, the start of a cycle.

```rust function Synth::advance(slot, draw)
fn advance(&mut self, slot: usize, draw: bool) {
  let rate = self.rate as f32;
  let noise_val = if self.voices[slot].kind == Kind::Noise && draw {
    Some(self.rand())
  } else {
    None
  };
  let bend = self.bend_cents(self.voices[slot].channel);
  let voice = &mut self.voices[slot];
  voice.idx = (voice.idx + 1) % 32;
  if voice.idx == 0 {
    @{take the pending expression and pan}
    @{compute the pitch again}
  }
  @{set the value and the length of the step}
}
```

Once per cycle, at index 0, the voice takes its new expression and pan.

```rust take the pending expression and pan
if let Some(expr) = voice.pend_expr.take() {
  voice.expr = expr;
}
if let Some(pan) = voice.pend_pan.take() {
  voice.pan_r = pan;
  voice.pan_l = 127 - pan;
}
```

It also computes its pitch again from bend, detune, vibrato and glide. Wave voices and noise voices do this alike. The vibrato is a sine with a divisor of `rate * 0.025`, about 6.4 Hz.

```rust compute the pitch again
let vib = if voice.vib_start >= 0 && (voice.age as i64) > voice.vib_start {
  ((voice.age as i64 - voice.vib_start) as f32 / (rate * 0.025)).sin()
    * voice.vib_depth
} else {
  0.0
};
voice.freq = cents_freq(
  voice.key,
  bend + voice.detune + vib + voice.gl_acc,
  voice.octave,
);
voice.period = rate / voice.freq;
```

A noise voice gets a new random value only when the caller asks for one, on the first step inside an output sample. Its period moves forward in both cases. The minimum of 0.001 stops an endless loop if a period is zero.

```rust set the value and the length of the step
if voice.kind == Kind::Noise {
  if let Some(noise) = noise_val {
    voice.cur = noise as f32;
  }
  voice.remain = voice.period.max(1e-3);
  return;
}
voice.cur = voice.wave[voice.idx as usize] as f32;
voice.remain = (voice.period * 0.03125).max(1e-3);
```

`remain` is how many output samples the current value `cur` still lasts. [`advance`](#functionsynth::advance(slot,draw)) sets it to the length of one step: 1/32 of the period for a wave, a whole period for a noise voice. Each output sample uses up 1.0 of it.

```rust function Synth::gen_sample(slot)
fn gen_sample(&mut self, slot: usize) -> f32 {
  if self.voices[slot].remain > 1.0 {
    @{keep the current value for this output sample}
  }
  if self.voices[slot].kind == Kind::Noise {
    @{take the last of the new random values}
  }
  @{average the wave steps over the output sample}
}
```

The fast case comes first: the current value lasts past this output sample.

```rust keep the current value for this output sample
let voice = &mut self.voices[slot];
voice.remain -= 1.0;
return voice.cur;
```

Noise is not averaged. Each output sample uses one new random value, and the last one wins.

```rust take the last of the new random values
let mut left = 1.0 - self.voices[slot].remain;
let mut first = true;
while left > 0.0 {
  self.advance(slot, first);
  first = false;
  left -= self.voices[slot].remain;
}
let voice = &mut self.voices[slot];
voice.remain = -left;
return voice.cur;
```

For a wave, the loop adds each value times the part of the window that it covers, until the window is full.

```rust average the wave steps over the output sample
let mut left = 1.0f32;
let mut acc = 0.0f32;
loop {
  let voice = &mut self.voices[slot];
  if voice.remain >= left {
    acc += voice.cur * left;
    voice.remain -= left;
    break;
  }
  acc += voice.cur * voice.remain;
  left -= voice.remain;
  self.advance(slot, true);
}
acc
```

### Noise

The noise generator is the Mersenne Twister MT19937, with the 1998 seeding.

```rust declare the Mersenne Twister state
struct Twister {
  state: [u32; 624],
  index: usize,
}
```

```rust implement the Mersenne Twister
impl Twister {
  @{function Twister::new()}
  @{function Twister::next()}
}
```

Each word takes the top half of two steps.

```rust function Twister::new()
fn new() -> Self {
  let mut state = [0u32; 624];
  let mut seed: u32 = 0x1105;
  for word in state.iter_mut() {
    *word = seed & 0xffff0000;
    seed = seed.wrapping_mul(69069).wrapping_add(1);
    *word |= (seed & 0xffff0000) >> 16;
    seed = seed.wrapping_mul(69069).wrapping_add(1);
  }
  Twister { state, index: 624 }
}
```

When all 624 words are used, the generator makes 624 new ones. Each result is then "tempered" with four shift and mask steps.

```rust function Twister::next()
fn next(&mut self) -> u32 {
  if self.index >= 624 {
    let mag = |y: u32| if y & 1 == 1 { 0x9908b0df } else { 0 };
    for k in 0..624 {
      let y = (self.state[k] & 0x80000000) | (self.state[(k + 1) % 624] & 0x7fffffff);
      self.state[k] = self.state[(k + 397) % 624] ^ (y >> 1) ^ mag(y);
    }
    self.index = 0;
  }
  let mut y = self.state[self.index];
  self.index += 1;
  y ^= y >> 11;
  y ^= (y << 7) & 0x9d2c5680;
  y ^= (y << 15) & 0xefc60000;
  y ^= y >> 18;
  y
}
```

The noise value is the signed 32-bit number modulo 65535, minus 32768. The result is not centred: it goes from -98302 to 32766.

```txt
20,000,000 calls of rand(): min = -98302, max = 32766
```

```rust function Synth::rand()
fn rand(&mut self) -> i32 {
  (self.rng.next() as i32) % 65535 - 32768
}
```

### The volume curve

By default a note volume goes through a logarithmic table. The synthesizer builds it in 16.16 fixed point when it starts. The top of the table is just below 127.

```txt
velocity  curve>>16  raw
     0      0  0
     1      0  25706
    16      6  435001
    32     14  929608
    64     33  2184309
    96     62  4122168
   100     68  4457785
   127    126  8322945
```

```rust function volume_curve()
fn volume_curve() -> [i32; 128] {
  let (peak, slope) = (8322945.0f64, 0.07086614173228346f64);
  let mut table = [0i32; 128];
  for i in 0..128 {
    table[127 - i] = (peak - peak * (1.0 + i as f64 * slope).log10()) as i32;
  }
  table
}
```

## Writing a WAV file

A PCM WAV file here has a 44-byte header and then the samples. The header holds the RIFF size, a `fmt ` chunk of 16 bytes with format code 1 (PCM), and the size of the `data` chunk. All numbers are little-endian ([WAVE format description](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/WAVE.html)). The byte rate is the rate times 4, because one stereo frame has 4 bytes.

The header of a file with 862800 frames at 48000 Hz:

```txt
00000000: 5249 4646 64a9 3400 5741 5645 666d 7420  RIFFd.4.WAVEfmt
00000010: 1000 0000 0100 0200 80bb 0000 00ee 0200  ................
00000020: 0400 1000 6461 7461 40a9 3400      ....data@.4.
```

```rust function wav_bytes(pcm, rate)
pub fn wav_bytes(pcm: &[i16], rate: u32) -> Vec<u8> {
  let size = (pcm.len() * 2) as u32;
  let mut bytes = Vec::with_capacity(44 + size as usize);
  bytes.extend_from_slice(b"RIFF");
  bytes.extend_from_slice(&(36 + size).to_le_bytes());
  bytes.extend_from_slice(b"WAVEfmt ");
  bytes.extend_from_slice(&16u32.to_le_bytes());
  bytes.extend_from_slice(&1u16.to_le_bytes());
  bytes.extend_from_slice(&2u16.to_le_bytes());
  bytes.extend_from_slice(&rate.to_le_bytes());
  bytes.extend_from_slice(&(rate * 4).to_le_bytes());
  bytes.extend_from_slice(&4u16.to_le_bytes());
  bytes.extend_from_slice(&16u16.to_le_bytes());
  bytes.extend_from_slice(b"data");
  bytes.extend_from_slice(&size.to_le_bytes());
  for sample in pcm {
    bytes.extend_from_slice(&sample.to_le_bytes());
  }
  bytes
}
```

## The tables

`data.rs` holds only constant tables and the type of a wave.

### Waves

A wave has a gain, an octave shift and 32 signed bytes.

```rust declare a built-in wave
pub struct Wave {
  pub gain: i32,
  pub octave: i32,
  pub data: [i8; 32],
}
```

.. raw:: html

   <figure><img src="img/waves.svg" alt="The 37 built-in waves, each drawn as 32 steps, with its number, gain and octave shift."><figcaption>Figure 5. All built-in waves, drawn from data.rs.</figcaption></figure>

```rust list the 37 built-in waves
pub const WAVES: [Wave; 37] = [
  Wave {
    gain: 98,
    octave: 0,
    data: [
      127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127,
      127, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128,
      -128, -128, -128, -128,
    ],
  },
  Wave {
    gain: 103,
    octave: 0,
    data: [
      127, 127, 127, 127, 127, 127, 127, 127, -128, -128, -128, -128, -128, -128,
      -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128,
      -128, -128, -128, -128, -128,
    ],
  },
  Wave {
    gain: 109,
    octave: 0,
    data: [
      127, 127, 127, 127, -128, -128, -128, -128, -128, -128, -128, -128, -128,
      -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, -128,
      -128, -128, -128, -128, -128, -128,
    ],
  },
  Wave {
    gain: 255,
    octave: 0,
    data: [
      0, -16, -32, -48, -64, -80, -96, -112, -128, -112, -96, -80, -64, -48, -32,
      -16, 0, 16, 32, 48, 64, 80, 96, 112, 127, 112, 96, 80, 64, 48, 32, 16,
    ],
  },
  Wave {
    gain: 255,
    octave: 0,
    data: [
      0, 32, 64, 96, 127, 96, 64, 32, 0, -32, -64, -96, -128, -96, -64, -32, 0, 32,
      64, 96, 127, 96, 64, 32, 0, -32, -64, -96, -128, -96, -64, -32,
    ],
  },
  Wave {
    gain: 230,
    octave: 0,
    data: [
      0, 25, 49, 71, 90, 106, 117, 125, 127, 125, 117, 106, 90, 71, 49, 25, 0, -25,
      -49, -71, -90, -106, -117, -125, -128, -125, -117, -106, -90, -71, -49, -25,
    ],
  },
  Wave {
    gain: 100,
    octave: 0,
    data: [
      0, 0, 0, 0, 0, 112, 112, 0, 0, -128, -128, -128, 0, 0, 0, 0, 112, 112, 112,
      0, -128, -128, 0, 0, 0, 0, 112, 112, 0, 0, -128, -128,
    ],
  },
  Wave {
    gain: 100,
    octave: 0,
    data: [
      0, 0, 0, -128, 0, 112, 112, 112, 0, 0, 0, -128, 0, 0, 0, -128, -128, -128,
      -128, 0, -128, -128, 0, 0, 0, 0, -128, -128, -128, 0, -128, -128,
    ],
  },
  Wave {
    gain: 130,
    octave: 0,
    data: [
      -128, -128, -112, -112, -96, -96, -80, -80, -64, -64, -48, -48, -32, -32,
      -16, -16, 0, 0, 16, 16, 32, 32, 48, 48, 64, 64, 80, 80, 96, 96, 112, 112,
    ],
  },
  Wave {
    gain: 80,
    octave: 0,
    data: [
      96, 96, 96, 96, 96, 96, 96, 96, -128, -128, -128, -128, -128, -128, -128,
      -128, 96, 96, 96, -128, -128, -128, 96, 96, 96, 96, 96, -128, -128, -128,
      -128, -128,
    ],
  },
  Wave {
    gain: 120,
    octave: 0,
    data: [
      0, 48, 80, 96, 112, 96, 80, 48, 0, -48, -80, -96, -112, -96, -80, -48, 0, 64,
      96, 112, 96, 64, 0, -64, -96, -112, -96, -64, 0, 112, 0, -112,
    ],
  },
  Wave {
    gain: 125,
    octave: 0,
    data: [
      0, 112, 80, 32, 80, 112, 48, 0, 80, 127, 96, 16, 48, 64, 0, -80, 16, 96, 0,
      -32, -16, 0, -80, -112, -64, 16, -32, -96, -64, -16, -64, -96,
    ],
  },
  Wave {
    gain: 130,
    octave: 0,
    data: [
      48, 80, 80, 48, 0, 0, 16, 64, 96, 112, 96, 48, -16, -32, -32, 0, 32, 32, 16,
      -64, -96, -112, -96, -64, 0, 0, -48, -80, -80, -48, 0, 0,
    ],
  },
  Wave {
    gain: 140,
    octave: 0,
    data: [
      -96, -112, -112, -112, -96, -96, -80, -80, -64, -64, -48, -48, -32, -32, -16,
      -16, 0, 0, 16, 16, 32, 32, 48, 48, 64, 64, 80, 80, 96, 96, 96, 80,
    ],
  },
  Wave {
    gain: 115,
    octave: 0,
    data: [
      -16, 0, 32, 48, -16, 80, 80, -16, 96, -16, 80, 80, -16, 48, 32, 16, -16, -48,
      -16, -80, -16, -112, -16, -128, -16, -128, -16, -112, -16, -80, -16, -48,
    ],
  },
  Wave {
    gain: 100,
    octave: -1,
    data: [
      112, 112, 96, -128, -112, -112, -128, -128, 64, 64, 48, -128, -112, -112,
      -128, -128, 32, 32, 16, -128, -112, -112, -128, -128, 0, 0, -16, -128, -112,
      -112, -128, -128,
    ],
  },
  Wave {
    gain: 240,
    octave: 0,
    data: [
      16, 32, 48, 64, 80, 80, 96, 96, 96, 80, 80, 64, 48, 32, 16, 16, -48, -80,
      -112, -128, -128, -112, -80, -48, 16, 48, 80, 96, 96, 80, 48, 16,
    ],
  },
  Wave {
    gain: 230,
    octave: 0,
    data: [
      0, 16, 32, 48, 64, 80, 96, 112, 127, 112, 96, 80, 64, 48, 32, 16, 0, -32,
      -64, -96, -128, -96, -64, -32, 0, 32, 64, 96, 127, 96, 64, 32,
    ],
  },
  Wave {
    gain: 100,
    octave: 0,
    data: [
      0, 25, 49, 71, 90, 106, 117, 125, 127, 125, 117, 106, 90, 71, 49, 25, 0, -32,
      -64, -96, -128, -96, -64, -32, 0, 32, 64, 96, 127, 96, 64, 32,
    ],
  },
  Wave {
    gain: 100,
    octave: 0,
    data: [
      0, -16, -32, -48, -64, -80, -96, -112, -128, -128, -128, -128, -128, -128,
      -128, -128, -128, -128, -128, -128, -128, -128, -128, -128, 127, 112, 96, 80,
      64, 48, 32, 16,
    ],
  },
  Wave {
    gain: 100,
    octave: 0,
    data: [
      -128, -80, -64, 16, 26, 42, 44, 26, 0, -32, -48, -32, 34, 83, 112, 117, 112,
      49, -22, -128, -120, -118, -116, -114, 0, 127, 117, 115, 98, 0, -64, -112,
    ],
  },
  Wave {
    gain: 140,
    octave: 0,
    data: [
      0, 25, 49, 71, 90, 106, 117, 125, 127, 125, 117, 106, 90, 71, 49, 25, -128,
      -112, -96, -80, -64, -48, -32, -16, 0, 16, 32, 48, 64, 80, 96, 112,
    ],
  },
  Wave {
    gain: 140,
    octave: 0,
    data: [
      0, 78, 98, 109, 117, 122, 125, 126, 127, 126, 125, 122, 117, 109, 98, 78, 0,
      -79, -99, -110, -118, -123, -126, -127, -128, -127, -126, -123, -118, -110,
      -99, -79,
    ],
  },
  Wave {
    gain: 110,
    octave: 0,
    data: [
      -128, -56, 32, 127, 48, -56, -128, -112, -88, -64, -32, 0, 32, 56, 80, 96,
      112, 120, 124, 127, 124, 120, 112, 96, 80, 56, 32, 0, -32, -64, -88, -112,
    ],
  },
  Wave {
    gain: 160,
    octave: 0,
    data: [
      0, 64, 127, 64, 16, 1, -22, -42, -61, -71, -81, -92, -100, -107, -113, -118,
      -122, -125, -127, -125, -122, -118, -113, -107, -100, -92, -81, -71, -61,
      -42, -22, -1,
    ],
  },
  Wave {
    gain: 150,
    octave: 0,
    data: [
      0, 64, 127, 64, 0, -64, -1, -64, 5, -21, -42, -61, -71, -81, -92, -100, -107,
      -113, -119, -124, -127, -124, -119, -113, -107, -100, -92, -81, -71, -61,
      -42, -22,
    ],
  },
  Wave {
    gain: 160,
    octave: 0,
    data: [
      -128, -60, -64, -64, 6, -28, 48, 26, 112, 58, 64, 64, -4, 22, -64, -112, -60,
      -64, -64, 4, -24, 48, 24, 112, 60, 64, 64, -2, 19, -32, -96, -112,
    ],
  },
  Wave {
    gain: 130,
    octave: 0,
    data: [
      0, 64, 127, 64, 1, -64, -127, -64, 1, 64, 127, 64, 1, -64, 1, 64, 1, -32, 1,
      32, 1, -16, 1, 16, 1, -1, -1, -1, -1, 64, 64, 64,
    ],
  },
  Wave {
    gain: 90,
    octave: 0,
    data: [
      0, 48, -16, 48, 64, 80, 96, 96, 112, 121, 112, 120, 64, 0, 0, 14, 112, -125,
      96, 80, 0, 0, 0, 38, 116, -126, -124, 101, 100, -28, -109, -124,
    ],
  },
  Wave {
    gain: 100,
    octave: 0,
    data: [
      -128, 0, 0, 0, 112, 112, 0, 0, -128, -128, -128, 0, 0, 0, 0, 112, 112, 112,
      -128, 127, -128, -128, -64, 0, 32, 52, 64, 52, 32, 0, -64, -128,
    ],
  },
  Wave {
    gain: 140,
    octave: 0,
    data: [
      0, 64, 127, 64, 1, -64, -127, -64, 1, 64, 127, 64, 1, -64, 1, 64, 1, -32, 1,
      32, 1, -16, 0, 0, 0, 0, 127, 127, 127, 127, 127, 127,
    ],
  },
  Wave {
    gain: 250,
    octave: 0,
    data: [
      112, 120, 112, 100, 80, 64, 32, -38, -112, -124, -112, -86, -64, -32, -16, 4,
      32, 4, -16, -36, -64, -84, -114, -127, -112, -38, 32, 64, 80, 100, 112, 120,
    ],
  },
  Wave {
    gain: 196,
    octave: 0,
    data: [
      127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127,
      127, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    ],
  },
  Wave {
    gain: 120,
    octave: 1,
    data: [
      0, 32, 64, 96, 127, 96, 64, 32, 0, -32, -64, -96, -128, -96, -64, -32, 0, 32,
      64, 96, 127, 96, 64, 32, 0, -32, -64, -96, -128, -96, -64, -32,
    ],
  },
  Wave {
    gain: 110,
    octave: 0,
    data: [
      0, 16, 32, 48, 64, 80, 96, 112, -128, -112, -96, -80, -64, -48, -32, -16, 0,
      16, 32, 48, 64, 80, 96, 112, -128, -112, -96, -80, -64, -48, -32, -16,
    ],
  },
  Wave {
    gain: 115,
    octave: 0,
    data: [
      0, 64, 127, 64, 1, -64, -127, -64, 1, 64, 127, 64, 1, -64, 1, 64, 1, -32, 1,
      32, -128, -128, -128, -128, -128, -128, 127, 127, 127, 127, 127, 127,
    ],
  },
  Wave {
    gain: 145,
    octave: -1,
    data: [
      -128, -86, -56, 0, 36, 64, 92, 112, 127, 106, 74, 38, 0, -48, -88, -116,
      -128, -86, -56, 0, 36, 64, 92, 112, 127, 106, 74, 38, 0, -48, -88, -116,
    ],
  },
];
```

### Instrument sets

There are 8 instrument sets. The first two use many waves. Each of the other six uses one or two waves for every program.

The table maps a set and a program to a wave number.

```rust map each program to a wave
pub const SETS: [[u8; 128]; 8] = [
  [
    5, 3, 3, 1, 10, 10, 6, 7, 2, 3, 3, 3, 3, 1, 2, 2, 12, 12, 12, 11, 0, 2, 29, 2,
    22, 21, 22, 2, 3, 30, 30, 33, 16, 31, 17, 17, 31, 31, 18, 16, 19, 19, 13, 18, 8,
    5, 3, 3, 8, 25, 19, 24, 22, 21, 22, 34, 9, 23, 28, 28, 9, 23, 23, 25, 24, 25, 25,
    23, 28, 23, 1, 5, 22, 5, 5, 3, 1, 1, 3, 5, 0, 8, 1, 0, 2, 2, 0, 36, 2, 0, 0, 0,
    2, 2, 0, 1, 2, 1, 2, 0, 0, 2, 3, 2, 7, 2, 6, 6, 2, 2, 3, 3, 1, 0, 3, 3, 3, 3, 5,
    27, 26, 27, 29, 4, 6, 13, 27, 10,
  ],
  [
    3, 3, 3, 1, 1, 1, 2, 2, 2, 3, 3, 3, 3, 1, 2, 2, 3, 3, 3, 0, 0, 2, 0, 2, 3, 3, 1,
    2, 3, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3, 3, 0, 0, 0, 0, 0, 0, 3, 3, 0, 0, 0, 0, 3, 3,
    1, 1, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 2, 3, 1, 1, 3, 3, 3, 3, 3, 1, 1, 3, 5, 0,
    0, 1, 0, 2, 2, 0, 3, 2, 0, 0, 0, 2, 2, 0, 1, 2, 1, 2, 0, 0, 2, 3, 2, 2, 2, 2, 2,
    2, 2, 3, 3, 1, 0, 3, 3, 3, 3, 3, 0, 0, 2, 1, 0, 3, 2, 2, 2,
  ],
  [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
  ],
  [
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3,
    3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 0,
  ],
  [
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 0,
  ],
  [
    11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    11, 11, 11, 11, 11, 11, 11, 0,
  ],
  [
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 0,
  ],
  [
    32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32,
    32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32,
    32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32,
    32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32,
    32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32,
    32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32,
    32, 32, 32, 32, 32, 32, 32, 0,
  ],
];
```

### Envelopes

Each program has five values: attack, decay, sustain level (16 bits), second decay and release. The times are in samples at 44100 Hz. All sets share this table.

```rust list the envelope of each program
pub const ENVS: [[u32; 5]; 128] = [
  [0, 3649, 40647, 132300, 2205],
  [0, 3649, 40647, 132300, 2205],
  [0, 3649, 40647, 132300, 2205],
  [0, 3649, 40647, 132300, 2205],
  [0, 3649, 40647, 132300, 2205],
  [0, 3649, 40647, 132300, 2205],
  [0, 3649, 44647, 88200, 1764],
  [0, 3649, 44647, 176400, 1764],
  [0, 3649, 44647, 176400, 1764],
  [0, 3649, 44647, 132300, 2646],
  [0, 4410, 24647, 110250, 1764],
  [0, 4410, 24647, 110250, 1764],
  [0, 4410, 24647, 110250, 1764],
  [0, 4410, 24647, 110250, 1764],
  [0, 4410, 24647, 110250, 1764],
  [0, 4410, 24647, 110250, 1764],
  [882, 4410, 65535, 0, 1764],
  [882, 4410, 65535, 0, 1764],
  [882, 4410, 65535, 0, 1764],
  [882, 4410, 65535, 0, 1764],
  [882, 4410, 65535, 0, 1764],
  [882, 4410, 65535, 0, 1764],
  [882, 4410, 65535, 0, 1764],
  [882, 4410, 65535, 0, 1764],
  [0, 4649, 34647, 88200, 1985],
  [0, 4649, 34647, 88200, 1985],
  [0, 4649, 34647, 88200, 1985],
  [0, 4649, 34647, 88200, 1985],
  [0, 0, 65535, 22050, 1985],
  [0, 1323, 54647, 264600, 882],
  [0, 1323, 54647, 264600, 882],
  [0, 4649, 54647, 441000, 882],
  [0, 4649, 64647, 441000, 1323],
  [0, 3649, 44647, 441000, 1323],
  [0, 2649, 44647, 441000, 1323],
  [0, 5649, 44647, 441000, 1323],
  [0, 1649, 34647, 441000, 1323],
  [0, 1649, 34647, 441000, 1323],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [1764, 0, 65535, 0, 1764],
  [1764, 0, 65535, 0, 1764],
  [1764, 0, 65535, 0, 1764],
  [1764, 0, 65535, 0, 1764],
  [1764, 0, 65535, 0, 1764],
  [0, 4410, 30000, 441000, 882],
  [0, 4410, 20000, 13230, 882],
  [0, 4410, 20000, 13230, 882],
  [1764, 0, 65535, 0, 882],
  [2646, 0, 65535, 0, 882],
  [1764, 0, 65535, 0, 1323],
  [1764, 0, 65535, 0, 1323],
  [1764, 0, 65535, 0, 1323],
  [1764, 0, 65535, 0, 1323],
  [0, 4649, 64647, 0, 1985],
  [1764, 22050, 1000, 0, 0],
  [441, 4649, 54647, 0, 1985],
  [1323, 4649, 54647, 0, 1985],
  [441, 4649, 54647, 0, 1985],
  [441, 4649, 54647, 0, 1985],
  [1323, 4649, 54647, 0, 1985],
  [441, 4649, 64647, 0, 1985],
  [441, 4649, 64647, 0, 1985],
  [441, 4649, 64647, 0, 1985],
  [882, 4649, 64647, 0, 1985],
  [882, 4649, 64647, 0, 1985],
  [882, 4649, 64647, 0, 1985],
  [1323, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [1323, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [441, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [882, 0, 65535, 0, 1985],
  [0, 0, 65535, 0, 65],
  [0, 0, 65535, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 220500, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 220500, 1985],
  [0, 4649, 64647, 132300, 1985],
  [0, 4649, 64647, 44100, 1985],
  [0, 4649, 64647, 44100, 1985],
  [0, 4649, 64647, 44100, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 44100, 1985],
  [0, 4649, 4410, 0, 1985],
  [0, 4649, 64647, 44100, 1985],
  [0, 4649, 64647, 22050, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 44100, 1985],
  [0, 0, 8647, 0, 12985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 4649, 64647, 0, 1985],
  [0, 0, 8647, 0, 12985],
  [0, 4649, 64647, 0, 1985],
];
```

## Putting the files together

```rust /src/main.rs
use xscc::smf;
use xscc::{Detune, Synth};

@{function arg_val(args, name)}
@{function cli_render(args)}
@{function main()}
```

```rust /src/smf.rs
use crate::Synth;

@{declare a timed message}
@{declare a song}
@{function Song::times_for_rate(rate)}
@{function be16(bytes)}
@{function be32(bytes)}

@{function vlq(data, pos)}
@{function parse(data)}
@{function apply(synth, msg)}
@{declare the player}
@{implement the player}
@{function render_song(song, synth, tail)}
```

```rust /src/lib.rs
pub mod data;
pub mod smf;
use data::{ENVS, SETS, WAVES};

@{set the engine constants}
@{function key_freq(note, oct)}
@{function cents_freq(note, cents, oct)}
@{function volume_curve()}
@{declare the Mersenne Twister state}
@{implement the Mersenne Twister}
@{declare the voice kinds and the envelope states}
@{declare a voice}
@{function Voice::idle()}
@{declare a MIDI channel}
@{declare the auto detune choices}
@{declare the synth}
@{implement the synthesizer}
@{function wav_bytes(pcm, rate)}
```

```rust /src/data.rs
@{declare a built-in wave}
@{list the 37 built-in waves}
@{map each program to a wave}
@{list the envelope of each program}
```

```toml /Cargo.toml
[package]
name = "xscc"
version = "0.1.0"
edition = "2024"
```
