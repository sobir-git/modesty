package io.github.sobirgit.modesty;

import androidx.annotation.NonNull;
import androidx.annotation.OptIn;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.view.TextureRegistry;
import java.util.HashMap;
import java.util.Map;

/** Video players for Dart, each with the id that Dart gave it. */
public final class ModestyPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
  private final Map<Integer, GatedPlayer> players = new HashMap<>();
  private FlutterPluginBinding flutter;
  private MethodChannel channel;

  @Override
  public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
    flutter = binding;
    channel = new MethodChannel(binding.getBinaryMessenger(), "modesty/player");
    channel.setMethodCallHandler(this);
  }

  @Override
  public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
    channel.setMethodCallHandler(null);
    closeAll();
  }

  private void closeAll() {
    for (GatedPlayer p : players.values()) p.close();
    players.clear();
  }

  @Override
  public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
    switch (call.method) {
      case "reset": // Dart started again (hot restart) and knows none of them.
        closeAll();
        result.success(null);
        return;
      case "warm":
        warm();
        result.success(null);
        return;
      case "open":
        result.success(open(call));
        return;
    }
    Integer id = call.argument("id");
    GatedPlayer p = players.get(id);
    if (p == null) {
      result.success(null);
      return;
    }
    switch (call.method) {
      case "play":
        p.play();
        break;
      case "pause":
        p.pause();
        break;
      case "seek":
        p.seek(((Number) call.argument("position")).longValue());
        break;
      case "volume":
        p.volume(((Number) call.argument("volume")).floatValue());
        break;
      case "looping":
        p.looping(Boolean.TRUE.equals(call.argument("looping")));
        break;
      case "decide":
        p.decide(
            ((Number) call.argument("token")).intValue(),
            Boolean.TRUE.equals(call.argument("safe")),
            call.argument("blur"));
        break;
      case "checked":
        p.checked(((Number) call.argument("token")).intValue());
        break;
      case "copy":
        p.copy(((Number) call.argument("token")).intValue(), result::success);
        return;
      case "close":
        players.remove(id);
        p.close();
        break;
      default:
        result.notImplemented();
        return;
    }
    result.success(null);
  }

  private long open(MethodCall call) {
    int id = call.argument("id");
    Map<String, String> headers = call.argument("headers");
    TextureRegistry.SurfaceTextureEntry texture = flutter.getTextureRegistry().createSurfaceTexture();
    long number = texture.id();
    players.put(
        id,
        new GatedPlayer(
            flutter.getApplicationContext(),
            texture,
            (event, values) -> {
              values.put("id", id);
              channel.invokeMethod(event, values);
            },
            call.argument("url"),
            headers,
            ((Number) call.argument("volume")).floatValue(),
            Boolean.TRUE.equals(call.argument("looping")),
            Boolean.TRUE.equals(call.argument("play"))));
    return number;
  }

  /** The list of decoders takes long to read the first time (0.3 s and more). */
  @OptIn(markerClass = UnstableApi.class)
  private static void warm() {
    new Thread(
            () -> {
              MediaCodecUtil.warmDecoderInfoCache(MimeTypes.VIDEO_H264, false, false);
              MediaCodecUtil.warmDecoderInfoCache(MimeTypes.AUDIO_AAC, false, false);
            })
        .start();
  }
}
