import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Hard reference into KeepAlive.m so the linker can never dead-strip that
    // translation unit — which is what carries the __attribute__((constructor))
    // that arms the silent keep-alive ~2s after launch without any user tap.
    //
    // The constructor itself runs before main() and installs the swizzle even
    // earlier than this line; calling it here again is a no-op, and it puts
    // the neutralised -[UIApplication applicationState] in place ahead of
    // GeneratedPluginRegistrant.register and super.application(...), i.e.
    // before any plugin or upload code can query the app state.
    KeepAliveInstallStateSwizzle()

    // iCloud Shared Albums Sync: the method channel that lists shared albums,
    // posts one asset into one and reads camera make/model. Registered before
    // the plugins so Dart finds a live channel as soon as it can ask.
    // `FlutterAppDelegate` is a plugin *registry*, not a registrar — the
    // registrar for this key is what actually carries the channel.
    if let registrar = registrar(forPlugin: "SharedAlbumSync") {
      SharedAlbumSync.register(with: registrar)
    }

    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
