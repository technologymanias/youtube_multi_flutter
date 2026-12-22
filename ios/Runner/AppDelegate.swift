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

    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
