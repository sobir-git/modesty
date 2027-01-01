import 'package:flutter/material.dart';
import 'package:modesty/modesty.dart';

import 'video_demo.dart';

/// Paste the image URLs you want to try (product photos work best).
const urls = <String>[
  'https://picsum.photos/id/1011/600/600',
  'https://picsum.photos/id/1025/600/600',
  'https://picsum.photos/id/1035/600/600',
  'https://picsum.photos/id/1043/600/600',
  'https://picsum.photos/id/1062/600/600',
  'https://picsum.photos/id/1074/600/600',
];

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  ModestyFilter.shared = ModestyFilter(
    cache: ModestyCache(modelId: ModestyModel.id, store: await FileModestyStore.inAppSupport()),
    onEvent: (e) {
      if (e.type == ModestyEventType.scored) {
        debugPrint('${e.key}: ${e.result} '
            '(decode ${e.decodeMicros ~/ 1000} ms, model ${e.inferenceMicros ~/ 1000} ms)');
      }
    },
  );
  runApp(const ExampleApp());
  WidgetsBinding.instance.addPostFrameCallback((_) => ModestyFilter.shared.warmUp());
}

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'modesty example',
        home: Scaffold(
          appBar: AppBar(
            title: const Text('modesty'),
            actions: [
              Builder(
                builder: (context) => IconButton(
                  tooltip: 'Video',
                  icon: const Icon(Icons.play_circle_outline),
                  onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const VideoDemo())),
                ),
              ),
              // Debug only: never give end users this switch.
              ValueListenableBuilder<bool>(
                valueListenable: ModestyFilter.shared.revealObscured,
                builder: (_, on, _) => IconButton(
                  tooltip: 'Debug: show obscured images',
                  icon: Icon(on ? Icons.visibility : Icons.visibility_off),
                  onPressed: () => ModestyFilter.shared.revealObscured.value = !on,
                ),
              ),
            ],
          ),
          body: GridView.builder(
            padding: const EdgeInsets.all(8),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
            ),
            itemCount: urls.length,
            itemBuilder: (_, i) => ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: ModestImage(
                url: urls[i],
                builder: (_) => Image.network(urls[i], fit: BoxFit.cover),
                partlyBuilder: (_, r) => Image(image: ModestPartsImage(NetworkImage(urls[i]), r.area!), fit: BoxFit.cover),
                onResult: (r) => debugPrint('${urls[i]} -> ${r.verdict.name}'),
              ),
            ),
          ),
        ),
      );
}
