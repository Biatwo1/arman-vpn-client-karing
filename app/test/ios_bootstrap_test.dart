import 'package:arman_vpn/ios_bootstrap.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app/ios');

  testWidgets('shows native startup errors instead of a black screen', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'dataDir');
      throw PlatformException(code: 'storage', message: 'App Group unavailable');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(const IosBootstrap());
    await tester.pump();

    expect(find.text('启动失败'), findsOneWidget);
    expect(find.textContaining('App Group unavailable'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });
}
