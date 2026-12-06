# Playback timelines and repair strength

1. **Add an inline preview timeline.** Keep the show timeline on the absolute clock and mark the rendered range there. Show a separate, labeled Preview Passage timeline with a local clock and show-time anchor. Scrubbing it clamps to the rendered PCM range, keeps the selected take and play state, and never requests a new render. Moving the show timeline selects a different passage. Keep the repair controls open beside the listening workflow in the existing detail pane. A macOS sheet would suspend interaction with those controls. [Apple’s sheet guidelines](https://developer.apple.com/design/human-interface-guidelines/sheets)
2. **Add Timeline, Waveform, and Spectrogram display modes to the preview.** Keep the whole-show slider. Analyze the exact rendered takes on shared scales. Render the selected mode for both takes with up to two workers, then prepare the alternate mode. Limit plots to one worker during export, audio preview rendering, or memory pressure. Switching takes or modes keeps active renders in progress and uses cached plots when available. The larger preview plots support pointer-centered scroll zoom and a shared zoom window across takes and modes. Rendering remains independent from audio rendering and export.
3. **Reuse existing libraries.** Use Apple Accelerate's vDSP reductions and the project's existing vDSP FFT wrapper for analysis, Core Graphics and Image I/O for the spectrogram, and SwiftUI for presentation. Keep FFmpeg as the existing stereo stream decoder for media containers. DSWaveformImage is a suitable AVFoundation-focused waveform library, but its reader and normalized envelope use a different media and amplitude path. AudioKitUI brings AudioKit and Controls dependencies and its analysis views are oriented toward live audio. FFmpeg’s static picture filters retain audio frames or have different time-binning behavior, so use the existing worker with bounded streaming. [Accelerate spectrogram sample](https://developer.apple.com/documentation/accelerate/visualizing-sound-as-an-audio-spectrogram) · [DSWaveformImage](https://github.com/dmrschmidt/DSWaveformImage) · [AudioKitUI](https://github.com/AudioKit/AudioKitUI) · [FFmpeg spectrogram source](https://github.com/FFmpeg/FFmpeg/blob/master/libavfilter/avf_showspectrum.c)
4. **Add five strength positions for Balance and Auto EQ in one disclosure.** Keep Regular at the center with byte-compatible default recipes and identical DSP at that setting. Balance adjusts the response to already corroborated stereo drift, with a bounded trim and conservative persistence rules. Auto EQ adjusts the evidence required and the maximum cut for persistent resonances, retains conservative boost limits, and separately tunes de-essing event depth. Keep the existing spectral and timing protections. Apollo stays on/off because the integrated model has no strength input and a dry/wet blend needs independent validation. [Dynamics design tutorial](https://aes.org/publications/elibrary/elibrary-page/?id=16354) · [Apollo paper](https://arxiv.org/abs/2409.08514)
5. **Verify and calibrate.** Test bounds, take alignment and time scale, old queue compatibility, default parity, endpoint behavior, and preview visualization runtime and memory. Compile the Xcode GUI coverage. Validate narrow-window fit, keyboard and VoiceOver, A/B scrubbing, and the audible usefulness of the profiles in the app.

## Preview-only Release measurement

The 32 GiB M2 Max rendered one set of Original and Preview plots for 30- and 120-second passages. Each render includes worker launch and PNG encoding. The plots render up to 12,288 columns from the actual audio. The overview fits the full passage. Maximum zoom uses the window's backing scale to crop one source column per screen pixel and disables interpolation at that endpoint. The waveform draws whole-pixel peaks. The spectrogram interpolates power between FFT bins where the logarithmic rows are more closely spaced than the analysis bins.

| Passage | Waveform per take | Spectrogram per take | Maximum worker RSS |
| --- | ---: | ---: | ---: |
| 30 seconds | 0.08 s | 0.78 s | 77.5 MiB |
| 120 seconds | 0.10 s | 0.78–0.79 s | 77.6 MiB |

On the same passages, the previous 12,288-column spectrogram took 1.26–1.27 seconds per take, with about 0.98–1.00 seconds in audio input and FFT analysis and 0.27–0.28 seconds in coloring and PNG output. The updated renderer skips tightly spaced extra FFT windows, reuses power bins, and uses a color lookup table. Analysis and input took 0.52–0.54 seconds, with 0.25–0.26 seconds for coloring and PNG output. These timings exclude the app's image loading and drawing.

### Earlier 2,800-column preview plots

| Passage | Waveform per take | Spectrogram per take | Maximum RSS |
| --- | ---: | ---: | ---: |
| 30 seconds | 0.04 s | 0.26 s | 21.0 MiB |
| 120 seconds | 0.06 s | 0.27 s | 21.0 MiB |

## Earlier Release measurement

One timed pass on the 32 GiB M2 Max used the 2:15:25 stereo AAC track in the representative MP4 and a 30-second excerpt at 45:00. The earlier whole-show images used 900 columns and took more than seven seconds each. The current design uses preview plots only.

| View | Wall time | Maximum RSS |
| --- | ---: | ---: |
| Whole-show waveform | 7.36 s | 147.7 MiB |
| Whole-show spectrogram | 7.45 s | 147.6 MiB |
| 30-second waveform, per take | 0.04 s | 16.9–17.4 MiB |
| 30-second spectrogram, per take | 0.19 s | 16.8–17.0 MiB |

The timings cover worker launch, decoding, analysis, and PNG output. Memory figures are the peak RSS reported by macOS `time -l` for the visualization command. This single-file run leaves app responsiveness during a parallel export unmeasured. The selected excerpt produced identical original and preview visualization PNGs at the configured settings. A separate anti-phase stereo fixture with known persistent resonances verified that both views distinguish actual PCM changes.
