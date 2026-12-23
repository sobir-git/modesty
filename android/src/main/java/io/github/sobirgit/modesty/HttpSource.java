package io.github.sobirgit.modesty;

import android.media.MediaDataSource;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * A video at a URL, read as the extractor asks for it. (Android's own HTTP source reads up to 20 MB
 * ahead, which would download the whole video at once.)
 */
final class HttpSource extends MediaDataSource {
  /** Skipping this much is quicker than a new request. */
  private static final int SKIP = 256 * 1024;

  private static final int BLOCK = 32 * 1024;

  private final Map<Long, byte[]> blocks = new LinkedHashMap<Long, byte[]>(16, .75f, true) {
    @Override
    protected boolean removeEldestEntry(Map.Entry<Long, byte[]> eldest) {
      return size() > 64;
    }
  };

  private final String url;
  private final Map<String, String> headers;
  private HttpURLConnection connection;
  private InputStream in;
  private long at = -1, size = -1;
  private volatile boolean closed;

  /** Why the last read failed; the extractor itself only says "no more samples". */
  volatile IOException broken;

  HttpSource(String url, Map<String, String> headers) {
    this.url = url;
    this.headers = headers;
  }

  private void open(long position) throws IOException {
    drop();
    HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
    connection = c;
    c.setConnectTimeout(15000);
    c.setReadTimeout(20000);
    if (headers != null) for (Map.Entry<String, String> h : headers.entrySet()) c.setRequestProperty(h.getKey(), h.getValue());
    c.setRequestProperty("Range", "bytes=" + position + "-");
    c.setRequestProperty("Accept-Encoding", "identity");
    int status = c.getResponseCode();
    if (status != 206 && !(status == 200 && position == 0)) throw new IOException("HTTP " + status);
    long length = c.getContentLengthLong();
    if (size < 0 && length >= 0) size = position + length;
    in = c.getInputStream();
    at = position;
  }

  @Override
  public int readAt(long position, byte[] buffer, int offset, int length) throws IOException {
    try {
      int n = read(position, buffer, offset, length);
      broken = null;
      return n;
    } catch (IOException e) {
      broken = e;
      drop();
      throw e;
    }
  }

  /** From the kept blocks: the extractor jumps back and forth while it opens a file. */
  private int read(long position, byte[] buffer, int offset, int length) throws IOException {
    int done = 0;
    while (done < length) {
      if (closed) throw new IOException("closed");
      long p = position + done;
      if (size >= 0 && p >= size) break;
      byte[] block = blocks.get(p / BLOCK);
      if (block == null) {
        block = new byte[BLOCK];
        int n = fetch(p / BLOCK * BLOCK, block);
        if (n < BLOCK) block = Arrays.copyOf(block, Math.max(n, 0));
        blocks.put(p / BLOCK, block);
      }
      int from = (int) (p % BLOCK), n = Math.min(length - done, block.length - from);
      if (n <= 0) break;
      System.arraycopy(block, from, buffer, offset + done, n);
      done += n;
    }
    return done == 0 && length > 0 ? -1 : done;
  }

  private int fetch(long position, byte[] buffer) throws IOException {
    int offset = 0, length = buffer.length;
    if (in == null || position < at || position > at + SKIP) open(position);
    while (at < position) {
      long n = in.skip(position - at);
      if (n <= 0) {
        if (in.read() < 0) return -1;
        n = 1;
      }
      at += n;
    }
    int done = 0;
    while (done < length) {
      int n = in.read(buffer, offset + done, length - done);
      if (n < 0) break;
      done += n;
      at += n;
    }
    return done == 0 ? -1 : done;
  }

  @Override
  public long getSize() throws IOException {
    if (size < 0 && in == null) {
      try {
        open(0);
      } catch (IOException e) {
        broken = e;
        throw e;
      }
    }
    return size;
  }

  private void drop() {
    HttpURLConnection c = connection;
    connection = null;
    in = null;
    if (c != null) c.disconnect();
  }

  /** From any thread: ends a read that waits for the network. */
  void cancel() {
    closed = true;
    HttpURLConnection c = connection;
    if (c != null) new Thread(c::disconnect).start();
  }

  @Override
  public void close() {
    closed = true;
    drop();
  }
}
