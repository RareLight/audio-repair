from math import ceil
from pathlib import Path

import numpy as np
import soundfile as sf
from numpy.lib.stride_tricks import sliding_window_view


MAX_CUT_DB = 3.0
MAX_SUSTAINED_CUT_DB = 2.0
SHORT_EVENT_SECONDS = 0.18
SUSTAINED_EVENT_SECONDS = 2.0
FLANK_SECONDS = 0.45
SPECTRAL_BATCH = 128


def _runs(mask: np.ndarray) -> np.ndarray:
    return np.flatnonzero(np.diff(mask, prepend=False, append=False)).reshape(-1, 2)


def _event_reductions(
    power: np.ndarray, frequencies: np.ndarray, valid: np.ndarray, hop_seconds: float,
) -> np.ndarray:
    """Return the cut in dB at each spectrogram frame."""
    sibilant = power[:, (frequencies >= 4500) & (frequencies < 10000)]
    mid = power[:, (frequencies >= 300) & (frequencies < 3400)].sum(axis=1)
    lower = power[:, (frequencies >= 3000) & (frequencies < 4200)].mean(axis=1)
    upper = power[:, (frequencies >= 10500) & (frequencies < 16000)].mean(axis=1)
    ess = sibilant.sum(axis=1)

    # Allow the voiced energy to be on either side of an unvoiced consonant.
    vicinity = ceil(0.045 / hop_seconds)
    nearby_mid = sliding_window_view(np.pad(mid, vicinity, mode="edge"), 2 * vicinity + 1).max(axis=1)
    ratio_db = 10 * np.log10((ess + 1e-12) / (nearby_mid + 1e-12))
    # Extend real ratios at file edges so zero padding cannot create a false rise.
    ratio_db = np.pad(ratio_db[valid], (int(valid.argmax()), int(valid[::-1].argmax())), mode="edge")
    radius = ceil(0.24 / hop_seconds)
    history = sliding_window_view(np.pad(ratio_db, radius, mode="edge"), 2 * radius + 1)
    excess_db = ratio_db - np.median(history, axis=1)

    mid_present = valid & (nearby_mid >= 1e-6)
    spectral_match = (mid_present & (ess >= 1e-5) & (ratio_db >= -15)
                      & (sibilant.mean(axis=1) >= 2.5 * np.maximum(lower, upper))
                      & (sibilant.max(axis=1) < 0.23 * ess))
    reductions = np.zeros(len(power))
    for first, last in _runs(spectral_match & (excess_db >= 6)):
        if 0.025 <= (last - first) * hop_seconds <= SHORT_EVENT_SECONDS:
            reductions[first:last] = np.minimum(MAX_CUT_DB, 0.55 * (excess_db[first:last] - 5))

    # A long event fills the short median window. Compare it to the audio around it instead.
    sustained = spectral_match.copy()
    for first, last in _runs(~spectral_match):
        if first > 0 and last < len(power) and (last - first) * hop_seconds <= 0.06:
            sustained[first:last] = True
    flank = ceil(FLANK_SECONDS / hop_seconds)
    guard = ceil(0.035 / hop_seconds)
    for first, last in _runs(sustained):
        duration = (last - first) * hop_seconds
        # Allow one analysis window of duration error from the Hann taper at the ends.
        if not SHORT_EVENT_SECONDS < duration <= SUSTAINED_EVENT_SECONDS + 4 * hop_seconds:
            continue
        before = slice(max(0, first - guard - flank), max(0, first - guard))
        after = slice(last + guard, last + guard + flank)
        left = ratio_db[before][mid_present[before]]
        right = ratio_db[after][mid_present[after]]
        if min(len(left), len(right)) < ceil(flank / 2):
            continue
        background = max(np.median(left), np.median(right))
        excess = ratio_db[first:last] - background
        if np.quantile(excess, 0.2) >= 6:
            reductions[first:last] = min(MAX_SUSTAINED_CUT_DB, 0.4 * (np.median(excess) - 5))

    radius = ceil(0.015 / hop_seconds)
    smooth = np.hanning(2 * radius + 1)
    return np.convolve(reductions, smooth / smooth.sum(), mode="same")


