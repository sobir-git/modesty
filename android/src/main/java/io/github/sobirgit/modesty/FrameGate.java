package io.github.sobirgit.modesty;

import android.content.Context;
import android.opengl.GLES20;
import androidx.annotation.OptIn;
import androidx.media3.common.C;
import androidx.media3.common.GlObjectsProvider;
import androidx.media3.common.GlTextureInfo;
import androidx.media3.common.VideoFrameProcessingException;
import androidx.media3.common.util.GlProgram;
import androidx.media3.common.util.GlUtil;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.effect.GlEffect;
import androidx.media3.effect.GlShaderProgram;
import java.nio.ByteBuffer;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

/**
 * The only way from the decoder to the screen. Eight times in a second of video it gives a small copy of
 * one frame to the model, and that frame and those up to the next check wait here until the answer. With
 * the answer may come the parts to blur in all of them. Without "safe" the last approved picture stays.
 * Sound goes on.
 *
 * <p>The player works ahead of the screen, so the next check is already known when the first of these
 * frames must show, and a check that is quick enough is not seen at all.
 */
@OptIn(markerClass = UnstableApi.class)
final class FrameGate implements GlEffect {
  interface Listener {
    /**
     * On the drawing thread: answer with {@link #decide}. The copy shows the whole frame, or the part in
     * {@code view} (left, top, width and height as shares of it); {@code small} always shows all of it.
     */
    void onHeld(int token, long atUs, byte[] rgba, float[] view, byte[] small);

    /** On the drawing thread: the answer for this frame cannot wait for the next one. */
    void onDue(int token);

    /** On the drawing thread: the first approved picture is in the texture. */
    void onShown();

    /** On the drawing thread: the copy asked for with {@link #copy}; null when there is none. */
    void onCopied(int token, Pixels picture);
  }

  /** A whole frame: RGBA, the top row first. */
  static final class Pixels {
    final ByteBuffer rgba;
    final int width, height;

    Pixels(ByteBuffer rgba, int width, int height) {
      this.rgba = rgba;
      this.width = width;
      this.height = height;
    }
  }

  static final int SIDE = 160;

  /** Between two checks; the second one on a phone where a check takes longer than {@link #SLOW_MS}. */
  static final long EVERY_US = 125_000, EVERY_SLOW_US = 250_000;

  private static final long SLOW_MS = 60;

  /** The side of the map of parts to blur: one byte for each point, 255 = blur, the top row first. */
  static final int MAP = 40;

  /** The side of the softened picture: it has no detail. */
  private static final int SOFT = 80;

  /** How strong the blur is: sigma as a share of the longer side. */
  private static final float STRENGTH = 1 / 17f;

  /**
   * The parts of a frame that the model sees enlarged, for an upright, a wide and a nearly square one:
   * left, top, width and height. They overlap.
   */
  private static final float[][][] PARTS_OF = {
    {{0, 0, 1, 0.6f}, {0, 0.4f, 1, 0.6f}},
    {{0, 0, 0.6f, 1}, {0.4f, 0, 0.6f, 1}},
    {{0.15f, 0, 0.7f, 0.7f}, {0.15f, 0.3f, 0.7f, 0.7f}}
  };

  /** The longer side of a copy ({@link #copy}). */
  private static final int COPY_SIDE = 1280;

  /** Without an answer a frame counts as sensitive. The first answer may wait for the model to load. */
  private static final long FIRST_WAIT_MS = 9_000, WAIT_MS = 4_000;

  /** Frames in work: those up to the next check, and those that are ready and wait for their time. */
  private static final int FRAMES = 10;

  /** The next frame to check did not come for so long, and nothing is left to show: do without it. */
  private static final long ALONE_MS = 50;

  /** The player draws here ({@link GatedPlayer}), so the gate can come back when an answer is there. */
  final ScheduledExecutorService thread =
      Executors.newSingleThreadScheduledExecutor(job -> new Thread(job, "modesty-gate"));

  private volatile Program program;

  private final Listener listener;
  private final Object lock = new Object();

  /** One frame that the model sees, and all frames up to the next one. */
  private static final class Check {
    final int token;
    final long asked = System.nanoTime();
    boolean answered, safe, wanted, due;
    byte[] blur;

