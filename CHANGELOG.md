# Changelog

## 0.10.3

- **The web version has the same model as the package** and blurs only the revealing parts. Most photos need only the front, which is a third of the former download; the back is loaded for the first photo that needs it. `modesty.start` takes its address as `back`. The Flutter package itself does not change.

## 0.10.2

- Videos: fast movement no longer ends a blur. It looked like a cut to another scene, and a cut forgot what was before. Now the blur goes on after a sensitive picture unless the model is sure that the new one is harmless.
- The model also sees the last picture of a video, wherever it falls between two checks.

## 0.10.1

- The round outline of a photo takes the UI thread much less work: 0.3 ms instead of 1.5 ms on a Redmi Note 14. It looks the same.

## 0.10.0

- **Half the work in videos:** four checks a second instead of eight, each of the whole frame. Reading the video as one story makes up for most of the difference (MODEL_CARD.md, "Video"). The enlarged views of 0.9.0 are gone: small, distant people are not worth a check of their own.
- **Round outlines:** blurred parts in photos and videos no longer show the steps of the model's grid. They cover as much as before, no small part gets lost, and the GPU has nothing more to do.
- Breaking, for a `ModestVideoPlayer` of your own: `ModestVideoFrame.view`, `small` and `checked` are gone again. `ModestyArea.bytes` holds the round outline, 128 and more for all of the blur; `ModestyArea.runs` is gone.

## 0.9.0

- **A video is read as one story, not as single pictures.** The checks of one scene decide together when the blur starts and ends. What lies between two checks is covered by what either of them needs, so the blur is there before the first sensitive check. A cut to another scene starts afresh.
- **The blur fits closer and does not tremble.** The margin around the parts is gone: the parts at both ends of a movement are covered instead. In a still picture the parts stay as they are.
- Every second check looks at an enlarged part of the picture, so smaller people are found, with the same work for the model.
- The player looks an eighth of a second ahead. On Android the frames wait in a short queue on the gate's own drawing thread, which no longer blocks.
- Blurred parts are blurred more strongly, in photos and videos.
- Breaking, for a `ModestVideoPlayer` of your own: `ModestVideoFrame` has `view`, `small`, `due` and `checked`. `ModestyArea.grown` is gone, `ModestyArea.values` is new. `ModestVideoChecks.flagged` counts the checks after which something was hidden.

## 0.8.0

- **Videos: only the revealing parts are blurred**, by the player itself on the GPU, so the blur always belongs to the picture under it. `ModestVideoController.partly` tells when. The parts of two checks count together, with a small margin, because people move in between, and the blur stays half a second after the last sensitive frame. When nobody knows which parts, the cover hides the whole picture as before (`obscured`). `ModestVideoController(parts: false)` always hides the whole picture.
- Videos are checked 8 times a second instead of 4, so a new scene is caught in half the time. On a phone where a check takes longer than 60 ms it stays at 4.
- New `ModestVideoChecks.partly`, `ModestVideoStatus.partly`, `ModestyArea.grown` and `ModestyArea.bytes`.
- Breaking: `ModestVideoFrame.decide` takes the parts to blur as a second, optional value. A `ModestVideoPlayer` of your own must blur them.

## 0.7.2

- Blurring the parts of a picture is drawn on the GPU and stays there. On a Redmi Note 14 the app's own work falls from 7 / 30 / 57 ms to 0.2 / 1 / 1.4 ms for a picture 400 / 800 / 1440 pixels wide, and the finished picture is there after 6 / 12 / 16 ms. It looks the same.
- `blurParts` returns the picture at once instead of a `Future`. `ModestyArea.soft` is gone; `ModestyArea.runs` is new.

## 0.7.1

- The soft edge of a blurred part is computed about ten times faster, with the same picture as the result.

## 0.7.0

- **Only the revealing parts are blurred.** `ModestyResult.area` says where they are, `ModestImage.partlyBuilder` draws such a picture, and the new `ModestPartsImage` is an image provider that blurs those parts in the picture itself, so cropping, zooming and hero animations work as before. Without a `partlyBuilder`, or when the model does not know the parts, the whole picture is obscured as before. Videos are still obscured as a whole.
- New model in two files. A small first step looks at the picture at 80 px and lets surely harmless pictures stop there; only the others get the full look at 160 px. On our test photos it finds more revealing ones than the model before, with slightly more false blurs (MODEL_CARD.md). `ModestyResult.early` tells where the small step was enough.
- Cached areas are kept with the scores. Verdicts of the old model are dropped.
- Breaking: `ModestyModel.asset`, `sha256` and `bytes` are now `frontAsset`, `backAsset`, `frontSha256` and `backSha256`; `matchesPin` needs the pin; `IsolateRuntime.start` takes both files; a threshold below `ModestyModel.earlyLine` is refused.
- The web version (`web/`) still uses the MobileOne model and obscures whole pictures.
- `ModestVideoController.sampler`: keep chosen checked frames of a video as JPEGs (longer side at most 1280 px), for example to improve the model. Off by default; nothing leaves the app by itself. A `ModestVideoPlayer` of your own can offer it with `ModestVideoFrame.copy`.
- New `web/`: the photo filter for ordinary web pages, with the model as WebAssembly. It runs in the visitor's browser.

## 0.6.0

