import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:calcai_app/theme/app_theme.dart';
import 'package:calcai_app/widgets/fast_mode_card.dart';
import 'package:calcai_app/widgets/provider_funding_label.dart';
import 'package:calcai_app/services/cloud_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('current OpenAI models support opt-in fast mode', () {
    for (final model in ['gpt-6-astra', 'gpt-6.1-sol', 'gpt-6-luna']) {
      expect(fastModeProvider(model), 'openai');
    }
    expect(fastModeProvider('gpt-6-made-up'), isNull);
  });
  testWidgets('the bolt shows availability and confirms the funding terms', (
    tester,
  ) async {
    bool? picked;
    Future<void> show(bool available) => tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: Scaffold(
          body: FastModeButton(
            enabled: false,
            available: available,
            costLabel: available ? 'Uses more CalcAI allowance' : 'Unavailable',
            onChanged: (value) => picked = value,
          ),
        ),
      ),
    );

    await show(false);
    await tester.tap(find.byTooltip('Fast mode'));
    await tester.pumpAndSettle();
    expect(find.text('Unavailable'), findsOneWidget);
    expect(find.text('Turn on'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(picked, isNull);

    await show(true);
    expect(find.byIcon(Icons.bolt_rounded), findsOneWidget);
    await tester.tap(find.byTooltip('Fast mode'));
    await tester.pumpAndSettle();
    expect(find.text('Uses more CalcAI allowance'), findsOneWidget);
    expect(picked, isNull);
    await tester.tap(find.text('Turn on'));
    await tester.pumpAndSettle();
    expect(picked, true);
  });

  testWidgets('the bolt fits on a small phone at large text size', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.darkTheme,
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
          child: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(20),
              child: FastModeButton(
                enabled: true,
                available: true,
                costLabel: 'High API cost',
                onChanged: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('an enabled bolt turns off even when Fast mode is unavailable', (
    tester,
  ) async {
    bool? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FastModeButton(
            enabled: true,
            available: false,
            costLabel: 'Fast mode is temporarily unavailable',
            onChanged: (value) => picked = value,
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Fast mode on'));
    expect(picked, false);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'provider payer label fits narrow phone and excludes disabled keys',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var enabled = true;
      final cloud = CloudService(
        client: MockClient(
          (_) async => http.Response(
            '{"ok":true,"keys":{"openai":{"active":true,"last4":"1234","enabled":$enabled}}}',
            200,
          ),
        ),
      );
      addTearDown(cloud.dispose);
      await cloud.listApiKeys('session');
      Future<void> show() => tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.darkTheme,
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.8)),
            child: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(30),
                child: ProviderFundingLabel(cloud: cloud, provider: 'openai'),
              ),
            ),
          ),
        ),
      );
      await show();
      expect(find.text('Using your OpenAI key ••••1234'), findsOneWidget);
      expect(
        find.textContaining('does not use your CalcAI allowance'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      enabled = false;
      await cloud.listApiKeys('session');
      await show();
      expect(find.text('Using CalcAI allowance'), findsOneWidget);
      expect(find.textContaining('Using your OpenAI key'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