    Check(int token) {
      this.token = token;
    }
  }

  private final ArrayDeque<Check> open = new ArrayDeque<>();
  private int token;
  private boolean answered, known;
  private long took;
  private volatile int jumps;
  private volatile boolean closed;

  /** For tests and measurements. */
  volatile int drawn;

  volatile long drawnAtUs = -1;

  FrameGate(Listener listener) {
    this.listener = listener;
  }

  private Check find(int token) {
    for (Check c : open) if (c.token == token) return c;
    return null;
  }

  /** This frame is also wanted as a picture. False: it does not wait any more. */
  boolean copy(int token) {
    synchronized (lock) {
      Check c = find(token);
      if (closed || c == null || c.answered) return false;
      c.wanted = true;
      return true;
    }
  }

  void decide(int token, boolean safe, byte[] blur) {
    synchronized (lock) {
      Check c = find(token);
      if (c == null || c.answered) return;
      // A map that is not one: nobody knows the parts.
      c.safe = safe && (blur == null || blur.length == MAP * MAP);
      c.blur = c.safe ? blur : null;
      c.answered = answered = true;
    }
    wake();
  }

  /** The model is done with this frame. The answer may still wait for the next one. */
  void checked(int token) {
    synchronized (lock) {
      Check c = find(token);
      // The first one may have waited for the model to load.
      if (c != null && known) took = (System.nanoTime() - c.asked) / 1_000_000;
      known = true;
    }
  }

  /** The video goes to another place: the frames that wait are not needed any more. */
  void jump() {
    synchronized (lock) {
      jumps++;
    }
    wake();
  }

  void close() {
    closed = true;
  }

  /** After the player is released: it draws on this thread until then. */
  void end() {
    thread.shutdownNow();
  }

  /** Looks at the waiting frames again, on the drawing thread. */
  private void wake() {
    later(0);
  }

  private void later(long ms) {
    Program p = program;
    if (p == null) return;
    try {
      thread.schedule(p::look, ms, TimeUnit.MILLISECONDS);
    } catch (RejectedExecutionException e) {
      // Closed.
    }
  }

  private boolean isAnswered(Check c) {
    synchronized (lock) {
      return c.answered;
    }
  }

  @Override
  public GlShaderProgram toGlShaderProgram(Context context, boolean useHdr) throws VideoFrameProcessingException {
    if (useHdr) throw new VideoFrameProcessingException("HDR video is not supported");
    return program = new Program();
  }

  /** A frame in one of the textures. */
  private static final class Frame {
    final GlTextureInfo picture;
    final long atUs;
    final Check check;

    /** The model saw this one. */
    final boolean first;

    Frame(GlTextureInfo picture, long atUs, Check check, boolean first) {
      this.picture = picture;
      this.atUs = atUs;
      this.check = check;
      this.first = first;
    }
  }

  /** All methods run on the drawing thread. */
  private final class Program implements GlShaderProgram {
    private static final String CORNERS =
        "attribute vec4 position; varying vec2 at; uniform float flip;"
            + "void main() { gl_Position = position;"
            + "at = position.xy * 0.5 + 0.5; at.y = mix(at.y, 1.0 - at.y, flip); }";
    private static final String COPY =
        "precision highp float; varying vec2 at; uniform sampler2D frame;"
            + "void main() { gl_FragColor = vec4(texture2D(frame, at).rgb, 1.0); }";

    /** 4 x 4 samples for each pixel of the small copy: one alone would skip most of the picture. */
    private static final String SHRINK =
        "precision highp float; varying vec2 at; uniform sampler2D frame; uniform float size; uniform vec4 part;"
            + "void main() { vec3 sum = vec3(0.0);"
            + "for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++)"
            + "sum += texture2D(frame, part.xy + part.zw * (at + (vec2(float(x), float(y)) - 1.5) / size)).rgb;"
            + "gl_FragColor = vec4(sum / 16.0, 1.0); }";

    /** Half of a soft blur: across or down. Two small steps, because a large program takes long to get ready. */
    private static final String SOFTEN =
        "precision highp float; varying vec2 at; uniform sampler2D frame; uniform vec2 sigma;"
            + "void main() { vec3 sum = vec3(0.0); float all = 0.0;"
            + "for (int i = -4; i <= 4; i++) { float d = float(i) * 0.55; float w = exp(-0.5 * d * d); all += w;"
            + "sum += w * texture2D(frame, at + d * sigma).rgb; }"
            + "gl_FragColor = vec4(sum / all, 1.0); }";

