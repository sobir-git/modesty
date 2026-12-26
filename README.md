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
- **Nothing unchecked is shown.** The package has its own player (ExoPlayer on Android, AVPlayer on iOS). Four times in a second of video it holds one frame back, gives a small copy of it to the model, and shows it only after the model approved it. The video is downloaded and decoded once, and the picture moves as soon as the first frame is approved.
- **Only the sensitive parts are blurred.** During them the cover is shown through `obscuredBuilder` (default `ModestBlur`) over the picture; playback, sound and controls go on, and the picture comes back with the second approved frame. `controller.obscured` says whether it is blurred now.
- **A phone that is slow to check** shows the last approved picture a little longer, while the sound goes on; a check without an answer counts as sensitive after 4 seconds (9 for the first one). `controller.checks` counts the frames, the sensitive ones, and how long the picture stood still for checks. Frames between two checks follow the last verdict, so something sensitive can show for less than 0.25 s.
- **`shareDownload: true`**: the package downloads the video itself and hands it to the player at `http://127.0.0.1`. A jump back and a second play then need no second download, and `prepare(download: true)` works. On Android the app must allow cleartext traffic to that address, see Setup. When that address cannot be reached, the player reads the URL directly.
- **`controller.prepare()`** sends a HEAD request when the page opens: a server of your own can get the video ready, and the connection is kept for `shareDownload`. No video is downloaded. **`prepare(download: true)`** (with `shareDownload`) also downloads the first 384 KB once the server has answered 200, opens the player and checks the first frame, so that play starts almost at once: about 0.1 s instead of 0.7 to 1.0 s on a Redmi Note 14 over Wi-Fi, 0.1 s from the server. Only the video prepared last stays open. It costs data for videos that are never played, so ask yourself whether your users pay for it.
- **Failures.** A video that cannot be opened, breaks, or gives no picture within `openTimeout` goes to `failed`: nothing of it shows, and `play()` tries again. When the model cannot check a frame, the filter's failure policy decides (`obscure` by default). `onResult` gets the first frame's result, and that of the first sensitive frame. With `revealObscured` on (debug), sensitive parts play inside `revealedBuilder`.
- **Measure it.** `onStart` reports how long a start took until the picture moved, with the time until the stream was open, the frame was taken and the check was done. `onFailure` reports a start that did not happen: `open`, `check` or `left` (paused, stopped or disposed before the picture moved), and how long was waited.
- **A browser-like User-Agent** is sent unless `httpHeaders` has one: some CDNs refuse requests without it.
- **Muted by default** (`muted: false` to start with sound). **At the end it returns to the cover** (`started` turns false) and the next `play()` starts from the beginning; pass `looping: true` to loop instead. `controller.toggleMute()`, `pause()`, `play()`, `stop()` (back to the cover), `seekTo()`; `phase` (`idle`, `loading`, `ready`, `failed`), `started`, `obscured`, `playing`, `muted`, `position`, `duration`, `result`, `error`. A video that cannot be opened goes to `failed`; `play()` tries again.
- **One controller, two places.** The caller owns the controller, so the same playback can be shown inline and full screen (one at a time), and paused from outside, for example when a gallery page scrolls away.
- **Your controls.** `controlsBuilder` gets a `ModestVideoStatus` (phase, loading, playing, started, obscured, muted, position, duration, progress, result, error, and `togglePlay`, `toggleMute`, `seek`, `fullscreen`) and draws everything over the cover or the video; `loadingBuilder` draws the waiting state. The defaults are plain Material controls and a spinner. Words for screen readers come from `labels` (`ModestVideoLabels`).
- **Keep frames to improve the model.** `sampler` is asked about each frame the model checked; return a function to get that frame as a JPEG (longer side at most 1280 px), or null. The package only hands it to your app and sends nothing anywhere. If your app sends such frames, tell your users.
- **Testing:** pass a `playerFactory` to the controller (see `test/video_test.dart`). `example/integration_test` tests the real player on a device, emulator or simulator.
- **The web** has no such player: a video plays there only while the filter is switched off, otherwise it goes to `failed`.
- **HDR** videos are not supported on Android: they go to `failed`.

Setup: Android needs `android.permission.INTERNET` in the app's manifest (an app that loads network images has it already); plain `http://` video URLs also need cleartext traffic allowed (Android network security config, iOS App Transport Security). It needs Android minSdk 24 and iOS 13.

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
- **Animated images:** only the first frame is checked. **Video:** use `ModestVideo`, which checks 4 frames a second: something shorter can be missed.

## The web

[`web/`](web/) holds the filter for ordinary web pages: `modesty.js` and the model as WebAssembly (`modesty.wasm`, and `modesty-nosimd.wasm` for browsers without SIMD; about 1 MB compressed, one of the two is loaded). It runs in a worker in the visitor's browser; no photo is sent anywhere. Photos only, no video.

```html
<style>
  img[data-modesty] { opacity: 0 }
  img[data-modesty=safe], img[data-modesty=blurred] { opacity: 1 }
</style>
<img crossorigin="anonymous" data-modesty src="https://...">
<script src="modesty.js"></script>
<script>
  modesty.start({ wasm: "modesty.wasm", wasmOld: "modesty-nosimd.wasm", photos: "img[data-modesty]" });
</script>
```

- A photo stays hidden until it is checked. A revealing one is replaced by a blurred picture. When the model cannot load, every photo is blurred.
- The photo's host must allow reading (`Access-Control-Allow-Origin`), else the photo stays hidden. Without JavaScript nothing is shown.
- Scores are kept in `localStorage`, so a photo is checked once.
- On 552 product photos, given the same 160 x 160 pixels, both builds gave the same verdict as the official TensorFlow Lite runtime on every photo. Browsers scale photos down slightly differently from Flutter: 3 of the 552, all near the threshold, got another verdict.
- `web/build.sh` builds the two files again after a change of the model or of `web/src/`.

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