def _spectral_power(windows: np.ndarray, taper: np.ndarray, bins: int, scale: float) -> np.ndarray:
    power = np.empty((len(windows), bins))
    for first in range(0, len(windows), SPECTRAL_BATCH):
        batch = slice(first, first + SPECTRAL_BATCH)
        spectrum = np.fft.rfft(windows[batch] * taper, axis=-1)[..., :bins]
        # Pool power so opposite polarity between channels cannot hide a band.
        power[batch] = np.mean(np.abs(spectrum)**2, axis=1) * scale
    return power


def deess(source_path: Path, output_path: Path, keep_start: int, keep_frames: int, *, format: str = "WAV") -> int:
    """Render linked split-band cuts and count the passages in the delivered interval."""
    with sf.SoundFile(str(source_path)) as source:
        rate = source.samplerate
        # The spectral test needs bins above the sibilance band for comparison.
        if rate < 24000:
            return 0
        size = 2 ** round(np.log2(rate * 0.022))
        hop = size // 4
        block = round(4 * rate / hop) * hop
        # Include a complete event and its background even when it straddles a block edge.
        context = ceil((SUSTAINED_EVENT_SECONDS + FLANK_SECONDS + 0.15) * rate / hop) * hop
        frequencies = np.fft.rfftfreq(size, 1 / rate)
        bins = int(np.searchsorted(frequencies, 16000))
        taper = np.hanning(size + 1)[:-1]
        power_scale = 2 / (size * np.sum(taper**2))
        # The squared periodic Hann windows sum to 1.5 at fourfold overlap.
        synthesis = taper[:, None] / 1.5
        # A soft band edge keeps the low mids and the top octave out of the cut.
        band = np.clip((frequencies - 3750) / 1250, 0, 1) * np.clip((12000 - frequencies) / 2500, 0, 1)

        events, previous = 0, False
        # A frame centered just outside a preview can still affect its edge samples.
        first_kept_center = max(0, keep_start - size // 2 + 1)
        last_kept_center = min(source.frames, keep_start + keep_frames + size // 2)
        with sf.SoundFile(str(output_path), "x", samplerate=rate, channels=source.channels,
                          format=format, subtype="FLOAT") as output:
            for start in range(0, source.frames, block):
                end = min(start + block, source.frames)
                first_center = start - context
                last_center = ceil(end / hop) * hop + context
                centers = np.arange(first_center, last_center + 1, hop)
                read_start, read_end = first_center - size // 2, last_center + size // 2
                source.seek(max(0, read_start))
                audio = source.read(min(source.frames, read_end) - max(0, read_start),
                                    dtype="float32", always_2d=True)
                audio = np.pad(audio, ((max(0, -read_start), max(0, read_end - source.frames)), (0, 0)))
                windows = sliding_window_view(audio, size, axis=0)[::hop]
                power = _spectral_power(windows, taper, bins, power_scale)
                reductions = _event_reductions(power, frequencies[:bins],
                                               (centers >= 0) & (centers < source.frames),
                                               hop / rate)
                delivered = reductions[(centers >= max(start, first_kept_center))
                                       & (centers < min(end, last_kept_center))] > 0
                if len(delivered):
                    events += np.count_nonzero(delivered & ~np.r_[previous, delivered[:-1]])
                    previous = delivered[-1]

                selected = np.flatnonzero((reductions > 0) & (centers + size // 2 > start)
                                          & (centers - size // 2 < end))
                crop = slice(start - read_start, end - read_start)
                if len(selected):
                    delta = np.zeros(audio.shape)
                    for first in range(0, len(selected), SPECTRAL_BATCH):
                        batch = selected[first:first + SPECTRAL_BATCH]
                        gains = (10 ** (-reductions[batch, None] / 20) - 1) * band
                        spectrum = np.fft.rfft(windows[batch] * taper, axis=-1)
                        correction = np.fft.irfft(spectrum * gains[:, None, :], n=size, axis=-1)
                        for index, window in zip(batch, correction):
                            offset = index * hop
                            delta[offset:offset + size] += window.T * synthesis
                    output.write(audio[crop] + delta[crop])
                else:
                    output.write(audio[crop])
    return int(events)