    /** The small pictures have the top row first, the frame has it last. */
    private static final String PARTS =
        "precision highp float; varying vec2 at; uniform sampler2D frame; uniform sampler2D soft; uniform sampler2D map;"
            + "void main() { vec2 down = vec2(at.x, 1.0 - at.y);"
            + "float hide = min(1.0, 2.0 * texture2D(map, down).r);"
            + "gl_FragColor = vec4(mix(texture2D(frame, at).rgb, texture2D(soft, down).rgb, hide), 1.0); }";

    private final GlProgram copy, shrink, soften, parts;
    private final ByteBuffer pixels = ByteBuffer.allocateDirect(SIDE * SIDE * 4);
    private final int[] output = new int[1];
    private int small, smallFbo;

    /** For blurred parts: the small copy made smaller, that one softened across, then down, and the map. */
    private int less, lessFbo, half, halfFbo, soft, softFbo, map;

    private byte[] blur;
    private final ByteBuffer fewPixels = ByteBuffer.allocateDirect(MAP * MAP * 4);
    private long every = EVERY_US;
    private int width, height;
    private int since = -1;
    private long next = Long.MIN_VALUE, last = Long.MIN_VALUE;
    private int count;
    private boolean shown, released, ended;
    private long arrived;

    private InputListener input = new InputListener() {};
    private OutputListener out = new OutputListener() {};
    private ErrorListener errors = e -> {};
    private Executor errorsOn = Runnable::run;

    /** Free textures, frames that wait for an answer, and pictures that wait for their time. */
    private final ArrayDeque<GlTextureInfo> free = new ArrayDeque<>();
    private final ArrayDeque<Frame> waiting = new ArrayDeque<>();
    private final ArrayList<GlTextureInfo> given = new ArrayList<>();
    private final ArrayList<GlTextureInfo> textures = new ArrayList<>();

    /** The last approved picture. It is not used again before there is a newer one. */
    private GlTextureInfo approved;

    private GlTextureInfo firstShown;

    private Check newest, uploaded;

    Program() throws VideoFrameProcessingException {
      try {
        copy = program(COPY, 0);
        shrink = program(SHRINK, 0);
        soften = program(SOFTEN, 0);
        parts = program(PARTS, 0);
        small = GlUtil.createTexture(SIDE, SIDE, false);
        smallFbo = GlUtil.createFboForTexture(small);
        less = GlUtil.createTexture(MAP, MAP, false);
        lessFbo = GlUtil.createFboForTexture(less);
        half = GlUtil.createTexture(SOFT, SOFT, false);
        halfFbo = GlUtil.createFboForTexture(half);
        soft = GlUtil.createTexture(SOFT, SOFT, false);
        softFbo = GlUtil.createFboForTexture(soft);
        map = GlUtil.createTexture(MAP, MAP, false);
      } catch (GlUtil.GlException e) {
        throw new VideoFrameProcessingException(e);
      }
    }

    private GlProgram program(String fragment, float flip) throws GlUtil.GlException {
      GlProgram p = new GlProgram(CORNERS, fragment);
      p.setBufferAttribute(
          "position", GlUtil.getNormalizedCoordinateBounds(), GlUtil.HOMOGENEOUS_COORDINATE_VECTOR_SIZE);
      p.setFloatUniform("flip", flip);
      return p;
    }

    @Override
    public void setInputListener(InputListener listener) {
      input = listener;
      for (int i = waiting.size() + given.size(); i < FRAMES; i++) listener.onReadyToAcceptInputFrame();
    }

    @Override
    public void setOutputListener(OutputListener listener) {
      out = listener;
    }

    @Override
    public void setErrorListener(Executor executor, ErrorListener listener) {
      errorsOn = executor;
      errors = listener;
    }

    private void fail(Exception e) {
      errorsOn.execute(() -> errors.onError(VideoFrameProcessingException.from(e)));
    }

