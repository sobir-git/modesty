import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'filter.dart';

/// Builds a picture of which only [ModestyResult.area] is obscured.
typedef ModestPartlyBuilder = Widget Function(BuildContext context, ModestyResult result);

/// Builds the obscured look around the real [image].
typedef ModestObscuredBuilder = Widget Function(BuildContext context, ModestyResult result, Widget image);

/// An image that is shown only after the filter has checked it.
///
/// - While the check runs, [placeholderBuilder] is shown: the image itself
///   never appears unchecked, not even for one frame.
/// - Safe: [builder] (your usual image widget, for example `Image.network`).
/// - Obscured, and the model knows which parts: [partlyBuilder], if you give
///   one. Use [ModestPartsImage] in it.
/// - Obscured otherwise: [obscuredBuilder] around [builder] (default:
///   [ModestBlur]).
///
/// The widget does not catch taps: a card stays tappable whatever the
/// verdict. When the answer is already known (cached), the first frame
/// shows it directly.
class ModestImage extends StatefulWidget {
  const ModestImage({
    super.key,
    required this.url,
    required this.builder,
    this.bytes,
    this.derivedFrom,
    this.filter,
    this.placeholderBuilder,
    this.partlyBuilder,
    this.obscuredBuilder,
    this.revealedBuilder,
    this.onResult,
    this.obscuredSemanticLabel = 'Hidden image',
  });

  /// The image's URL: what is downloaded and checked, and its cache key.
  final String url;

  /// Encoded bytes of the image when the app already has them. Nothing is
  /// downloaded then; [url] is only the cache key.
  final Uint8List? bytes;

  /// URL of the image this one was made from (a translated, cropped or
  /// retouched copy). The copy is obscured when either is.
  final String? derivedFrom;

  /// Default: [ModestyFilter.shared].
  final ModestyFilter? filter;

  /// The image itself.
  final WidgetBuilder builder;

  /// Shown while the check runs. Default: a light grey box.
  final WidgetBuilder? placeholderBuilder;

  /// The picture with only [ModestyResult.area] obscured (never null here).
  /// Without this builder the whole picture is obscured.
  final ModestPartlyBuilder? partlyBuilder;

  /// Obscured look. Default: [ModestBlur] over the image.
  final ModestObscuredBuilder? obscuredBuilder;

  /// Debug only: how an obscured image looks while
  /// [ModestyFilter.revealObscured] is on. Default: the image with a thin red
  /// frame and its score.
  final ModestObscuredBuilder? revealedBuilder;

  /// Called once per answer (outside build).
  final ValueChanged<ModestyResult>? onResult;

  final String obscuredSemanticLabel;

  @override
  State<ModestImage> createState() => _ModestImageState();
}

class _ModestImageState extends State<ModestImage> {
  ModestyResult? _result;
  Completer<void>? _cancel;
  int _gen = 0;

  ModestyFilter get _filter => widget.filter ?? ModestyFilter.shared;

  @override
  void initState() {
    super.initState();
    _filter.revealObscured.addListener(_onReveal);
    _resolve();
  }

  @override
  void didUpdateWidget(ModestImage old) {
    super.didUpdateWidget(old);
    final oldFilter = old.filter ?? ModestyFilter.shared;
    if (!identical(oldFilter, _filter)) {
      oldFilter.revealObscured.removeListener(_onReveal);
      _filter.revealObscured.addListener(_onReveal);
    }
    if (old.url != widget.url ||
        !identical(old.bytes, widget.bytes) ||
        old.derivedFrom != widget.derivedFrom ||
        !identical(oldFilter, _filter)) {
      _result = null;
      _resolve();
    }
  }

  @override
  void dispose() {
    _filter.revealObscured.removeListener(_onReveal);
    _stop();
    super.dispose();
  }

  void _onReveal() {
    if (mounted && _result?.obscured == true) setState(() {});
  }

