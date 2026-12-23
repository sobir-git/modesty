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

Platforms: Android and iOS, through [`tflite_flutter`](https://pub.dev/packages/tflite_flutter). The package also compiles for the web, where TensorFlow Lite does not run: the model fails to load with the reason `unsupported`, and every image gets the failure policy (an app can switch the filter off there with `enabled = false`). Desktop is not tested.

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

## Video

`ModestVideo` plays a network video and blurs its sensitive parts, found with the same model. It was made for product videos (an mp4 of a few MB on a marketplace CDN).

```dart
final video = ModestVideoController(url: product.videoUrl);   // in initState; dispose() it later

ModestVideo(
  controller: video,
  coverBuilder: (_) => ModestImage(url: product.imageUrl, builder: (_) => Image.network(product.imageUrl, fit: BoxFit.cover)),
  onFullscreen: () => Navigator.of(context).push(/* a route with another ModestVideo on the same controller */),
)
```

- **Nothing is fetched before play.** The widget shows your cover with a play button. The first `play()` (a tap, or your own call) opens the video.
- **Everything is checked on the phone**, like the images.
- **It starts as soon as its first frame is checked.** The player opens the stream while the first frame is decoded and checked; nothing shows before that. The rest is checked while the video plays, 4 frames a second and up to 10 seconds ahead of the picture.
- **Only the sensitive parts are blurred.** During them the cover is shown through `obscuredBuilder` (default `ModestBlur`) in place of the picture; playback, sound and controls go on, and the picture comes back afterwards. `controller.obscured` says whether the current position is blurred. After a jump to a place that is not checked yet, the picture is blurred until its frame is.
- **A phone that is too slow** plays on with the last verdict and checks what it still can in time. `controller.checks` counts the frames, the sensitive ones, and how long the picture was ahead of the check. Something sensitive that shows for less than the time between two frames can be missed.
- **Frames** come from `PlatformFrameReader`. On Android the package decodes the video itself, once and in order (`MediaCodec`). On iOS, and for a video this decoder cannot read, single frames are taken through [`get_thumbnail_video`](https://pub.dev/packages/get_thumbnail_video), one per second. Pass `frameReader` to use your own.
- **One download instead of two:** with `shareDownload: true` the video is downloaded once and handed to the player and the check at `http://127.0.0.1`. On Android the app must allow cleartext traffic to that address, see Setup. When that address cannot be reached, both read the URL directly.
- **`controller.prepare()`** sends a HEAD request when the page opens: a server of your own can get the video ready, and the connection is kept for `shareDownload`. No video is downloaded. **`prepare(download: true)`** (with `shareDownload`) also downloads the first 384 KB and checks the first second, once the server has answered 200, so that play starts almost at once: 0.55 s instead of 1.0 s on a Redmi Note 14 over Wi-Fi, 0.1 s from the server. It costs data for videos that are never played, so ask yourself whether your users pay for it.
- **Frames that fail.** A first frame that cannot be taken (slow or broken network, `openTimeout`) fails like the video itself: nothing shows, the phase is `failed` and `play()` tries again; a later one is tried again while the video plays. A frame that is taken but cannot be decoded gets the filter's failure policy (`obscure` by default). The first frame's score is cached under `controller.frameKey` (`'<url>#frame=first'`), those of the others only while the controller lives. `onResult` gets the first frame's result, and that of the first sensitive frame. With `revealObscured` on (debug), sensitive parts play inside `revealedBuilder`.
- **Measure it.** `onStart` reports how long a start took until the picture moved, with the time until the stream was open, the frame was taken and the check was done. `onFailure` reports a start that did not happen: `open`, `check` or `left` (paused, stopped or disposed before the picture moved), and how long was waited.
- **A browser-like User-Agent** is sent unless `httpHeaders` has one: some CDNs refuse requests without it.
- **Muted by default** (`muted: false` to start with sound). **At the end it returns to the cover** (`started` turns false) and the next `play()` starts from the beginning; pass `looping: true` to loop instead. `controller.toggleMute()`, `pause()`, `play()`, `stop()` (back to the cover), `seekTo()`; `phase` (`idle`, `loading`, `ready`, `failed`), `started`, `obscured`, `playing`, `muted`, `position`, `duration`, `result`, `error`. A video that cannot be opened goes to `failed`; `play()` tries again.
- **One controller, two places.** The caller owns the controller, so the same playback can be shown inline and full screen (one at a time), and paused from outside, for example when a gallery page scrolls away.
- **Your controls.** `controlsBuilder` gets a `ModestVideoStatus` (phase, loading, playing, started, obscured, muted, position, duration, progress, result, error, and `togglePlay`, `toggleMute`, `seek`, `fullscreen`) and draws everything over the cover or the video; `loadingBuilder` draws the waiting state. The defaults are plain Material controls and a spinner. Words for screen readers come from `labels` (`ModestVideoLabels`).
- **Testing:** pass `frameReader` and `playerFactory` to the controller (see `test/video_test.dart`).

Setup: Android needs `android.permission.INTERNET` in the app's manifest (an app that loads network images has it already); plain `http://` video URLs also need cleartext traffic allowed (Android network security config, iOS App Transport Security). `video_player` needs Android minSdk 24 and iOS 13.

For `shareDownload` on Android, allow cleartext traffic to the phone itself only. In `android/app/src/main/res/xml/network_security_config.xml`:

```xml
<network-security-config>
    <domain-config cleartextTrafficPermitted="true">
        <domain includeSubdomains="false">127.0.0.1</domain>
    </domain-config>
</network-security-config>
```

and in the manifest `<application android:networkSecurityConfig="@xml/network_security_config" ...>`.

## What it detects, and its limits

- **Target:** product photos that show underwear, lingerie, swimwear, nudity or similarly revealing clothing or poses. This is a modesty filter for shops, so it flags more than explicit content.
- **Tuned for e-commerce product photos** (marketplace listings, catalogue shots, detail images). On selfies, art, memes, medical images or screenshots it is untested and will be less reliable.
- **The score is not a probability.** It ranks images. The threshold was chosen to catch most revealing photos, and that has a cost: some harmless photos are blurred too (skin-coloured products, close-ups, fitness wear). See [MODEL_CARD.md](MODEL_CARD.md) for measured rates.
- **It makes mistakes in both directions.** Some revealing photos pass. Do not use it as the only safeguard where a miss is unacceptable.
- **Whole image, 160 px.** The model sees the whole picture shrunk to 160×160. Small details in large collages or very tall description images can be missed.
- **Animated images:** only the first frame is checked. **Video:** use `ModestVideo`, which checks frames while it plays (4 a second on Android, 1 a second on iOS): something shorter can be missed.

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

`example/` is a small app showing a grid of images through `ModestImage`, and a video through `ModestVideo` (the play button in the app bar). Run it with `cd example && flutter run`.

## License

Apache-2.0 for the code **and** the model weights. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