    /** One texture for each frame in work, one for the last approved picture, one to paint the next into. */
    private void resize(int width, int height) throws GlUtil.GlException {
      // A picture that is on its way to the screen is deleted when it was shown.
      for (GlTextureInfo t : textures) if (!given.contains(t)) t.release();
      textures.clear();
      free.clear();
      approved = null;
      this.width = width;
      this.height = height;
      for (int i = 0; i < FRAMES + 2; i++) {
        int texture = GlUtil.createTexture(width, height, false);
        GlTextureInfo t = 
            new GlTextureInfo(texture, GlUtil.createFboForTexture(texture), C.INDEX_UNSET, width, height);
        textures.add(t);
        free.add(t);
      }
    }

    private void deleteTextures() throws GlUtil.GlException {
      for (GlTextureInfo t : textures) t.release();
      textures.clear();
      free.clear();
      waiting.clear();
      given.clear();
      approved = null;
    }

    @Override
    public void queueInputFrame(GlObjectsProvider objects, GlTextureInfo frame, long atUs) {
      try {
        if (frame.width != width || frame.height != height) {
          dropAll();
          resize(frame.width, frame.height);
          forget();
        }
        arrived = System.nanoTime();
        int now = jumps;
        if (now != since || atUs < last) {
          dropAll();
          since = now;
          forget();
        }
        last = atUs;
        GlTextureInfo mine = free.remove();
        GlUtil.focusFramebufferUsingCurrentContext(mine.fboId, width, height);
        draw(copy, frame.texId);
        input.onInputFrameProcessed(frame);
        boolean check = newest == null || atUs >= next;
        if (check) check(mine.texId, atUs);
        waiting.add(new Frame(mine, atUs, newest, check));
        pump();
      } catch (GlUtil.GlException | RuntimeException e) {
        fail(e);
      }
    }

    /** What comes now has nothing to do with what was before. */
    private void forget() {
      newest = null;
      next = Long.MIN_VALUE;
      count = 0;
    }

    private void check(int frame, long atUs) throws GlUtil.GlException {
      // Whole, a part, whole, the other part.
      float[] view = count % 2 == 0 ? null : PARTS_OF[shape()][count / 2 % 2];
      count++;
      byte[] rgba = read(frame, view);
      // All of it, for the package to see whether the picture changed.
      if (view != null) {
        GlUtil.focusFramebufferUsingCurrentContext(smallFbo, SIDE, SIDE);
        shrinkTo(SIDE, 1, frame, null);
      }
      GlUtil.focusFramebufferUsingCurrentContext(lessFbo, MAP, MAP);
      shrinkTo(MAP, 0, small, null);
      byte[] few = pixels(MAP, fewPixels);
      synchronized (lock) {
        newest = new Check(++token);
        open.add(newest);
        every = took > SLOW_MS ? EVERY_SLOW_US : EVERY_US;
      }
      next = (Math.floorDiv(atUs, every) + 1) * every;
      later((answered ? WAIT_MS : FIRST_WAIT_MS) + 1);
      listener.onHeld(newest.token, atUs, rgba, view, few);
    }

    private int shape() {
      return height * 5L >= width * 6L ? 0 : width * 5L >= height * 6L ? 1 : 2;
    }

    /** From {@link #wake} and {@link #later}. */
    private void look() {
      if (released) return;
      try {
        pump();
      } catch (GlUtil.GlException | RuntimeException e) {
        fail(e);
      }
    }

    /** Hands over all pictures that are decided. */
    private void pump() throws GlUtil.GlException {
      while (!waiting.isEmpty()) {
        Frame f = waiting.peek();
        if (closed || jumps != since) {
          waiting.remove();
          drop(f);
          continue;
        }
        if (!isAnswered(f.check)) {
          long age = (System.nanoTime() - f.check.asked) / 1_000_000, wait = answered ? WAIT_MS : FIRST_WAIT_MS;
          if (age < wait) {
            if (f.check == newest && !f.check.due) askNow(f.check);
            return;
          }
          // Nobody answers: these pictures count as sensitive.
          synchronized (lock) {
            f.check.answered = true;
          }
        }
        waiting.remove();
        show(f);
      }
      finish();
    }

