# ConSordino

Neural noise suppression for the built-in microphone on macOS, exposed as a
selectable input device, with a menu bar on/off toggle.

*Con sordino* — "with the mute", the device you clip onto a violin or trumpet to
strip harshness from its sound.

Replaces the Windows setup this came from: Equalizer APO + RNNoise plugin.

Target: MacBook Air, Apple Silicon, macOS 26. Low CPU and low RAM are hard
requirements, not nice-to-haves.

---

# Setup

From a fresh clone. Steps 2 and 3 need no privileges; step 4 does.

```sh
# 1. Build and install the app into ~/Applications
cd app && ./build.sh

# 2. Build the virtual audio driver
cd ../driver && ./build.sh

# 3. Install it (restarts coreaudiod — briefly cuts ALL audio, not mid-call)
sudo ./install.sh

# 4. Launch
open ~/Applications/ConSordino.app
```

Then in Meet: **Settings → Audio → Microphone → ConSordino**.

The device only exists while the app is running, so if it is not in the list,
the app is not running. That is by design, not a fault.

`ffmpeg` is needed only for the sample corpus and the recording helper, never at
runtime: `brew install ffmpeg`.

**Nothing third-party is redistributed here.** `app/build.sh` downloads the
DeepFilterNet3 CoreML model, `driver/build.sh` downloads BlackHole source at a
pinned commit, and `make-samples.sh` downloads the speech and noise corpus. All
three are automatic; you need a network connection the first time. See `NOTICE`
for what comes from where and under which licence.

This project is **GPL-3.0**, inherited from BlackHole — see `NOTICE`.

Rebuilding the driver does nothing until `sudo driver/install.sh` is re-run —
the installed copy is a copy.

**Rebuilding costs a microphone prompt.** TCC keys the grant on signing identity
plus bundle ID, and ad-hoc signing has no stable identity — the code hash *is*
the identity, so every rebuild looks like a different app. macOS then denies
silently rather than re-prompting, which presents as "the app runs but the device
never appears". `app/build.sh` therefore resets the permission on every build, so
you get a visible prompt instead. Allow it. A stable self-signed identity would
remove this entirely.

# Local tools

```sh
# Cost of each engine on a file (throughput, not realtime — see the note below)
app/.build/release/ConSordino --bench samples/mix/fan-6db.wav

# Score against a clean reference
app/.build/release/ConSordino --bench samples/mix/fan-6db.wav \
    --ref samples/mix/_clean-reference.wav

# What it actually costs while running: rnnoise | dfn | bypass
app/.build/release/ConSordino --live dfn 15

# Rebuild the noisy-speech corpus (needs ffmpeg)
./make-samples.sh

# Record one take of your own voice through both engines and play them back
./listen.sh

# The two comparison pages (localhost, because a hosted iframe cannot get mic access)
python3 -m http.server 8765
#   http://localhost:8765/compare.html         file A/B, incl. official DeepFilterNet
#   http://localhost:8765/listening-test.html  record through the live chain
```

Ground truth for engine quality comes from the official `deep-filter` binary;
see the footer of `make-samples.sh` for the one-liner that fetches it.

---

## Why a virtual device is unavoidable

macOS has no Equalizer APO equivalent. Applications open the microphone directly
through the CoreAudio HAL, and the only interception point is a HAL virtual audio
device. So the chain is necessarily:

    built-in mic  ->  [ConSordino.app: denoiser]  ->  ConSordino device  ->  Chrome/Meet

Meet is pointed at the ConSordino device instead of the built-in mic.

### Why the DSP is NOT in the driver

A HAL plugin (AudioServerPlugIn) runs inside `coreaudiod`, as root, on a realtime
thread. It has no TCC identity, so it cannot open the microphone itself — every
project that ships its own driver still needs a userspace pump. And a crash in
that context takes down all audio on the machine.