- `ModestVideo` has its own player, on Android (ExoPlayer) and iOS (AVPlayer). The frames for the model come from the player itself, 4 a second on both, and a frame that is due for a check shows only after it is approved. Before, a second reader decoded the video beside the player, only 1 frame a second on iOS, and a slow phone could show a part before it was checked.
- The video is downloaded and decoded once, also without `shareDownload`.
- `prepare(download: true)` opens the player and checks the first frame before play. Only the video prepared last stays open.
- `ModestVideoChecks.late` is now how long the picture stood still for checks.
- New `ModestyFilter.checkPixels` for pictures that are already in the model's form.
- Breaking: `ModestFrameReader`, `PlatformFrameReader`, `frameReader`, `frameKey` and `ModestVideoCheckedBy` are gone; `ModestVideoStart.by` is now `prepared`; `check(remember:)` is gone. A `ModestVideoPlayer` of your own gives its frames to `onFrame` and has `shown` and `error`.
- `get_thumbnail_video` is not needed any more.

## 0.5.0

- `ModestVideo` checks the whole video on the phone: it starts as soon as the first frame is checked, and the rest is checked while it plays, ahead of the picture (4 frames a second on Android, 1 on iOS). Before, only four frames were checked.
- New Android frame reader (`MediaCodec`, decoded once and in order); the package is now an Android plugin. `ModestFrameReader` and `frameReader` replace `ModestFrameSampler` and `sampler`.
- New `shareDownload`: one download for the player and the check. New `prepare()`, `checks` and `ModestVideoChecks`.
- `prepare(download: true)` downloads and checks the first second before play (`ModestVideoCheckedBy.ahead`).
- Play is asked for as soon as the first frame is checked, also while the player still opens. A `ModestVideoPlayer` of your own must accept `play`, `pause`, `setVolume` and `setLooping` before `initialize` is done.
- A jump to a place that is not checked yet is blurred until its frame is.
- `ModestyFilter.check(remember: false)` keeps a verdict out of the cache.
- Breaking: `checked`, `ModestVideoChecked`, `ModestVideoSection`, `blurredSections`, `frames`, `coverAt`, `ModestVideoStart.blurred` and `ModestVideoCheckedBy.outside` are gone; `frameKey` is now the first frame's key; `ModestySource.given` is now `unchecked`.

## 0.4.0

- `ModestVideo` blurs only the sensitive parts of a video instead of hiding all of it: playback, sound and controls go on. `ModestVideoController.obscured` is now about the current position; new `blurredSections`, and `obscured` on `ModestVideoStatus`.
- New `ModestVideoController.checked`: the parts to blur, worked out elsewhere (for example on your server), also while the video is still being checked there. The phone then takes no frames, and the video starts as soon as the player is ready.
- New `onStart` and `onFailure`: how long a start took, step by step, and why one did not happen. New `openTimeout`.
- A pause while the video opens keeps it from starting.
- Breaking: `ModestVideoPhase.obscured` is gone; `ModestySource` has the new value `given`.

## 0.3.1

- Compiles for the web: `IsolateRuntime` (TensorFlow Lite through `dart:ffi`) is now a conditional export, and on the web `IsolateRuntime.start` fails with the new reason `unsupported`, which counts as permanent (no retry every 30 s). Images get the failure policy there.

## 0.3.0

- `ModestVideo` streams instead of downloading the whole file first: the player opens while the cover frame is taken from the URL and checked, and the picture shows as soon as the cover frame passed. The other frames are checked while the video plays; a flagged one stops it and shows the obscured cover. `onResult` may now be called twice (the cover's verdict, then a flagged later frame's).
- At the end (the moment the player stops near the end, so a stale position right after `play()` does not count) the video returns to its cover (`started` is false) and plays again from the start on the next `play()`; `looping` now defaults to false. New `stop()`, `started` (also on `ModestVideoStatus`) and `ModestVideoController.coverAt`.
- A cover frame that cannot be taken (network, timeout) now fails like the video (`failed`, play retries) instead of being judged by the failure policy; a later one is skipped. Frames taken but not decodable still follow the policy. `PlatformFrameSampler.timeout` (30 s).
- Breaking: `ModestFrameSampler.frameAt(url, headers, at)` and `ModestVideoPlayerFactory(url, headers)` take the URL and headers; `fetcher` and `cachedVideoFetcher` are gone.

## 0.2.0

- `ModestVideo` and `ModestVideoController`: a network video that plays only after its cover frame and a few sampled frames (default 4) pass the model. Nothing is fetched before play; the video is downloaded once and both sampled and played from the local file. One flagged frame shows the obscured cover instead; frames that cannot be taken follow the failure policy. Frame verdicts are cached (`'<url>#frame=N'`). Muted by default, loops, own controls through `controlsBuilder`, full screen through a shared controller and `onFullscreen`.
- New dependencies: `video_player`, `get_thumbnail_video`.

## 0.1.0

First release.

- `ModestImage`: shows an image only after it has been checked; revealing images are obscured (default: heavy blur with a crossed-out eye). Placeholder, obscured and debug looks are builder hooks.
- `ModestyFilter`: background-isolate TensorFlow Lite runtime (2 threads), whole-image straight-RGBA 160×160 preprocessing through Flutter's decoder, newest-first queue with cancellation, per-key memory and disk cache of scores, variant groups that share only obscured verdicts, fail-safe policy (`obscure` or `show`), debug reveal and events.
- Bundled model: MobileOne S0, 160 px, INT8 (1,404,232 bytes, SHA-256 `a24577ed…57c2`), pinned and verified before it runs. Threshold `0.455037385225296`.
- `alicdnVariantKey` for photos served by Alibaba's CDN in many sizes.
