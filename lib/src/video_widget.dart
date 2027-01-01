import 'package:flutter/material.dart';

import 'filter.dart';
import 'video.dart';
import 'widget.dart';

/// What [ModestVideo.controlsBuilder] gets: the state to draw and the actions
/// to call.
@immutable
class ModestVideoStatus {
  const ModestVideoStatus({
    required this.phase,
    required this.loading,
    required this.playing,
    required this.started,
    required this.obscured,
    this.partly = false,
    required this.muted,
    required this.position,
    required this.duration,
    required this.result,
    required this.error,
    required this.togglePlay,
    required this.toggleMute,
    required this.seek,
    required this.fullscreen,
  });

  final ModestVideoPhase phase;

  /// Opening and checking the first picture, or the player is buffering.
  final bool loading;
  final bool playing;

  /// The picture shows (playing or paused part-way); false on the cover
  /// before the first play, after the end and after
  /// [ModestVideoController.stop].
  final bool started;

  /// The cover hides the picture at this position; playback and sound go on.
  final bool obscured;

  /// The picture shows, with its revealing parts blurred.
  final bool partly;
  final bool muted;
  final Duration position;
  final Duration duration;
  final ModestyResult? result;
  final Object? error;

  /// Plays (opening and checking first when needed; retries after a
  /// failure) or pauses.
  final VoidCallback togglePlay;
  final VoidCallback toggleMute;
  final ValueChanged<Duration> seek;

  /// [ModestVideo.onFullscreen], or null when none was given.
  final VoidCallback? fullscreen;

  /// Share of the video played, 0..1.
  double get progress =>
      duration.inMilliseconds <= 0 ? 0 : (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
}

/// Builds the controls over the video (or the cover) for [status].
typedef ModestVideoControlsBuilder = Widget Function(BuildContext context, ModestVideoStatus status);

/// Words of the default controls, for screen readers.
@immutable
class ModestVideoLabels {
  const ModestVideoLabels({
    this.play = 'Play video',
    this.pause = 'Pause video',
    this.mute = 'Mute',
    this.unmute = 'Unmute',
    this.fullscreen = 'Full screen',
    this.retry = 'Try again',
    this.hidden = 'Hidden video',
  });
  final String play, pause, mute, unmute, fullscreen, retry, hidden;
}

/// A video whose sensitive parts are blurred (see [ModestVideoController]).
///
/// - Idle, loading, failed, and after the end: [coverBuilder] (your poster
///   image, checked on its own, for example a [ModestImage]) with the
///   controls over it. Nothing is fetched before the first tap on play.
/// - Ready: the streamed video, muted by default, with the controls.
/// - In a sensitive part: the picture with its revealing parts blurred. When
///   nobody knows which parts they are: [obscuredBuilder] around the cover (default:
///   [ModestBlur]) in place of the picture, while playback, sound and the
///   controls go on. With [ModestyFilter.revealObscured] on (debug), the
///   picture stays, inside [revealedBuilder].
///
/// The widget does not own [controller]: two widgets may show one controller
/// (inline and full screen), one at a time.
class ModestVideo extends StatelessWidget {
  const ModestVideo({
    super.key,
    required this.controller,
    required this.coverBuilder,
    this.fit = BoxFit.contain,
    this.background = const Color(0xFF000000),
    this.controlsBuilder,
    this.loadingBuilder,
    this.obscuredBuilder,
    this.revealedBuilder,
    this.onFullscreen,
    this.labels = const ModestVideoLabels(),
  });

  final ModestVideoController controller;

  /// The poster shown before playing and, obscured, in place of the sensitive
  /// parts.
  final WidgetBuilder coverBuilder;

  /// How the video fills the box.
  final BoxFit fit;

  /// Behind the video (letterbox bars).
  final Color background;

  /// Your own controls; default: [ModestVideoDefaultControls].
  final ModestVideoControlsBuilder? controlsBuilder;

  /// Shown over the cover or the video while loading or buffering, under the
  /// controls. Default: a small spinner. Pass `(_) => const SizedBox()` when
  /// [controlsBuilder] draws its own.
  final WidgetBuilder? loadingBuilder;

  /// Obscured look around the cover. Default: [ModestBlur].
  final ModestObscuredBuilder? obscuredBuilder;

  /// Debug only: how a sensitive part looks while
  /// [ModestyFilter.revealObscured] is on. Default: a thin red frame.
  final ModestObscuredBuilder? revealedBuilder;

