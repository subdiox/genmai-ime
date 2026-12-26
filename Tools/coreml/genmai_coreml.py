"""Export Genmai v2's BERT scorer and its native lexical ranker tables.

python Tools/coreml/genmai_coreml.py <v2 checkpoint> <output directory>
The archive is deliberately incompatible with the Genmai 1.x installer.
"""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import zipfile

import coremltools as ct
import numpy as np
import torch
import torch.nn.functional as F
from safetensors.torch import load_file


class Scorer(torch.nn.Module):
    def __init__(self, weights):
        super().__init__()
        self.weights = weights

    def forward(self, inputs):
        # One input keeps all three sequence lengths synchronized on iOS 18.
        ids, segments = inputs[0], inputs[1]
        n = ids.shape[1]
        weights = self.weights

        def norm(x, name):
            return F.layer_norm(x, (768,), weights[name + ".weight"], weights[name + ".bias"], 1e-12)

        def linear(x, name):
            return F.linear(x, weights[name + ".weight"], weights[name + ".bias"])

        def heads(x, name):
            return linear(x, name).reshape(32, n, 12, 64).transpose(1, 2)

        emb = "base.embeddings."
        x = F.embedding(ids, weights[emb + "word_embeddings.weight"])
        x = x + F.embedding(segments, weights[emb + "token_type_embeddings.weight"])
        x = norm(x + weights[emb + "position_embeddings.weight"][:n], emb + "LayerNorm")
        mask = (ids == 0).float()[:, None, None, :] * -10000
        for i in range(12):
            layer = f"base.encoder.layer.{i}."
            attn = layer + "attention."
            q, k, v = (heads(x, attn + "self." + s) for s in ("query", "key", "value"))
            p = torch.softmax((q * 0.125) @ k.transpose(-1, -2) + mask, -1)
            h = (p @ v).transpose(1, 2).reshape(32, n, 768)
            x = norm(x + linear(h, attn + "output.dense"), attn + "output.LayerNorm")
            h = F.gelu(linear(x, layer + "intermediate.dense"))
            x = norm(x + linear(h, layer + "output.dense"), layer + "output.LayerNorm")
        return F.linear(x[:, 0], weights["head.weight"]).flatten()


def export(src, dst):
    manifest = json.loads((src / "model.json").read_text())
    for name in ("config.json", "vocab.txt", "relwords.json", "model.safetensors"):
        with (src / name).open("rb") as f:
            if hashlib.file_digest(f, "sha256").hexdigest() != manifest["sha256"][name]:
                raise ValueError(f"Bad checksum for {name}")
    weights = load_file(src / "model.safetensors")
    dst.mkdir(parents=True, exist_ok=True)
    # Sorted int64 keys followed by float32 scores. Swift memory maps this file.
    keys = weights.pop("keys")
    values = weights.pop("lex.weight").flatten()
    if keys.shape != values.shape or not torch.all(keys[1:] > keys[:-1]):
        raise ValueError("Invalid lexical table")
    with (dst / "lex.bin").open("wb") as f:
        keys.numpy().astype("<i8").tofile(f)
        values.numpy().astype("<f4").tofile(f)
    spec = dict(format="genmai-bert-2", version=manifest["version"], entries=len(keys),
                shortlist=weights.pop("shortlist.weight").flatten().tolist(),
                combine=weights.pop("combine.weight").flatten().tolist())
    (dst / "genmai_coreml.json").write_text(json.dumps(spec, indent=2))
    for name in ("config.json", "vocab.txt", "relwords.json"):
        shutil.copyfile(src / name, dst / name)
    model = Scorer(weights).eval()
    sample = torch.ones(2, 32, 32, dtype=torch.int32)
    traced = torch.jit.trace(model, sample, check_trace=False)
    shapes = ct.EnumeratedShapes(shapes=[(2, 32, n) for n in (16, 32, 64)], default=(2, 32, 32))
    ml = ct.convert(traced, inputs=[ct.TensorType(name="tokens", shape=shapes, dtype=np.int32)],
                    outputs=[ct.TensorType(name="scores", dtype=np.float32)],
                    minimum_deployment_target=ct.target.iOS18, compute_precision=ct.precision.FLOAT16,
                    skip_model_load=True)
    package = dst / "genmai.mlpackage"
    ml.author = "subdiox"
    ml.license = "CC BY-SA 4.0"
    ml.short_description = "Genmai v2 BERT candidate scorer converted from subdiox/genmai-90M"
    ct.utils.materialize_dynamic_shape_mlmodel(ml, {("main" if n==32 else f"score{n}"): {"tokens": (2,32,n)} for n in [32,16,64]}, str(package))
    with zipfile.ZipFile(dst / "model-bert-coreml.zip", "w", zipfile.ZIP_STORED) as archive:
        for path in [dst / "genmai_coreml.json", dst / "lex.bin", *sorted(package.rglob("*"))]:
            if path.is_file():
                archive.write(path, path.relative_to(dst))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("src", type=Path)
    parser.add_argument("dst", type=Path)
    args = parser.parse_args()
    export(args.src, args.dst)
