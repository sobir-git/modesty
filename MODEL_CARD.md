# Model card: modesty MobileNetV4 INT8, in two steps

The model of the Flutter package since 0.7.0. The one before it, MobileOne S0, is still used by the web version: [its card](https://github.com/sobir-git/modesty/blob/90021c45e3b4adc78b33eff1c094e531c0e53deb/MODEL_CARD.md).

## Summary

| | |
|---|---|
| Task | Is this product photo revealing (underwear, lingerie, swimwear, nudity, very tight clothes or similar), and which parts of it? |
| Architecture | MobileNetV4 ([Qin et al., ECCV 2024](https://arxiv.org/abs/2404.10518)) in two files. The **front** sees 80×80 pixels and has an answer of its own; when that says "surely harmless", nothing else runs. The **back** sees 160×160 pixels, goes on from the front's features, and gives the final answer and a 40×40 map. |
| Files, tensors, rules | README.md, "Use without Flutter"; SHA-256 in `models/SHA256SUMS` |
| Lines | early answer `0.108437`, final answer `0.342302`, map `0.15` |
| Normalisation | Inside the graphs |
| Format | TensorFlow Lite, INT8 |
| License | Apache-2.0 |

## Intended use

- Blurring the revealing parts of photos in shopping apps (product grids, product pages, description images) for audiences who expect modest imagery.
- It runs on the phone, for every photo in a scrolling feed.

Not intended for:

- Legal or safety-critical moderation (CSAM detection, age checks, evidence). It was not built or evaluated for that.
- Judging people. It looks at images, not at the people in them.
- Content far from product photography (selfies, art, medical imagery, memes, screenshots of text). This is untested.

## Training data

- **Whether:** about 146,000 labelled e-commerce product photos, each labelled as revealing or not, with a larger network as teacher.
- **Where:** about 11,000 such photos with areas marked by an AI model. Two larger networks learned from them and marked the other revealing photos.

The dataset is not published.

## What the map covers

On women: shoulders, chest, belly, upper arms, bare legs, and tight clothes above the knee. On everyone: underwear, swimwear and nudity. It was taught to leave visible: faces, necks, hands and forearms, lower legs in dark opaque clothes, and a man's chest.

## How the lines were chosen

On validation photos, before the test photos below were looked at: at least as many revealing photos found as with the model before, and then as few false blurs and as many early stops as possible.

## Measured quality

On 9,858 random covers of a marketplace, which were used for nothing else before. Their labels come from AI models, which agree with known labels on about 94 % of photos. The pixels are those of Flutter's decoder.

| | This model | MobileOne S0 (before) |
|---|---|---|
| Revealing photos found | **83.3 %** | 76.9 % |
| Harmless photos blurred | 2.5 % | **2.2 %** |
| Stopped after the front | 76 % | – |
| Time per photo, one thread of a laptop CPU | 36 % | 100 % |

- About one revealing photo in six passes unblurred.
- **The map:** in about 2 of 100 photos that need it, a clear part stays visible (481 photos looked at by eye, one version earlier; the map got better on jeans and collages since). About a fifth of such a photo is covered.
- On a deliberately hard slice (photos the model before got wrong or was unsure about) it finds slightly fewer than the model before, with far fewer false blurs.

The scores are not calibrated probabilities.

## Preprocessing must match

The model was trained and its lines chosen on pictures shrunk by Pillow (`BILINEAR`). With Flutter's own decoder the results on the covers above are practically the same (83.5 % and 2.6 % with Pillow). See README.md, "Use without Flutter". Premultiplied alpha, crops and letterboxing are wrong inputs, and so is an 80×80 picture made in another way.

## Known gaps

- Weak points of the map: small people in collages, raised legs, tight jeans in some poses, bare shoulders. It sometimes covers wide trousers and harmless objects.
- INT8 scores drift slightly from the float model. Images near a line can flip.
- It was trained on still photos. `ModestVideo` uses its answer for frames too, which was not measured separately, and obscures the whole frame.
- Very tall or very wide images are squashed to a square, so small regions can be missed.
- Not separately evaluated across skin tones, body types, or children's clothing.
- Speed and battery use on a phone are not measured yet for this model.

## Updating the model

A new model needs, in the same commit:

1. the new files in `assets/models/` and `models/`;
2. their SHA-256 and the lines in `lib/src/model.dart`;
3. updated `models/SHA256SUMS`, README.md ("Use without Flutter") and this card.

The runtime refuses any file whose SHA-256 differs from the pin, and cached verdicts are tied to the pins, so old verdicts are dropped automatically.
