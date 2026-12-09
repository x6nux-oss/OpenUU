import argparse
import json

from PIL import Image, ImageDraw, ImageFont
import numpy as np
import torch
from torch import nn
from torch.nn import functional as F


def examples(seed, count):
    rng = np.random.default_rng(seed)
    for _ in range(count):
        background = int(rng.integers(12, 244))
        image = Image.new("L", (128, 96), background)
        draw = ImageDraw.Draw(image)
        for _ in range(18):
            x, y = rng.integers([0, 0], [118, 88]).tolist()
            width, height = rng.integers([2, 2], [60, 24]).tolist()
            ink = int(rng.integers(5, 250))
            if rng.random() < 0.55:
                font = ImageFont.load_default(size=int(rng.integers(8, 24)))
                draw.text((x, y), rng.choice(["OpenUU", "File 123", "if (true)", "0.8x", "Aa æ⇒"]), fill=ink, font=font)
            elif rng.random() < 0.5:
                draw.line((x, y, x + width, y + height), fill=ink, width=int(rng.integers(1, 4)))
            else:
                draw.rectangle((x, y, x + width, y + height), outline=ink)
        low = image.resize((64, 48), Image.Resampling.LANCZOS)
        yield np.asarray(low), np.asarray(image)


def dataset(seed, count):
    low, target = zip(*examples(seed, count))
    return tuple(torch.tensor(np.stack(images), dtype=torch.float32).unsqueeze(1) / 255 for images in (low, target))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--channels", type=int, choices=(2, 8), default=8)
    channels = parser.parse_args().channels
    torch.set_num_threads(4)
    torch.manual_seed(903)
    train, target = dataset(11, 128)
    validation, reference = dataset(27, 24)
    spatial = nn.Conv2d(1, channels, 3, padding=1, padding_mode="replicate")
    subpixel = nn.Conv2d(channels, 4, 1)
    nn.init.zeros_(subpixel.weight)
    nn.init.zeros_(subpixel.bias)
    optimizer = torch.optim.Adam([*spatial.parameters(), *subpixel.parameters()], lr=0.006)

    def predict(source, bounded):
        baseline = F.interpolate(source, scale_factor=2, mode="bilinear", align_corners=False)
        residual = F.pixel_shuffle(subpixel(F.relu(spatial(source - 0.5))), 2)
        if not bounded:
            return baseline + residual, baseline
        neighbors = F.unfold(F.pad(source, (1, 1, 1, 1), mode="replicate"), 3)
        limits = [F.interpolate(bound.reshape_as(source), scale_factor=2, mode="nearest")
                  for bound in (neighbors.amin(dim=1), neighbors.amax(dim=1))]
        return (baseline + residual.clamp(-0.16, 0.16)).clamp(*limits), baseline

    for _ in range(80):
        for indices in torch.randperm(len(train)).split(8):
            output, _ = predict(train[indices], bounded=False)
            loss = F.mse_loss(output, target[indices])
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()

    with torch.no_grad():
        output, baseline = predict(validation, bounded=True)
        print(json.dumps({
            "validationBilinearMse": float(F.mse_loss(baseline, reference)),
            "validationModelMse": float(F.mse_loss(output, reference)),
            "spatial": [[round(float(value), 6) for value in row] for row in spatial.weight.flatten(1)],
            "spatialBias": [round(float(value), 6) for value in spatial.bias],
            "subpixel": [[round(float(value), 6) for value in row] for row in subpixel.weight.flatten(1)],
            "subpixelBias": [round(float(value), 6) for value in subpixel.bias],
        }, indent=2))


if __name__ == "__main__":
    main()
