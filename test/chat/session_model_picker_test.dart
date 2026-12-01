import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langshenagent/chat/chat_session.dart';
import 'package:langshenagent/chat/composer/composer_picker.dart';
import 'package:langshenagent/chat/composer/session_model_picker.dart';
import 'package:langshenagent/chat/floating/floating_registry.dart';
import 'package:langshenagent/kernel/agent_kernel.dart';
import 'package:langshenagent/kernel/claude_code/claude_code_kernel.dart';
import 'package:langshenagent/kernel/mock/mock_kernels.dart';
import 'package:langshenagent/l10n/app_localizations.dart';
import 'package:langshenagent/models/model_provider.dart';
import 'package:langshenagent/models/model_providers.dart';
import 'package:langshenagent/theme/app_theme.dart';

import '../kernel_test.dart' show FakeCli;

const _gateway = ModelProvider(
  id: 'gw',
  name: 'Gateway',
  protocol: ProviderProtocol.openaiChat,
  baseUrl: 'https://gw.example.com/v1',
  models: [
    ProviderModel(id: 'gpt-5', contextWindow: 400000),
    ProviderModel(id: 'glm-4.6', contextWindow: 128000),
  ],
);

const _openRouter = ModelProvider(
  id: 'or',
  name: 'OpenRouter',
  protocol: ProviderProtocol.openaiChat,
  baseUrl: 'https://or.example.com/v1',
  models: [
    ProviderModel(id: 'deepseek-r1', contextWindow: 128000),
  ],
);

void main() {
  Future<ChatSession> createClaudeSession(
    WidgetTester tester, {
    List<ModelProvider> providers = const [_gateway, _openRouter],
    String? gatewayError,
  }) async {
    final cli = FakeCli();
    final modelProviders = ModelProviders.memory(providers: providers);
    if (gatewayError != null) {
      modelProviders.reportError('gw', gatewayError);
    }
    final previousProviders = ModelProviders.current;
    ModelProviders.current = modelProviders;
    addTearDown(() => ModelProviders.current = previousProviders);

    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'claude-code',
      label: 'Claude Code',
      icon: Icons.auto_awesome_rounded,
      description: 'Test kernel',
      create: (context) => ClaudeCodeKernel(
        descriptor,
        context,
        providers: modelProviders,
        start: (command, {environment, workingDirectory}) async => cli,
        providerEnvironment: (provider, model) async => {
          'ANTHROPIC_BASE_URL': 'http://proxy/${provider.id}',
        },
      ),
    );
    final session = ChatSession(
      kernel: descriptor,
      kernels: [descriptor],
      kernelContext: KernelContext(cwd: '/tmp/project'),
      historyCount: 0,
    );
    addTearDown(session.dispose);
    session.send(const ComposerMessage(text: 'hi'));
    await tester.pump(const Duration(milliseconds: 100));
    cli.push({
      'type': 'system',
      'subtype': 'init',
      'session_id': 'test-session',
      'model': 'claude-sonnet-4-6',
      'models': [
        {
          'value': 'default',
          'displayName': 'Default (recommended)',
          'description': 'Default model',
        },
        {
          'value': 'opus',
          'displayName': 'Opus',
          'description': 'Opus model',
        },
      ],
    });
    cli.push({'type': 'result', 'subtype': 'success', 'is_error': false});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    return session;
  }

  Future<void> pumpPicker(WidgetTester tester, ChatSession session) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomLeft,
            child: Focus(
              focusNode: focus,
              onKeyEvent: (_, event) =>
                  FloatingRegistry.handleKey(event) ?? KeyEventResult.ignored,
              child: ListenableBuilder(
                listenable: session,
                builder: (context, _) => SessionModelPicker(
                  session: session,
                  focusNode: focus,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('two-level cascading: channel pill filters model pill and '
      'auto-opens models on channel switch', (tester) async {
    final session = await createClaudeSession(
      tester,
      gatewayError: 'HTTP 401',
    );
    await pumpPicker(tester, session);

    final pickers = find.descendant(
      of: find.byType(SessionModelPicker),
      matching: find.byType(ComposerPicker),
    );
    expect(pickers, findsNWidgets(2));

    // Initial state: Claude Code channel + Default model.
    expect(
      find.descendant(of: pickers.first, matching: find.text('Claude Code')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: pickers.last, matching: find.textContaining('Default')),
      findsOneWidget,
    );

    // Opening the model pill only shows Claude Code's models, not Gateway's.
    await tester.tap(pickers.last);
    await tester.pumpAndSettle();
    expect(find.text('Opus'), findsOneWidget);
    expect(find.text('gpt-5'), findsNothing);
    expect(find.text('deepseek-r1'), findsNothing);

    // Pick Opus in Claude Code.
    await tester.tap(find.text('Opus').last);
    await tester.pumpAndSettle();
    expect(session.models!.selected.id, 'opus');

    // Open channel pill: lists all channels and shows Gateway warning.
    await tester.tap(pickers.first);
    await tester.pumpAndSettle();
    expect(find.text('Gateway'), findsOneWidget);
    expect(find.text('HTTP 401'), findsOneWidget);
    expect(find.text('OpenRouter'), findsOneWidget);

    // Select Gateway: switches to Gateway's first model and auto-opens model menu.
    await tester.tap(find.text('Gateway').last);
    await tester.pumpAndSettle();
    expect(session.models!.selected.id, '@gw/glm-4.6');
    // Model menu auto-opened showing Gateway's models, not Claude Code's.
    expect(find.text('gpt-5'), findsOneWidget);
    expect(find.text('Opus'), findsNothing);

    // Pick gpt-5 in Gateway.
    await tester.tap(find.text('gpt-5').last);
    await tester.pumpAndSettle();
    expect(session.models!.selected.id, '@gw/gpt-5');

    // Switch back to Claude Code: remembers Opus was last selected there.
    await tester.tap(pickers.first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude Code').last);
    await tester.pumpAndSettle();
    expect(session.models!.selected.id, 'opus');
  });

  testWidgets('ungrouped kernel models render a single model pill', (
    tester,
  ) async {
    final descriptor = MockKernels.codex;
    final session = ChatSession(
      kernel: descriptor,
      kernels: [descriptor],
      kernelContext: const KernelContext(cwd: '/tmp/project'),
      historyCount: 0,
    );
    addTearDown(session.dispose);
    await pumpPicker(tester, session);

    final pickers = find.descendant(
      of: find.byType(SessionModelPicker),
      matching: find.byType(ComposerPicker),
    );
    expect(pickers, findsOneWidget);
  });
}
