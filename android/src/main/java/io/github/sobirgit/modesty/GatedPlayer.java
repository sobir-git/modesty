package io.github.sobirgit.modesty;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.view.Surface;
import android.view.SurfaceHolder;
import androidx.annotation.NonNull;
import androidx.annotation.OptIn;
import androidx.media3.common.AudioAttributes;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MediaItem;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.common.Tracks;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.datasource.DefaultDataSource;
import androidx.media3.datasource.DefaultHttpDataSource;
import androidx.media3.exoplayer.DefaultLoadControl;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.effect.DefaultVideoFrameProcessor;
import androidx.media3.effect.SingleInputVideoGraph;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.Renderer;
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector;
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory;
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer;
import androidx.media3.exoplayer.video.PlaybackVideoGraphWrapper;
import androidx.media3.exoplayer.video.VideoFrameReleaseControl;
import androidx.media3.exoplayer.video.VideoRendererEventListener;
import io.flutter.view.TextureRegistry;
import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** ExoPlayer whose picture goes through a {@link FrameGate} into a Flutter texture. Main thread only. */
@OptIn(markerClass = UnstableApi.class)
final class GatedPlayer implements Player.Listener, FrameGate.Listener {
  interface Events {
    void send(String event, Map<String, Object> values);
  }

  interface Answer {
    void give(byte[] jpeg);
  }

  private static final long TICK_MS = 100;

