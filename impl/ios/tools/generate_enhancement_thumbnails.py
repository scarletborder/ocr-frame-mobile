"""Generate bundled preset samples from one test page and real DocRes weights.

Requires Pillow, NumPy and ONNX Runtime. Pillow approximates the traditional
GPU filters; the two AI presets use the same prompts and tile bounds as the app.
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


def _luma(rgb: np.ndarray) -> np.ndarray:
    return rgb[..., 0] * 0.2126 + rgb[..., 1] * 0.7152 + rgb[..., 2] * 0.0722


def modern_metal(image: Image.Image) -> Image.Image:
    """Approximate the iOS Metal shadow-removal operator for the preset thumbnail."""
    rgb = np.asarray(image).astype(np.float32) / 255.0
    background = np.asarray(image.filter(ImageFilter.GaussianBlur(10))).astype(np.float32) / 255.0
    background_luma = np.maximum(_luma(background), 0.04)
    luma = _luma(rgb)

    hi = rgb.max(axis=-1)
    lo = rgb.min(axis=-1)
    saturation = (hi - lo) / np.maximum(hi, 0.001)
    colorful = np.clip((saturation - 0.25) / (0.6 - 0.25), 0.0, 1.0)
    colorful = colorful * colorful * (3.0 - 2.0 * colorful)
    ink = np.clip((background_luma - luma) / np.maximum(background_luma, 0.08), 0.0, 1.0)
    protect = np.clip(np.maximum(ink * 0.7, colorful * 0.8), 0.0, 1.0)

    gain = np.clip(1.0 / background_luma, 0.85, 2.2)
    gain_amount = 1.0 + (gain - 1.0) * 0.95
    gain_amount = gain_amount * (1.0 - protect) + protect

    paper = background / np.maximum(background_luma, 0.05)[..., None]
    paper_gain = np.clip(1.0 / np.maximum(paper, 0.2), 0.75, 1.35)
    balance = 1.0 + (paper_gain - 1.0) * (1.0 - protect)[..., None]
    output = rgb * balance

    balanced_luma = _luma(output)
    lifted = np.clip(balanced_luma * gain_amount, 0.0, 1.0)
    output = output + (lifted - balanced_luma)[..., None]

    output_luma = _luma(output)[..., None]
    output = output_luma + (output - output_luma) * 1.04
    output = (output - 0.5) * 1.06 + 0.5 + 0.01
    return Image.fromarray(np.clip(output * 255, 0, 255).astype(np.uint8))


def deep_rescue_metal(image: Image.Image) -> Image.Image:
    """Approximate the iOS Metal luminance Laplacian + local-contrast operator."""
    rgb = np.asarray(image).astype(np.float32) / 255.0
    luma = _luma(rgb)
    background = np.asarray(image.filter(ImageFilter.GaussianBlur(12))).astype(np.float32) / 255.0
    low = np.clip(luma - _luma(background), -0.3, 0.3)
    padded = np.pad(luma, 1, mode="edge")
    laplacian = 4.0 * luma - (padded[:-2, 1:-1] + padded[2:, 1:-1]
                              + padded[1:-1, :-2] + padded[1:-1, 2:])
    high = np.sign(laplacian) * np.maximum(np.abs(laplacian) - 0.015, 0.0)
    output = rgb + high[..., None] * 0.35 + low[..., None] * 0.2
    output = (output - 0.5) * 1.10 + 0.5 + 0.015
    return Image.fromarray(np.clip(output * 255, 0, 255).astype(np.uint8))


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
    write_asset(args.catalog, "modern-metal", modern_metal(original))
    write_asset(args.catalog, "deep-rescue-metal", deep_rescue_metal(original))
    mono = ImageOps.grayscale(modern_metal(original)).convert("RGB")
    mono = ImageEnhance.Contrast(mono).enhance(1.3).point(lambda channel: channel + 8)
    write_asset(args.catalog, "crisp-bw", mono)
    write_asset(args.catalog, "archival", original.point(lambda channel: channel + 5))
    for name, task in (("modern", "appearance"), ("deep-rescue", "deblurring")):
        enhanced = run_docres(session, bgr, task)
        write_asset(args.catalog, name, Image.fromarray(enhanced[:, :, ::-1]))
        print(f"{name}: real DocRes {task}, {enhanced.shape[1]}x{enhanced.shape[0]}", flush=True)


if __name__ == "__main__":
    main()
