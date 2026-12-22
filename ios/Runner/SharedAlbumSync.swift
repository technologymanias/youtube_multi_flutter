import Flutter
import Photos
import AVFoundation
import ImageIO
import UIKit

/// Native half of the **iCloud Shared Albums Sync** module.
///
/// Everything Apple lets a third-party app do with a *shared* album lives
/// behind this one method channel (`com.harlogs.youtubemulti/shared_album_sync`)
/// so the Dart side can be rewritten without touching a scanner, a queue
/// integration or a page again.
///
/// What the headers actually promise (iOS 26.1 SDK, read before writing this):
///
///  * `PHAssetCollectionTypeAlbum` + `.albumCloudShared` **enumerates** shared
///    albums — `fetchAssetCollections(with:subtype:)` with `subtype: .albumCloudShared`.
///  * `PHCollection.canPerform(.addContent)` is Apple's own
///    runtime answer to "may I add to this collection?". `PHAssetCollectionChangeRequest`
///    documents that it *raises an exception* when the collection refuses the
///    change, so that check is mandatory and is done before every attempt.
///  * `PHAssetCollectionChangeRequest(for:)` is `nullable` — a nil back from a
///    shared album is reported as `change_request_unavailable`, never as success.
///  * Every attempt is **verified** by re-fetching the album and looking for
///    the asset. No response from this file is ever a guessed success.
///
/// Camera make/model is not exposed by `photo_manager` (it has no EXIF API),
/// so it is read here: ImageIO for stills, `AVAsset` metadata for video.
class SharedAlbumSync: NSObject, FlutterPlugin {
  static let channelName = "com.harlogs.youtubemulti/shared_album_sync"

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName, binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(SharedAlbumSync(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "listSharedAlbums":
      listSharedAlbums(result)
    case "checkAlbum":
      checkAlbum(args, result)
    case "postAsset":
      postAsset(args, result)
    case "cameraInfo":
      cameraInfo(args, result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Authorization

  private func readWriteGranted() -> Bool {
    // `authorizationStatus(for:)` and `.limited` are iOS 14+; the app still
    // ships with a 13.0 deployment target, where read access is all-or-nothing.
    if #available(iOS 14, *) {
      let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      return status == .authorized || status == .limited
    }
    return PHPhotoLibrary.authorizationStatus() == .authorized
  }

  private func fail(_ code: String, _ detail: String = "", _ result: FlutterResult) {
    result(["ok": false, "code": code, "error": detail])
  }

  // MARK: - Enumeration

  /// Every iCloud Shared Album on this account, with the capability flags the
  /// settings screen shows as its validation status.
  private func listSharedAlbums(_ result: FlutterResult) {
    guard readWriteGranted() else {
      fail("not_authorized", "Photos access is not granted", result)
      return
    }
    let fetch = PHAssetCollection.fetchAssetCollections(
      with: .album, subtype: .albumCloudShared, options: nil)
    var albums: [[String: Any]] = []
    fetch.enumerateObjects { collection, _, _ in
      let count = PHAsset.fetchAssets(in: collection, options: nil).count
      albums.append([
        "id": collection.localIdentifier,
        "title": collection.localizedTitle ?? "",
        "assetCount": count,
        "canAdd": collection.canPerform(.addContent),
        "canRemove": collection.canPerform(.removeContent),
      ])
    }
    albums.sort {
      ($0["title"] as? String ?? "").localizedCaseInsensitiveCompare(
        $1["title"] as? String ?? "") == .orderedAscending
    }
    result(["ok": true, "albums": albums])
  }

  /// Re-resolves one stored album id. Called on launch and before a batch so
  /// an album the user deleted (or a revoked permission) surfaces as a clear
  /// "reconfigure" error instead of a stream of failed jobs.
  private func checkAlbum(_ args: [String: Any], _ result: FlutterResult) {
    guard let id = args["id"] as? String else {
      fail("bad_arguments", "id is required", result)
      return
    }
    guard readWriteGranted() else {
      fail("not_authorized", "Photos access is not granted", result)
      return
    }
    let fetch = PHAssetCollection.fetchAssetCollections(
      withLocalIdentifiers: [id], options: nil)
    guard let album = fetch.firstObject else {
      fail("album_not_found", "The selected shared album no longer exists", result)
      return
    }
    guard album.assetCollectionSubtype == .albumCloudShared else {
      fail("not_a_shared_album", "The selected album is not a shared album", result)
      return
    }
    result([
      "ok": true,
      "id": album.localIdentifier,
      "title": album.localizedTitle ?? "",
      "canAdd": album.canPerform(.addContent),
      "assetCount": PHAsset.fetchAssets(in: album, options: nil).count,
    ])
  }

  // MARK: - Posting

  /// Posts one asset into one shared album, then **proves** it landed.
  ///
  /// Order matters: authorization → album resolves → really a shared album →
  /// Apple says `.addContent` is allowed → asset resolves → change block →
  /// re-fetch and look for the asset. Any failure short-circuits with its own
  /// code so the queue page can show a reason instead of "failed".
  private func postAsset(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let assetId = args["assetId"] as? String,
          let albumId = args["albumId"] as? String else {
      fail("bad_arguments", "assetId and albumId are required", result)
      return
    }
    guard readWriteGranted() else {
      fail("not_authorized", "Photos access is not granted", result)
      return
    }
    guard let album = PHAssetCollection.fetchAssetCollections(
      withLocalIdentifiers: [albumId], options: nil).firstObject else {
      fail("album_not_found", "The destination shared album no longer exists", result)
      return
    }
    guard album.assetCollectionSubtype == .albumCloudShared else {
      fail("not_a_shared_album", "The destination is not a shared album", result)
      return
    }
    guard album.canPerform(.addContent) else {
      fail(
        "add_not_allowed",
        "iOS does not allow this app to add to “\(album.localizedTitle ?? "")”",
        result)
      return
    }
    guard let asset = PHAsset.fetchAssets(
      withLocalIdentifiers: [assetId], options: nil).firstObject else {
      fail("asset_not_found", "The photo is no longer in the library", result)
      return
    }

    var blockError: Error?
    PHPhotoLibrary.shared().performChanges({
      guard let request = PHAssetCollectionChangeRequest(for: album) else {
        blockError = NSError(
          domain: "SharedAlbumSync", code: 1,
          userInfo: [NSLocalizedDescriptionKey:
            "PhotoKit returned no change request for this shared album"])
        return
      }
      request.addAssets([asset] as NSFastEnumeration)
    }) { success, error in
      if let error = error ?? blockError {
        self.fail("change_failed", error.localizedDescription, result)
        return
      }
      guard success else {
        self.fail("change_rejected", "Photos rejected the change", result)
        return
      }
      self.verifyPosted(assetId: assetId, albumId: albumId, result)
    }
  }

  /// The only thing that may report success: the asset is really in the album.
  private func verifyPosted(assetId: String, albumId: String, _ result: FlutterResult) {
    guard let album = PHAssetCollection.fetchAssetCollections(
      withLocalIdentifiers: [albumId], options: nil).firstObject else {
      fail("album_not_found", "The destination album disappeared mid-upload", result)
      return
    }
    let assets = PHAsset.fetchAssets(in: album, options: nil)
    var found = false
    assets.enumerateObjects { asset, _, stop in
      if asset.localIdentifier == assetId {
        found = true
        stop.pointee = true
      }
    }
    if found {
      result(["ok": true, "verified": true, "code": "posted"])
    } else {
      // Accepted but not (yet) visible. Never claimed as a success.
      fail(
        "not_verified",
        "Photos accepted the change but the album does not show it yet",
        result)
    }
  }

  // MARK: - Camera metadata

  /// Make/model for one asset. `photo_manager` exposes no EXIF at all, so the
  /// header is read here — ImageIO reads a still's metadata without decoding
  /// the image, and `AVAsset` reads a movie's without downloading it whole.
  ///
  /// Two-stage on purpose: a photo that only exists in iCloud is first asked
  /// for **offline** so the common case never triggers a download; only a miss
  /// retries with the network allowed.
  private func cameraInfo(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let assetId = args["assetId"] as? String else {
      fail("bad_arguments", "assetId is required", result)
      return
    }
    guard readWriteGranted() else {
      fail("not_authorized", "Photos access is not granted", result)
      return
    }
    guard let asset = PHAsset.fetchAssets(
      withLocalIdentifiers: [assetId], options: nil).firstObject else {
      fail("asset_not_found", "The photo is no longer in the library", result)
      return
    }
    requestInput(asset, networkAllowed: false) { [weak self] input in
      guard let self = self else { return }
      if let input = input, let payload = self.metadataFrom(input) {
        result(payload)
        return
      }
      self.requestInput(asset, networkAllowed: true) { input in
        guard let input = input, let payload = self.metadataFrom(input) else {
          self.fail("no_metadata", "No camera metadata on this item", result)
          return
        }
        result(payload)
      }
    }
  }

  private func requestInput(
    _ asset: PHAsset, networkAllowed: Bool,
    _ completion: @escaping (PHContentEditingInput?) -> Void
  ) {
    let options = PHContentEditingInputRequestOptions()
    options.isNetworkAccessAllowed = networkAllowed
    asset.requestContentEditingInput(with: options) { input, _ in
      completion(input)
    }
  }

  private func metadataFrom(_ input: PHContentEditingInput) -> [String: Any]? {
    if input.mediaType == .image, let url = input.fullSizeImageURL {
      // The URL is turned into a source first: `CGImageSourceCopyPropertiesAtIndex`
      // reads from a *source*, not from a URL, and takes an integer index.
      guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [String: Any] else { return nil }
      let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
      let make = (tiff?[kCGImagePropertyTIFFMake as String] as? String) ?? ""
      let model = (tiff?[kCGImagePropertyTIFFModel as String] as? String) ?? ""
      return ["ok": true, "make": make, "model": model, "mediaType": "image"]
    }
    if input.mediaType == .video, let asset = input.audiovisualAsset {
      var make = ""
      var model = ""
      for item in asset.metadata {
        let id = item.identifier?.rawValue ?? ""
        // `key` is only `NSCopying & NSObjectProtocol` in Swift; the standard
        // keys are plain strings underneath.
        let key = (item.key as? String) ?? ""
        let value = item.stringValue ?? ""
        if value.isEmpty { continue }
        if id == AVMetadataIdentifier.quickTimeMetadataModel.rawValue
          || id == AVMetadataIdentifier.quickTimeUserDataModel.rawValue
          || key.lowercased() == "model" || key.lowercased().hasSuffix(".model") {
          if model.isEmpty { model = value }
        } else if id.lowercased().contains("make")
          || key.lowercased() == "make" || key.lowercased().hasSuffix(".make") {
          if make.isEmpty { make = value }
        }
      }
      return ["ok": true, "make": make, "model": model, "mediaType": "video"]
    }
    return nil
  }
}
