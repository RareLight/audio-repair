import hashlib
from pathlib import Path


CHECKPOINT_REPO = "JusperLee/Apollo"
CHECKPOINT_REVISION = "c68bd80fdd9c0d93d2f4a833cb154624f660a561"
CHECKPOINT_SHA256 = "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"


class CheckpointError(RuntimeError):
    pass


def verified_checkpoint(repo: str, revision: str, expected_digest: str) -> Path:
    try:
        from huggingface_hub import hf_hub_download
        from huggingface_hub.errors import LocalEntryNotFoundError

        kwargs = dict(repo_id=repo, filename="pytorch_model.bin",
                      revision=revision, token=False)
        try:
            path = Path(hf_hub_download(**kwargs, local_files_only=True))
        except LocalEntryNotFoundError:
            path = Path(hf_hub_download(**kwargs))
        digest = hashlib.sha256()
        with path.open("rb") as source:
            for block in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != expected_digest:
            raise CheckpointError(f"Official Apollo checkpoint checksum mismatch: {path}")
        return path
    except CheckpointError:
        raise
    except Exception as exc:
        raise CheckpointError(f"Could not obtain or verify the official Apollo checkpoint: {exc}") from exc