  /// Called by the full-screen control; push your own route there with
  /// another [ModestVideo] on the same [controller].
  final VoidCallback? onFullscreen;
  final ModestVideoLabels labels;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final c = controller;
          final status = ModestVideoStatus(
            phase: c.phase,
            loading: c.phase == ModestVideoPhase.loading || (c.started && c.buffering),
            playing: c.playing,
            started: c.started,
            obscured: c.started && c.obscured,
            partly: c.started && c.partly,
            muted: c.muted,
            position: c.position,
            duration: c.duration,
            result: c.result,
            error: c.error,
            togglePlay: () => c.togglePlay(),
            toggleMute: () => c.toggleMute(),
            seek: (d) => c.seekTo(d),
            fullscreen: onFullscreen,
          );
          final player = c.player;
          final r = c.result;
          final flagged =
              r != null && r.obscured ? r : const ModestyResult(ModestyVerdict.obscured, ModestySource.unchecked);
          Widget picture;
          if (c.phase == ModestVideoPhase.ready && player != null && c.started) {
            picture = ColoredBox(
              color: background,
              child: ClipRect(
                child: FittedBox(
                  fit: fit,
                  child: SizedBox(width: 1000 * c.aspectRatio, height: 1000, child: player.buildView(context)),
                ),
              ),
            );
            if ((status.obscured || status.partly) && c.filter.revealObscured.value) {
              picture = (revealedBuilder ?? _revealed)(context, flagged, picture);
            } else if (status.obscured) {
              // The player holds the last approved picture. It stays under the
              // cover, because Android's player waits when nobody takes its
              // pictures.
              picture = Stack(
                fit: StackFit.expand,
                children: [
                  picture,
                  Semantics(
                    label: labels.hidden,
                    image: true,
                    excludeSemantics: true,
                    child: (obscuredBuilder ?? _obscured)(context, flagged, coverBuilder(context)),
                  ),
                ],
              );
            }
          } else {
            picture = coverBuilder(context);
          }
          return Stack(
            fit: StackFit.expand,
            children: [
              picture,
              if (status.loading) (loadingBuilder ?? _loading)(context),
              (controlsBuilder ?? (ctx, s) => ModestVideoDefaultControls(status: s, labels: labels))(context, status),
            ],
          );
        },
      );
}

Widget _obscured(BuildContext context, ModestyResult result, Widget cover) => ModestBlur(child: cover);

Widget _revealed(BuildContext context, ModestyResult result, Widget video) => Stack(
      fit: StackFit.expand,
      children: [
        video,
        IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(border: Border.all(color: const Color(0xFFE53935), width: 2)),
            child: Align(
              alignment: Alignment.topLeft,
              child: ColoredBox(
                color: const Color(0xCCE53935),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  child: Text(
                    result.score?.toStringAsFixed(2) ?? result.error ?? result.source.name,
                    style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 10),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );

Widget _loading(BuildContext context) => const Center(
      child: SizedBox(
        width: 28,
        height: 28,
        child: CircularProgressIndicator(strokeWidth: 2.5, color: Color(0xFFFFFFFF)),
      ),
    );

/// The package's plain controls: a round play button on the cover, tap the
/// video to pause, a mute button, a thin progress line, and full screen when
/// [ModestVideoStatus.fullscreen] is set.
class ModestVideoDefaultControls extends StatelessWidget {
  const ModestVideoDefaultControls({super.key, required this.status, this.labels = const ModestVideoLabels()});
  final ModestVideoStatus status;
  final ModestVideoLabels labels;

  static const _white = Color(0xFFFFFFFF);
  static const _shade = Color(0x73000000);

  Widget _round(IconData icon, String label, VoidCallback onTap, {double size = 36}) => Semantics(
        button: true,
        label: label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Container(
              width: size,
              height: size,
              decoration: const BoxDecoration(color: _shade, shape: BoxShape.circle),
              child: Icon(icon, color: _white, size: size * 0.6),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final s = status;
    switch (s.phase) {
      case ModestVideoPhase.idle:
      case ModestVideoPhase.failed:
      case ModestVideoPhase.ready when !s.started:
        final retry = s.phase == ModestVideoPhase.failed;
        return Center(
          child: _round(retry ? Icons.refresh_rounded : Icons.play_arrow_rounded, retry ? labels.retry : labels.play,
              s.togglePlay,
              size: 64),
        );
      case ModestVideoPhase.loading:
        return const SizedBox.expand();
      case ModestVideoPhase.ready:
        return Stack(
          fit: StackFit.expand,
          children: [
            Semantics(
              button: true,
              label: s.playing ? labels.pause : labels.play,
              child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: s.togglePlay),
            ),
            if (!s.playing && !s.loading)
              IgnorePointer(
                child: Center(
                  child: Container(
                    width: 64,
                    height: 64,
                    decoration: const BoxDecoration(color: _shade, shape: BoxShape.circle),
                    child: const Icon(Icons.play_arrow_rounded, color: _white, size: 40),
                  ),
                ),
              ),
            Positioned(
              right: 4,
              bottom: 8,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _round(s.muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                      s.muted ? labels.unmute : labels.mute, s.toggleMute),
                  if (s.fullscreen != null) _round(Icons.fullscreen_rounded, labels.fullscreen, s.fullscreen!),
                ],
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Container(
                  height: 3,
                  color: const Color(0x40FFFFFF),
                  alignment: Alignment.centerLeft,
                  child: FractionallySizedBox(
                      widthFactor: s.progress, heightFactor: 1, child: const ColoredBox(color: _white)),
                ),
              ),
            ),
          ],
        );
    }
  }
}
