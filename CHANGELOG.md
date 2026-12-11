# Changelog

## 0.2.0

- `ModestVideo` and `ModestVideoController`: a network video that plays only after its cover frame and a few sampled frames (default 4) pass the model. Nothing is fetched before play; the video is downloaded once and both sampled and played from the local file. One flagged frame shows the obscured cover instead; frames that cannot be taken follow the failure policy. Frame verdicts are cached (`'<url>#frame=N'`). Muted by default, loops, own controls through `controlsBuilder`, full screen through a shared controller and `onFullscreen`.
- New dependencies: `video_player`, `get_thumbnail_video`.

## 0.1.0

First release.

- `ModestImage`: shows an image only after it has been checked; revealing images are obscured (default: heavy blur with a crossed-out eye). Placeholder, obscured and debug looks are builder hooks.
- `ModestyFilter`: background-isolate TensorFlow Lite runtime (2 threads), whole-image straight-RGBA 160×160 preprocessing through Flutter's decoder, newest-first queue with cancellation, per-key memory and disk cache of scores, variant groups that share only obscured verdicts, fail-safe policy (`obscure` or `show`), debug reveal and events.
- Bundled model: MobileOne S0, 160 px, INT8 (1,404,232 bytes, SHA-256 `a24577ed…57c2`), pinned and verified before it runs. Threshold `0.455037385225296`.
- `alicdnVariantKey` for photos served by Alibaba's CDN in many sizes.
