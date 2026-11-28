import Flutter
import UIKit

@main
final class AppDelegate: FlutterAppDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
#if PAID_TUNNEL_APP
        if let registrar = registrar(forPlugin: "IosCorePlugin") {
            IosCorePlugin.register(with: registrar)
        }
#else
        if let registrar = registrar(forPlugin: "KaringPlugin") {
            KaringPlugin.register(with: registrar)
        }
#endif
        GeneratedPluginRegistrant.register(with: self)
        return super.application(
            application,
            didFinishLaunchingWithOptions: launchOptions
        )
    }
}
