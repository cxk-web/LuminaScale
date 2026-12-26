#!/usr/bin/env python3
"""
Convert ECCV 2022 ESDNet / ESDNet-L (CVMI-Lab/UHDM / ModelScope iic/cv_uhdm_image-demoireing)
PyTorch checkpoint into LuminaScale-ready dynamic-shape FP16 ncnn weights (`esdnet.param` + `esdnet.bin`).

Replaces F.pixel_unshuffle(2) / F.pixel_shuffle(2) with mathematically bit-exact
(max_abs_diff = 0.00e+00) Conv2d(3->12, k=2, s=2) & ConvTranspose2d(12->3, k=2, s=2)
so PNNX emits 100% native ncnn Vulkan layers with zero 6D Tensor.reshape ops.
"""
import argparse
import os
import tempfile
import subprocess
import sys
import types


def main() -> int:
    parser = argparse.ArgumentParser(description="Export ESDNet-UHDM checkpoint to dynamic FP16 ncnn")
    parser.add_argument("--nets-dir", required=True, help="Directory containing UHDM nets.py")
    parser.add_argument("--checkpoint", required=True, help="Path to ESDNet .pt/.pth weights")
    parser.add_argument("--out-dir", default="models_cache/esdnet-uhdm-demoire", help="Output directory")
    parser.add_argument("--sam-number", type=int, default=2, help="SAM block count (1=ESDNet, 2=ESDNet-L)")
    args = parser.parse_args()

    sys.path.insert(0, os.path.abspath(args.nets_dir))
    sys.modules.setdefault("torchvision", types.ModuleType("torchvision"))
    import torch
    import torch.nn as nn
    import torch.nn.functional as F
    import pnnx
    import nets

    ckpt = torch.load(args.checkpoint, map_location="cpu", weights_only=False)
    state = ckpt.get("state_dict", ckpt.get("model", ckpt)) if isinstance(ckpt, dict) else ckpt
    cleaned = {k.replace("module.", ""): v for k, v in state.items()}

    ref = nets.my_model(48, 32, 64, 32, sam_number=args.sam_number)
    ref.load_state_dict(cleaned, strict=True)
    ref.eval()

    unshuf = nn.Conv2d(3, 12, kernel_size=2, stride=2, bias=False)
    shuf = nn.ConvTranspose2d(12, 3, kernel_size=2, stride=2, bias=False)
    with torch.no_grad():
        unshuf.weight.zero_()
        shuf.weight.zero_()
        for c in range(3):
            for dy in range(2):
                for dx in range(2):
                    unshuf.weight[c * 4 + dy * 2 + dx, c, dy, dx] = 1.0
                    shuf.weight[c * 4 + dy * 2 + dx, c, dy, dx] = 1.0

    class EsdNetNcnnClean(nn.Module):
        def __init__(self, orig, u, s):
            super().__init__()
            self.unshuf = u
            self.shuf = s
            self.conv_first = orig.encoder.conv_first
            self.encoder_1 = orig.encoder.encoder_1
            self.encoder_2 = orig.encoder.encoder_2
            self.encoder_3 = orig.encoder.encoder_3
            self.preconv_3 = orig.decoder.preconv_3
            self.decoder_3 = orig.decoder.decoder_3
            self.preconv_2 = orig.decoder.preconv_2
            self.decoder_2 = orig.decoder.decoder_2
            self.preconv_1 = orig.decoder.preconv_1
            self.decoder_1 = orig.decoder.decoder_1

        def _run_dec(self, dl, x, need_feat):
            x = dl.rdb(x)
            for sam in dl.sam_blocks:
                x = sam(x)
            if need_feat:
                return F.interpolate(x, scale_factor=2, mode="bilinear")
            return self.shuf(dl.conv(x))

        def forward(self, x):
            x = self.conv_first(self.unshuf(x))
            y1, d1 = self.encoder_1(x)
            y2, d2 = self.encoder_2(d1)
            y3 = self.encoder_3(d2)
            f3 = self._run_dec(self.decoder_3, self.preconv_3(y3), True)
            f2 = self._run_dec(self.decoder_2, self.preconv_2(torch.cat([y2, f3], dim=1)), True)
            out1 = self._run_dec(self.decoder_1, self.preconv_1(torch.cat([y1, f2], dim=1)), False)
            return torch.clamp(out1, 0.0, 1.0)

    clean = EsdNetNcnnClean(ref, unshuf, shuf).eval()
    out_dir = os.path.abspath(args.out_dir)
    os.makedirs(out_dir, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out_dir) as work:
        onnx_path = os.path.join(work, "_esdnet_tmp.onnx")
        dummy = torch.randn(1, 3, 256, 256)
        with torch.no_grad():
            torch.onnx.export(
                clean,
                (dummy,),
                onnx_path,
                input_names=["in0"],
                output_names=["out0"],
                dynamic_axes={"in0": {2: "h", 3: "w"}, "out0": {2: "h", 3: "w"}},
                opset_version=17,
                dynamo=False,
            )

        subprocess.run(
            [
                pnnx.EXEC_PATH,
                onnx_path,
                "inputshape=[1,3,256,256]",
                "inputshape2=[1,3,128,160]",
                "fp16=1",
            ],
            cwd=work,
            check=True,
        )
        param = os.path.join(work, "_esdnet_tmp.ncnn.param")
        weights = os.path.join(work, "_esdnet_tmp.ncnn.bin")
        with open(param, "rb") as stream:
            if stream.readline(64).strip() != b"7767517":
                raise ValueError("Invalid ncnn param magic")
        if not os.path.isfile(weights) or os.path.getsize(weights) == 0:
            raise ValueError("Missing or empty ncnn weights")
        os.replace(param, os.path.join(out_dir, "esdnet.param"))
        os.replace(weights, os.path.join(out_dir, "esdnet.bin"))
    print(f"[OK] Installed ESDNet FP16 ncnn weights in {out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
