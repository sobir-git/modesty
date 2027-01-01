#!/bin/sh
# Builds modesty.wasm (SIMD) and modesty-nosimd.wasm (old browsers) with the
# front of the model inside, and modesty-back.bin, its back, from the model.
# Needs zig 0.17 and python3 with `tflite` and `numpy`; $PYTHON names it.
set -eu
cd "$(dirname "$0")/src"
"${PYTHON:-python3}" convert.py ../../models front.bin ../modesty-back.bin
build() {
  zig build-exe modesty.zig -target wasm32-freestanding -mcpu "$1" -O ReleaseFast -fstrip -fno-entry \
    --export=pixels --export=look --export=back --export=more --export=map --export=lookExact -femit-bin="../$2"
}
build generic+simd128+nontrapping_fptoint modesty.wasm
build mvp modesty-nosimd.wasm
rm -rf front.bin ../*.o
ls -l ../*.wasm ../*.bin
