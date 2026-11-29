# Stereo balance correction

`--balance` opts into one stereo gain curve that can correct a constant bias,
a moving bias, or both. The detector uses shared sound captured by both mics.
Vocals and instruments from the same PA feed can provide a strong common
signal. Direct stage sound can provide the same evidence when it is coherent.
The analysis measures a change in the stereo image. Inferring that a source
belongs at center requires a listening reference. [Localization research](https://aes.org/publications/elibrary/elibrary-page/?id=11307)
and [stereo spectrogram analysis](https://www.ee.columbia.edu/~dpwe/pubs/MandWE09-messl.pdf)
inform which cues to measure.

## Command and output

- `--balance` analyzes the selected stereo track and corrects sustained shifts
  away from a stable position that the recording returns to.
- `--balance-reference START END` supplies an excerpt you know should sound
  centered. Both times use the source playback timeline and the same syntax
  as `--start`. It requires `--balance` and one input. Choose a stable
  3–120 second interval. The reference can lie outside a preview. Both the
  inferred baseline and the explicit reference are analyzed internally.
- `.balance` follows the other processing suffixes and precedes the collision
  counter, for example `concert.repaired.eq.balance-2.mkv`. The suffix records
  the requested operation. `-o` still selects an exact path.
- Mono tracks skip balancing. An explicit reference requires stereo. Invalid
  or unavailable reference ranges fail. An available but unstable reference
  is reported and the detector falls back to relative correction.

## Implementation steps

1. **Decode and validate.** Reuse the selected stream, sample-rate policy and
   timing checks. Measure the decoded source before inference. Decode an explicit
   reference separately at the same processing sample rate using bounded sample
   extraction, and validate that the selected interval is present. During a
   preview, automatic detection uses the preview and its decoded context.
2. **Measure shared stereo content.** Use one-second windows spaced a quarter
   second apart. Inside each window, average auto- and cross-spectra from
   overlapping Hann frames. Search for a positive shared arrival peak within
   ±2 ms in the 250 Hz–4 kHz region. Account for this lag in the detector only.
   Measure the left/right power ratio from bins with coherence of at least 0.7
   and phase alignment with cosine of at least 0.7. Use four octave bands from
   250 Hz to 4 kHz. Reject a window if either channel is quieter than −60 dBFS
   RMS, and require at least three usable bands with at least three shared bins
   each. A band's shared power must be within 25 dB of the strongest spectral
   bin in the analysis range. The detector requires a sample rate of at least
   10 kHz to cover the full analysis band.
3. **Establish a baseline.** In automatic mode, use the first two-second span
   with stable measurements in at least three common bands. Derive the median
   left/right level difference separately for each usable band. This lets a
   stable difference in mic coloration coexist with a common broadband shift.
   Limit the spread of band ratios in the automatic anchor to 0.65 dB. For a
   user-supplied reference, use the same limit between the 10th and 90th
   percentiles and require support in at least 75% of its windows. Fit the
   band baselines and take their consensus as the fixed trim.
   Require the reliable bands to agree within 0.85 dB of their median for
   absolute centering. Ignore fixed trims smaller than 0.75 dB.
4. **Track excursions.** Subtract each band's baseline and require at least
   three remaining band estimates to agree within 0.85 dB of their median.
   Bridge gaps up to 0.75 seconds when adjacent estimates differ by at most
   1 dB. Require a same-direction shift of at least 1 dB for two seconds.
   In automatic mode, correct excursions only between stable baseline passages.
   The explicit reference provides an anchor for sustained shifts that never
   return. During longer gaps in reliable evidence, fall back to the fixed trim
   if there is one, or to unity gain.
5. **Build and render one envelope.** Smooth the movement estimate with a
   one-second Hann window. Add it to the fixed trim and cap the sum at ±3 dB.
   Interpolate at sample resolution in bounded render blocks. For a positive
   correction, cut the left channel by that amount. For a negative correction,
   cut the right. The other channel stays at unity. Apply this envelope after
   Apollo and before Auto EQ and de-essing. Preserve the stereo channels,
   sample rate and frame count. Skip the render when the delivered interval
   has no correction. Run the usual headroom and remux checks on the result.
6. **Report and verify.** Report a fixed trim and the maximum delivered cut
   when applicable. A dry run describes the requested mode without decoding.
   Budget an extra float WAV for the render and a bounded scratch file for the
   optional reference. Verify fixed offsets, returning and persistent shifts,
   changes limited to one band, incoherent passages, interchannel delay,
   preview references outside the output, naming and video synchronization.

## Verification cases

| Case | Expected result |
| --- | --- |
| Shared PA-like signal, temporary gain shift and interchannel lag | Correct the sustained gain shift while retaining the original baseline and lag. |
| Stable imbalance with a trusted centered reference | Apply a constant cut to the louder channel. |
| Permanent re-aim after a trusted reference | Add the sustained movement to the fixed trim and cap the total at 3 dB. |
| Permanent re-aim with automatic baseline only | Leave the new position alone without a confirmed return. |
| One-band coloration or uncorrelated overlap | Leave the passage alone when the shared bands disagree or become unreliable. |
| Preview with the reference earlier in the file | Decode the reference separately, preserve the requested preview interval and report the applied trim. |
| Mono, overlapping destinations and video | Skip mono, preserve collision numbering, and verify video sync and the audio frame count. |

The initial thresholds prioritize abstaining on ambiguous material. Correlated
content may still be intentionally panned, and moving between speaker coverage
areas can change arrival times or frequency response in ways a gain trim cannot
compensate for. Audition the result against the same excerpt at a matched level.
