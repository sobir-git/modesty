# modesty

On-device image filter for Flutter. It blurs **revealing product photos**: underwear, lingerie, swimwear, nudity and similar immodest pictures. It is not just a nudity detector. A small TensorFlow Lite model (1.4 MB, MobileOne S0, INT8) scores every image on the phone before the image is shown. No server is involved, and no image leaves the device.

It was built for shopping apps whose customers expect modest imagery: a product grid where a swimsuit listing shows up blurred rather than as a full photo.

```dart
ModestImage(
  url: product.imageUrl,
  builder: (context) => Image.network(product.imageUrl, fit: BoxFit.cover),
)
```

- **Nothing unchecked is shown.** While a check runs, a placeholder is shown. The photo itself appears only after it passes, so it never flashes for a frame.
- **Fast enough for a feed.** Images are decoded on the engine's background threads, and the model runs on its own isolate with 2 CPU threads, so the UI thread never waits. On a 2019 budget phone (Redmi Note 8T, Snapdragon 665), one check takes about 21 ms of model time plus about 65 ms to decode (medians), and frame times in a scrolling feed are the same with the filter on or off. Verdicts are cached in memory and on disk, so an image is checked once.
- **Fails safe.** If the model cannot run (a damaged model file, an image that cannot be decoded), the image stays obscured by default. You can switch this to "show".
- **Your look.** You supply the placeholder and the obscured look, or you use the default heavy blur with a small crossed-out eye.

> Not on pub.dev yet. It will be published there later. For now, install it from git (see below).

## Install

```yaml
dependencies:
  modesty:
    git:
      url: https://github.com/sobir-git/modesty
```

