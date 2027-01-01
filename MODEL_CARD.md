# Model card: modesty MobileNetV4 INT8, in two steps

The model of the Flutter package since 0.7.0, and of the web version since 0.10.3. The one before it was MobileOne S0: [its card](https://github.com/sobir-git/modesty/blob/90021c45e3b4adc78b33eff1c094e531c0e53deb/MODEL_CARD.md).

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

E-commerce product photos (marketplace listings, catalogue shots and product description images). The dataset is not published.

## How the lines were chosen

On validation photos, before the test photos below were looked at: at least as many revealing photos found as with the model before, and then as few false blurs and as many early stops as possible.

## Measured quality

On about 10,000 random product photos that were used for nothing else before, with the pixels of Flutter's decoder. The labels are not perfect, so the numbers are estimates.

| | This model | MobileOne S0 (before) |
|---|---|---|
| Revealing photos found | **83.3 %** | 76.9 % |
| Harmless photos blurred | 2.5 % | **2.2 %** |
| Stopped after the front | 76 % | – |
| Time per photo, one thread of a laptop CPU | 36 % | 100 % |

- About one revealing photo in six passes unblurred.
- **The map:** in about 2 of 100 photos that need it, a clear part stays visible, judged by eye. About a fifth of such a photo is covered.
- On a deliberately hard slice (photos the model before got wrong or was unsure about) it finds slightly fewer than the model before, with far fewer false blurs.

The scores are not calibrated probabilities.

## Video

`ModestVideo` (`lib/src/track.dart`) puts the answers for one scene together. Measured on product videos; the first two lines against a look by eye, and only on videos that did not choose the settings:

| | 0.8.0 | 0.10.2 |
| --- | --- | --- |
| Immodest time without any blur | 10.5 % | 8.0 % |
| Harmless time with some blur | 13.0 % | 14.8 % |
| Blurred area for which the model saw no reason | about half | 21–24 % |
| Moments in which the blur of a still picture jumps (more than 1 % of the picture) | 28 % | about 9 % |
| Checks a second | 8 | 4 |

Most of what stays open are people the model does not recognise at all, and no rule about time can add them. With the margin of 0.8.0 gone, about 3 % of the area the model itself marks is open for a moment while people move (1.2 % before). Eight checks a second instead of four brought little for twice the work. After a cut from a sensitive scene, the blur goes on unless the model is sure: that took the open time from 10.0 % to 8.0 %, and the harmless time with blur from 12.1 % to 14.8 %. Following the movement with a search between two checks was no better than covering both ends of it.

### The outline

The 40 × 40 points of the map are softened with a bell curve one point wide before they are drawn. On photos that did not choose the settings, the round outline leaves 9.5 % of the marked area open (the grid itself: 10.1 %) and blurs 23.0 % of the picture (22.3 %). It costs the processor 0.3 ms for a picture on a Redmi Note 14.

### Cost in a video

Measured on a Redmi Note 14 with four videos, 24 pictures a second, each three times with the filter on and off: the model works 50–60 ms per second of a harmless video and 105–120 ms where it finds something (the phone runs at a low clock then, so a whole check takes about 28 ms, not 13). The whole app uses about 11 % more processor time than without the checks. No pictures were lost.

## Preprocessing must match

The model was trained and its lines chosen on pictures shrunk by Pillow (`BILINEAR`). With Flutter's own decoder the results on the covers above are practically the same (83.5 % and 2.6 % with Pillow). See README.md, "Use without Flutter". Premultiplied alpha, crops and letterboxing are wrong inputs, and so is an 80×80 picture made in another way.

## Known gaps

- Weak points of the map: small people in collages, raised legs, tight jeans in some poses, bare shoulders. It sometimes covers wide trousers and harmless objects.
- INT8 scores drift slightly from the float model. Images near a line can flip.
- It was trained on still photos. `ModestVideo` uses its answer and its map for frames too, see "Video".
- Very tall or very wide images are squashed to a square, so small regions can be missed.
- Not separately evaluated across skin tones, body types, or children's clothing.
- Speed is measured on one Android phone only (Redmi Note 14, two threads, median): 3 ms when the front is enough, 13 ms for the full look; MobileOne S0 took 9.5 ms for every photo. Battery use is not measured.

## Updating the model

A new model needs, in the same commit:

1. the new files in `assets/models/` and `models/`;
2. their SHA-256 and the lines in `lib/src/model.dart`;
3. updated `models/SHA256SUMS`, README.md ("Use without Flutter") and this card.

The runtime refuses any file whose SHA-256 differs from the pin, and cached verdicts are tied to the pins, so old verdicts are dropped automatically.
