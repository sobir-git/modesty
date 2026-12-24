#!/bin/sh
# Builds modesty.wasm (SIMD) and modesty-nosimd.wasm (old browsers) from the
# model. Needs zig 0.17 and python3 with `tflite` and `numpy`; $PYTHON names it.
set -eu
cd "$(dirname "$0")/src"
"${PYTHON:-python3}" convert.py ../../models/modesty_mobileone_s0_160_int8.tflite net.bin
build() {
  zig build-exe modesty.zig -target wasm32-freestanding -mcpu "$1" -O ReleaseFast -fstrip -fno-entry \
    --export=pixels --export=score --export=scoreExact -femit-bin="../$2"
}
build generic+simd128+nontrapping_fptoint modesty.wasm
build mvp modesty-nosimd.wasm
rm -rf net.bin ../*.o
ls -l ../*.wasm