Platforms: Android and iOS, through [`tflite_flutter`](https://pub.dev/packages/tflite_flutter). Web and desktop are not tested. On those platforms the model is unavailable and the failure policy applies.

## Use

```dart
import 'package:modesty/modesty.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  ModestyFilter.shared = ModestyFilter(
    // Keep verdicts across launches (optional).
    cache: ModestyCache(
      modelId: ModestyModel.id,
      store: await FileModestyStore.inAppSupport(),
    ),
    // One obscured size of a CDN photo obscures its other sizes (optional).
    variantKeyOf: alicdnVariantKey,
    // What to do when the model cannot run: obscure (default) or show.
    onFailure: ModestyFailurePolicy.obscure,
    // Counts and timings for your analytics (optional).
    onEvent: (e) => debugPrint('${e.type} ${e.result}'),
  );
  runApp(const MyApp());
  // Load the model after the first frame instead of at the first image.
  WidgetsBinding.instance.addPostFrameCallback((_) => ModestyFilter.shared.warmUp());
}
```

### The widget

```dart
ModestImage(
  url: url,                                         // downloaded, checked and used as the cache key
  builder: (context) => Image.network(url),         // the image itself
  placeholderBuilder: (context) => const ColoredBox(color: Colors.black12),
  obscuredBuilder: (context, result, image) => ModestBlur(child: image),
  onResult: (result) => print(result),              // ModestyResult: verdict, score, source, error
)
```

- If the app already has the bytes (a picture taken on the phone, an edited or translated copy), pass `bytes:`. Nothing is downloaded, and `url` serves only as the cache key.
- `derivedFrom:` names the original of a copy. The copy is obscured if either the copy or the original is obscured.
- `ModestImage` does not take taps, so a product card stays tappable when its photo is obscured.

### Loading the bytes once

The filter needs the encoded bytes. The default loader is a plain HTTP GET. If your app shows images through a disk cache (for example `cached_network_image`), have the check read from that same cache. Each photo is then downloaded once:

```dart
ModestyFilter(
  loader: (url) async => (await DefaultCacheManager().getSingleFile(url)).readAsBytes(),
)
```

### Variants and the cache

- Verdicts are kept per exact image key (`keyOf`, which defaults to the URL).
- `variantKeyOf` groups keys that show the same picture, for example one photo served in several sizes. Only an **obscured** verdict is shared across a group. A safe verdict for a thumbnail never approves the full-size image, which needs its own check.
- The cache stores scores, not verdicts, and is tied to the model's SHA-256. A new model starts with an empty cache, and changing the threshold needs no new runs.

### Policy knobs

| Option | Default | Meaning |
|---|---|---|
| `threshold` | `0.455037385225296` | Images with a score at or above this value are obscured. |
| `onFailure` | `obscure` | `obscure` or `show` when the model cannot score an image. |
| `enabled` | `true` | `false` shows everything (`ModestySource.disabled`). |
| `revealObscured` | `false` | **Debug only.** Shows obscured images with their score. Never expose it to end users. It does not change or store any verdict. |
| `threads` | `2` | CPU threads for the interpreter. |
| `maxFetches` / `maxDecodes` | `6` / `2` | Parallel downloads and parallel decode/score jobs. The newest request goes first. |

### Events

`onEvent` receives `modelReady`, `modelFailed` (with an error code), `scored` (with fetch, decode and inference times), `cacheHit` and `failed` (with an error code). Failure codes: `load_failed`, `pin_mismatch`, `bad_signature`, `timeout`, `inference_failed`, `decode_failed`, `fetch_failed`.

## What it detects, and its limits

- **Target:** product photos that show underwear, lingerie, swimwear, nudity or similarly revealing clothing or poses. This is a modesty filter for shops, so it flags more than explicit content.
- **Tuned for e-commerce product photos** (marketplace listings, catalogue shots, detail images). On selfies, art, memes, medical images or screenshots it is untested and will be less reliable.
- **The score is not a probability.** It ranks images. The threshold was chosen to catch most revealing photos, and that has a cost: some harmless photos are blurred too (skin-coloured products, close-ups, fitness wear). See [MODEL_CARD.md](MODEL_CARD.md) for measured rates.
- **It makes mistakes in both directions.** Some revealing photos pass. Do not use it as the only safeguard where a miss is unacceptable.
- **Whole image, 160 px.** The model sees the whole picture shrunk to 160×160. Small details in large collages or very tall description images can be missed.
- **Animated images:** only the first frame is checked. **Video** is not checked. Cover video posters and do not autoplay unchecked video.

## Use without Flutter

The model is an ordinary TFLite file, published in [`models/`](models/) together with its `SHA256SUMS`.

| | |
|---|---|
| File | `models/modesty_mobileone_s0_160_int8.tflite` (1,404,232 bytes) |
| SHA-256 | `a24577edb523db589d6965ece8a342506f12cbca854c2a05c4b7a73ef91357c2` |
| Input | one tensor `uint8[1, 160, 160, 4]`: **RGBA**, straight (not premultiplied) alpha, row-major, top-left first |
| Output | one tensor `float32[1]`: score in [0, 1]; higher means more revealing |
| Rule | obscure when `score >= 0.455037385225296` |

Preprocessing:

1. Decode the image with its colours as stored (no colour management beyond what the decoder normally applies).
2. Resize the **whole** image to exactly 160×160. Squash it: no crop and no letterbox, so the aspect ratio is not kept.
3. Pass the RGBA bytes as `uint8`. Do not normalise them: the model does that itself (it drops alpha, divides by 255, and applies ImageNet mean `(0.485, 0.456, 0.406)` and std `(0.229, 0.224, 0.225)`, then a sigmoid). The alpha channel is ignored, so for RGB images use 255.

The model was trained and its threshold chosen on images resized by Flutter's decoder (Skia), which you get with `instantiateImageCodec(targetWidth: 160, targetHeight: 160)` and `rawStraightRgba`. Other resizers (Pillow, OpenCV) give slightly different pixels and therefore slightly different scores. Use an area or antialiased filter, not nearest-neighbour.

```python
import numpy as np
from PIL import Image
from ai_edge_litert.interpreter import Interpreter  # or tf.lite.Interpreter

it = Interpreter(model_path="modesty_mobileone_s0_160_int8.tflite", num_threads=2)
it.allocate_tensors()
inp, out = it.get_input_details()[0], it.get_output_details()[0]

img = Image.open("photo.jpg").convert("RGBA").resize((160, 160), Image.Resampling.BOX)
it.set_tensor(inp["index"], np.asarray(img, dtype=np.uint8)[None])
it.invoke()
score = float(it.get_tensor(out["index"])[0])
print(score, "obscure" if score >= 0.455037385225296 else "show")
```

## Example

`example/` is a small app showing a grid of images through `ModestImage`. Run it with `cd example && flutter run`.

## License

Apache-2.0 for the code **and** the model weights. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
