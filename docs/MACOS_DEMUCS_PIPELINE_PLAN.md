# Stem Balance and macOS processing order

## Processing priorities

Keep the captured stereo perspective, timing and headroom intact. Use
source separation for a specific balance problem, stereo balance for
recorder drift, and tonal correction for broad coloration and harshness.
A clearer vocal or a less dominant percussion estimate can make the
performance feel closer. Missing direct sound, heavy room reflections,
and weak information between the microphones set limits on the repair.
Judge depth, stereo placement and tone on real recordings at matched
listening levels. Leave widening and room reduction for separate trials.

| Order | Operation | Input and reason |
| --- | --- | --- |
| 1 | Decode and inspect | Preserve the stereo channels, origin and sample grid. Estimate optional Balance from the decoded source and an unprocessed center reference. This measurement only observes the source. |
| 2 | Apollo Restore | When selected, repair the decoded waveform. Use the existing 44.1 kHz Apollo route. |
| 3 | Demucs Stem Balance | Estimate the stems from the original decoded waveform in one pass per window. Sum the requested gain changes and add them to the current mix, which includes Apollo when selected. The mix keeps everything outside the separator's model bandwidth. |
| 4 | Stereo Balance | Apply the curve measured in step 1. This preserves the original detector and centered-reference behavior while keeping intentional gain changes outside the learned models. |
| 5 | Auto EQ and de-essing | Estimate tonal correction on the finished mix so it reflects the new relative levels and stereo balance. Keep the linked de-esser after EQ so it can respond to the tonal result. |
| 6 | Delivery | Apply existing output headroom policy, encode or remux, then verify timeline, frame count and publication. Match listening levels in the A/B transport. |

One stage order applies to every recipe. Omit the disabled stages and
retain the order of those selected. Demucs alone receives decoded stereo.
Balance with Demucs measures the original and applies its correction
after the remix. EQ with either model uses the post-model mix. When
combining the models, each sees the original decoded waveform. The render
adds the Demucs gain change after Restore and before Balance and EQ.

The M2 Max trial compared the serial orders with this independent-input
approach. Listening validation remains open. In one added 48 kb/s AAC
stress test, Demucs alone was closest in level-sensitive
waveform agreement to the uncompressed-input stem target. Keeping the
model inputs independent gives Apollo the unmodified mix and keeps
Apollo's spectral changes out of the source estimate. Use Restore when
codec repair helps the recording. Treat these measurements as a guide for
listening, since waveform agreement does not score perceived depth.

## Implementation sequence

1. **Choose and provision the runtime.** Build the pinned MIT-licensed
   Swift/MLX CLI as a separately supervised local executable. Keep its
   Metal resources and verified HTDemucs weights in an ignored workspace
   directory. Use only the prepared local asset during inference. Keep
   model preparation separate from running the app. [Swift/MLX Demucs](https://github.com/ssmall256/demucs-mlx-swift)
2. **Extend the recipe and stage report.** Add optional Stem Balance
   with independent signed gains for Vocals, Drums, Bass and Other. Preserve
   decoding of old queues and receipts, including single-stem adjustments.
   Include the new setting in preview identity,
   frozen batch snapshots and export naming. Report the target, gain and
   processing order on new results. The Python reference remains able to
   run its existing recipes and must reject the new stage explicitly.
3. **Render bounded stem-gain changes.** Stage bounded waveform windows
   with real neighbor context, retain the same five-second or longer
   overlap wherever a window boundary is introduced, and blend estimates
   on their original time grid. Run the separator on 44.1 kHz stereo.
   When Apollo is off, keep the decode and delivery at source rate and
   resample only the estimate back. Validate exact output lengths and
   finite samples before summing `(gain - 1) × estimate` for each changed
   stem and adding the sum to both channels of the mix. Use a single
   resample for the combined stereo adjustment when rates differ.
   Remove attempt-owned intermediates and keep cancellation in the
   existing owned worker process group.
4. **Connect the pipeline and queue policy.** Use one planner for
   preview and export. Preserve Balance analysis on the decoded signal,
   keep the existing DSP and publication stages, and give separation
   preview real context. Use the existing admission policy to keep two
   ML requests from competing until simultaneous work is measured.
   Provide an actionable missing-model error for Stem Balance only.
5. **Add the controls.** Keep the existing repair checkboxes and provide
   one centered slider for Vocals, Drums, Bass and Other. Center each at
   +0 dB. Returning all four there skips the stage. Use the same controls
   for queued settings, comparison candidates and defaults. Render one
   stereo show, with the established Original/Preview and
   Original/Finished comparisons.
6. **Validate before recommending defaults.** Exercise all 16 stage
   subsets in Swift Testing, including existing queues and recipes. With
   the real model on the M2 Max, check standalone and combined renders,
   sample rates, seams and tails, missing assets, preview/export timeline,
   cancellation and output publication. Measure a longer passage and
   verify that buffering is bounded. Prepare a level-matched comparison
   of the model order options for a real excerpt. Check lead sound,
   transients, low-end texture, room bleed, stable left/right placement
   and mono fold-down before setting any show-specific preference.

## M2 Max observations

A 120-second Stem Balance export took 3.81 seconds from process start
through verified delivery on the local 48 kHz stereo test excerpt. It
preserved all 5,760,000 frames, crossed one wrapper overlap, and measured
zero lag in the checked windows. Peak sampled process-tree physical
footprint was 5.04 GiB and sampled scratch use was 205 MiB. Cancellation
during a live Demucs child let the worker recover without publishing.

| Model inputs and application | Recording as supplied | Added 48 kb/s AAC encode |
| --- | ---: | ---: |
| Apollo output into Demucs | 16.07 dB | 6.30 dB |
| Demucs remix into Apollo | 19.94 dB | 7.00 dB |
| Both models estimate from the decoded input | 16.44 dB | 6.90 dB |
| Demucs alone | Reference | 7.31 dB |

The reference is the stem-only result for the excerpt before the additional
AAC encode. Higher signal-to-difference here means greater sample agreement
with that chosen result. These figures do not rank audible quality. The
independent-input route keeps each selected repair isolated from the other
model's decisions, while a user can leave Restore off when its changes do
not help. Match levels and audition the recording in the app before applying
the settings to a batch.
[Validation measurements](benchmarks/m2-max-demucs-pipeline-2026-12-04.json)
