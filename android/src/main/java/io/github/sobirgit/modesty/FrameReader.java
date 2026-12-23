package io.github.sobirgit.modesty;

import android.graphics.Rect;
import android.media.Image;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Decodes a video once, in order, and hands out small pictures of it. (MediaMetadataRetriever starts
 * again at the last key frame for every picture, and web videos have one only every 8 seconds or so.)
 */
final class FrameReader {
  /** Further ahead than this, the search starts at the key frame before the wanted time. */
  private static final long JUMP_US = 2_000_000;

  private static final long STUCK_MS = 20_000;

  private final HttpSource source;
  private final int maxSide;
  private MediaExtractor extractor;
  private MediaCodec codec;
  private int rotation;
  private boolean bt709;
  private long lastUs = -1;
  private boolean inputDone, outputDone;
  private volatile boolean cancelled;

  FrameReader(String url, Map<String, String> headers, int maxSide) {
    source = new HttpSource(url, headers);
    this.maxSide = maxSide;
  }

  private void open() throws IOException {
    extractor = new MediaExtractor();
    extractor.setDataSource(source);
    for (int i = 0; i < extractor.getTrackCount(); i++) {
      MediaFormat f = extractor.getTrackFormat(i);
      String mime = f.getString(MediaFormat.KEY_MIME);
      if (mime == null || !mime.startsWith("video/")) continue;
      extractor.selectTrack(i);
      rotation = f.containsKey(MediaFormat.KEY_ROTATION) ? f.getInteger(MediaFormat.KEY_ROTATION) : 0;
      bt709 = f.containsKey(MediaFormat.KEY_COLOR_STANDARD)
          ? f.getInteger(MediaFormat.KEY_COLOR_STANDARD) == MediaFormat.COLOR_STANDARD_BT709
          : Math.min(f.getInteger(MediaFormat.KEY_WIDTH), f.getInteger(MediaFormat.KEY_HEIGHT)) >= 720;
      f.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible);
      codec = start(mime, f);
      return;
    }
    throw new IOException("No video track");
  }

  /**
   * The phone's first decoder that starts. One that runs only two videos at a time is left to the
   * player.
   */
  private static MediaCodec start(String mime, MediaFormat format) throws IOException {
    Exception last = null;
    for (String name : decoders(mime)) {
      MediaCodec c = null;
      try {
        c = MediaCodec.createByCodecName(name);
        c.configure(format, null, null, 0);
        c.start();
        return c;
      } catch (Exception e) {
        last = e;
        if (c != null) c.release();
      }
    }
    throw new IOException("No decoder for " + mime + (last == null ? "" : ": " + last));
  }

  private static final Map<String, List<String>> DECODERS = new HashMap<>();

  /** Looked up once: the first look at the phone's list of decoders is slow. */
  static synchronized List<String> decoders(String mime) {
    List<String> names = DECODERS.get(mime);
    if (names != null) return names;
    names = new ArrayList<>();
    for (MediaCodecInfo info : new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
      if (info.isEncoder()) continue;
      for (String type : info.getSupportedTypes()) {
        if (!type.equalsIgnoreCase(mime)) continue;
        MediaCodecInfo.CodecCapabilities can = info.getCapabilitiesForType(type);
        if (can.getMaxSupportedInstances() > 2) names.add(info.getName());
      }
    }
    DECODERS.put(mime, names);
    return names;
  }

  /** The first frame at or after [atUs] as {at, bytes (BMP)}; null when the video ends before it. */
  Map<String, Object> next(long atUs) throws IOException {
    if (cancelled) throw new IOException("closed");
    if (codec == null) open();
    if (atUs <= lastUs || atUs - lastUs > JUMP_US && lastUs >= 0 || atUs > JUMP_US && lastUs < 0) {
      extractor.seekTo(atUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC);
      codec.flush();
      inputDone = outputDone = false;
    }
    MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
    long moved = System.nanoTime();
    while (!outputDone) {
      if (cancelled) throw new IOException("closed");
      if ((System.nanoTime() - moved) / 1_000_000 > STUCK_MS) throw new IOException("The decoder is stuck");
      while (!inputDone) {
        int i = codec.dequeueInputBuffer(0);
        if (i < 0) break;
        ByteBuffer b = codec.getInputBuffer(i);
        int n = b == null ? -1 : extractor.readSampleData(b, 0);
        if (cancelled) throw new IOException("closed");
        if (n < 0 && source.broken != null) throw source.broken;
        if (n < 0) {
          codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
          inputDone = true;
        } else {
          codec.queueInputBuffer(i, 0, n, extractor.getSampleTime(), 0);
          extractor.advance();
        }
        // A frame that is ready goes first.
        int o = codec.dequeueOutputBuffer(info, 0);
        if (o >= 0) {
          moved = System.nanoTime();
          Map<String, Object> frame = take(o, info, atUs);
          if (frame != null) return frame;
        }
      }
      int o = codec.dequeueOutputBuffer(info, 10_000);
      if (o >= 0) {
        moved = System.nanoTime();
        Map<String, Object> frame = take(o, info, atUs);
        if (frame != null) return frame;
      }
    }
    return null;
  }

  private Map<String, Object> take(int index, MediaCodec.BufferInfo info, long atUs) throws IOException {
    boolean wanted = false;
    try {
      if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) outputDone = true;
      if (info.size == 0 && outputDone) return null;
      lastUs = info.presentationTimeUs;
      wanted = lastUs >= atUs;
      if (!wanted) return null;
      try (Image image = codec.getOutputImage(index)) {
        if (image == null) throw new IOException("The decoder gives no picture");
        Map<String, Object> frame = new HashMap<>();
        frame.put("at", lastUs);
        frame.put("bytes", bitmap(image));
        return frame;
      }
    } finally {
      codec.releaseOutputBuffer(index, false);
    }
  }

  /** The picture, turned upright and scaled down, as a BMP file: no time is lost on compressing. */
  private byte[] bitmap(Image image) {
    Rect crop = image.getCropRect();
    int sw = crop.width(), sh = crop.height();
    boolean turned = rotation % 180 != 0;
    float scale = Math.min(1f, (float) maxSide / Math.max(sw, sh));
    int w = Math.max(1, Math.round((turned ? sh : sw) * scale)), h = Math.max(1, Math.round((turned ? sw : sh) * scale));
    Image.Plane[] p = image.getPlanes();
    ByteBuffer yb = p[0].getBuffer(), ub = p[1].getBuffer(), vb = p[2].getBuffer();
    int yr = p[0].getRowStride(), yp = p[0].getPixelStride(), cr = p[1].getRowStride(), cp = p[1].getPixelStride();
    int vr = p[2].getRowStride(), vp = p[2].getPixelStride();
    int rv = bt709 ? 459 : 409, gu = bt709 ? 55 : 100, gv = bt709 ? 136 : 208, bu = bt709 ? 541 : 516;

    byte[] out = new byte[54 + w * h * 4];
    ByteBuffer head = ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN);
    head.put((byte) 'B').put((byte) 'M').putInt(out.length).putInt(0).putInt(54);
    head.putInt(40).putInt(w).putInt(h).putShort((short) 1).putShort((short) 32).putInt(0).putInt(w * h * 4);
    int o = 54;
    // A BMP starts with its bottom row.
    for (int y = h - 1; y >= 0; y--) {
      for (int x = 0; x < w; x++) {
        // The area of the source this pixel stands for, looked at in 4 places.
        int sum = 0, cx = 0, cy = 0;
        for (int k = 0; k < 4; k++) {
          float fx = (x + ((k & 1) == 0 ? .25f : .75f)) / w, fy = (y + (k < 2 ? .25f : .75f)) / h, t = fx;
          switch (rotation) {
            case 90: fx = fy; fy = 1 - t; break;
            case 180: fx = 1 - fx; fy = 1 - fy; break;
            case 270: fx = 1 - fy; fy = t; break;
            default:
          }
          cx = crop.left + Math.min(sw - 1, (int) (fx * sw));
          cy = crop.top + Math.min(sh - 1, (int) (fy * sh));
          sum += yb.get(cy * yr + cx * yp) & 255;
        }
        int l = 298 * ((sum >> 2) - 16);
        int u = (ub.get((cy >> 1) * cr + (cx >> 1) * cp) & 255) - 128, v = (vb.get((cy >> 1) * vr + (cx >> 1) * vp) & 255) - 128;
        out[o++] = clip(l + bu * u);
        out[o++] = clip(l - gu * u - gv * v);
        out[o++] = clip(l + rv * v);
        out[o++] = (byte) 255;
      }
    }
    return out;
  }

  private static byte clip(int v) {
    v = (v + 128) >> 8;
    return (byte) (v < 0 ? 0 : Math.min(v, 255));
  }

  /** The last failure was the network's, not the decoder's. */
  boolean networkBroken() {
    return source.broken != null;
  }

  /** From any thread: a running {@link #next} ends soon. */
  void cancel() {
    cancelled = true;
    source.cancel();
  }

  void release() {
    try {
      if (codec != null) codec.release();
      if (extractor != null) extractor.release();
    } catch (RuntimeException ignored) {
      // It was broken already.
    }
    source.close();
  }
}