  /** Copies of frames become JPEGs here, behind everything the person waits for. */
  private static final ExecutorService ENCODER =
      Executors.newSingleThreadExecutor(
          job -> {
            Thread t =
                new Thread(
                    () -> {
                      android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_BACKGROUND);
                      job.run();
                    },
                    "modesty-jpeg");
            t.setDaemon(true);
            return t;
          });

  private final Handler main = new Handler(Looper.getMainLooper());
  private final Events events;
  private final TextureRegistry.SurfaceTextureEntry texture;
  private final Output output;
  private final FrameGate gate = new FrameGate(this);
  private final ExoPlayer player;
  private final Runnable tick = this::tick;
  private int width, height;
  private boolean ready, shown, closed;
  private final Map<Integer, Answer> copies = new HashMap<>();

  GatedPlayer(
      Context context,
      TextureRegistry.SurfaceTextureEntry texture,
      Events events,
      String url,
      Map<String, String> headers,
      float volume,
      boolean looping,
      boolean play) {
    this.events = events;
    this.texture = texture;
    output = new Output(texture);

    DefaultHttpDataSource.Factory http = new DefaultHttpDataSource.Factory().setAllowCrossProtocolRedirects(true);
    http.setDefaultRequestProperties(headers);
    // This phone's own address answers when the bytes are there. That may be after play is tapped.
    if (url.startsWith("http://127.0.0.1:")) http.setReadTimeoutMs(0);
    for (Map.Entry<String, String> h : headers.entrySet()) {
      if (h.getKey().equalsIgnoreCase("User-Agent")) http.setUserAgent(h.getValue());
    }
    player =
        new ExoPlayer.Builder(context, new Renderers(context, gate.thread).setEnableDecoderFallback(true))
            .setMediaSourceFactory(new DefaultMediaSourceFactory(new DefaultDataSource.Factory(context, http)))
            // Starts with a quarter of a second in hand: the person waits for the picture, not for a buffer.
            .setLoadControl(new DefaultLoadControl.Builder().setBufferDurationsMs(15_000, 30_000, 250, 1_500).build())
            .build();
    player.setHandleAudioBecomingNoisy(true);
    player.setVideoEffects(Collections.singletonList(gate));
    player.setVideoSurfaceHolder(output);
    player.addListener(this);
    volume(volume);
    looping(looping);
    player.setPlayWhenReady(play);
    player.setMediaItem(MediaItem.fromUri(url.startsWith("/") ? Uri.fromFile(new java.io.File(url)) : Uri.parse(url)));
    player.prepare();
  }

  void play() {
    player.play();
  }

  void pause() {
    player.pause();
  }

  void volume(float volume) {
    player.setVolume(volume);
    // Without sound it leaves the person's music alone.
    player.setAudioAttributes(
        new AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(),
        volume > 0);
  }

  void looping(boolean looping) {
    player.setRepeatMode(looping ? Player.REPEAT_MODE_ONE : Player.REPEAT_MODE_OFF);
  }

  void seek(long ms) {
    gate.jump();
    player.seekTo(ms);
    state();
  }

  void decide(int token, boolean safe, byte[] blur) {
    gate.decide(token, safe, blur);
  }

  void checked(int token) {
    gate.checked(token);
  }

  /** The frame that waits for its answer, as a JPEG. Ask before {@link #decide}. */
  void copy(int token, Answer answer) {
    if (closed || !gate.copy(token)) {
      answer.give(null);
      return;
    }
    copies.put(token, answer);
  }

  void close() {
    if (closed) return;
    closed = true;
    for (Answer a : copies.values()) a.give(null);
    copies.clear();
    main.removeCallbacksAndMessages(null);
    gate.close();
    player.release();
    gate.end();
    output.release();
    texture.release();
  }

  // From the drawing thread.

  @Override
  public void onHeld(int token, long atUs, byte[] rgba, float[] view, byte[] small) {
    main.post(
        () -> {
          if (closed) return;
          Map<String, Object> v = new HashMap<>();
          v.put("token", token);
          v.put("at", atUs);
          v.put("rgba", rgba);
          if (view != null) v.put("view", new double[] {view[0], view[1], view[2], view[3]});
          v.put("small", small);
          events.send("frame", v);
        });
  }

  @Override
  public void onDue(int token) {
    main.post(
        () -> {
          if (closed) return;
          Map<String, Object> v = new HashMap<>();
          v.put("token", token);
          events.send("due", v);
        });
  }

  @Override
  public void onShown() {
    main.post(
        () -> {
          if (closed) return;
          shown = true;
          state();
        });
  }

  @Override
  public void onCopied(int token, FrameGate.Pixels picture) {
    ENCODER.execute(
        () -> {
          byte[] jpeg = picture == null ? null : jpeg(picture);
          main.post(
              () -> {
                Answer a = copies.remove(token);
                if (a != null) a.give(jpeg);
              });
        });
  }

  private static byte[] jpeg(FrameGate.Pixels p) {
    try {
      Bitmap b = Bitmap.createBitmap(p.width, p.height, Bitmap.Config.ARGB_8888);
      p.rgba.rewind();
      b.copyPixelsFromBuffer(p.rgba);
      ByteArrayOutputStream out = new ByteArrayOutputStream();
      boolean ok = b.compress(Bitmap.CompressFormat.JPEG, 95, out);
      b.recycle();
      return ok ? out.toByteArray() : null;
    } catch (RuntimeException | OutOfMemoryError e) {
      return null;
    }
  }

  // From the player.

  @Override
  public void onTracksChanged(@NonNull Tracks tracks) {
    for (Tracks.Group g : tracks.getGroups()) {
      if (g.getType() != C.TRACK_TYPE_VIDEO || !g.isSelected()) continue;
      Format f = g.getTrackFormat(0);
      if (f.width <= 0 || f.height <= 0) continue;
      boolean turned = f.rotationDegrees % 180 != 0;
      int w = Math.max(1, Math.round(f.width * f.pixelWidthHeightRatio));
      width = turned ? f.height : w;
      height = turned ? w : f.height;
      // Known before the first answer, so nothing is drawn at a wrong size.
      output.resize(width, height);
    }
    tellReady();
  }

  @Override
  public void onPlaybackStateChanged(int state) {
    tellReady();
    // Stopped at the end: a jump back to the start must not play by itself.
    if (state == Player.STATE_ENDED) player.pause();
    tick();
  }

  @Override
  public void onPlayWhenReadyChanged(boolean playWhenReady, int reason) {
    tick();
  }

  @Override
  public void onIsPlayingChanged(boolean isPlaying) {
    tick();
  }

  @Override
  public void onPlayerError(@NonNull PlaybackException e) {
    if (closed) return;
    Map<String, Object> v = new HashMap<>();
    Throwable cause = e.getCause();
    v.put("message", e.getErrorCodeName() + (cause == null ? "" : ": " + cause));
    events.send("error", v);
  }

  private void tellReady() {
    if (closed || ready || width == 0 || player.getDuration() == C.TIME_UNSET) return;
    ready = true;
    Map<String, Object> v = new HashMap<>();
    v.put("width", width);
    v.put("height", height);
    v.put("duration", player.getDuration());
    events.send("ready", v);
  }

  private void tick() {
    main.removeCallbacks(tick);
    if (closed) return;
    state();
    if (player.isPlaying()) main.postDelayed(tick, TICK_MS);
  }

  private void state() {
    Map<String, Object> v = new HashMap<>();
    int s = player.getPlaybackState();
    v.put("position", player.getCurrentPosition());
    v.put("playing", player.getPlayWhenReady() && s != Player.STATE_ENDED);
    v.put("buffering", s == Player.STATE_BUFFERING);
    v.put("shown", shown);
    v.put("drawn", gate.drawn);
    v.put("drawn_at", gate.drawnAtUs);
    events.send("state", v);
  }

  /** The usual ones; only the video is drawn on the gate's own thread. */
  private static final class Renderers extends DefaultRenderersFactory {
    private final ExecutorService thread;

    Renderers(Context context, ExecutorService thread) {
      super(context);
      this.thread = thread;
    }

    @Override
    protected void buildVideoRenderers(
        @NonNull Context context,
        int extensionRendererMode,
        @NonNull MediaCodecSelector selector,
        boolean fallback,
        @NonNull Handler handler,
        @NonNull VideoRendererEventListener listener,
        long joiningTimeMs,
        @NonNull ArrayList<Renderer> out) {
      MediaCodecVideoRenderer.Builder usual =
          new MediaCodecVideoRenderer.Builder(context)
              .setCodecAdapterFactory(getCodecAdapterFactory())
              .setMediaCodecSelector(selector)
              .setAllowedJoiningTimeMs(joiningTimeMs)
              .setEnableDecoderFallback(fallback)
              .setEventHandler(handler)
              .setEventListener(listener)
              .setMaxDroppedFramesToNotify(MAX_DROPPED_VIDEO_FRAME_COUNT_TO_NOTIFY);
      out.add(
          new MediaCodecVideoRenderer(usual) {
            @NonNull
            @Override
            protected PlaybackVideoGraphWrapper createPlaybackVideoGraphWrapper(
                @NonNull Context context, @NonNull VideoFrameReleaseControl release) {
              return new PlaybackVideoGraphWrapper.Builder(context, release)
                  .setEnablePlaylistMode(true)
                  .setClock(getClock())
                  .setVideoGraphFactory(
                      new SingleInputVideoGraph.Factory(
                          new DefaultVideoFrameProcessor.Factory.Builder().setExecutorService(thread).build()))
                  .build();
            }
          });
    }
  }

  /** The texture as a surface with a known size: effects need one, and a plain Surface does not tell it. */
  private static final class Output implements SurfaceHolder {
    /** The longer side. Enough for a full screen, without the work of a larger video. */
    private static final int MAX = 1280;

    private final TextureRegistry.SurfaceTextureEntry texture;
    private final Surface surface;
    private final List<Callback> callbacks = new ArrayList<>();
    private Rect frame = new Rect(0, 0, 1, 1);

    Output(TextureRegistry.SurfaceTextureEntry texture) {
      this.texture = texture;
      surface = new Surface(texture.surfaceTexture());
    }

    void resize(int width, int height) {
      float scale = Math.min(1f, (float) MAX / Math.max(width, height));
      frame = new Rect(0, 0, Math.max(1, Math.round(width * scale)), Math.max(1, Math.round(height * scale)));
      texture.surfaceTexture().setDefaultBufferSize(frame.width(), frame.height());
      for (Callback c : new ArrayList<>(callbacks)) {
        c.surfaceChanged(this, PixelFormat.OPAQUE, frame.width(), frame.height());
      }
    }

    void release() {
      callbacks.clear();
      surface.release();
    }

    @Override
    public void addCallback(Callback callback) {
      callbacks.add(callback);
    }

    @Override
    public void removeCallback(Callback callback) {
      callbacks.remove(callback);
    }

    @Override
    public Surface getSurface() {
      return surface;
    }

    @Override
    public Rect getSurfaceFrame() {
      return new Rect(frame);
    }

    @Override
    public boolean isCreating() {
      return false;
    }

    @Override
    @SuppressWarnings("deprecation")
    public void setType(int type) {}

    @Override
    public void setFixedSize(int width, int height) {}

    @Override
    public void setSizeFromLayout() {}

    @Override
    public void setFormat(int format) {}

    @Override
    public void setKeepScreenOn(boolean screenOn) {}

    @Override
    public Canvas lockCanvas() {
      throw new UnsupportedOperationException();
    }

    @Override
    public Canvas lockCanvas(Rect dirty) {
      throw new UnsupportedOperationException();
    }

    @Override
    public void unlockCanvasAndPost(Canvas canvas) {
      throw new UnsupportedOperationException();
    }
  }
}
