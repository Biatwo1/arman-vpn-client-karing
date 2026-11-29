import 'package:material_ui/material_ui.dart';

import 'app_settings.dart';
import 'core/core_controller.dart';
import 'core/ios_core.dart';
import 'core/updates.dart';
import 'ui/app.dart';

class IosBootstrap extends StatefulWidget {
  const IosBootstrap({super.key});

  @override
  State<IosBootstrap> createState() => _IosBootstrapState();
}

class _IosBootstrapState extends State<IosBootstrap> {
  CoreController? _core;
  AppSettings? _settings;
  AppLifecycleListener? _lifecycle;
  String? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    setState(() => _error = null);
    try {
      final dataDir = await IosCore.dataDir();
      final settings = await AppSettings.load(dataDir);
      if (settings.firstRun) {
        settings.firstRunRegion = AppSettings.regionForCountries([
          WidgetsBinding.instance.platformDispatcher.locale.countryCode,
        ]);
      }
      final core = CoreController(
        IosCore(dataDir).connect,
        turnOn: IosCore.setOn,
      )..start();
      final lifecycle = AppLifecycleListener(
        onResume: core.retryNow,
        onShow: () => core.onScreen = true,
        onHide: () => core.onScreen = false,
      );
      Updates.start(core, settings);
      if (!mounted) {
        lifecycle.dispose();
        core.dispose();
        return;
      }
      _lifecycle = lifecycle;
      setState(() {
        _core = core;
        _settings = settings;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error.toString());
    }
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    _core?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final core = _core;
    final settings = _settings;
    if (core != null && settings != null) {
      return VpnApp(core: core, settings: settings);
    }
    final error = _error;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: error == null
                  ? const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 16),
                        Text('正在启动 Arman VPN…'),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.error_outline, size: 40),
                        const SizedBox(height: 12),
                        const Text(
                          '启动失败',
                          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 8),
                        SelectableText(error),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed: _start,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
