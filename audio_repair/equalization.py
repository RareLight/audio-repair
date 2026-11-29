from dataclasses import dataclass
from pathlib import Path

import numpy as np
import soundfile as sf


@dataclass(frozen=True)
class EqBand:
    frequency: float
    gain_db: float
    q: float

    def ffmpeg_filter(self) -> str:
        return (f"equalizer=f={self.frequency:.6f}:width_type=q:w={self.q:g}:"
                f"g={self.gain_db:g}:precision=f64")


def analyze(path: Path, start: int, frames: int) -> tuple[EqBand, ...]:
    """Fit linked, static bell filters from persistent local spectral deviations."""
    with sf.SoundFile(str(path)) as source:
        rate = source.samplerate
        # About 170 ms at 44.1/48 kHz, with enough bins for low-frequency bands.
        fft_size = 2 ** round(np.log2(rate * 0.17))
        window_count = min(12, frames // (3 * fft_size))
        if window_count < 3:
            return ()
        window_frames = min(2 * rate, frames // window_count)
        offsets = np.linspace(start, start + frames - window_frames, window_count, dtype=int)
        centers = 31.25 * 2 ** (np.arange(28) / 3)  # Third-octave centers through 16 kHz.
        centers = centers[centers * 2 ** (1 / 6) <= rate * 0.45]
        if len(centers) < 5:
            return ()
        bins = np.fft.rfftfreq(fft_size, 1 / rate)
        edges = np.r_[centers / 2 ** (1 / 6), centers[-1] * 2 ** (1 / 6)]
        boundaries = np.searchsorted(bins, edges)
        # Discard bands with too few FFT bins to estimate local energy.
        first = np.flatnonzero(np.diff(boundaries) >= 2)
        if not len(first):
            return ()
        centers = centers[first[0]:]
        boundaries = boundaries[first[0]:]
        taper = np.hanning(fft_size)[:, None]
        levels, spectra = [], []
        for offset in offsets:
            source.seek(int(offset))
            audio = source.read(window_frames, dtype="float32", always_2d=True)
            levels.append(float(np.mean(np.square(audio, dtype=np.float64))))
            power = np.zeros(len(bins))
            for frame in range(0, len(audio) - fft_size + 1, fft_size // 2):
                spectrum = np.fft.rfft(audio[frame:frame + fft_size] * taper, axis=0)
                # Pool channel powers so opposite polarity cannot cancel a band.
                power += np.mean(np.abs(spectrum) ** 2, axis=1)
            powers = np.add.reduceat(power[:boundaries[-1]], boundaries[:-1])
            spectra.append(10 * np.log10(np.maximum(powers / np.diff(boundaries), 1e-30)))

    active = np.asarray(levels) >= max(1e-7, np.quantile(levels, 0.75) / 1000)
    if active.sum() < 3:
        return ()
    spectra = np.asarray(spectra)[active]
    candidates = []
    floor = spectra.max(axis=1) - 32
    for index in range(2, len(centers) - 2):
        frequency = float(centers[index])
        if not 90 <= frequency <= 7100:
            continue
        left, middle, right = spectra[:, [index - 2, index, index + 2]].T
        # Interpolate between equally spaced log-frequency anchors to retain broad spectral tilt.
        deviation = middle - (left + right) / 2
        supported = np.minimum(left, right) >= floor
        # Require prominence on both sides to reduce false peaks near deep dips.
        peak = supported & (middle > np.maximum(left, right) + 2.5)
        dip = (supported & (middle < np.minimum(left, right) - 2.5)
               & (middle >= floor) & (deviation >= -12))
        cut_score = np.quantile(np.where(peak, deviation, 0), 0.25, method="lower")
        boost_score = np.quantile(np.where(dip, -deviation, 0), 0.25, method="lower")
        if cut_score >= 3:
            candidates.append((cut_score, EqBand(frequency, round(-min(3, cut_score * 0.5), 1), 1.6)))
        elif boost_score >= 4.5:
            candidates.append((boost_score - 2, EqBand(frequency, round(min(1, boost_score * 0.2), 1), 1.2)))

    selected = []
    for _, band in sorted(candidates, key=lambda candidate: candidate[0], reverse=True):
        if any(max(band.frequency, other.frequency) / min(band.frequency, other.frequency) < 2
               for other in selected):
            continue
        if band.gain_db > 0 and any(other.gain_db > 0 for other in selected):
            continue
        selected.append(band)
        if len(selected) == 3:
            break
    return tuple(sorted(selected, key=lambda band: band.frequency))
