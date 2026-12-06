"""Provision the macOS Apollo model assets from the pinned official checkpoint."""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import warnings

import coremltools as ct
import numpy as np
import torch
from torch import nn


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from audio_repair.apollo_checkpoint import (  # noqa: E402
    CHECKPOINT_REPO, CHECKPOINT_REVISION, CHECKPOINT_SHA256, verified_checkpoint,
)
from look2hear.models import BaseModel  # noqa: E402


class SpectralApollo(nn.Module):
    """Export the learned network with ordinary Float32 tensors on both sides."""

    def __init__(self, model):
        super().__init__()
        self.encoder = model.BN
        self.body = model.net
        self.decoder = model.output
        self.widths = tuple(int(width) for width in model.band_width)
        self.eps = model.eps

    def forward(self, real, imaginary):
        bands = []
        start = 0
        for width, encoder in zip(self.widths, self.encoder):
            band_re = real[:, start:start + width]
            band_im = imaginary[:, start:start + width]
            power = (band_re.square() + band_im.square()).sum(dim=1, keepdim=True).add(self.eps).sqrt()
            bands.append(encoder(torch.cat([band_re / power, band_im / power, power.log()], dim=1)))
            start += width

        features = self.body(torch.stack(bands, dim=1))
        out_re, out_im = [], []
        for index, (width, decoder) in enumerate(zip(self.widths, self.decoder)):
            band = decoder(features[:, index]).reshape(real.shape[0], 2, width, real.shape[-1])
            out_re.append(band[:, 0])
            out_im.append(band[:, 1])
        return torch.stack([torch.cat(out_re, dim=1), torch.cat(out_im, dim=1)], dim=1)


def prepare(destination):
    if destination.exists():
        files = ("ApolloFixed.mlmodelc", "ApolloShort.mlmodelc", "hann.f32")
        if all(destination.joinpath(name).exists() for name in files):
            print(f"Apollo assets already installed at {destination}")
            return
        raise SystemExit(f"Incomplete Apollo model directory. Choose an empty destination: {destination}")

    checkpoint = verified_checkpoint(CHECKPOINT_REPO, CHECKPOINT_REVISION, CHECKPOINT_SHA256)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="apollo-coreml-", dir=destination.parent) as temporary:
        folder = Path(temporary)
        staged = folder / "compiled"
        staged.mkdir()
        torch.set_num_threads(6)
        with torch.no_grad(), warnings.catch_warnings():
            warnings.simplefilter("ignore", category=torch.jit.TracerWarning)
            apollo = BaseModel.from_pretrain(str(checkpoint), sr=44_100, win=20, feature_dim=256, layer=6).eval()
            assert (apollo.win, apollo.stride, sum(apollo.band_width)) == (882, 441, 442)
            torch.hann_window(apollo.win).numpy().astype("<f4").tofile(staged / "hann.f32")
            example = torch.zeros(2, 442, 9, dtype=torch.float32)
            trace = torch.jit.trace(SpectralApollo(apollo).eval(), (example, example), check_trace=False).eval()
            variants = [("ApolloFixed", 801), ("ApolloShort", ct.RangeDim(lower_bound=2, upper_bound=601, default=9))]
            for name, frames in variants:
                inputs = [ct.TensorType(name=component, shape=(2, 442, frames), dtype=np.float32)
                          for component in ("real", "imaginary")]
                model = ct.convert(trace, inputs=inputs, outputs=[ct.TensorType(name="spectrum", dtype=np.float32)],
                                   convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
                                   compute_precision=ct.precision.FLOAT32, skip_model_load=True)
                model.short_description = "Apollo spectral inference for Audio Repair"
                model.author = "Apollo by Kai Li and Yi Luo (Look2Hear), converted for Audio Repair"
                model.license = "CC BY-SA 4.0 — https://huggingface.co/JusperLee/Apollo"
                model.user_defined_metadata.update(checkpoint_revision=CHECKPOINT_REVISION,
                                                   checkpoint_sha256=CHECKPOINT_SHA256,
                                                   torch_version=str(torch.__version__))
                package = folder / f"{name}.mlpackage"
                model.save(str(package))
                subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(staged)], check=True)
        # Publish both compiled models and the exact reference window together.
        os.rename(staged, destination)
    print(f"Installed Apollo assets at {destination}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "models" / "apollo-coreml-v1")
    prepare(parser.parse_args().output.resolve())