    /** The answer waits for the next check, unless none can come: no room, or no more frames. */
    private void askNow(Check c) {
      boolean full = waiting.size() + given.size() >= FRAMES;
      if (!given.isEmpty()) return;
      long quiet = (System.nanoTime() - arrived) / 1_000_000;
      if (!full && quiet < ALONE_MS) {
        later(ALONE_MS - quiet + 1);
        return;
      }
      c.due = true;
      listener.onDue(c.token);
    }

    private void delete(GlTextureInfo picture) {
      try {
        picture.release();
      } catch (GlUtil.GlException e) {
        fail(e);
      }
    }

    private void dropAll() {
      while (!waiting.isEmpty()) drop(waiting.remove());
    }

    private void drop(Frame f) {
      free.add(f.picture);
      if (f.first) done(f);
      input.onReadyToAcceptInputFrame();
    }

    /** The question is over; the copy is taken from the frame before anything is painted over it. */
    private void done(Frame f) {
      boolean wanted;
      synchronized (lock) {
        open.remove(f.check);
        wanted = f.check.wanted;
      }
      if (wanted) listener.onCopied(f.check.token, closed ? null : whole(f.picture.texId));
    }

    private void show(Frame f) throws GlUtil.GlException {
      if (f.first) done(f);
      GlTextureInfo picture = f.picture;
      if (!f.check.safe) {
        GlUtil.focusFramebufferUsingCurrentContext(picture.fboId, width, height);
        if (approved == null) GlUtil.clearFocusedBuffers();
        else draw(copy, approved.texId);
      } else {
        if (f.check.blur != null) {
          if (uploaded != f.check) upload(f.check.blur);
          uploaded = f.check;
          GlTextureInfo painted = free.remove();
          drawParts(picture.texId, painted.fboId);
          free.add(picture);
          picture = painted;
        }
        if (firstShown == null) firstShown = picture;
        GlTextureInfo before = approved;
        approved = picture;
        if (before != null && !given.contains(before)) free.add(before);
        drawn++;
        drawnAtUs = f.atUs;
      }
      given.add(picture);
      out.onOutputFrameAvailable(picture, f.atUs);
    }

    /** The player has copied this picture to the screen's texture. Before, that is still black. */
    @Override
    public void releaseOutputFrame(GlTextureInfo picture) {
      if (!given.remove(picture)) return;
      if (!textures.contains(picture)) delete(picture);
      else if (picture != approved) free.add(picture);
      if (!shown && picture == firstShown) {
        shown = true;
        listener.onShown();
      }
      input.onReadyToAcceptInputFrame();
      try {
        pump();
      } catch (GlUtil.GlException | RuntimeException e) {
        fail(e);
      }
    }

    /** The player calls it between two videos, and not at the end of the last one. */
    @Override
    public void signalEndOfCurrentInputStream() {
      ended = true;
      finish();
    }

    private void finish() {
      if (!ended || !waiting.isEmpty()) return;
      ended = false;
      // The video may start again: its end says nothing about that.
      forget();
      out.onCurrentOutputStreamEnded();
    }

