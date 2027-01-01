# modesty

On-device image filter for Flutter. It blurs **revealing product photos**: underwear, lingerie, swimwear, nudity and similar immodest pictures. It is not just a nudity detector. A small TensorFlow Lite model (2.8 MB, MobileNetV4, INT8) looks at every image on the phone before the image is shown, and says **whether** to blur it and **which parts**. No server is involved, and no image leaves the device.

It was built for shopping apps whose customers expect modest imagery: a product grid where the swimsuit in a listing shows up blurred, and the rest of the photo stays.

```dart
ModestImage(
  url: product.imageUrl,
  builder: (context) => Image.network(product.imageUrl, fit: BoxFit.cover),
)
```

- **Nothing unchecked is shown.** While a check runs, a placeholder is shown. The photo itself appears only after it passes, so it never flashes for a frame.
- **Fast enough for a feed.** Images are decoded on the engine's background threads, and the model runs on its own isolate with 2 CPU threads, so the UI thread never waits. Most harmless images need only the first, small step of the model. Verdicts are cached in memory and on disk, so an image is checked once.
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

### Blurring only the parts

By default an obscured picture is blurred as a whole. Give a `partlyBuilder`, and only the revealing parts are, whenever the model knows them:

```dart
ModestImage(
  url: url,
  builder: (context) => Image(image: NetworkImage(url), fit: BoxFit.cover),
  partlyBuilder: (context, result) =>
      Image(image: ModestPartsImage(NetworkImage(url), result.area!), fit: BoxFit.cover),
)
```

- `ModestPartsImage` wraps any `ImageProvider` and blurs the parts in the decoded picture itself. Crop it, zoom it, use it in a hero animation: the parts stay covered. Put a `ResizeImage` inside it, not around it.
- `result.area` is a grid of 40×40 points over the whole picture. It is null when the model finds the picture revealing but not the place; then `obscuredBuilder` is used.
- The areas are rough and can miss a part. Where a miss is unacceptable, leave `partlyBuilder` out.
- A copy with `derivedFrom:` gets the parts of both pictures.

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
| `threshold` | `0.342302` | Images with a score at or above this value are obscured. At least `ModestyModel.earlyLine`. |
| `onFailure` | `obscure` | `obscure` or `show` when the model cannot score an image. |
| `enabled` | `true` | `false` shows everything (`ModestySource.disabled`). |
| `revealObscured` | `false` | **Debug only.** Shows obscured images with their score. Never expose it to end users. It does not change or store any verdict. |
| `threads` | `2` | CPU threads for the interpreter. |
| `maxFetches` / `maxDecodes` | `6` / `2` | Parallel downloads and parallel decode/score jobs. The newest request goes first. |

### Events

`onEvent` receives `modelReady`, `modelFailed` (with an error code), `scored` (with fetch, decode and inference times), `cacheHit` and `failed` (with an error code). Failure codes: `load_failed`, `pin_mismatch`, `bad_signature`, `timeout`, `inference_failed`, `decode_failed`, `fetch_failed`.

## Video