So: the driver stays a dumb pipe, all processing happens in our app. This is also
the only TCC-compatible arrangement, and it is debuggable.

### Our own driver, and why it appears only while the app runs

`driver/` builds `ConSordino.driver` — a virtual audio device that is **hidden
unless the app is running**. Selecting a mic in Meet shows "ConSordino" while
the app is up and nothing at all when it is not.

It is derived from BlackHole (GPL-3.0), so this driver is GPL-3.0 too, and since
BlackHole's licence forbids modified builds carrying its name or branding,
everything user-visible is renamed. It builds with plain clang — upstream needs
Xcode, but the driver is one C file in a CFPlugIn bundle.

Visibility is driven by the freshness of `/tmp/.consordino-visible`, which the
app touches every 2 s; the driver hides the device if it goes stale for 6 s.
A heartbeat rather than a flag set at launch, because **the failure worth
designing for is the app dying, not quitting**. On a crash or SIGKILL no cleanup
runs — but the file goes stale on its own, the device vanishes, and you are never
left with a dead "ConSordino" input selected in Meet that silently records
nothing.

There is no fallback to BlackHole. It existed briefly and was removed: the menu
text and the engine resolved the device name independently, so they could end up
naming different devices — audio going somewhere Meet was not listening, with
the status line insisting otherwise.

### Historical: why BlackHole rather than our own driver

Shipping our own driver would buy exactly one thing: the device appearing as
"Con Sordino" instead of "BlackHole 2ch". It also requires Xcode (only Command
Line Tools are installed) or CMake. Deferred as cosmetics.

If we ever do it, use **libASPL (MIT)** — not a BlackHole fork. BlackHole is
**GPL-3.0**, which would force this project to GPL. Depending on the stock
installed driver over CoreAudio creates no such obligation.

Apple's guidance confirms the HAL plugin is the correct, non-deprecated path for
virtual devices; `AudioDriverKit` supports only physical devices.

---

## Hardware facts (this machine)

- Built-in mic: `MacBook Air Microphone`, **1 channel**, **48000 Hz**
- 48 kHz is what both RNNoise and DeepFilterNet3 expect natively — no resampling
- Mono means a single denoiser instance

## Measured, on this machine

librnnoise built from source with plain clang (no autotools, no CMake; the
default model is compiled into `src/rnn_data.c`, so there is no model download):

| Metric | Value |
|---|---|
| Static library | 146 KB |
| Per-instance state | 18,512 bytes |
| Frame size | 480 samples = 10 ms @ 48 kHz |
| Throughput | 425x realtime |
| CPU, one mono stream | **0.235 % of one core** |

## The DeepFilterNet integration was broken, and is now fixed

The vendored DSP was not implementing DeepFilterNet3's feature pipeline. Five
defects, found by diffing against libDF and the shipped `model.mil`, confirmed
by two independent passes:

1. **`spec_buf` was compressed and normalised.** DeepFilterNet feeds the network
   the raw complex STFT; only `feat_erb` and `feat_spec` are normalised. The code
   applied `mag^0.6` plus a unit norm, then undid both after inference. Since the
   model computes `enhanced = g * spec_buf`, every mask applied as **`g^1.667`** —
   a 3 dB duck became 5 dB, a 12 dB duck became 20 dB. It also broke the
   deep-filter stage, which coherently sums five consecutive frames: each had
   been divided by a different time-varying mean and passed through a
   non-linearity, so they no longer summed in phase.
2. **The ERB filterbank was the wrong filterbank.** Upstream uses 32 contiguous
   rectangular bands over all 481 bins from 0 Hz, taking the mean power per band.
   The code built overlapping triangular filters, log-spaced from 100 Hz to
   18.4 kHz. The inverse filterbank is baked into the CoreML model and uses the
   reference layout, so gains estimated on one frequency map were applied on
   another — a genuine frequency-axis warp, which is what "the voice sounds
   shifted" actually was.
