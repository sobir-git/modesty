import AVFoundation
import Accelerate
import CoreImage
import Flutter
import ImageIO
import QuartzCore

/// AVPlayer plays the sound and keeps the time; its pictures come here and not to the screen. Four times
/// in a second of video one of them is held back, and a small copy of it goes to the model. It is shown
/// (and the pictures up to the next check) only after the answer "safe". Until then, and after
/// "sensitive", the last approved picture stays. Sound goes on. Main thread only.
final class GatedPlayer: NSObject {
  private static let every: Int64 = 250_000

  /// Without an answer a picture counts as sensitive. The first answer may wait for the model to load.
  private static let firstWait = 9.0, wait = 4.0

  private let send: (String, [String: Any]) -> Void
  private let textures: FlutterTextureRegistry
  private let picture = Picture()
  private(set) var textureId: Int64 = 0
  private let player: AVPlayer
  private let item: AVPlayerItem
  private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    // Flutter draws a picture only from memory that the GPU can read too.
    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    kCVPixelBufferMetalCompatibilityKey as String: true,
  ])
  private var link: CADisplayLink?
  private var watching: [NSKeyValueObservation] = []
  private var ending: NSObjectProtocol?

  var looping = false
  private var wanted = false, ended = false, ready = false, closed = false, seeking = false
  private var volume: Float = 1
  private var lastState = 0.0

  // The gate.
  private var held: CVPixelBuffer?
  private var heldAt: Int64 = 0
  private var token = 0
  private var giveUp: DispatchWorkItem?
  private var answered = false, approved = false, shown = false
  private var next = Int64.min, last = Int64.min
  private var drawn = 0
  private var drawnAt: Int64 = -1

  init(
    url: URL, headers: [String: String], textures: FlutterTextureRegistry,
    send: @escaping (String, [String: Any]) -> Void
  ) {
    self.send = send
    self.textures = textures
    let options = headers.isEmpty || url.isFileURL ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let asset = AVURLAsset(url: url, options: options)
    item = AVPlayerItem(asset: asset)
    output.suppressesPlayerRendering = true
    item.add(output)
    player = AVPlayer(playerItem: item)
    player.actionAtItemEnd = .pause
    super.init()
    textureId = textures.register(picture)

    watching = [
      item.observe(\.status) { [weak self] item, _ in
        let failed = item.status == .failed, error = item.error
        DispatchQueue.main.async { if failed { self?.fail(error) } else { self?.tellReady() } }
      },
      // It also stops by itself: a phone call, headphones pulled out.
      player.observe(\.timeControlStatus) { [weak self] player, _ in
        let paused = player.timeControlStatus == .paused
        DispatchQueue.main.async {
          guard let self = self else { return }
          if paused, self.player.timeControlStatus == .paused, !self.seeking { self.wanted = false }
          self.state()
        }
      },
    ]
    ending = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
    ) { [weak self] _ in self?.end() }

    let link = CADisplayLink(target: Weak(self), selector: #selector(Weak.tick))
    link.add(to: .main, forMode: .common)
    self.link = link

    asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) { [weak self] in
      DispatchQueue.main.async { self?.tellReady() }
    }
  }

  // MARK: From Dart

  func play() {
    guard !closed else { return }
    wanted = true
    ended = false
    useSpeaker()
    player.play()
    state()
  }

  func pause() {
    wanted = false
    player.pause()
    state()
  }

  func setVolume(_ volume: Float) {
    self.volume = volume
    player.volume = volume
    player.isMuted = volume == 0
    if wanted { useSpeaker() }
  }

  func seek(_ ms: Int64) {
    guard !closed else { return }
    drop()
    approved = false
    ended = false
    next = .min
    last = .min
    seeking = true
    item.cancelPendingSeeks()
    player.seek(
      to: CMTime(value: ms, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero
    ) { [weak self] done in
      DispatchQueue.main.async {
        guard let self = self, done, !self.closed else { return }
        self.seeking = false
        if self.wanted { self.player.play() }
        self.state()
      }
    }
    state()
  }

  func decide(token: Int, safe: Bool) {
    guard !closed, token == self.token, let buffer = held else { return }
    drop()
    answered = true
    approved = safe
    if safe { show(buffer, at: heldAt) }
  }

  /// The frame that waits for its answer, as a JPEG. Ask before `decide`.
  func copy(token: Int, _ answer: @escaping (Data?) -> Void) {
    guard !closed, token == self.token, let buffer = held else { return answer(nil) }
    Self.encoder.async {
      let jpeg = autoreleasepool { Self.jpeg(buffer) }
      DispatchQueue.main.async { answer(jpeg) }
    }
  }

  /// Copies become JPEGs here, behind everything the person waits for. Not `.background`: iOS may hold
  /// that back for minutes, and a held copy keeps its frame in memory.
  private static let encoder = DispatchQueue(label: "modesty.jpeg", qos: .utility)
  private static let drawing = CIContext(options: [.cacheIntermediates: false])

  /// The longer side of a copy.
  private static let copySide: CGFloat = 1280

  private static func jpeg(_ buffer: CVPixelBuffer) -> Data? {
    var image = CIImage(cvPixelBuffer: buffer)
    let scale = min(1, copySide / max(image.extent.width, image.extent.height))
    if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
    return drawing.jpegRepresentation(of: image, colorSpace: space, options: [quality: 0.95])
  }

  func close() {
    guard !closed else { return }
    closed = true
    drop()
    link?.invalidate()
    link = nil
    watching.forEach { $0.invalidate() }
    watching = []
    if let ending = ending { NotificationCenter.default.removeObserver(ending) }
    player.pause()
    player.replaceCurrentItem(with: nil)
    textures.unregisterTexture(textureId)
  }

  /// With sound it plays also when the phone is set to silent, like every video. Without sound it leaves
  /// the person's music alone.
  private func useSpeaker() {
    guard volume > 0 else { return }
    let session = AVAudioSession.sharedInstance()
    if session.category != .playback && session.category != .playAndRecord {
      try? session.setCategory(.playback)
    }
  }

  // MARK: The gate

  fileprivate func tick() {
    let now = CACurrentMediaTime()
    if now - lastState > 0.1, player.timeControlStatus != .paused { state() }
    guard !closed, ready, !seeking, held == nil else { return }
    let time = output.itemTime(forHostTime: now)
    var shownFor = CMTime.invalid
    guard output.hasNewPixelBuffer(forItemTime: time),
      let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shownFor)
    else { return }
    let at = CMTimeConvertScale(
      shownFor.isNumeric ? shownFor : time, timescale: 1_000_000, method: .default
    ).value
    if at < last {
      next = .min
      approved = false
    }
    last = at
    if at >= next {
      next = (Int64((Double(at) / Double(Self.every)).rounded(.down)) + 1) * Self.every
      guard let rgba = Self.shrink(buffer) else { return approved = false }
      hold(buffer, at: at, rgba: rgba)
    } else if approved {
      show(buffer, at: at)
    }
  }

  private func hold(_ buffer: CVPixelBuffer, at: Int64, rgba: Data) {
    token += 1
    held = buffer
    heldAt = at
    let work = DispatchWorkItem { [weak self] in
      self?.approved = false
      self?.drop()
    }
    giveUp = work
    DispatchQueue.main.asyncAfter(deadline: .now() + (answered ? Self.wait : Self.firstWait), execute: work)
    send("frame", ["token": token, "at": at, "rgba": FlutterStandardTypedData(bytes: rgba)])
  }

  private func drop() {
    giveUp?.cancel()
    giveUp = nil
    held = nil
  }

  private func show(_ buffer: CVPixelBuffer, at: Int64) {
    picture.set(buffer)
    textures.textureFrameAvailable(textureId)
    drawn += 1
    drawnAt = at
    if !shown {
      shown = true
      state()
    }
  }

  /// The picture as the model wants it: 160 x 160, RGBA, the top row first.
  static func shrink(_ buffer: CVPixelBuffer) -> Data? {
    let side = 160
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    var from = vImage_Buffer(
      data: base, height: vImagePixelCount(CVPixelBufferGetHeight(buffer)),
      width: vImagePixelCount(CVPixelBufferGetWidth(buffer)), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
    var rgba = Data(count: side * side * 4)
    let ok = rgba.withUnsafeMutableBytes { bytes -> Bool in
      var to = vImage_Buffer(
        data: bytes.baseAddress, height: vImagePixelCount(side), width: vImagePixelCount(side), rowBytes: side * 4)
      guard vImageScale_ARGB8888(&from, &to, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return false }
      let order: [UInt8] = [2, 1, 0, 3]  // BGRA to RGBA
      return vImagePermuteChannels_ARGB8888(&to, &to, order, vImage_Flags(kvImageNoFlags)) == kvImageNoError
    }
    guard ok else { return nil }
    for i in stride(from: 3, to: rgba.count, by: 4) { rgba[i] = 255 }
    return rgba
  }

  // MARK: To Dart

  private func tellReady() {
    guard !closed, !ready, item.status == .readyToPlay else { return }
    let asset = item.asset
    guard asset.statusOfValue(forKey: "tracks", error: nil) == .loaded,
      asset.statusOfValue(forKey: "duration", error: nil) == .loaded
    else { return }
    guard let track = asset.tracks(withMediaType: .video).first else { return fail(nil) }
    ready = true
    let turn = track.preferredTransform
    // The output gives the pictures as they were filmed. A phone's upright video needs turning.
    if !turn.isIdentity { item.videoComposition = AVMutableVideoComposition(propertiesOf: asset) }
    let size = track.naturalSize.applying(turn)
    let seconds = asset.duration.seconds
    send(
      "ready",
      [
        "width": Int(abs(size.width).rounded()), "height": Int(abs(size.height).rounded()),
        "duration": seconds.isFinite ? Int(seconds * 1000) : 0,
      ])
  }

  private func fail(_ error: Error?) {
    guard !closed else { return }
    let e = error as NSError?
    send("error", ["message": e.map { "\($0.domain) \($0.code): \($0.localizedDescription)" } ?? "No video in it"])
  }

  private func end() {
    guard !closed else { return }
    if looping {
      seek(0)
      return
    }
    wanted = false
    ended = true
    state()
  }

  private func state() {
    guard !closed else { return }
    lastState = CACurrentMediaTime()
    let seconds = (ended ? item.duration : player.currentTime()).seconds
    send(
      "state",
      [
        "position": seconds.isFinite ? Int(max(0, seconds) * 1000) : 0,
        "playing": wanted, "buffering": wanted && player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
        "shown": shown, "drawn": drawn, "drawn_at": drawnAt,
      ])
  }
}

/// The approved picture. Flutter reads it on its own thread.
private final class Picture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var buffer: CVPixelBuffer?

  func set(_ buffer: CVPixelBuffer) {
    lock.lock()
    self.buffer = buffer
    lock.unlock()
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    return buffer.map { Unmanaged.passRetained($0) }
  }
}

/// A display link keeps its target alive: this keeps the player free to go.
private final class Weak: NSObject {
  private weak var player: GatedPlayer?
  init(_ player: GatedPlayer) { self.player = player }
  @objc func tick() { player?.tick() }
}