`ModestVideo` plays a network video and blurs the revealing parts of its pictures, found with the same model. It was made for product videos (an mp4 of a few MB on a marketplace CDN).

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
- **Nothing unchecked is shown.** The package has its own player (ExoPlayer on Android, AVPlayer on iOS). Four times in a second of video it holds one frame back, gives a small copy of it to the model, and shows it, and the frames up to the next check, only after the answer. The video is downloaded and decoded once, and the picture moves as soon as the first frame is approved.
- **Only the revealing parts are blurred**, when the model knows them. The player draws the blur into the picture itself, with a round outline, so it is never late. When nobody knows which parts, your cover hides the picture, through `obscuredBuilder` (default `ModestBlur`). Playback, sound and controls go on in both cases; `controller.partly` and `controller.obscured` say which one it is now. `ModestVideoController(parts: false)` always does that.
- **A video is read as one story, not as single pictures.** The checks of one scene decide together, so one odd answer neither starts nor ends the blur. The pictures between two checks are covered by what either of them needs: the blur is there before the first sensitive check, not after it, because the player looks one check (a quarter of a second) ahead. A cut to another scene starts afresh. In a still picture the blurred parts do not tremble. The model does not run more often for any of this. The numbers: [MODEL_CARD.md](MODEL_CARD.md), "Video".
- **A phone that is slow to check** shows the last approved picture a little longer, while the sound goes on; a check without an answer counts as sensitive after 4 seconds (9 for the first one). `controller.checks` counts the frames, the sensitive ones, and how long the picture stood still for checks. Frames between two checks follow the last verdict, so something sensitive can show for less than 1/8 s (1/4 s on a slow phone).
- **`shareDownload: true`**: the package downloads the video itself and hands it to the player at `http://127.0.0.1`. A jump back and a second play then need no second download, and `prepare(download: true)` works. On Android the app must allow cleartext traffic to that address, see Setup. When that address cannot be reached, the player reads the URL directly.
- **`controller.prepare()`** sends a HEAD request when the page opens: a server of your own can get the video ready, and the connection is kept for `shareDownload`. No video is downloaded. **`prepare(download: true)`** (with `shareDownload`) also downloads the first 384 KB once the server has answered 200, opens the player and checks the first frame, so that play starts almost at once: about 0.1 s instead of 0.7 to 1.0 s on a Redmi Note 14 over Wi-Fi, 0.1 s from the server. Only the video prepared last stays open. It costs data for videos that are never played, so ask yourself whether your users pay for it.
- **Failures.** A video that cannot be opened, breaks, or gives no picture within `openTimeout` goes to `failed`: nothing of it shows, and `play()` tries again. When the model cannot check a frame, the filter's failure policy decides (`obscure` by default). `onResult` gets the first frame's result, and that of the first sensitive frame. With `revealObscured` on (debug), sensitive parts play inside `revealedBuilder`.
- **Measure it.** `onStart` reports how long a start took until the picture moved, with the time until the stream was open, the frame was taken and the check was done. `onFailure` reports a start that did not happen: `open`, `check` or `left` (paused, stopped or disposed before the picture moved), and how long was waited.
- **A browser-like User-Agent** is sent unless `httpHeaders` has one: some CDNs refuse requests without it.
- **Muted by default** (`muted: false` to start with sound). **At the end it returns to the cover** (`started` turns false) and the next `play()` starts from the beginning; pass `looping: true` to loop instead. `controller.toggleMute()`, `pause()`, `play()`, `stop()` (back to the cover), `seekTo()`; `phase` (`idle`, `loading`, `ready`, `failed`), `started`, `obscured`, `playing`, `muted`, `position`, `duration`, `result`, `error`. A video that cannot be opened goes to `failed`; `play()` tries again.
- **One controller, two places.** The caller owns the controller, so the same playback can be shown inline and full screen (one at a time), and paused from outside, for example when a gallery page scrolls away.
- **Your controls.** `controlsBuilder` gets a `ModestVideoStatus` (phase, loading, playing, started, obscured, partly, muted, position, duration, progress, result, error, and `togglePlay`, `toggleMute`, `seek`, `fullscreen`) and draws everything over the cover or the video; `loadingBuilder` draws the waiting state. The defaults are plain Material controls and a spinner. Words for screen readers come from `labels` (`ModestVideoLabels`).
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
- **The parts are rough.** The map has 40×40 points. It can leave a part visible, most often small people in collages and unusual poses, and it sometimes covers harmless clothes.
- **Whole image, 160 px.** The model sees the whole picture shrunk to 160×160. Small details in large collages or very tall description images can be missed.
- **Animated images:** only the first frame is checked. **Video:** use `ModestVideo`, which checks 4 frames a second: something shorter can be missed.

## The web

[`web/`](web/) holds the filter for ordinary web pages, with the same model: `modesty.js`, the front of the model as WebAssembly (`modesty.wasm`, or `modesty-nosimd.wasm` for browsers without SIMD; about 0.36 MB compressed) and its back (`modesty-back.bin`, 1.7 MB compressed), which is loaded for the first photo that the front is not sure about. It runs in a worker in the visitor's browser; no photo is sent anywhere. Photos only, no video.

```html
<style>
  img[data-modesty] { opacity: 0 }
  img[data-modesty=safe], img[data-modesty=blurred] { opacity: 1 }
</style>
<img crossorigin="anonymous" data-modesty src="https://...">
<script src="modesty.js"></script>
<script>
  modesty.start({ wasm: "modesty.wasm", wasmOld: "modesty-nosimd.wasm", back: "modesty-back.bin", photos: "img[data-modesty]" });
</script>
```

