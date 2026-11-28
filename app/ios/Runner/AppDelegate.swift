import Flutter
import UIKit

@main
final class AppDelegate: FlutterAppDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
#if PAID_TUNNEL_APP
        IosCorePlugin.register(with: self)
#else
        KaringPlugin.register(with: self)
#endif
        GeneratedPluginRegistrant.register(with: self)
        return super.application(
            application,
            didFinishLaunchingWithOptions: launchOptions
        )
    }
}
