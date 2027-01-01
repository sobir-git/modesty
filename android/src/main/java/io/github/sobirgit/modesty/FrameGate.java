package io.github.sobirgit.modesty;

import android.content.Context;
import android.opengl.GLES20;
import androidx.annotation.OptIn;
import androidx.media3.common.GlTextureInfo;
import androidx.media3.common.VideoFrameProcessingException;
import androidx.media3.common.util.GlProgram;
import androidx.media3.common.util.GlUtil;
import androidx.media3.common.util.Size;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.effect.BaseGlShaderProgram;
import androidx.media3.effect.GlEffect;
import androidx.media3.effect.GlShaderProgram;
import java.nio.ByteBuffer;

/**
 * The only way from the decoder to the screen. Eight times in a second of video it holds one frame back,
 * gives a small copy of it to the model, and draws it (and the frames up to the next check) only after
 * the answer "safe". With the answer may come the parts to blur in all these frames. Until then, and
 * after "sensitive", the last approved picture stays. Sound goes on.
 *
 * <p>The frame waits on the video's drawing thread, which works a little ahead of the screen: a check
 * that is quick enough is not seen at all.
 */
@OptIn(markerClass = UnstableApi.class)
final class FrameGate implements GlEffect {
  interface Listener {
    /** On the drawing thread: answer with {@link #decide}. */
    void onHeld(int token, long atUs, byte[] rgba);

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

  /** The longer side of a copy ({@link #copy}). */
  private static final int COPY_SIDE = 1280;

  /** Without an answer a frame counts as sensitive. The first answer may wait for the model to load. */
  private static final long FIRST_WAIT_MS = 9_000, WAIT_MS = 4_000;

  private final Listener listener;
  private final Object lock = new Object();
  private int token;
  private Boolean answer;
  private byte[] answerBlur;
  private boolean answered;
  private boolean asking;
  private int copyOf;
  private volatile int jumps;
  private volatile boolean closed;

  /** For tests and measurements. */
  volatile int drawn;

  volatile long drawnAtUs = -1;

  FrameGate(Listener listener) {
    this.listener = listener;
  }

  /** The frame that waits now is also wanted as a picture. False: it does not wait any more. */
  boolean copy(int token) {
    synchronized (lock) {
      if (closed || !asking || token != this.token || answer != null) return false;
      copyOf = token;
      return true;
    }
  }

  /** The question is over: the token of its frame when a copy is wanted, else 0. */
  private int takeCopy() {
    synchronized (lock) {
      int wanted = copyOf;
      asking = false;
      copyOf = 0;
      return wanted;
    }
  }

  void decide(int token, boolean safe, byte[] blur) {
    synchronized (lock) {
      if (token != this.token) return;
      // A map that is not one: nobody knows the parts.
      boolean map = blur == null || blur.length == MAP * MAP;
      answer = safe && map;
      answerBlur = answer ? blur : null;
      lock.notifyAll();
    }
  }

  /** The video goes to another place: the frame that waits is not needed any more. */
  void jump() {
    synchronized (lock) {
      jumps++;
      lock.notifyAll();
    }
  }

  void close() {
    synchronized (lock) {
      closed = true;
      lock.notifyAll();
    }
  }

  private boolean ask(int since, long atUs, byte[] rgba) {
    int mine;
    synchronized (lock) {
      if (closed || jumps != since) return false;
      mine = ++token;
      answer = null;
      answerBlur = null;
      asking = true;
    }
    listener.onHeld(mine, atUs, rgba);
    synchronized (lock) {
      long end = System.nanoTime() / 1_000_000 + (answered ? WAIT_MS : FIRST_WAIT_MS);
      try {
        while (answer == null && !closed && jumps == since) {
          long left = end - System.nanoTime() / 1_000_000;
          if (left <= 0) return false;
          lock.wait(left);
        }
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        return false;
      }
      if (answer == null || closed || jumps != since) return false;
      answered = true;
      return answer;
    }
  }

  private byte[] takeBlur() {
    synchronized (lock) {
      return answerBlur;
    }
  }

  @Override
  public GlShaderProgram toGlShaderProgram(Context context, boolean useHdr) throws VideoFrameProcessingException {
    if (useHdr) throw new VideoFrameProcessingException("HDR video is not supported");
    return new Program();
  }

  private final class Program extends BaseGlShaderProgram {
    private static final String CORNERS =
        "attribute vec4 position; varying vec2 at; uniform float flip;"
            + "void main() { gl_Position = position;"
            + "at = position.xy * 0.5 + 0.5; at.y = mix(at.y, 1.0 - at.y, flip); }";
    private static final String COPY =
        "precision highp float; varying vec2 at; uniform sampler2D frame;"
            + "void main() { gl_FragColor = vec4(texture2D(frame, at).rgb, 1.0); }";

