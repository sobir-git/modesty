package io.github.sobirgit.modesty;

import android.os.Handler;
import android.os.Looper;
import androidx.annotation.NonNull;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Frames of videos for the model: one {@link FrameReader} with its own thread for each open video. */
public final class ModestyPlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {
  private interface Work {
    Object run() throws Exception;
  }

  private static final class Reader {
    final FrameReader frames;
    final ExecutorService thread = Executors.newSingleThreadExecutor();

    Reader(FrameReader frames) {
      this.frames = frames;
    }

    void close() {
      frames.cancel();
      thread.execute(frames::release);
      thread.shutdown();
    }
  }

  private final Handler main = new Handler(Looper.getMainLooper());
  private final Map<Integer, Reader> readers = new HashMap<>();
  private MethodChannel channel;
  private int last;

  @Override
  public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
    channel = new MethodChannel(binding.getBinaryMessenger(), "modesty/frames");
    channel.setMethodCallHandler(this);
  }

  @Override
  public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
    channel.setMethodCallHandler(null);
    for (Reader r : readers.values()) r.close();
    readers.clear();
  }

  @Override
  public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
    if (call.method.equals("open")) {
      Map<String, String> headers = call.argument("headers");
      readers.put(++last, new Reader(new FrameReader(call.argument("url"), headers, call.argument("maxSide"))));
      result.success(last);
      return;
    }
    if (call.method.equals("warm")) {
      new Thread(() -> FrameReader.decoders("video/avc")).start();
      result.success(null);
      return;
    }
    Integer id = call.argument("id");
    Reader r = readers.get(id);
    switch (call.method) {
      case "next":
        if (r == null) {
          result.error("closed", "The reader is closed", null);
          return;
        }
        long at = ((Number) call.argument("at")).longValue();
        on(r, result, () -> r.frames.next(at));
        break;
      case "close":
        readers.remove(id);
        if (r != null) r.close();
        result.success(null);
        break;
      default:
        result.notImplemented();
    }
  }

  private void on(Reader r, MethodChannel.Result result, Work work) {
    r.thread.execute(() -> {
      try {
        Object value = work.run();
        main.post(() -> result.success(value));
      } catch (Exception e) {
        String code = r.frames.networkBroken() ? "network" : "decoder";
        main.post(() -> result.error(code, e.toString(), null));
      }
    });
  }
}
