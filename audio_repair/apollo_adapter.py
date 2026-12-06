"""Private model host. The Swift worker owns media, chunk placement and overlap-add."""

import contextlib
import json
import os
import sys
import warnings
from pathlib import Path

from .apollo_checkpoint import CHECKPOINT_REPO, CHECKPOINT_REVISION, CHECKPOINT_SHA256, verified_checkpoint


def run(source: Path, target: Path, schedule: Path):
    import torch
    import torch.nn.functional as functional

    from look2hear.models import BaseModel

    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    checkpoint = verified_checkpoint(CHECKPOINT_REPO, CHECKPOINT_REVISION, CHECKPOINT_SHA256)
    print("device=" + str(device), flush=True)
    with (contextlib.redirect_stdout(sys.stderr), warnings.catch_warnings(), torch.inference_mode(),
          source.open("rb") as pcm, target.open("xb") as output, schedule.open() as requests):
        warnings.filterwarnings(
            "ignore", message=r"An output with one or more elements was resized since it had shape \[\]",
            category=UserWarning, module=r"^(torch\.functional|look2hear\.models\.apollo)$",
        )
        model = BaseModel.from_pretrain(str(checkpoint), sr=44_100, win=20, feature_dim=256, layer=6)
        model = model.to(device).eval()
        frames = os.fstat(pcm.fileno()).st_size // 8
        for index, line in enumerate(requests):
            row = json.loads(line)
            start, length, leading, kept = [row[key] for key in ("start", "length", "leading", "kept")]
            if not (0 <= start < frames and 442 <= length <= 352_800 and 0 < kept <= length
                    and 0 <= leading <= length - kept and start + leading + kept <= frames):
                raise ValueError("Invalid Apollo input bounds")
            pcm.seek(start * 8)
            count = min(length, frames - start)
            contents = bytearray(pcm.read(count * 8))
            if len(contents) != count * 8:
                raise OSError("Apollo PCM input ended early")
            audio = torch.frombuffer(contents, dtype=torch.float32).reshape(-1, 2).T.unsqueeze(0).contiguous()
            if count < length:
                audio = functional.pad(audio, (0, length - count))
            prediction = model(audio.to(device)).detach().to("cpu")
            if prediction.ndim != 3 or prediction.shape[:2] != (1, 2) or prediction.shape[-1] < length:
                raise RuntimeError("Apollo returned an invalid tensor shape")
            chunk = prediction[0, :, leading:leading + kept].T.contiguous().numpy()
            output.write(memoryview(chunk).cast("B"))
            print(f"chunk={index + 1}", file=sys.__stdout__, flush=True)


def main():
    try:
        run(*(Path(value) for value in sys.argv[1:]))
    except Exception as exc:
        print(f"Apollo inference failed: {exc}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
