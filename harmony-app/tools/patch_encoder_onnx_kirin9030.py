#!/usr/bin/env python3
"""Patch INT64 comparison ops (Less/Equal/Greater) in Fun-ASR encoder_adaptor.onnx to INT32
so Huawei CANN Kirin 9030 OMG/ATC compiles cleanly with zero numerical loss."""

import argparse
from pathlib import Path
import onnx
from onnx import TensorProto, helper


def patch_onnx(src: Path, dst: Path) -> int:
    model = onnx.load(str(src))
    graph = model.graph

    comp_ops = ("Less", "Equal", "Greater", "LessOrEqual", "GreaterOrEqual")
    dtypes = {}
    for init in graph.initializer:
        dtypes[init.name] = init.data_type
    for inp in graph.input:
        dtypes[inp.name] = inp.type.tensor_type.elem_type
    for n in graph.node:
        if n.op_type == "Constant":
            for a in n.attribute:
                if a.name == "value":
                    dtypes[n.output[0]] = a.t.data_type
        elif n.op_type == "Cast":
            for a in n.attribute:
                if a.name == "to":
                    dtypes[n.output[0]] = a.i
        elif n.op_type in ("Shape", "Range"):
            dtypes[n.output[0]] = TensorProto.INT64
        elif n.op_type in comp_ops:
            dtypes[n.output[0]] = TensorProto.BOOL
        elif (
            n.op_type in ("Unsqueeze", "Squeeze", "Reshape", "Expand", "Slice", "Gather", "Transpose")
            and n.input
            and n.input[0] in dtypes
        ):
            dtypes[n.output[0]] = dtypes[n.input[0]]

    new_nodes = []
    patched = 0
    for n in graph.node:
        if n.op_type in comp_ops:
            t0 = dtypes.get(n.input[0], TensorProto.INT64)
            t1 = dtypes.get(n.input[1], TensorProto.INT64)
            if t0 != TensorProto.FLOAT and t1 != TensorProto.FLOAT:
                c0_out = f"{n.name}_in0_i32"
                c1_out = f"{n.name}_in1_i32"
                new_nodes.append(
                    helper.make_node("Cast", [n.input[0]], [c0_out], name=f"{n.name}_cast0_i32", to=TensorProto.INT32)
                )
                new_nodes.append(
                    helper.make_node("Cast", [n.input[1]], [c1_out], name=f"{n.name}_cast1_i32", to=TensorProto.INT32)
                )
                n.input[0] = c0_out
                n.input[1] = c1_out
                patched += 1
            new_nodes.append(n)
        else:
            new_nodes.append(n)

    del graph.node[:]
    graph.node.extend(new_nodes)
    onnx.save(model, str(dst))
    return patched


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("src", type=Path)
    parser.add_argument("dst", type=Path)
    args = parser.parse_args()
    patched = patch_onnx(args.src, args.dst)
    print(f"[Patch] Patched {patched} INT64 comparison ops to INT32 -> {args.dst}")


if __name__ == "__main__":
    main()