- A photo stays hidden until it is checked. Of a revealing one the page gets a picture with its revealing parts blurred, or the whole of it when the parts are not known. When the front cannot load, every photo is blurred; without the back, those that the front is not sure about.
- The photo's host must allow reading (`Access-Control-Allow-Origin`), else the photo stays hidden. Without JavaScript nothing is shown.
- Scores are kept in `localStorage`, so a photo is checked once.
- On 900 product photos, given the same 160 x 160 pixels, the SIMD build gave the same verdict as the official TensorFlow Lite runtime on 899, and 99.4 % of the map's points were on the same side of the line. On 180 of them the build without SIMD gave the same numbers as the one with it; it is about four times slower. Browsers scale photos down slightly differently from Flutter, so a photo near the threshold can get another verdict.
- `web/build.sh` builds the files again after a change of the model or of `web/src/`.

## Use without Flutter

The model is two ordinary TFLite files, published in [`models/`](models/) together with `SHA256SUMS`.

| | Front | Back |
|---|---|---|
| File | `modesty_mnv4_front_80_int8.tflite` (531,824 bytes) | `modesty_mnv4_back_160_int8.tflite` (2,274,376 bytes) |
| Input | the picture, `uint8[1, 80, 80, 4]` RGBA | the picture, `uint8[1, 160, 160, 4]` RGBA, and the two feature tensors of the front |
| Output | score `float32[1]`, features `float32[1, 10, 10, 64]` and `float32[1, 5, 5, 96]` | score `float32[1]`, map `float32[1, 1, 40, 40]` |
| Rule | harmless, stop, when `score < 0.108437` | obscure when `score >= 0.342302`; the parts are the points `>= 0.15`; none of them: the whole picture |

Match the tensors by their shape, not by their order.

Preprocessing:

1. Decode the image with its colours as stored (no colour management beyond what the decoder normally applies).
2. Resize the **whole** image to exactly 160×160. Squash it: no crop and no letterbox. Use an antialiased filter: Pillow's `BILINEAR`, as in training, or Flutter's decoder (`instantiateImageCodec(targetWidth: 160, targetHeight: 160)` and `rawStraightRgba`), as in this package. Both give practically the same results.
3. Make the 80×80 picture **from the 160×160 one** with an antialiased bilinear resize (weights 1, 3, 3, 1 on each axis, then rounded): `frontInput` in this package, or `torch.nn.functional.interpolate(x, size=80, mode="bilinear", antialias=True)`. A plain mean of 2×2 pixels gives other scores.
4. Pass the bytes as `uint8`, not normalised: the model does that itself. Alpha is ignored; for RGB images use 255.

```python
import numpy as np, torch
from PIL import Image
from ai_edge_litert.interpreter import Interpreter  # or tf.lite.Interpreter

def load(path):
    it = Interpreter(model_path=path, num_threads=2)
    it.allocate_tensors()
    return it

def outputs(it):
    return {tuple(t["shape"]): it.get_tensor(t["index"]) for t in it.get_output_details()}

front, back = load("modesty_mnv4_front_80_int8.tflite"), load("modesty_mnv4_back_160_int8.tflite")
rgb = np.asarray(Image.open("photo.jpg").convert("RGB").resize((160, 160), Image.Resampling.BILINEAR))
x = torch.from_numpy(rgb.copy()).permute(2, 0, 1)[None].float()
half = torch.nn.functional.interpolate(x, size=80, mode="bilinear", antialias=True).round().clamp(0, 255)
half = half[0].permute(1, 2, 0).byte().numpy()
rgba = lambda a: np.dstack([a, np.full(a.shape[:2], 255, np.uint8)])[None]

front.set_tensor(front.get_input_details()[0]["index"], rgba(half))
front.invoke()
found = outputs(front)
score = next(float(v.reshape(-1)[0]) for v in found.values() if v.size == 1)
if score < 0.108437:
    print(score, "show")
else:
    for t in back.get_input_details():
        picture = t["dtype"] == np.uint8
        back.set_tensor(t["index"], rgba(rgb) if picture else found[tuple(t["shape"])])
    back.invoke()
    said = outputs(back)
    score = next(float(v.reshape(-1)[0]) for v in said.values() if v.size == 1)
    parts = next(v.squeeze() >= 0.15 for v in said.values() if v.size > 1)  # 40 x 40, over the whole picture
    print(score, "show" if score < 0.342302 else "obscure the parts" if parts.any() else "obscure all of it")
```

## Example

`example/` is a small app showing a grid of images through `ModestImage`, and a video through `ModestVideo` (the play button in the app bar). Run it with `cd example && flutter run`.

## License

Apache-2.0 for the code **and** the model weights. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