    /** 4 x 4 samples for each pixel of the small copy: one alone would skip most of the picture. */
    private static final String SHRINK =
        "precision highp float; varying vec2 at; uniform sampler2D frame; uniform float size;"
            + "void main() { vec3 sum = vec3(0.0);"
            + "for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++)"
            + "sum += texture2D(frame, at + (vec2(float(x), float(y)) - 1.5) / size).rgb;"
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
    private long every = EVERY_US;
    private int width, height;
    private int since = -1;
    private long next = Long.MIN_VALUE, last = Long.MIN_VALUE;
    private boolean approved, started, shown;

    Program() throws VideoFrameProcessingException {
      super(/* useHighPrecisionColorComponents= */ false, /* texturePoolCapacity= */ 1);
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
    public Size configure(int inputWidth, int inputHeight) {
      width = inputWidth;
      height = inputHeight;
      started = false;
      return new Size(inputWidth, inputHeight);
    }

    /** There is one output picture, and it keeps what was approved last. */
    @Override
    public boolean shouldClearTextureBuffer() {
      return false;
    }

    @Override
    public void drawFrame(int frame, long atUs) throws VideoFrameProcessingException {
      try {
        if (!started) {
          started = true;
          GlUtil.clearFocusedBuffers();
        }
        int now = jumps;
        if (now != since || atUs < last) {
          since = now;
          approved = false;
          next = Long.MIN_VALUE;
        }
        last = atUs;
        if (atUs >= next) {
          byte[] rgba = shrink(frame);
          boolean first = !answered;
          long asked = System.nanoTime();
          approved = ask(now, atUs, rgba);
          if (!first) every = (System.nanoTime() - asked) / 1_000_000 > SLOW_MS ? EVERY_SLOW_US : EVERY_US;
          next = (Math.floorDiv(atUs, every) + 1) * every;
          blur = approved ? takeBlur() : null;
          if (blur != null) upload(blur);
          int wanted = takeCopy();
          if (wanted != 0) listener.onCopied(wanted, closed ? null : whole(frame));
        }
        if (!approved || closed || jumps != now) return;
        if (blur == null) draw(copy, frame);
        else drawParts(frame);
        drawn++;
        drawnAtUs = atUs;
      } catch (GlUtil.GlException e) {
        throw new VideoFrameProcessingException(e, atUs);
      }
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

    /** The frame with the parts of the map blurred. */
    private void drawParts(int frame) throws GlUtil.GlException {
      GLES20.glGetIntegerv(GLES20.GL_FRAMEBUFFER_BINDING, output, 0);
      try {
        GlUtil.focusFramebufferUsingCurrentContext(smallFbo, SIDE, SIDE);
        shrinkTo(SIDE, 1, frame);
        GlUtil.focusFramebufferUsingCurrentContext(lessFbo, MAP, MAP);
        shrinkTo(MAP, 0, small);
        // As strong on every shape of picture.
        float sigma = Math.max(width, height) / 28f;
        GlUtil.focusFramebufferUsingCurrentContext(halfFbo, SOFT, SOFT);
        soften.setFloatsUniform("sigma", new float[] {sigma / width, 0});
        draw(soften, less);
        GlUtil.focusFramebufferUsingCurrentContext(softFbo, SOFT, SOFT);
        soften.setFloatsUniform("sigma", new float[] {0, sigma / height});
        draw(soften, half);
      } finally {
        GlUtil.focusFramebufferUsingCurrentContext(output[0], width, height);
      }
      parts.use();
      parts.setSamplerTexIdUniform("soft", soft, 1);
      parts.setSamplerTexIdUniform("map", map, 2);
      draw(parts, frame);
    }

    /** The player has copied this program's picture into the texture. Before, the texture is still black. */
    @Override
    public void releaseOutputFrame(GlTextureInfo picture) {
      super.releaseOutputFrame(picture);
      if (shown || !approved) return;
      shown = true;
      listener.onShown();
    }

    /** The frame as the model wants it: 160 x 160, RGBA, the top row first. */
    private byte[] shrink(int frame) throws GlUtil.GlException {
      GLES20.glGetIntegerv(GLES20.GL_FRAMEBUFFER_BINDING, output, 0);
      byte[] rgba = new byte[SIDE * SIDE * 4];
      try {
        GlUtil.focusFramebufferUsingCurrentContext(smallFbo, SIDE, SIDE);
        shrinkTo(SIDE, 1, frame);
        pixels.clear();
        GLES20.glReadPixels(0, 0, SIDE, SIDE, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pixels);
        GlUtil.checkGlError();
        pixels.get(rgba);
      } finally {
        GlUtil.focusFramebufferUsingCurrentContext(output[0], width, height);
      }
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

    private void shrinkTo(int side, float flip, int from) throws GlUtil.GlException {
      shrink.setFloatUniform("size", 4f * side);
      shrink.setFloatUniform("flip", flip);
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
      next = last = Long.MIN_VALUE;
      approved = false;
      super.flush();
    }

    @Override
    public void release() throws VideoFrameProcessingException {
      super.release();
      try {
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
