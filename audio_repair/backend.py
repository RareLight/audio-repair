import contextlib
import io
import sys
import warnings
from pathlib import Path
from typing import Callable

from .apollo_checkpoint import (
    CHECKPOINT_REPO, CHECKPOINT_REVISION, CHECKPOINT_SHA256, CheckpointError,
    verified_checkpoint as _verified_checkpoint,
)
from .media import RepairError
from .planner import CHUNK_BATCH_SIZE, CHUNK_SECONDS, CONTEXT_SECONDS, OVERLAP_SECONDS


def verified_checkpoint() -> Path:
    try:
        return _verified_checkpoint(CHECKPOINT_REPO, CHECKPOINT_REVISION, CHECKPOINT_SHA256)
    except CheckpointError as exc:
        raise RepairError(str(exc)) from exc


def repair(
    input_wav: Path, output_wav: Path, device: str, *,
    chunk_progress: Callable[[int, int], None] | None = None,
    verbose: bool = False,
) -> str:
    checkpoint = verified_checkpoint()
    try:
        output = sys.stderr if verbose else io.StringIO()
        with contextlib.redirect_stdout(output), warnings.catch_warnings():
            if not verbose:
                # PyTorch's internal MPS FFT output buffer warning from issue #174003.
                warnings.filterwarnings(
                    "ignore", message=r"An output with one or more elements was resized since it had shape \[\]",
                    category=UserWarning, module=r"^(torch\.functional|look2hear\.models\.apollo)$",
                )
            from inference import run_inference
            return str(run_inference(
                input_wav, output_wav, checkpoint, requested_device=device,
                chunk_seconds=CHUNK_SECONDS, overlap_seconds=OVERLAP_SECONDS,
                chunk_pad_seconds=CONTEXT_SECONDS, chunk_batch_size=CHUNK_BATCH_SIZE,
                chunk_progress=chunk_progress,
            ))
    except (ImportError, OSError, ValueError, RuntimeError) as exc:
        raise RepairError(f"Apollo inference failed: {exc}") from exc
