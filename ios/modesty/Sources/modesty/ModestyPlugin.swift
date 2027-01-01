import Flutter
import Foundation

/// Video players for Dart, each with the id that Dart gave it.
public final class ModestyPlugin: NSObject, FlutterPlugin {
  private let channel: FlutterMethodChannel
  private let textures: FlutterTextureRegistry
  private var players: [Int: GatedPlayer] = [:]

  private init(channel: FlutterMethodChannel, textures: FlutterTextureRegistry) {
    self.channel = channel
    self.textures = textures
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "modesty/player", binaryMessenger: registrar.messenger())
    let plugin = ModestyPlugin(channel: channel, textures: registrar.textures())
    registrar.addMethodCallDelegate(plugin, channel: channel)
    registrar.publish(plugin)
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    closeAll()
  }

  private func closeAll() {
    players.values.forEach { $0.close() }
    players = [:]
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "reset":  // Dart started again (hot restart) and knows none of them.
      closeAll()
      return result(nil)
    case "warm":
      return result(nil)
    case "open":
      return open(args, result)
    default:
      break
    }
    guard let id = args["id"] as? Int, let player = players[id] else { return result(nil) }
    switch call.method {
    case "play": player.play()
    case "pause": player.pause()
    case "seek": player.seek((args["position"] as? NSNumber)?.int64Value ?? 0)
    case "volume": player.setVolume((args["volume"] as? NSNumber)?.floatValue ?? 1)
    case "looping": player.looping = args["looping"] as? Bool ?? false
    case "decide":
      player.decide(
        token: (args["token"] as? NSNumber)?.intValue ?? 0, safe: args["safe"] as? Bool ?? false,
        blur: (args["blur"] as? FlutterStandardTypedData)?.data)
    case "checked": player.checked(token: (args["token"] as? NSNumber)?.intValue ?? 0)
    case "copy":
      return player.copy(token: (args["token"] as? NSNumber)?.intValue ?? 0) { jpeg in
        result(jpeg.map { FlutterStandardTypedData(bytes: $0) })
      }
    case "close":
      players[id] = nil
      player.close()
    default:
      return result(FlutterMethodNotImplemented)
    }
    result(nil)
  }

  private func open(_ args: [String: Any], _ result: FlutterResult) {
    guard let id = args["id"] as? Int, let address = args["url"] as? String,
      let url = address.hasPrefix("/") ? URL(fileURLWithPath: address) : URL(string: address)
    else {
      return result(FlutterError(code: "url", message: "Not a URL", details: nil))
    }
    let player = GatedPlayer(
      url: url, headers: args["headers"] as? [String: String] ?? [:], textures: textures
    ) { [weak self] event, values in
      var values = values
      values["id"] = id
      self?.channel.invokeMethod(event, arguments: values)
    }
    players[id] = player
    player.setVolume((args["volume"] as? NSNumber)?.floatValue ?? 1)
    player.looping = args["looping"] as? Bool ?? false
    if args["play"] as? Bool ?? false { player.play() }
    result(player.textureId)
  }
}
