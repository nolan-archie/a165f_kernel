#!/usr/bin/env python3
"""Plot how a single outlier affects symmetric INT8 quantization of inliers."""

from __future__ import annotations

import argparse
from pathlib import Path

try:
    import matplotlib.pyplot as plt
    import numpy as np
except ModuleNotFoundError as exc:
    raise SystemExit(
        "A plotting dependency is missing. On Arch Linux, install the system "
        "packages with:\n\n"
        "    sudo pacman -Syu python-numpy python-matplotlib\n"
    ) from exc


INT8_QMAX = 127
SYMMETRIC_INT8_LEVELS = 2 * INT8_QMAX + 1
DEFAULT_OUTPUT = Path(__file__).resolve().with_name("quantization_outlier_impact.png")


def simulate_quantization(
    *,
    n_inliers: int = 1_000,
    seed: int = 42,
    outlier_min: float = 3.0,
    outlier_max: float = 100.0,
    steps: int = 50,
    output: Path = DEFAULT_OUTPUT,
) -> Path:
    """Simulate per-vector symmetric INT8 quantization and save a chart."""
    if n_inliers < 1:
        raise ValueError("n_inliers must be at least 1")
    if steps < 2:
        raise ValueError("steps must be at least 2")
    if outlier_min < 0 or outlier_max <= outlier_min:
        raise ValueError("require 0 <= outlier_min < outlier_max")

    rng = np.random.default_rng(seed)
    inliers = np.clip(rng.normal(loc=0.0, scale=1.0, size=n_inliers), -3.0, 3.0)
    magnitudes = np.linspace(outlier_min, outlier_max, steps)
    nonzero_mask = np.abs(inliers) > 0.05
    if not np.any(nonzero_mask):
        raise ValueError("no inlier values exceed the relative-error threshold of 0.05")

    mean_relative_errors = []
    active_levels = []

    for magnitude in magnitudes:
        scale = max(float(np.max(np.abs(inliers))), magnitude) / INT8_QMAX
        quantized = np.clip(
            np.rint(inliers / scale), -INT8_QMAX, INT8_QMAX
        ).astype(np.int8)
        dequantized = quantized.astype(np.float64) * scale

        relative_error = np.abs(inliers[nonzero_mask] - dequantized[nonzero_mask])
        relative_error /= np.abs(inliers[nonzero_mask])
        mean_relative_errors.append(float(np.mean(relative_error) * 100.0))
        active_levels.append(int(np.unique(quantized).size))

    plt.rcParams.update(
        {
            "axes.grid": True,
            "axes.spines.top": False,
            "axes.spines.right": False,
            "font.family": "DejaVu Sans",
            "grid.alpha": 0.25,
        }
    )
    fig, (error_ax, levels_ax) = plt.subplots(1, 2, figsize=(14, 5.5))

    error_ax.plot(
        magnitudes,
        mean_relative_errors,
        color="#d62728",
        linewidth=2.5,
        label="Mean relative error",
    )
    error_ax.axvline(
        x=3.0,
        color="gray",
        linestyle="--",
        alpha=0.7,
        label="Baseline clip limit (|x| = 3)",
    )
    error_ax.set_title("Outliers Increase Inlier Quantization Error", fontweight="bold")
    error_ax.set_xlabel("Outlier magnitude")
    error_ax.set_ylabel("Mean inlier relative error (%)")
    error_ax.legend(frameon=True)

    levels_ax.plot(
        magnitudes,
        active_levels,
        color="#1f77b4",
        linewidth=2.5,
        label="Distinct codes used by inliers",
    )
    levels_ax.axhline(
        y=SYMMETRIC_INT8_LEVELS,
        color="green",
        linestyle=":",
        label=f"Full symmetric range ({SYMMETRIC_INT8_LEVELS} codes)",
    )
    levels_ax.set_title("Outliers Leave Fewer Codes for Inliers", fontweight="bold")
    levels_ax.set_xlabel("Outlier magnitude")
    levels_ax.set_ylabel("Unique INT8 codes used")
    levels_ax.set_ylim(bottom=0, top=SYMMETRIC_INT8_LEVELS * 1.08)
    levels_ax.legend(frameon=True)

    fig.suptitle(
        "Impact of an Activation Outlier on Symmetric INT8 Quantization",
        fontsize=14,
        fontweight="bold",
    )
    fig.tight_layout(rect=(0, 0, 1, 0.92), pad=1.5)

    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=150, bbox_inches="tight")
    plt.close(fig)
    return output


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inliers", type=int, default=1_000, help="number of normal inlier values")
    parser.add_argument("--seed", type=int, default=42, help="random number seed")
    parser.add_argument("--outlier-min", type=float, default=3.0, help="smallest outlier magnitude")
    parser.add_argument("--outlier-max", type=float, default=100.0, help="largest outlier magnitude")
    parser.add_argument("--steps", type=int, default=50, help="number of outlier magnitudes to simulate")
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT,
        help="path for the output PNG",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    try:
        output = simulate_quantization(
            n_inliers=args.inliers,
            seed=args.seed,
            outlier_min=args.outlier_min,
            outlier_max=args.outlier_max,
            steps=args.steps,
            output=args.output,
        )
    except ValueError as exc:
        raise SystemExit(f"error: {exc}") from exc

    print(f"Simulation complete. Chart saved to {output}")


if __name__ == "__main__":
    main()