3. ERB features were 4x too large (`log10` not `10*log10`, missing `/40`).
4. `band_unit_norm` divided by the running mean instead of its square root.
5. `wnorm` (1/960) belongs on the forward transform, not `1/N` on the inverse.

Plus the vorbis window (was sqrt-Hann) and unconditional normaliser updates.

### On the SNR metric, and its limits

`--bench --ref` scores an engine by delay-aligning its output against the clean
source, fitting a gain, and reporting SNR. It was decisive for catching gross
breakage — the broken integration scored **below the untouched noisy input**,
which admits no argument — and it is what proved the model was fine and our glue
was not.

It is **not** a reliable perceptual ranking. It measures waveform fidelity, and a
non-linear denoiser can legitimately alter the waveform while sounding clean.
After the fixes it still reports a 6-9 dB gap to the official `deep-filter`
binary, but by ear the two are close to indistinguishable. Trust the ears for
ranking; use this number to catch things that are broken.

| Clip | Broken | Fixed | Official |
|---|---|---|---|
| fan 6 dB | 5.7 | 7.7 | 17.3 |
| typing 6 dB | 5.3 | 7.2 | 15.4 |
| babble 6 dB | 3.7 | 6.3 | 11.4 |
| neighbour 6 dB | 3.5 | 6.1 | 10.4 |
| room 0 dB | 2.2 | 4.5 | 6.5 |
| crowd 0 dB | 3.5 | 7.3 | 16.1 |
| fan 0 dB | 4.5 | 7.0 | 13.1 |

Best-fit gain went from 1.06-1.32 to 0.91-1.00, so the "too quiet" symptom is
gone, and by ear the result is close to indistinguishable from the official
build. One unresolved lead, parked: the exported model may be internally
misaligned (DF branch reads `spec_buf[5:10]`, mask branch reads `spec_buf[-1]`),
which would put bins 0-95 two hops behind the rest. A uniform output-offset
sweep changed nothing, but that test cannot detect a band-relative shift, so it
neither confirmed nor refuted the idea. The sweep scaffolding has been removed;
confirming it would need an impulse test.

## Measured cost, live

`ConSordino --live [rnnoise|dfn|bypass] <seconds>` runs the real AUHAL chain —
same engine, worker thread and rings as the menu bar app — and reports what it
costs to sit there doing it. Steady state, after a 3 s warm-up.

| Mode | Mean CPU (of one core) | p95 | RSS added |
|---|---|---|---|
| Bypass (plumbing only) | **0.69 %** | 0.71 % | +7.5 MB |
| RNNoise | **3.80 %** | 4.33 % | +7.8 MB |
| DeepFilterNet 3 | **26.45 %** | 29.91 % | +21.7 MB |

So the audio path itself is nearly free; the denoiser is the cost. Marginal cost
over bypass is ~3.1 % for RNNoise and ~25.8 % for DeepFilterNet — about **8x**,
which matches the ratio the offline benchmark found even though both absolute
numbers are far higher.

**Live costs roughly 4x what the offline benchmark suggests** (RNNoise 0.76 % ->
3.80 %, DeepFilterNet 6.69 % -> 26.45 %). Offline runs hops back-to-back in a
tight, cache-hot loop; live does one 480-sample hop every 10 ms, paying a thread
wake-up each time, and for DeepFilterNet a CoreML dispatch that never amortises.
Treat `--bench` as a comparative tool, not a prediction of realtime cost.

Known avoidable overhead: the DSP worker polls with `usleep(2000)` and so wakes
~500x/second even when idle. A semaphore signalled from the input callback would
remove most of that; it is the obvious next optimisation if the ~0.7 % floor
ever matters.

On a MacBook Air, 26 % of one core is roughly 3 % of total CPU but is real
battery and thermal load on a long call. That is the honest case for keeping
both engines: RNNoise for everyday calls, DeepFilterNet when the room warrants
it.

