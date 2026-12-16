"""Export only the Qwen3-ASR-0.6B audio encoder's one full 800-mel-frame window."""

import argparse
import os
import tempfile
from pathlib import Path

import onnx
import torch

from static_encoder import INPUT_NAME, INPUT_SHAPE, OUTPUT_NAME, OUTPUT_SHAPE, load_encoder


def export(model_dir: Path, output: Path, threads: int) -> None:
    if output.suffix.lower() != ".onnx":
        raise ValueError("Use a .onnx output filename")
    if output.exists():
        raise FileExistsError(output)
    torch.set_num_threads(threads)
    encoder = load_encoder(model_dir)
    example = torch.zeros(INPUT_SHAPE, dtype=torch.float32)

    # Stage the graph next to the requested destination. Do not leave a partial graph
    # that could accidentally be passed to ATC if export or ONNX checking fails.
    with tempfile.TemporaryDirectory(prefix=".encoder-export-", dir=output.parent) as stage:
        temporary = Path(stage) / output.name
        with torch.no_grad():
            torch.onnx.export(
                encoder,
                (example,),
                str(temporary),
                input_names=[INPUT_NAME],
                output_names=[OUTPUT_NAME],
                opset_version=13,
                dynamo=False,
                external_data=False,
                do_constant_folding=True,
            )
        onnx.checker.check_model(str(temporary))
        if output.exists():
            raise FileExistsError(output)
        os.replace(temporary, output)

    print(f"ONNX: {output} ({output.stat().st_size:,} bytes)")
    print(f"{INPUT_NAME} float32 {INPUT_SHAPE} -> {OUTPUT_NAME} float32 {OUTPUT_SHAPE}")
    print("Full 800-mel-frame window only. Audio projection, decoding and partial windows are excluded.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", required=True, type=Path, help="Local Qwen3-ASR-0.6B HF snapshot")
    parser.add_argument("--output", required=True, type=Path, help="New .onnx path, preferably outside the repository")
    parser.add_argument("--threads", type=int, default=4, help="CPU threads for export")
    args = parser.parse_args()
    if args.threads < 1:
        parser.error("--threads must be positive")
    export(args.model_dir, args.output, args.threads)


if __name__ == "__main__":
    main()
