# macOS workflow implementation checklist

The queue stays on the left, the recording and transport stay in the center, and preview and export status stay in the fixed footer. These changes cover audition, plot selection, delivery, and access to detailed repair settings.

## 1. Make settings comparison visible

- [x] Put **Compare Settings** on the transport beside the audition and preview actions. Keep it disabled until an aligned, current preview is available and the recording can be edited. Remove the duplicate Playback Options menu entry.
- [x] Show **Use B Settings** and **Cancel Comparison** in the same transport area while comparing. Keep the recipe editor’s A/B context visible and leave level matching, passage length, and unaligned-take playback in Playback Options.
- [x] Wrap the transport by control group on narrow windows. Reserve stable space for the render and cancel label changes so background processing does not move the editor.
- [x] Verify that a comparison can be started with the visible button, survives a passage change, and applies or cancels B through the existing model. Confirm finished recordings still offer their existing playback actions.

## 2. Group the preview display modes

- [x] Replace the individual plot buttons with a native segmented picker labeled **Preview Display**, with **Timeline**, **Waveform**, and **Spectrogram** segments.
- [x] Keep the existing display preference and artwork keys. The picker follows the visible preview passage, requests artwork for the active take and selected mode, and exposes the selected segment to VoiceOver.
- [x] Verify that changing display modes preserves audition and seek behavior, plot zoom and reset work, and visible artwork hands progress back to the fixed footer correctly.

## 3. Put timing recovery next to delivery

- [x] Make **Delivery** own the format, output path, attenuation option, and MKV timing recovery. Keep the summary and disclosure left-aligned.
- [x] When MKV has a repairable timing warning, show the warning and its override directly under the Delivery summary even when delivery options are collapsed. Show start mismatch and sample-clock discontinuity once each when both apply. Keep the option inside expanded delivery settings for MKV without a known timing warning.
- [x] Keep the override off by default and preserve the saved value, eligibility rules, supported repair paths, and disabled state for frozen items. Audio-only delivery hides the MKV override. Keep other failures visible.
- [x] Verify that enabling the override unblocks both a start-offset fixture and a discontinuity fixture, that disabling it restores the block in the start-offset case, and that both opted-in queued exports succeed.

## 4. Add a repair inspector for wide windows

- [x] Add a **Repair Inspector** toolbar toggle for recordings with editable repair settings when the window is at least 1,240 points wide. Keep the inspector closed initially and use SwiftUI’s native trailing inspector.
- [x] Keep the common repair toggles inline. When the inspector is open, place Repair Strength, Stem Balance, Manual EQ, noise reduction amount, and reference/profile controls in the inspector. Keep the track selector, comparison context, repair report, and delivery inline.
- [x] Share the recipe and disclosure state between both layouts. Closing the inspector or narrowing the window returns advanced controls inline with current values and expansion state. Resizing back to a wide window restores the open inspector within the same window session.
- [x] Preserve automatic preview, draft B editing, reset gestures and accessibility actions, and frozen-recording behavior. Let the inspector scroll independently. The main detail still scrolls from the footer, and the wheel still zooms a plot under the pointer.
- [x] Verify wide and narrow layouts, independent inspector scrolling, and automatic preview after an inspector edit. The UI test confirmed that the gain and disclosure survive shrinking, widening, and closing the inspector.

## 5. Validate

- [x] Build the macOS app and test bundles. All 31 Swift core tests and both focused worker timing regressions passed.
- [x] Run the macOS workflow tests. Eleven tests passed in the full run. The inspector passed on a focused rerun after correcting the test's handling of the slider accessibility value. The hover screenshot showed the full sample-clock step, and Xcode observed the queue bar advance during decoding.