## Measured engine cost (offline, file throughput)

`./app/.build/release/ConSordino --bench samples/*.wav`, on `noisy_snr0.wav`
(DeepFilterNet's own 0 dB SNR test clip, 10.6 s, 48 kHz mono):

| Engine | CPU (% of one core, realtime) | Throughput | RSS added |
|---|---|---|---|
| RNNoise | **0.76 %** | 131x realtime | 2.1 MB |
| DeepFilterNet 3 | **6.69 %** | 13x realtime | 8.1 MB |

**This inverts the reasoning used to choose DeepFilterNet.** The argument was
that DFN3 on the Neural Engine would cost near-zero CPU, making it the leaner
choice on a RAM-limited laptop. Measured, it costs roughly **8x more CPU** than
RNNoise and about 4x the memory.

The reason: only the neural core runs on the ANE. The STFT, the 32-band ERB
filterbank, the normalizers and the ISTFT overlap-add are ordinary Swift/vDSP
work on the CPU, every hop, and they dominate.

Both are comfortably realtime — 13x headroom is plenty. So this is a quality
decision, not a performance one. Listen to the generated
`samples/*.rnnoise.wav` vs `samples/*.deepFilterNet.wav` and pick by ear.

## Design decisions

1. **Two denoisers, switchable from the menu bar.** RNNoise is the default and the
   cheap one; DeepFilterNet3 runs its neural core on the Neural Engine but costs
   ~8x the CPU because its STFT/ERB/ISTFT layer is CPU work every hop (see the
   measured table above). Both are comfortably realtime, so the choice is about
   quality, not cost — which is why both ship.
2. **Skip AVAudioEngine.** With input and output on different devices it silently
   builds a hidden aggregate device — precisely our mic->BlackHole case, and the
   documented source of clock-drift and channel-count failures. We use two raw
   AUHAL units (`kAudioUnitSubType_HALOutput`) with lock-free SPSC rings between
   them. The two devices have independent clocks, so instead of an aggregate
   device with drift correction, each ring's **consumer** trims when it grows
   past the target fill. That bounds latency rather than letting drift
   accumulate. Trimming from the producer side is a data race — it was one, see
   git history.
3. **480-frame device buffers**, so the 10 ms denoiser quantum adds no extra
   buffering. Estimated end-to-end latency 20-30 ms (not yet measured).
4. **Ship a real `.app` bundle**, not a bare SwiftPM executable — TCC microphone
   permission needs `NSMicrophoneUsageDescription` in an Info.plist plus a stable
   signing identity. A bare binary run from Terminal gets the grant attributed to
   Terminal instead, which is not reproducible.
5. **RNNoise sample scaling:** it expects floats in **int16 range (+/-32768)**, not
   +/-1.0. CoreAudio hands out +/-1.0. Get this wrong and its internal silence
   threshold classifies every frame as silent and mutes the output completely.

## What "off" means

Bypass **passes the raw mic through**; it does not stop the chain. Stopping is a
separate, deliberate action ("Release Microphone", behind the Option key), and it
takes the virtual device out of Meet's picker with it — so stopping cannot leave
you selected-but-silent. Bypass keeps the audio path running and skips only the
denoise call.

## Open risks

- **Chrome applies its own WebRTC noise suppression** to whatever input it is
  given. It may double-process our output or partly negate the project. Still
  untested — it is the one open question that could undermine the whole thing.
- Unsigned/ad-hoc-signed HAL drivers are believed to load on Apple Silicon
  macOS 26 (`coreaudiod` has no library validation), but this was not
  demonstrated end to end. Only relevant if we do our own driver.
- End-to-end latency is derived from buffer sizes, not measured.

## Status

- [x] Prior-art survey — no maintained macOS equivalent exists; building is justified
- [x] Architecture decided
- [x] BlackHole installed
- [x] Route A — **abandoned, see below**
- [x] Route B — native menu bar app: AUHAL chain + vendored RNNoise. Working.
- [x] DeepFilterNet3 CoreML added as a second engine behind `NoiseSuppressor`,
      switchable live from the menu bar
- [x] DeepFilterNet integration debugged against the official build; now close to
      indistinguishable by ear
- [ ] Confirm the fixed DeepFilterNet on live microphone input, not just files
- [ ] Test whether Chrome's own WebRTC noise suppression double-processes this
- [ ] Measure real end-to-end latency (currently only derived from buffer sizes)

## Why Route A (ffmpeg) was abandoned

ffmpeg's `audiotoolbox` output device cannot clock a realtime input source.
Measured, on this machine:

| Test | Result |
|---|---|
| Generated tone -> `audiotoolbox` -> BlackHole | works, -24.1 dB |
| Mic -> file (teed from the live chain) | works, -37.4 dB mean / -18.3 dB peak |
| Mic -> `audiotoolbox` -> BlackHole | **digital silence**, then hangs |

So both halves work in isolation and the combination does not. The prior-art
survey had found **zero** projects using ffmpeg's `arnndn` for a live mic chain
on macOS — that was a warning, not a curiosity.

The `.rnnn` model files in `route-a/models/` are kept: they are the same format
`rnnoise_model_from_file()` reads, so they remain useful for A/B testing
alternative models against the built-in one.

---

# Install log

Every system-level change is recorded here so it can be undone exactly.

| # | What | How | Scope | Status |
|---|------|-----|-------|--------|
| 1 | `ffmpeg` | `brew install ffmpeg` | Homebrew, user-level. Route A only. | **installed** |
| 2 | `blackhole-2ch` | `brew install --cask blackhole-2ch` | Was system-level. | **removed** — replaced by our own driver |
| 4 | `ConSordino.driver` | `sudo driver/install.sh` | **System-level.** `/Library/Audio/Plug-Ins/HAL/ConSordino.driver`. Needs admin password. | **installed** |
| 5 | `ConSordino.app` | `app/build.sh` | `~/Applications/ConSordino.app`. User-level, no admin. | **installed** |
| 3 | `route-a/models/*.rnnn` | `curl` from `GregorR/rnnoise-models` | Files inside this project only. | downloaded |

Nothing has been added to login items or LaunchAgents. The app does **not**
launch at login, so after a reboot the device is absent from Meet until it is
opened — see the open questions below.

### Unrelated change made during this work

`~/.claude/CLAUDE.md` was created to hold this machine's per-folder GitHub
account routing, so it loads in every session. Not part of ConSordino; delete
that file to undo.

---

# Uninstall / full removal

## 1. Point Meet back at the built-in mic

Meet -> three-dot menu -> Settings -> Audio -> Microphone -> `MacBook Air Microphone`.
Also check System Settings -> Sound -> Input.

## 2. Stop and remove the app

```sh
pkill -f -i consordino 2>/dev/null
rm -rf ~/Applications/ConSordino.app
rm -f /tmp/.consordino-visible /tmp/.consordino.lock
tccutil reset Microphone com.naifuu.consordino
rm -rf ~/prj/consordino
```

Any login item or LaunchAgent added later will be listed in the install log
above with its exact path — remove it before deleting the project.

## 3. Remove ffmpeg (Route A only)

```sh
brew uninstall ffmpeg
```

Skip if you use ffmpeg for other things.

## 4. Remove the ConSordino driver

```sh
sudo driver/install.sh --uninstall
```

Removes `/Library/Audio/Plug-Ins/HAL/ConSordino.driver`, deletes the heartbeat
file, and restarts `coreaudiod`. That briefly interrupts audio everywhere on the
machine, so not mid-call.

## 5. BlackHole

Already removed — the project ships its own driver now. Nothing to do.

## 6. Verify

```sh
system_profiler SPAudioDataType | grep -i -i blackhole   # expect no output
```
