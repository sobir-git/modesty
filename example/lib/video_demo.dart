import 'package:flutter/material.dart';
import 'package:modesty/modesty.dart';

/// Paste a product video URL to try (an mp4 of a few MB).
const videoUrl = 'https://cloud.video.taobao.com/play/u/2218685125591/p/1/e/6/t/1/534987756429.mp4';

/// Poster shown before playing; in a real app, the product's first photo
/// through [ModestImage].
const posterUrl = 'https://picsum.photos/id/1011/600/600';

class VideoDemo extends StatefulWidget {
  const VideoDemo({super.key});

  @override
  State<VideoDemo> createState() => _VideoDemoState();
}

class _VideoDemoState extends State<VideoDemo> {
  late final _video = ModestVideoController(
    url: videoUrl,
    onResult: (r) => debugPrint('video -> ${r.verdict.name} (${r.source.name}, ${r.score ?? r.error})'),
  );

  @override
  void dispose() {
    _video.dispose();
    super.dispose();
  }

  Widget _cover(BuildContext context) => ModestImage(
        url: posterUrl,
        builder: (_) => Image.network(posterUrl, fit: BoxFit.cover),
      );

  void _fullscreen() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white),
        // The same controller: playback goes on where it was.
        body: ModestVideo(controller: _video, coverBuilder: _cover),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('ModestVideo')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: ModestVideo(controller: _video, coverBuilder: _cover, onFullscreen: _fullscreen),
              ),
            ),
            const SizedBox(height: 12),
            const Text('Nothing is fetched until you tap play. Then the video streams and plays muted '
                'as soon as its first frame is checked on the device; the rest is checked while it plays, '
                'and only the sensitive parts are blurred.'),
          ],
        ),
      );
}
