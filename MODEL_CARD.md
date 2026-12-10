# Model card: modesty MobileOne S0 160 INT8

## Summary

| | |
|---|---|
| Task | Binary image scoring: is this product photo revealing (underwear, lingerie, swimwear, nudity or similar)? |
| Architecture | MobileOne S0 ([Vasu et al., CVPR 2023](https://arxiv.org/abs/2206.04040)), reparameterised for inference, with a one-logit head |
| Input | `uint8[1, 160, 160, 4]`: the whole image squashed to 160×160, straight RGBA. Alpha is ignored. |
| Output | `float32[1]`: sigmoid score in [0, 1] |
| Normalisation | Inside the graph: RGB / 255, then ImageNet mean `(0.485, 0.456, 0.406)` and std `(0.229, 0.224, 0.225)` |
| Format | TensorFlow Lite, selective INT8 quantisation |
| File | `modesty_mobileone_s0_160_int8.tflite`, 1,404,232 bytes |
| SHA-256 | `a24577edb523db589d6965ece8a342506f12cbca854c2a05c4b7a73ef91357c2` |
| Threshold | `0.455037385225296` (float32 bits `0x3ee8faa9`), inclusive: `score >= threshold` means obscure |
| License | Apache-2.0 |

## Intended use

- Blurring revealing photos in shopping apps (product grids, product pages, description images) for audiences who expect modest imagery.
- It runs on the phone. It is cheap enough to score every photo in a scrolling feed on budget Android phones.

Not intended for:

- Legal or safety-critical moderation (CSAM detection, age checks, evidence). It was not built or evaluated for that.
- Judging people. It scores images, not the people in them.
- Content far from product photography (selfies, art, medical imagery, memes, screenshots of text). This is untested.

## Training data

Trained on about 170,000 labelled e-commerce product photos (marketplace listings, catalogue shots and product description images), each labelled as revealing or not. The dataset is not published.

## How the threshold was chosen

On a held-out validation set, the threshold is the highest one that keeps recall of revealing photos at least as high as the previous model version. In other words, it favours catching revealing photos over sparing harmless ones.

## Measured quality

On held-out product photos weighted to the traffic they were sampled from, at the threshold above:

- **Recall of revealing photos: about 84%.** About one revealing photo in six passes unblurred.
- **Harmless photos blurred: about 6%.**
- PR-AUC about 0.87.

On a deliberately hard slice (photos the previous model got wrong or was unsure about), recall is about 96% but well over half of the harmless photos in that slice are blurred. Expect false blurs to concentrate on hard cases: skin-coloured products, close-ups of fabric, fitness wear, mannequins and body-shaped products.

The score is not a calibrated probability. Use it to rank images and compare them against the threshold, nothing more.

## Preprocessing must match

The threshold was chosen on pixels produced by Flutter's decoder: `ImageDescriptor.instantiateCodec(targetWidth: 160, targetHeight: 160)` followed by `toByteData(rawStraightRgba)`. Other resizers produce slightly different scores. Premultiplied alpha, crops and letterboxing are wrong inputs.

## Known gaps

- INT8 scores drift slightly from the float model. Images near the threshold can flip.
- Only still images. For animated images, use the first frame. Video frames are not covered by the package.
- Very tall or very wide images (long description images, collages) are squashed to a square, so small regions can be missed.
- Not separately evaluated across skin tones, body types, men's versus women's clothing, or children's clothing.
- Tested on Android (arm64). iOS should work through the same runtime but has not been measured.

## Updating the model

A new model needs, in the same commit:

1. the new file in `assets/models/` and `models/`;
2. updated `ModestyModel.sha256`, `ModestyModel.bytes` and, if needed, `defaultThreshold` (`lib/src/model.dart`);
3. updated `models/SHA256SUMS` and this card.

The runtime refuses any file whose SHA-256 differs from the pin, and cached verdicts are tied to the pin, so old verdicts are dropped automatically.
