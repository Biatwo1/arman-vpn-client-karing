import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        return super.application(
            application,
            didFinishLaunchingWithOptions: launchOptions
        )
    }

    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        let registry = engineBridge.pluginRegistry
#if PAID_TUNNEL_APP
        if let registrar = registry.registrar(forPlugin: "IosCorePlugin") {
            IosCorePlugin.register(with: registrar)
        }
#else
        if let registrar = registry.registrar(forPlugin: "KaringPlugin") {
            KaringPlugin.register(with: registrar)
        }
#endif
        GeneratedPluginRegistrant.register(with: registry)
    }
}
