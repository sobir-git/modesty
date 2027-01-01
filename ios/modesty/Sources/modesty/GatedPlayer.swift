import AVFoundation
import Accelerate
import CoreImage
import Flutter
import ImageIO
import QuartzCore

/// AVPlayer plays the sound and keeps the time; its pictures come here and not to the screen. Eight times
/// in a second of video a small copy of one goes to the model, and that picture and those up to the next
/// check wait here until the answer. With the answer may come the parts to blur in all of them. Without
/// "safe" the last approved picture stays. Sound goes on. The pictures are fetched a little before their
/// time, so the next check is usually known when the first of them must show. Main thread only.
final class GatedPlayer: NSObject {
  /// Between two checks; the second one on a phone where a check takes longer than `slow` seconds.
  private static let fastEvery: Int64 = 125_000, slowEvery: Int64 = 250_000
  private static let slow = 0.06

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

  /// One picture that the model sees, and all pictures up to the next one.
  private final class Check {
    let token: Int
    let first: CVPixelBuffer
    let asked = CACurrentMediaTime()
    var answered = false, safe = false, due = false
    var blur: CIImage?
    var giveUp: DispatchWorkItem?
    init(token: Int, first: CVPixelBuffer) {
      self.token = token
      self.first = first
    }
  }

  /// How far before its time a picture is fetched, when the player has it; and how long before its time it
  /// must be decided.
  private static let ahead = 0.2, soon = 0.04

  /// Pictures in memory at the same time.
  private static let most = 14

  /// The parts of a picture that the model sees enlarged, for an upright, a wide and a nearly square one:
  /// left, top, width and height as shares of it. They overlap.
  private static let partsOf: [[[Double]]] = [
    [[0, 0, 1, 0.6], [0, 0.4, 1, 0.6]], [[0, 0, 0.6, 1], [0.4, 0, 0.6, 1]],
    [[0.15, 0, 0.7, 0.7], [0.15, 0.3, 0.7, 0.7]],
  ]

  // The gate.
  private var waiting: [(buffer: CVPixelBuffer, at: Int64, check: Check)] = []
  private var newest: Check?
  private var took = 0.0, known = false
  private var token = 0, count = 0
  private var answered = false, shown = false
  private var next = Int64.min, last = Int64.min
  private var fetched = CMTime.invalid

  /// The video is higher than wide, or the other way round; nil for a square one.
  private var upright: Bool?
  private var drawn = 0
  private var drawnAt: Int64 = -1

  // The order of the pictures: one that is still being painted must not come after a newer one.
  private let painter = Painter()
  private var order = 0, published = 0, painting = 0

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
    forget()
    published = order
    ended = false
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

  private func find(_ token: Int) -> Check? {
    if newest?.token == token { return newest }
    return waiting.first { $0.check.token == token }?.check
  }

  func decide(token: Int, safe: Bool, blur: Data?) {
    guard !closed, let check = find(token), !check.answered else { return }
    // A map that is not one: nobody knows the parts.
    check.safe = safe && (blur == nil || blur!.count == Painter.map * Painter.map)
    check.blur = check.safe ? blur.map(Painter.image) : nil
    check.answered = true
    check.giveUp?.cancel()
    answered = true
    release()
  }

  /// The model is done with this picture. The answer may still wait for the next one.
  func checked(token: Int) {
    // The first one may have waited for the model to load.
    if let check = find(token), known { took = CACurrentMediaTime() - check.asked }
    known = true
  }

  /// The picture of this check as a JPEG. Ask before `decide`.
  func copy(token: Int, _ answer: @escaping (Data?) -> Void) {
    guard !closed, let check = find(token), !check.answered else { return answer(nil) }
    let buffer = check.first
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
    forget()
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
    guard !closed, ready, !seeking else { return }
    fetch(output.itemTime(forHostTime: now))
    release()
  }