  void _stop() {
    _gen++;
    final c = _cancel;
    _cancel = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  void _resolve() {
    _stop();
    final f = _filter;
    final main = f.peek(widget.url);
    final parent = widget.derivedFrom == null ? null : f.peek(widget.derivedFrom!);
    if (main != null && (widget.derivedFrom == null || parent != null)) {
      _set(_combine(main, parent));
      return;
    }
    final gen = _gen;
    final cancel = _cancel = Completer<void>();
    Future<ModestyResult?> get(String url, ModestyResult? known, {Uint8List? bytes}) =>
        known != null ? Future.value(known) : f.check(url, bytes: bytes, cancel: cancel.future);
    Future.wait([
      get(widget.url, main, bytes: widget.bytes),
      if (widget.derivedFrom != null) get(widget.derivedFrom!, parent),
    ]).then((r) {
      if (!mounted || gen != _gen || r.any((x) => x == null)) return;
      setState(() => _set(_combine(r[0]!, r.length > 1 ? r[1] : null)));
    });
  }

  static ModestyResult _combine(ModestyResult a, ModestyResult? b) {
    if (b == null || !b.obscured) return a;
    if (!a.obscured) return b;
    // Both: the parts of both, or the whole picture when one has none.
    final x = a.area, y = b.area;
    return ModestyResult(a.verdict, a.source,
        score: a.score, error: a.error, area: x == null || y == null ? null : x | y);
  }

  void _set(ModestyResult r) {
    _result = r;
    final cb = widget.onResult;
    if (cb != null) scheduleMicrotask(() => cb(r));
  }

  @override
  Widget build(BuildContext context) {
    final r = _result;
    if (r == null) return (widget.placeholderBuilder ?? _defaultPlaceholder)(context);
    if (!r.obscured) return widget.builder(context);
    if (!_filter.revealObscured.value && r.area != null && widget.partlyBuilder != null) {
      return widget.partlyBuilder!(context, r);
    }
    final image = widget.builder(context);
    if (_filter.revealObscured.value) {
      return (widget.revealedBuilder ?? _defaultRevealed)(context, r, image);
    }
    return Semantics(
      label: widget.obscuredSemanticLabel,
      image: true,
      excludeSemantics: true,
      child: (widget.obscuredBuilder ?? _defaultObscured)(context, r, image),
    );
  }
}

Widget _defaultPlaceholder(BuildContext context) => const _FillBox(color: Color(0xFFEDEDED));

Widget _defaultObscured(BuildContext context, ModestyResult result, Widget image) => ModestBlur(child: image);

Widget _defaultRevealed(BuildContext context, ModestyResult result, Widget image) => Stack(
      fit: StackFit.passthrough,
      children: [
        image,
        Positioned.fill(
          child: IgnorePointer(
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
        ),
      ],
    );

/// Fills the space it is given; square when the height is open.
class _FillBox extends StatelessWidget {
  const _FillBox({required this.color});
  final Color color;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (_, box) {
        final w = box.hasBoundedWidth ? box.maxWidth : 0.0;
        final h = box.hasBoundedHeight ? box.maxHeight : w;
        return SizedBox(width: w, height: h, child: ColoredBox(color: color));
      });
}

/// A heavy blur, scaled to the image's size so nothing in it can be made
/// out, with an optional small mark in the middle. Clipped to its bounds.
class ModestBlur extends StatelessWidget {
  const ModestBlur({
    super.key,
    required this.child,
    this.strength = 0.09,
    this.minSigma = 12,
    this.tint = const Color(0x33FFFFFF),
    this.mark = const ModestMark(),
  });

  final Widget child;

  /// Blur sigma as a share of the shorter side.
  final double strength;

  /// Smallest sigma in logical pixels.
  final double minSigma;

  /// Wash over the blur (flattens what colour shapes remain).
  final Color? tint;

  /// Shown in the middle; null for none.
  final Widget? mark;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (_, box) {
        final side = math.min(
          box.hasBoundedWidth ? box.maxWidth : 200.0,
          box.hasBoundedHeight ? box.maxHeight : (box.hasBoundedWidth ? box.maxWidth : 200.0),
        );
        final sigma = math.max(minSigma, side * strength);
        return ClipRect(
          child: Stack(
            fit: StackFit.passthrough,
            alignment: Alignment.center,
            children: [
              ImageFiltered(
                imageFilter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma, tileMode: TileMode.clamp),
                child: child,
              ),
              if (tint != null) Positioned.fill(child: IgnorePointer(child: ColoredBox(color: tint!))),
              // Centred loosely: the stack passes its full size to plain children.
              if (mark != null) Center(child: IgnorePointer(child: mark!)),
            ],
          ),
        );
      });
}

/// The default mark on an obscured image: a small crossed-out eye.
class ModestMark extends StatelessWidget {
  const ModestMark({super.key, this.size = 28, this.color = const Color(0xFFFFFFFF)});
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => Icon(
        Icons.visibility_off_rounded,
        size: size,
        color: color,
        shadows: const [Shadow(color: Color(0x66000000), blurRadius: 8)],
      );
}
