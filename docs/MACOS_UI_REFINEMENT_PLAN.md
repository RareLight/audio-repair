# macOS UI refinement implementation plan

Keep the queue sidebar, the audio-only player, and the separate preview and whole-show export workflows. Preserve the current macOS deployment target, repair pipeline, delivery formats, and queue persistence.

## 1. Make Compare Settings predictable

1. Give the detail pane one repair editor. Bind it to the queued recipe in normal use and to the B draft in comparison, with an **Editing B** label and accessible take names.
2. Make **Use B Settings** apply the rendered B recipe independently of the selected listening take. Disable it until the current draft has rendered and while the item is locked. Give **Cancel Comparison** a separate action that restores the prior preview and leaves the queued recipe alone.
3. Preserve the B draft across jumps, scrubbing, and passage-length changes. Invalidate renders for the old passage. Render both settings for the new passage before restoring aligned switching. Keep a valid render of the queued settings when canceling if one exists for the current passage. Switching items ends the comparison. Resolve context-changing controls such as track and center-reference changes explicitly while comparing.
4. Check commit from A, cancel from B, edits after a render, moves while rendering, a new passage, and a locked queue item. A superseded render must never make stale settings eligible to save.

## 2. Keep playback and batch actions within reach

1. Pin the player above the scrolling recording controls. Keep the timeline, passage shortcuts, playback, take selector, and render action available while editing. Let long diagnostics scroll with the details.
2. Use a two-group SwiftUI `Layout` for the wide and two-row transport so both arrangements keep the same controls and focus. Use `ViewThatFits` for simple groups of secondary buttons. Keep the existing split view and minimum window dimensions.
3. Bound the destination label and status in the batch footer. Keep **Process** or **Stop Batch** visible while retaining the full folder name and status for inspection.

## 3. Reduce the number of open controls

1. Keep Restore, Balance, and Auto EQ visible. Put the four Demucs gain sliders and Reset inside **Stem Balance**, with a compact summary for neutral and adjusted settings. Keep every gain centered at +0 dB and apply the gains together in one separation pass as before.
2. Combine finished timing, peak worker RAM, and repair-stage results under **Run Details**. Continue to show the finished filename and delivery summary outside the disclosure.

## 4. Summarize the effective output destination

1. Put the output format and effective folder in the collapsed **Delivery** summary. Use the export precedence of an explicit per-item output path, then the queue destination, then the source folder. Make the full folder available on hover and through accessibility.
2. Keep format, filename, reset, and clipping protection inside Delivery. Show the exact path when a user chose a filename. Keep automatic names subject to the existing export naming and collision rules.
3. Check all three folder sources and ensure the summary follows format changes and clearing an explicit output.

## 5. Make finished playback recoverable beside Play

1. Keep the segmented Original and Finished control for aligned playback. If playback can only use individual takes, show the available take or takes and a visible **Retry Comparison** action. Surface **Locate Original…** or **Locate Output…** when the corresponding file needs to be found.
2. Preserve the current position and play or pause intent when switching to another available take or retrying. Use the same window and player for the aligned and single-take cases.
3. Check an aligned pair, unaligned available takes, each missing file, and recovery after relinking.

## Validation and handoff

- Run Swift unit tests and build the native Xcode app for Apple Silicon. Compile the GUI regression tests for the existing show workflow and the new comparison and fallback behavior.
- Validate the smallest window with the sidebar expanded, long filenames and folders, keyboard focus, and VoiceOver. Play while resizing and switching takes, edit a stem gain with playback in view, verify the destination, then move a finished output temporarily and test relinking. The app owner will run the interactive checks.

The arm64 Debug test build and all 20 Swift unit tests passed. The native worker integration test passed for aligned playback, two unaligned takes, either file missing, and recovery with the moved output path. The GUI tests compiled. Interactive layout, listening, and accessibility checks remain open.
