from dataclasses import dataclass
from pathlib import Path

import numpy as np
import soundfile as sf
from numpy.lib.stride_tricks import sliding_window_view


MAX_CUT_DB = 3.0
STABLE_STEPS = 8  # Two seconds on a quarter-second grid.
AGREEMENT_DB = 0.85


@dataclass(frozen=True)
class BalanceCurve:
    centers: np.ndarray
    correction_db: np.ndarray  # Positive cuts the left channel. Negative cuts the right.
    fixed_db: float
    reference_used: bool
    available: bool = True

    def peak(self, start: int, frames: int) -> float:
        end = start + frames - 1
        edges = np.interp([start, end], self.centers, self.correction_db,
                          left=self.fixed_db, right=self.fixed_db)
        inside = self.correction_db[(self.centers > start) & (self.centers < end)]
        return float(max(np.abs(edges).max(), np.abs(inside).max(initial=0)))


def _measure(path: Path, start: int, frames: int) -> tuple[np.ndarray, np.ndarray]:
    """Measure interchannel level differences in four octave bands of shared sound."""
    with sf.SoundFile(str(path)) as source:
        rate = source.samplerate
        if rate < 10000 or frames < rate:
            return np.empty(0, dtype=int), np.empty((0, 4))
        step = round(rate / 4)
        offsets = np.arange(start, start + frames - rate + 1, step)
        differences = np.full((len(offsets), 4), np.nan)
        size = 2 ** round(np.log2(rate * 0.045))
        frequency = np.fft.rfftfreq(size, 1 / rate)
        edges = np.searchsorted(frequency, (250, 500, 1000, 2000, 4000))
        shared_band = slice(edges[0], edges[-1])
        taper = np.hanning(size)
        lag_limit = round(0.002 * rate)
        lags = np.arange(-lag_limit, lag_limit + 1)

        for row, offset in enumerate(offsets):
            source.seek(int(offset))
            audio = source.read(rate, dtype="float32", always_2d=True)
            if len(audio) != rate or np.min(np.mean(audio**2, axis=0)) < 1e-6:
                continue
            windows = sliding_window_view(audio, size, axis=0)[::size // 2]
            spectra = np.fft.rfft(windows * taper, axis=-1)
            powers = np.mean(np.abs(spectra)**2, axis=0)
            cross = np.mean(spectra[:, 0] * spectra[:, 1].conj(), axis=0)
            normalized = cross / np.maximum(np.sqrt(powers[0] * powers[1]), 1e-18)
            lag_spectrum = np.zeros_like(cross)
            lag_spectrum[shared_band] = normalized[shared_band] * np.abs(cross[shared_band])
            correlation = np.fft.irfft(lag_spectrum, n=size)[lags]
            lag = lags[correlation.argmax()]
            aligned = normalized * np.exp(2j * np.pi * frequency * lag / rate)
            good = (np.abs(normalized) >= 0.7) & (aligned.real >= 0.7 * np.abs(normalized))
            band_power = powers * good
            powers_by_band = np.add.reduceat(band_power[:, :edges[-1]], edges[:-1], axis=1)
            counts = np.add.reduceat(good[:edges[-1]].astype(int), edges[:-1])
            shared = np.min(powers_by_band, axis=0)
            power_floor = np.max(powers[:, shared_band])
            # Reject tonal leakage and bands too weak to describe the shared signal.
            usable = (counts >= 3) & (shared > power_floor * 10**-2.5)
            if usable.sum() >= 3:
                left, right = powers_by_band[:, usable]
                differences[row, usable] = 10 * np.log10(left / right)
    return offsets + rate // 2, differences


def _stable_reference(differences: np.ndarray) -> np.ndarray:
    """Keep bands with stable offsets and support throughout the selected period."""
    result = np.full(4, np.nan)
    minimum = max(STABLE_STEPS, int(np.ceil(0.75 * len(differences))))
    for index, band in enumerate(differences.T):
        active = band[np.isfinite(band)]
        if len(active) >= minimum and np.ptp(np.quantile(active, [0.1, 0.9])) <= 0.65:
            result[index] = np.median(active)
    return result


def _consensus(values: np.ndarray) -> np.ndarray:
    shifts = np.full(len(values), np.nan)
    for index in np.flatnonzero(np.isfinite(values).sum(axis=1) >= 3):
        bands = values[index, np.isfinite(values[index])]
        middle = np.median(bands)
        if np.max(np.abs(bands - middle)) <= AGREEMENT_DB:
            shifts[index] = middle
    return shifts


def _runs(mask: np.ndarray) -> np.ndarray:
    return np.flatnonzero(np.diff(mask, prepend=False, append=False)).reshape(-1, 2)


def estimate_balance(
    path: Path, frames: int, reference: tuple[Path, int, int] | None = None,
) -> BalanceCurve:
    centers, differences = _measure(path, 0, frames)
    fixed, reference_used = 0.0, False
    baseline = np.full(4, np.nan)
    if reference is not None:
        _, measured = _measure(*reference)
        baseline = _stable_reference(measured)
        absolute = _consensus(baseline[None, :])[0]
        if np.isfinite(absolute):
            reference_used = True
            fixed = float(absolute) if abs(absolute) >= 0.75 else 0.0

    first_dynamic, end_dynamic = 0, len(centers)
    if not reference_used:
        # Locate the first two-second plateau with common, stable band offsets.
        if len(differences) >= STABLE_STEPS:
            windows = sliding_window_view(differences, STABLE_STEPS, axis=0)
            stable = np.isfinite(windows).all(axis=2) & (np.ptp(windows, axis=2) <= 0.65)
            starts = np.flatnonzero(stable.sum(axis=1) >= 3)
            if len(starts):
                start = starts[0]
                baseline = np.median(windows[start], axis=1)
                baseline[~stable[start]] = np.nan
                first_dynamic = start + STABLE_STEPS

    residual = _consensus(differences - baseline)
    for first, last in _runs(~np.isfinite(residual)):
        if 0 < first and last < len(residual) and last - first <= 3:
            before, after = residual[first - 1], residual[last]
            if abs(before - after) <= 1:
                residual[first:last] = np.linspace(before, after, last - first + 2)[1:-1]

    if not reference_used:
        returns = _runs(np.abs(residual) <= 0.6)
        returns = returns[(returns[:, 0] >= first_dynamic) & (np.diff(returns, axis=1)[:, 0] >= STABLE_STEPS)]
        end_dynamic = int(returns[-1, 0]) if len(returns) else 0

    movement = np.zeros(len(residual))
    for sign in (-1, 1):
        for first, last in _runs(sign * residual >= 1):
            if first >= first_dynamic and last <= end_dynamic and last - first >= STABLE_STEPS:
                movement[first:last] = residual[first:last]
    initial, final = 0.0, 0.0
    if np.any(movement):
        kernel = np.hanning(5)  # Smooth across plus or minus half a second.
        movement = np.convolve(np.pad(movement, 2, mode="edge"), kernel / kernel.sum(), mode="valid")
        initial, final = movement[0], movement[-1]

    # Carry sustained evidence across the half-window at each file boundary.
    positions = np.r_[0, centers, frames]
    correction = np.clip(fixed + np.r_[initial, movement, final], -MAX_CUT_DB, MAX_CUT_DB)
    available = reference_used or bool(np.isfinite(residual).any())
    return BalanceCurve(positions, correction, float(np.clip(fixed, -MAX_CUT_DB, MAX_CUT_DB)),
                        reference_used, available)


def render_balance(source_path: Path, output_path: Path, curve: BalanceCurve, *, format: str = "WAV") -> None:
    with sf.SoundFile(str(source_path)) as source, sf.SoundFile(
        str(output_path), "x", samplerate=source.samplerate, channels=source.channels,
        format=format, subtype="FLOAT",
    ) as output:
        offset = 0
        for audio in source.blocks(blocksize=65536, dtype="float32", always_2d=True):
            positions = np.arange(offset, offset + len(audio))
            cut = np.interp(positions, curve.centers, curve.correction_db)
            audio[:, 0] *= 10 ** (-np.maximum(cut, 0) / 20)
            audio[:, 1] *= 10 ** (np.minimum(cut, 0) / 20)
            output.write(audio)
            offset += len(audio)
