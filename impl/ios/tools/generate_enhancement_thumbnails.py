"""Generate bundled preset samples from one test page and real DocRes weights.

Requires Pillow, NumPy and ONNX Runtime. Pillow approximates the Core Image
filters; the two AI presets use the same prompts and tile bounds as the app.
"""

import argparse
import json
from pathlib import Path

import numpy as np
from PIL import Image, ImageEnhance, ImageFilter, ImageOps

from pipeline_reference import docres_session, run_docres


def write_asset(catalog: Path, name: str, image: Image.Image) -> None:
    asset = catalog / f"enhance-{name}.imageset"
    asset.mkdir(parents=True, exist_ok=True)
    ImageOps.fit(image, (240, 160), Image.Resampling.LANCZOS).save(
        asset / "preview.jpg", quality=90, optimize=True
    )
    contents = {"images": [{"filename": "preview.jpg", "idiom": "universal"}],
                "info": {"author": "xcode", "version": 1}}
    (asset / "Contents.json").write_text(json.dumps(contents, indent=2) + "\n", encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", required=True, type=Path)
    parser.add_argument("--docres", required=True, type=Path)
    parser.add_argument("--catalog", type=Path, default=Path(__file__).resolve().parents[1] /
                        "VLOCR" / "Resources" / "EnhancementSamples.xcassets")
    args = parser.parse_args()

    with Image.open(args.image) as source:
        original = ImageOps.exif_transpose(source).convert("RGB")
    bgr = np.asarray(original)[:, :, ::-1]
    session = docres_session(str(args.docres))
    args.catalog.mkdir(parents=True, exist_ok=True)
    (args.catalog / "Contents.json").write_text('{"info":{"author":"xcode","version":1}}\n', encoding="utf-8")

    write_asset(args.catalog, "original", original)
    classical = ImageEnhance.Brightness(original).enhance(2**0.25).filter(ImageFilter.UnsharpMask(2, 50, 2))
    write_asset(args.catalog, "classical", classical)
    mono = ImageOps.grayscale(original).convert("RGB")
    mono = ImageEnhance.Contrast(mono).enhance(1.6).point(lambda channel: channel + 15)
    write_asset(args.catalog, "crisp-bw", mono)
    write_asset(args.catalog, "archival", original.point(lambda channel: channel + 5))
    for name, task in (("modern", "appearance"), ("deep-rescue", "deblurring")):
        enhanced = run_docres(session, bgr, task)
        write_asset(args.catalog, name, Image.fromarray(enhanced[:, :, ::-1]))
        print(f"{name}: real DocRes {task}, {enhanced.shape[1]}x{enhanced.shape[0]}", flush=True)


if __name__ == "__main__":
    main()
