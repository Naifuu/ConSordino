# Vendored from MetalVoice

Source: https://github.com/Ghostkwebb/MetalVoice — MIT, see `LICENSE-MetalVoice`.

The shipped `DeepFilterNet3_Streaming.mlmodelc` exposes only the bare network:
it consumes STFT spectra, ERB features and recurrent state, not audio. The DSP
front/back end here (STFT, 32-band ERB filterbank, exponential normalization,
ISTFT overlap-add) is what turns that into a raw-audio denoiser, and it has to
match DeepFilterNet's constants exactly or the output is garbage. That is why
this is vendored rather than reimplemented.

## Local patches

- `DeepFilterNetDSP.swift`: `isModelLoaded` changed from `private` to
  `private(set)`. The model loads asynchronously and we must not feed audio
  through before it is up.

## Known limitation

`DeepFilterNetDSP.process()` allocates (`Array(...)`, `append`, `removeFirst`)
and runs CoreML inference. It is therefore NOT safe to call from a CoreAudio
render callback. ConSordino drives it from a dedicated worker thread instead —
see `AudioEngine.workerLoop()`.