  /// Takes the pictures that the player has from now until a little later.
  private func fetch(_ now: CMTime) {
    guard now.isNumeric else { return }
    // The video went back by itself.
    if fetched.isNumeric, now.seconds < fetched.seconds - Self.ahead - 0.3 { forget() }
    var time = fetched.isNumeric ? CMTimeMaximum(now, fetched) : now
    let end = now.seconds + Self.ahead
    while time.seconds <= end, waiting.count < Self.most {
      var shownFor = CMTime.invalid
      if output.hasNewPixelBuffer(forItemTime: time),
        let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shownFor)
      {
        take(
          buffer, at: CMTimeConvertScale(shownFor.isNumeric ? shownFor : time, timescale: 1_000_000, method: .default).value)
        fetched = time
      }
      time = CMTimeAdd(time, CMTime(value: 1, timescale: 120))
    }
  }

  private func take(_ buffer: CVPixelBuffer, at: Int64) {
    guard at > last else { return }
    // The first ones may come before the player turns them.
    if let upright = upright, upright != (CVPixelBufferGetHeight(buffer) > CVPixelBufferGetWidth(buffer)) { return }
    last = at
    if newest == nil || at >= next {
      let view = count % 2 == 0 ? nil : Self.parts(of: buffer)[count / 2 % 2]
      count += 1
      let every = took > Self.slow ? Self.slowEvery : Self.fastEvery
      next = (Int64((Double(at) / Double(every)).rounded(.down)) + 1) * every
      token += 1
      let check = Check(token: token, first: buffer)
      newest = check
      if let rgba = Self.shrink(buffer, view: view), let small = Self.shrink(buffer, side: Painter.map) {
        let work = DispatchWorkItem { [weak self, weak check] in
          check?.answered = true
          self?.release()
        }
        check.giveUp = work
        DispatchQueue.main.asyncAfter(
          deadline: .now() + (answered ? Self.wait : Self.firstWait), execute: work)
        var values: [String: Any] = [
          "token": token, "at": at, "rgba": FlutterStandardTypedData(bytes: rgba),
          "small": FlutterStandardTypedData(bytes: small),
        ]
        if let view = view { values["view"] = view }
        send("frame", values)
      } else {
        check.answered = true
      }
    }
    if let check = newest { waiting.append((buffer, at, check)) }
  }

  /// Shows the newest picture whose time has come, if it is decided; asks for an answer that is needed soon.
  private func release() {
    guard !closed, !seeking else { return }
    let time = output.itemTime(forHostTime: CACurrentMediaTime())
    guard time.isNumeric else { return }
    let now = Int64(time.seconds * 1_000_000), soon = now + Int64(Self.soon * 1_000_000)
    for w in waiting where w.at <= soon || !shown {
      if w.check.answered { continue }
      // The next check is not there: this one cannot wait for it.
      if w.check === newest, !w.check.due {
        w.check.due = true
        send("due", ["token": w.check.token])
      }
      break
    }
    var show: (buffer: CVPixelBuffer, at: Int64, check: Check)?
    // The first picture shows as soon as it is approved.
    while let w = waiting.first, w.at <= now || (!shown && show == nil && order == 0), w.check.answered {
      waiting.removeFirst()
      if w.check.safe { show = w }
    }
    if let w = show { self.show(w.buffer, at: w.at, blur: w.check.blur) }
  }

  /// What comes now has nothing to do with what was before.
  private func forget() {
    newest?.giveUp?.cancel()
    waiting.forEach { $0.check.giveUp?.cancel() }
    waiting = []
    newest = nil
    next = .min
    last = .min
    fetched = .invalid
    count = 0
  }

  private static func parts(of buffer: CVPixelBuffer) -> [[Double]] {
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
    return partsOf[h * 5 >= w * 6 ? 0 : w * 5 >= h * 6 ? 1 : 2]
  }

  private func show(_ buffer: CVPixelBuffer, at: Int64, blur: CIImage?) {
    order += 1
    let mine = order
    guard let blur = blur else { return publish(buffer, mine, at: at) }
    // On a slow phone rather fewer pictures than late ones.
    guard painting < 2 else { return }
    painting += 1
    let painter = self.painter
    Painter.queue.async { [weak self] in
      let painted = autoreleasepool { painter.paint(buffer, hiding: blur) }
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.painting -= 1
        if let painted = painted { self.publish(painted, mine, at: at) }
      }
    }
  }

  private func publish(_ buffer: CVPixelBuffer, _ mine: Int, at: Int64) {
    guard !closed, mine > published else { return }
    published = mine
    picture.set(buffer)
    textures.textureFrameAvailable(textureId)
    drawn += 1
    drawnAt = at
    if !shown {
      shown = true
      state()
    }
  }

  /// The picture, or a part of it, as the model wants it: RGBA, the top row first.
  static func shrink(_ buffer: CVPixelBuffer, view: [Double]? = nil, side: Int = 160) -> Data? {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    let w = Double(CVPixelBufferGetWidth(buffer)), h = Double(CVPixelBufferGetHeight(buffer))
    let part = view ?? [0, 0, 1, 1], row = CVPixelBufferGetBytesPerRow(buffer)
    var from = vImage_Buffer(
      data: base + Int(part[1] * h) * row + Int(part[0] * w) * 4, height: vImagePixelCount(part[3] * h),
      width: vImagePixelCount(part[2] * w), rowBytes: row)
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
    if abs(size.width) != abs(size.height) { upright = abs(size.height) > abs(size.width) }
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

/// Blurs parts of a picture, on the GPU. One for each video, and only on its queue.
private final class Painter {
  static let queue = DispatchQueue(label: "modesty.blur", qos: .userInteractive)

  /// The side of the map of parts to blur: one byte for each point, 255 = blur, the top row first.
  static let map = 40

  /// The blur is worked out on a small copy: it has no detail anyway.
  private static let small: CGFloat = 160

  private static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
  private var pool: CVPixelBufferPool?
  private var size = (0, 0)

  static func image(_ map: Data) -> CIImage {
    CIImage(
      bitmapData: map, bytesPerRow: Self.map, size: CGSize(width: Self.map, height: Self.map), format: .L8,
      colorSpace: nil)
  }

  /// Nil when it did not work: then the picture before stays.
  func paint(_ buffer: CVPixelBuffer, hiding map: CIImage) -> CVPixelBuffer? {
    guard let to = empty(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)) else { return nil }
    let from = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    let all = from.extent
    let scale = min(1, Self.small / max(all.width, all.height))
    let soft = from.clampedToExtent()
      .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      .applyingGaussianBlur(sigma: Double(max(all.width, all.height) * scale / 17))
      .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
      .cropped(to: all)
    let twice = CIVector(x: 2, y: 0, z: 0, w: 0)
    let mask = map.clampedToExtent()
      .transformed(by: CGAffineTransform(scaleX: all.width / CGFloat(Self.map), y: all.height / CGFloat(Self.map)))
      .cropped(to: all)
      .applyingFilter("CIColorMatrix", parameters: ["inputRVector": twice, "inputGVector": twice, "inputBVector": twice])
      .applyingFilter("CIColorClamp")
    let painted = soft.applyingFilter(
      "CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: from, kCIInputMaskImageKey: mask])
    CVBufferPropagateAttachments(buffer, to)
    Self.context.render(painted, to: to, bounds: all, colorSpace: nil)
    return to
  }

  private func empty(_ width: Int, _ height: Int) -> CVPixelBuffer? {
    if pool == nil || size != (width, height) {
      size = (width, height)
      pool = nil
      let like: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVPixelBufferMetalCompatibilityKey as String: true,
      ]
      CVPixelBufferPoolCreate(nil, nil, like as CFDictionary, &pool)
    }
    guard let pool = pool else { return nil }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
    return buffer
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
