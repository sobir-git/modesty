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
 * The only way from the decoder to the screen. Four times in a second of video it holds one frame back,
 * gives a small copy of it to the model, and draws it (and the frames up to the next check) only after
 * the answer "safe". Until then, and after "sensitive", the last approved picture stays. Sound goes on.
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
  }

  static final int SIDE = 160;
  static final long EVERY_US = 250_000;

  /** Without an answer a frame counts as sensitive. The first answer may wait for the model to load. */
  private static final long FIRST_WAIT_MS = 9_000, WAIT_MS = 4_000;

  private final Listener listener;
  private final Object lock = new Object();
  private int token;
  private Boolean answer;
  private boolean answered;
  private volatile int jumps;
  private volatile boolean closed;

  /** For tests and measurements. */
  volatile int drawn;

  volatile long drawnAtUs = -1;

  FrameGate(Listener listener) {
    this.listener = listener;
  }

  void decide(int token, boolean safe) {
    synchronized (lock) {
      if (token != this.token) return;
      answer = safe;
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
        "precision highp float; varying vec2 at; uniform sampler2D frame;"
            + "void main() { vec3 sum = vec3(0.0);"
            + "for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++)"
            + "sum += texture2D(frame, at + (vec2(float(x), float(y)) - 1.5) / " + (4 * SIDE) + ".0).rgb;"
            + "gl_FragColor = vec4(sum / 16.0, 1.0); }";

    private final GlProgram copy, shrink;
    private final ByteBuffer pixels = ByteBuffer.allocateDirect(SIDE * SIDE * 4);
    private final int[] output = new int[1];
    private int small, smallFbo;
    private int width, height;
    private int since = -1;
    private long next = Long.MIN_VALUE, last = Long.MIN_VALUE;
    private boolean approved, started, shown;

    Program() throws VideoFrameProcessingException {
      super(/* useHighPrecisionColorComponents= */ false, /* texturePoolCapacity= */ 1);
      try {
        copy = program(COPY, 0);
        shrink = program(SHRINK, 1);
        small = GlUtil.createTexture(SIDE, SIDE, false);
        smallFbo = GlUtil.createFboForTexture(small);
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
          approved = ask(now, atUs, shrink(frame));
          next = (Math.floorDiv(atUs, EVERY_US) + 1) * EVERY_US;
        }
        if (!approved || closed || jumps != now) return;
        draw(copy, frame);
        drawn++;
        drawnAtUs = atUs;
      } catch (GlUtil.GlException e) {
        throw new VideoFrameProcessingException(e, atUs);
      }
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
        draw(shrink, frame);
        pixels.clear();
        GLES20.glReadPixels(0, 0, SIDE, SIDE, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pixels);
        GlUtil.checkGlError();
        pixels.get(rgba);
      } finally {
        GlUtil.focusFramebufferUsingCurrentContext(output[0], width, height);
      }
      return rgba;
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
        GlUtil.deleteFbo(smallFbo);
        GlUtil.deleteTexture(small);
      } catch (GlUtil.GlException e) {
        throw new VideoFrameProcessingException(e);
      }
    }
  }
}