    private void upload(byte[] blur) throws GlUtil.GlException {
      GLES20.glActiveTexture(GLES20.GL_TEXTURE0);
      GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, map);
      GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 1);
      GLES20.glTexImage2D(GLES20.GL_TEXTURE_2D, 0, GLES20.GL_LUMINANCE, MAP, MAP, 0, GLES20.GL_LUMINANCE,
          GLES20.GL_UNSIGNED_BYTE, ByteBuffer.wrap(blur));
      GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 4);
      GlUtil.checkGlError();
    }

    /** The frame with the parts of the map blurred, into another picture. */
    private void drawParts(int frame, int to) throws GlUtil.GlException {
      GlUtil.focusFramebufferUsingCurrentContext(smallFbo, SIDE, SIDE);
      shrinkTo(SIDE, 1, frame, null);
      GlUtil.focusFramebufferUsingCurrentContext(lessFbo, MAP, MAP);
      shrinkTo(MAP, 0, small, null);
      // As strong on every shape of picture.
      float sigma = Math.max(width, height) * STRENGTH;
      GlUtil.focusFramebufferUsingCurrentContext(halfFbo, SOFT, SOFT);
      soften.setFloatsUniform("sigma", new float[] {sigma / width, 0});
      draw(soften, less);
      GlUtil.focusFramebufferUsingCurrentContext(softFbo, SOFT, SOFT);
      soften.setFloatsUniform("sigma", new float[] {0, sigma / height});
      draw(soften, half);
      GlUtil.focusFramebufferUsingCurrentContext(to, width, height);
      parts.use();
      parts.setSamplerTexIdUniform("soft", soft, 1);
      parts.setSamplerTexIdUniform("map", map, 2);
      draw(parts, frame);
    }

    /** The frame, or a part of it, as the model wants it: RGBA, the top row first. */
    private byte[] read(int frame, float[] view) throws GlUtil.GlException {
      GlUtil.focusFramebufferUsingCurrentContext(smallFbo, SIDE, SIDE);
      shrinkTo(SIDE, 1, frame, view);
      return pixels(SIDE, pixels);
    }

    private byte[] pixels(int side, ByteBuffer through) throws GlUtil.GlException {
      byte[] rgba = new byte[side * side * 4];
      through.clear();
      GLES20.glReadPixels(0, 0, side, side, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, through);
      GlUtil.checkGlError();
      through.get(rgba);
      return rgba;
    }

    /** The whole frame, or null: a copy never stops the video. */
    private Pixels whole(int frame) {
      int texture = 0, fbo = 0;
      GLES20.glGetIntegerv(GLES20.GL_FRAMEBUFFER_BINDING, output, 0);
      try {
        float scale = Math.min(1f, (float) COPY_SIDE / Math.max(width, height));
        int w = Math.max(1, Math.round(width * scale)), h = Math.max(1, Math.round(height * scale));
        ByteBuffer rgba = ByteBuffer.allocateDirect(w * h * 4);
        texture = GlUtil.createTexture(w, h, false);
        fbo = GlUtil.createFboForTexture(texture);
        GlUtil.focusFramebufferUsingCurrentContext(fbo, w, h);
        copy.setFloatUniform("flip", 1);
        draw(copy, frame);
        GLES20.glReadPixels(0, 0, w, h, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, rgba);
        GlUtil.checkGlError();
        return new Pixels(rgba, w, h);
      } catch (GlUtil.GlException | OutOfMemoryError e) {
        return null;
      } finally {
        copy.setFloatUniform("flip", 0);
        try {
          GlUtil.focusFramebufferUsingCurrentContext(output[0], width, height);
          if (fbo != 0) GlUtil.deleteFbo(fbo);
          if (texture != 0) GlUtil.deleteTexture(texture);
        } catch (GlUtil.GlException e) {
          // The next draw reports it.
        }
      }
    }

    /** {@code view}: the part of the frame to take; null = all of it. */
    private void shrinkTo(int side, float flip, int from, float[] view) throws GlUtil.GlException {
      shrink.setFloatUniform("size", 4f * side);
      shrink.setFloatUniform("flip", flip);
      // A view counts from the top, the frame from the bottom.
      shrink.setFloatsUniform(
          "part",
          view == null ? new float[] {0, 0, 1, 1} : new float[] {view[0], 1 - view[1] - view[3], view[2], view[3]});
      draw(shrink, from);
    }

    private void draw(GlProgram p, int frame) throws GlUtil.GlException {
      p.use();
      p.setSamplerTexIdUniform("frame", frame, /* texUnitIndex= */ 0);
      p.bindAttributesAndUniforms();
      GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4);
      GlUtil.checkGlError();
    }

    @Override
    public void flush() {
      waiting.clear();
      given.clear();
      free.clear();
      for (GlTextureInfo t : textures) if (t != approved) free.add(t);
      synchronized (lock) {
        open.clear();
      }
      last = Long.MIN_VALUE;
      ended = false;
      forget();
      input.onFlush();
      for (int i = 0; i < FRAMES; i++) input.onReadyToAcceptInputFrame();
    }

    @Override
    public void release() throws VideoFrameProcessingException {
      released = true;
      try {
        deleteTextures();
        copy.delete();
        shrink.delete();
        soften.delete();
        parts.delete();
        for (int fbo : new int[] {smallFbo, lessFbo, halfFbo, softFbo}) GlUtil.deleteFbo(fbo);
        for (int texture : new int[] {small, less, half, soft, map}) GlUtil.deleteTexture(texture);
      } catch (GlUtil.GlException e) {
        throw new VideoFrameProcessingException(e);
      }
    }
  }
}
