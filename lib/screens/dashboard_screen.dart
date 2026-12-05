import '../widgets/daily_usage_card.dart';
import '../widgets/fast_mode_card.dart';
import '../widgets/provider_funding_label.dart';
import '../models/ai_funding.dart';
import '../widgets/ble_portal_status.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../services/auth_service.dart';
import '../services/ble_service.dart';
import '../services/cloud_service.dart';
import '../theme/app_colors.dart';
import '../widgets/glass_card.dart';
import 'custom_instructions_screen.dart';
import 'link_device_screen.dart';
import 'wifi_screen.dart';
import '../utils/latex_readable.dart';
import '../utils/safe_image.dart';
import '../widgets/calc_photo.dart';
import '../widgets/qa_line.dart';
import '../models/initial_release_ai.dart';
import '../widgets/response_style_usage_dots.dart';

/// What the backend falls back to when a device has no model set
/// (`OPENAI_MODEL` in edge-worker/wrangler.toml).
const String kDefaultModel = InitialReleaseAi.defaultModel;

/// Model IDs usable on the free plan. Everything else is premium.
///
/// Used only for model selection labels; daily allowance comes from the API.
const Set<String> kFreeModels = {
  'gpt-6-luna',
  'gpt-5.6-luna',
  'claude-haiku-4-5',
  // Retired from the picker but still valid on devices provisioned earlier.
  'gpt-5-mini',
};

bool isFreeModel(String model) => kFreeModels.contains(model);

/// Notification dispatched when the user taps "Connect Device" on the
/// locked dashboard. MainShell listens for this to switch to the WiFi tab.
class SwitchToWifiTabNotification extends Notification {}

/// Main dashboard screen — the hub after login.
///
/// Shows device status, AI model selector, usage info, and quick actions.
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key, this.isActive = true});
  final bool isActive;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _enterController;
  late final Animation<double> _fadeIn;
  bool _isLoadingModel = false;
  bool _savingFastMode = false;
  Future<void>? _historyRefreshing;
  Future<void>? _aiSettingsRefreshing;

  /// Whether the response-style inline dropdown is open.
  bool _styleExpanded = false;
  bool _effortExpanded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _enterController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );
    _fadeIn = CurvedAnimation(parent: _enterController, curve: Curves.easeOut);
    _enterController.forward();

    // Load dashboard data
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadData());
  }

  Future<void> _loadData() async {
    if (!mounted) return;
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    if (auth.token == null) return;
    if (auth.primaryMac != null) {
      await cloud.loadDashboard(auth.token!, auth.primaryMac!);
    } else {
      await cloud.getUsage(auth.token!);
    }
  }

  @override
  void didUpdateWidget(DashboardScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _refreshHistory();
        _refreshAiSettings();
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshHistory();
      _refreshAiSettings();
    }
  }

  Future<void> _refreshAiSettings() async {
    if (!mounted || !widget.isActive) return;
    final auth = context.read<AuthService>();
    if (auth.token == null || auth.primaryMac == null) return;
    await (_aiSettingsRefreshing ??= context
        .read<CloudService>()
        .refreshAiSettings(auth.token!, auth.primaryMac!)
        .whenComplete(() => _aiSettingsRefreshing = null));
  }

  Future<void> _refreshHistory() {
    if (!mounted || !widget.isActive) return Future.value();
    return _historyRefreshing ??= _fetchHistory().whenComplete(
      () => _historyRefreshing = null,
    );
  }

  Future<void> _fetchHistory() async {
    final auth = context.read<AuthService>();
    if (auth.token != null && auth.primaryMac != null) {
      await context.read<CloudService>().refreshHistory(
        auth.token!,
        auth.primaryMac!,
        limit: 10,
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _enterController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(gradient: AppColors.backgroundGradient),
      child: SafeArea(
        child: FadeTransition(
          opacity: _fadeIn,
          child: Column(
            children: [
              const BlePortalStatus(),
              Expanded(
                child: RefreshIndicator(
                  onRefresh: _loadData,
                  color: AppColors.electricBlue,
                  backgroundColor: AppColors.surface,
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 100),
                    children: [
                      _buildTopBar(),
                      _buildPairBanner(),
                      _buildSectionHeader('AI Usage', Icons.data_usage_rounded),
                      _buildUsage(),
                      const SizedBox(height: 16),
                      _buildSectionHeader('AI', Icons.auto_awesome_rounded),
                      const SizedBox(height: 12),
                      _buildModelSelector(),
                      const SizedBox(height: 10),
                      _buildStyleDropdown(),
                      const SizedBox(height: 10),
                      _buildEffortDropdown(),
                      const SizedBox(height: 24),
                      _buildSectionHeader(
                        'Latest activity',
                        Icons.history_rounded,
                      ),
                      const SizedBox(height: 12),
                      _buildLastPromptCard(),
                      const SizedBox(height: 24),
                      _buildSectionHeader('Wi-Fi', Icons.wifi_rounded),
                      const SizedBox(height: 12),
                      _buildWifiCard(),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Minimal top spacer. The old "CalcAI" logo + calculator icon were removed;
  /// this reserves a little breathing room for a future centered element.
  Widget _buildTopBar() {
    return const SizedBox(height: 8);
  }

  /// Slim "pair your device" prompt, shown only when no device is linked
  /// (e.g. the user chose "Set up later"). Tapping launches the setup flow.
  Widget _buildPairBanner() {
    return Consumer<AuthService>(
      builder: (context, auth, _) {
        if (auth.primaryMac != null && auth.primaryMac!.isNotEmpty) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: GlassCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            onTap: () => Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const LinkDeviceScreen())),
            child: Row(
              children: [
                const Icon(
                  Icons.add_link_rounded,
                  color: AppColors.electricBlue,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Pair your CalcAI to get started',
                    style: GoogleFonts.inter(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
                const Icon(
                  Icons.chevron_right_rounded,
                  color: AppColors.textTertiary,
                  size: 20,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Section heading with a small leading icon (calendar / sparkles / history /
  /// wifi) sitting before the title.
  Widget _buildSectionHeader(String title, IconData icon) {
    return Row(
      children: [
        Icon(icon, size: 18, color: AppColors.electricBlue),
        const SizedBox(width: 8),
        Text(
          title,
          style: GoogleFonts.outfit(
            fontSize: 17,
            fontWeight: FontWeight.w600,
            color: AppColors.textPrimary,
          ),
        ),
      ],
    );
  }

  Widget _buildModelSelector() {
    return Consumer2<AuthService, CloudService>(
      builder: (context, auth, cloud, _) {
        final provider = cloud.modelProvider(cloud.currentModel ?? '');
        final fast = _fastModeButton(auth, cloud);
        return Row(
          children: [
            Expanded(
              child: GlassCard(
                padding: const EdgeInsets.all(16),
                onTap: () => _showModelPicker(cloud),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: AppColors.surfaceHighlight,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.auto_awesome_rounded,
                        color: AppColors.textPrimary,
                        size: 20,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'AI Model',
                            style: GoogleFonts.inter(
                              fontSize: 13,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            cloud.modelUnavailable
                                ? 'Choose an available AI model'
                                : cloud.currentModel ?? 'Not set',
                            style: GoogleFonts.inter(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textPrimary,
                            ),
                          ),
                          if (cloud.modelUnavailable) ...[
                            const SizedBox(height: 4),
                            const Text(
                              InitialReleaseAi.unavailableMessage,
                              style: TextStyle(color: AppColors.textSecondary),
                            ),
                          ],
                          if (provider != null) ...[
                            const SizedBox(height: 4),
                            ProviderFundingLabel(
                              cloud: cloud,
                              provider: provider,
                              currentModel: true,
                              onRetry: _refreshAiSettings,
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (_isLoadingModel)
                      const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation(
                            AppColors.textSecondary,
                          ),
                        ),
                      )
                    else
                      const Icon(
                        Icons.chevron_right_rounded,
                        color: AppColors.textTertiary,
                      ),
                  ],
                ),
              ),
            ),
            if (fast != null) ...[const SizedBox(width: 10), fast],
          ],
        );
      },
    );
  }

  Widget? _fastModeButton(AuthService auth, CloudService cloud) {
    final model = cloud.currentModel ?? kDefaultModel;
    final capability = cloud.fastModeCapability;
    if (cloud.modelUnavailable ||
        capability?.supported == false ||
        cloud.modelFastModeProvider(model) == null) {
      return null;
    }
    final available = capability?.available == true;
    final costLabel = capability == null
        ? 'Could not confirm Fast mode availability.'
        : available
        ? capability.funding == AiFunding.allowance
              ? 'Fast mode uses more of your CalcAI allowance when you send a request.'
              : 'Your API provider charges a higher rate for Fast mode requests.'
        : switch (capability.reason) {
            'platform_fast_unavailable' => 'Unavailable with CalcAI allowance.',
            'provider_key_unavailable' =>
              'Check your personal API key in Settings.',
            _ => 'Fast mode is temporarily unavailable.',
          };
    final token = auth.token;
    final mac = auth.primaryMac;
    return FastModeButton(
      enabled: cloud.fastMode,
      available: available,
      costLabel: costLabel,
      saving: _savingFastMode || _isLoadingModel,
      onRetry: capability == null ? _refreshAiSettings : null,
      onChanged: token == null || mac == null || cloud.modelSettingsLoading
          ? null
          : (value) async {
              if (!mounted ||
                  _savingFastMode ||
                  auth.token != token ||
                  auth.primaryMac != mac ||
                  (cloud.currentModel ?? kDefaultModel) != model) {
                return;
              }
              setState(() => _savingFastMode = true);
              try {
                await cloud.setModel(
                  token,
                  mac,
                  model,
                  cloud.responseStyle,
                  fastMode: value,
                  fastModeFunding: value ? capability?.funding?.apiValue : null,
                );
                if (mounted && cloud.error != null) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(SnackBar(content: Text(cloud.error!)));
                }
              } finally {
                if (mounted) setState(() => _savingFastMode = false);
              }
            },
    );
  }

  static const _styles = [
    ('answer', 'Answers only'),
    ('small', 'Brief explanation'),
    ('detailed', 'Detailed explanation'),
  ];

  static const _efforts = [
    ('fast', 'Minimal'),
    ('balanced', 'Balanced'),
    ('thorough', 'Take your time'),
  ];

  Widget _thinkingIcon(String effort) {
    return ExcludeSemantics(
      child: effort == 'fast'
          ? const Icon(
              Icons.bolt_rounded,
              size: 18,
              color: AppColors.electricBlue,
            )
          : Text(
              effort == 'thorough' ? '🧠🧠🧠' : '🧠🧠',
              style: const TextStyle(fontSize: 14),
            ),
    );
  }

  LinearGradient? _styleGradient(String style) {
    final colors = switch (style) {
      'answer' => const [Color(0xFF173B35), Color(0xFF17262C)],
      'small' => const [Color(0xFF203B63), Color(0xFF1B2638)],
      'detailed' => const [Color(0xFF422A5C), Color(0xFF2C243B)],
      _ => null,
    };
    if (colors == null) return null;
    return LinearGradient(
      colors: colors,
      begin: Alignment.centerLeft,
      end: Alignment.centerRight,
    );
  }

  /// "Response style" inline dropdown: a compact row that, on tap, animates
  /// open to reveal the presets right below it (chevron rotates, list expands).
  Widget _buildStyleDropdown() {
    return Consumer<CloudService>(
      builder: (context, cloud, _) {
        final current = cloud.responseStyle;
        final match = _styles.firstWhere(
          (s) => s.$1 == current,
          orElse: () => _styles[1],
        );
        return _presetDropdown(
          label: 'Response style',
          selectedLabel: match.$2,
          presets: _styles,
          current: current,
          expanded: _styleExpanded,
          showUsage: true,
          onToggle: () {
            setState(() => _styleExpanded = !_styleExpanded);
          },
          onSelect: (id) {
            _setStyle(id);
            setState(() => _styleExpanded = false);
          },
          // The presets are three ways of saying "how much to show". Writing
          // your own belongs in the same list, not in a separate card.
          extraOption: _addYourOwnOption(cloud.customContext),
        );
      },
    );
  }

  /// "Thinking" inline dropdown — same widget as the response style row.
  Widget _buildEffortDropdown() {
    return Consumer<CloudService>(
      builder: (context, cloud, _) {
        final current = cloud.thinkingEffort;
        final match = _efforts.firstWhere(
          (e) => e.$1 == current,
          orElse: () => _efforts[0],
        );
        return _presetDropdown(
          label: 'Thinking',
          selectedLabel: match.$2,
          presets: _efforts,
          current: current,
          expanded: _effortExpanded,
          onToggle: () {
            setState(() => _effortExpanded = !_effortExpanded);
          },
          onSelect: (id) {
            _setEffort(id);
            setState(() => _effortExpanded = false);
          },
        );
      },
    );
  }

  /// "Add your own" — the last entry in the response-style list. Opens the
  /// full-screen editor. Its usage depends on the instructions supplied.
  Widget _addYourOwnOption(String saved) {
    final text = saved.trim();
    final hasText = text.isNotEmpty;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () async {
          setState(() => _styleExpanded = false);
          await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const CustomInstructionsScreen()),
          );
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  hasText ? 'Your own instructions' : 'Add your own',
                  style: GoogleFonts.inter(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: AppColors.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              const ResponseStyleUsageDots(style: null),
              const SizedBox(width: 32),
            ],
          ),
        ),
      ),
    );
  }

  /// The shared expand-in-place dropdown used by both settings rows.
  Widget _presetDropdown({
    required String label,
    required String selectedLabel,
    required List<(String, String)> presets,
    required String current,
    required bool expanded,
    required VoidCallback onToggle,
    required ValueChanged<String> onSelect,
    Widget? extraOption,
    bool showUsage = false,
  }) {
    return GlassCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ── Header row (tap to toggle) ────────────────
          Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: onToggle,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 13,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            label,
                            style: GoogleFonts.inter(
                              fontSize: 12,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            selectedLabel,
                            style: GoogleFonts.inter(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (showUsage) ...[
                      const SizedBox(width: 12),
                      ResponseStyleUsageDots(style: current),
                      const SizedBox(width: 10),
                    ] else ...[
                      _thinkingIcon(current),
                      const SizedBox(width: 10),
                    ],
                    AnimatedRotation(
                      turns: expanded ? 0.5 : 0.0,
                      duration: const Duration(milliseconds: 220),
                      child: const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // ── Animated options list ─────────────────────
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            alignment: Alignment.topCenter,
            child: expanded
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Container(
                        height: 0.5,
                        margin: const EdgeInsets.symmetric(horizontal: 14),
                        color: AppColors.glassBorder,
                      ),
                      ...presets.map(
                        (s) =>
                            _option(s, current, onSelect, showUsage: showUsage),
                      ),
                      if (extraOption != null) ...[
                        Container(
                          height: 0.5,
                          margin: const EdgeInsets.symmetric(horizontal: 14),
                          color: AppColors.glassBorder,
                        ),
                        extraOption,
                      ],
                      const SizedBox(height: 6),
                    ],
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }

  /// A single option row inside either dropdown.
  Widget _option(
    (String, String) preset,
    String current,
    ValueChanged<String> onSelect, {
    bool showUsage = false,
  }) {
    final (id, title) = preset;
    final selected = id == current;
    const radius = BorderRadius.all(Radius.circular(10));
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      child: Semantics(
        selected: selected,
        button: true,
        child: Material(
          color: Colors.transparent,
          child: Ink(
            decoration: BoxDecoration(
              gradient: showUsage ? _styleGradient(id) : null,
              borderRadius: radius,
            ),
            child: InkWell(
              borderRadius: radius,
              onTap: () => onSelect(id),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: GoogleFonts.inter(
                          fontSize: 14,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                    if (showUsage)
                      ResponseStyleUsageDots(style: id)
                    else
                      _thinkingIcon(id),
                    const SizedBox(width: 10),
                    if (selected)
                      const Icon(
                        Icons.check_circle_rounded,
                        color: AppColors.electricBlue,
                        size: 20,
                      )
                    else
                      const SizedBox(width: 20),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Opens the full Wi-Fi management page, which connects to the CalcAI over
  /// Bluetooth and walks the user through adding a network.
  void _openWifi() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const WifiScreen()));
  }

  /// Home-screen Wi-Fi section: the saved networks sit inside a boxed card, and
  /// a bare "Add or manage networks" row (no box, no chevron) sits below it and
  /// opens the Bluetooth provisioning page.
  Widget _buildWifiCard() {
    return Consumer<BleService>(
      builder: (context, ble, _) {
        final saved = ble.savedNetworks;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── Boxed saved-networks list ─────────────────────
            GlassCard(
              padding: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: saved.isEmpty
                    ? [
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.wifi_off_rounded,
                                color: AppColors.textTertiary,
                                size: 20,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  'No networks saved yet',
                                  style: GoogleFonts.inter(
                                    fontSize: 14,
                                    color: AppColors.textTertiary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ]
                    : saved.asMap().entries.map((e) {
                        final ssid = e.value;
                        final isConnected = ssid == ble.connectedSsid;
                        final isLast = e.key == saved.length - 1;
                        return Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 13,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.wifi_rounded,
                                    color: isConnected
                                        ? AppColors.success
                                        : AppColors.textSecondary,
                                    size: 20,
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          ssid,
                                          style: GoogleFonts.inter(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w600,
                                            color: AppColors.textPrimary,
                                          ),
                                        ),
                                        Text(
                                          isConnected ? 'Connected' : 'Saved',
                                          style: GoogleFonts.inter(
                                            fontSize: 12,
                                            color: isConnected
                                                ? AppColors.success
                                                : AppColors.textTertiary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (!isLast)
                              Container(
                                height: 0.5,
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                color: AppColors.glassBorder,
                              ),
                          ],
                        );
                      }).toList(),
              ),
            ),

            const SizedBox(height: 12),

            // Keep this action separate from the saved-list text in iOS
            // accessibility, with bounds matching the tappable row.
            Semantics(
              container: true,
              button: true,
              label: 'Edit network',
              onTap: _openWifi,
              excludeSemantics: true,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: _openWifi,
                  borderRadius: BorderRadius.circular(12),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 6,
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            color: AppColors.electricBlue.withOpacity(0.12),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(
                            Icons.add_rounded,
                            color: AppColors.electricBlue,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Text(
                          'Edit network',
                          style: GoogleFonts.inter(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildUsage() => DailyUsageCard(active: widget.isActive);

  Widget _buildLastPromptCard() {
    return Consumer<CloudService>(
      builder: (context, cloud, _) {
        if (cloud.history.isEmpty && cloud.isHistoryLoading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (cloud.history.isEmpty && cloud.historyError != null) {
          return _historyRefreshNotice(cloud.historyError!);
        }
        if (cloud.history.isEmpty) {
          return Padding(
            padding: const EdgeInsets.all(20),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.chat_bubble_outline_rounded,
                    color: AppColors.textTertiary,
                    size: 32,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'No prompt yet',
                    style: GoogleFonts.inter(
                      fontSize: 14,
                      color: AppColors.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final last = cloud.history.first;
        final isImage = (last['type'] ?? '').toString().contains('image');
        // For photos the logged prompt is the auto instruction, so label it
        // "Photo" instead of surfacing that text.
        final question = isImage
            ? 'Photo'
            : (last['question'] ?? last['prompt'] ?? '').toString();
        final response = latexToReadable((last['response'] ?? '').toString());
        final imageUrl = safeImageUrl(last['imageUrl']?.toString());

        return Column(
          children: [
            if (cloud.isHistoryLoading) const LinearProgressIndicator(),
            if (cloud.historyError != null)
              _historyRefreshNotice(
                '${cloud.historyError} Showing saved activity.',
              ),
            GlassCard(
              padding: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Photo thumbnail if it's an image entry. Tapping opens it full
                  // screen; a failed load offers a retry instead of vanishing.
                  if (isImage && imageUrl != null)
                    CalcPhoto(
                      imageUrl: imageUrl,
                      height: 140,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(16),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (question.isNotEmpty)
                          QaLine(
                            letter: 'Q',
                            text: question,
                            maxLines: 2,
                            textStyle: GoogleFonts.inter(
                              fontSize: 14,
                              height: 1.35,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        if (response.isNotEmpty) ...[
                          if (question.isNotEmpty) const SizedBox(height: 8),
                          QaLine(
                            letter: 'A',
                            text: response,
                            maxLines: 3,
                            textStyle: GoogleFonts.inter(
                              fontSize: 13,
                              height: 1.35,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _historyRefreshNotice(String message) => Row(
    children: [
      const Icon(Icons.cloud_off_rounded, color: AppColors.textTertiary),
      const SizedBox(width: 8),
      Expanded(
        child: Text(
          message,
          style: GoogleFonts.inter(
            fontSize: 13,
            color: AppColors.textSecondary,
          ),
        ),
      ),
      TextButton(onPressed: _refreshHistory, child: const Text('Retry')),
    ],
  );

  Future<void> _showModelPicker(CloudService cloud) async {
    final token = context.read<AuthService>().token;
    setState(() => _isLoadingModel = true);
    if (token != null) await cloud.loadModelCatalog(token);
    if (!mounted) return;
    setState(() => _isLoadingModel = false);
    final providers = [
      for (final entry in [
        ('openai', 'OpenAI', Icons.auto_awesome_rounded),
        ('anthropic', 'Anthropic', Icons.psychology_rounded),
      ])
        if (cloud.modelCatalog.any((m) => m.provider == entry.$1))
          _ModelProvider(
            entry.$2,
            entry.$3,
            cloud.modelCatalog
                .where((m) => m.provider == entry.$1)
                .map((m) => m.id)
                .toList(),
          ),
    ];

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _ModelPickerSheet(
        providers: providers,
        currentModel: cloud.currentModel,
        freeModels: cloud.modelCatalog
            .where((m) => m.free)
            .map((m) => m.id)
            .toSet(),
        onSelected: (model) {
          Navigator.pop(ctx);
          _setModel(model);
        },
      ),
    );
  }

  Future<void> _setModel(String model) async {
    setState(() => _isLoadingModel = true);
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    if (auth.token != null && auth.primaryMac != null) {
      await cloud.setModel(
        auth.token!,
        auth.primaryMac!,
        model,
        cloud.responseStyle,
      );
    }
    if (mounted) setState(() => _isLoadingModel = false);
  }

  Future<void> _setStyle(String style) async {
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    if (auth.token != null && auth.primaryMac != null) {
      await cloud.updateModelPreferences(
        auth.token!,
        auth.primaryMac!,
        style: style,
      );
    }
  }

  Future<void> _setEffort(String effort) async {
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    if (auth.token != null && auth.primaryMac != null) {
      await cloud.updateModelPreferences(
        auth.token!,
        auth.primaryMac!,
        effort: effort,
      );
    }
  }
}

// ── Model Picker ────────────────────────────────────────────────────────

class _ModelProvider {
  final String name;
  final IconData icon;
  final List<String> models;
  const _ModelProvider(this.name, this.icon, this.models);
}

class _ModelPickerSheet extends StatefulWidget {
  final List<_ModelProvider> providers;
  final String? currentModel;
  final Set<String> freeModels;
  final ValueChanged<String> onSelected;

  const _ModelPickerSheet({
    required this.providers,
    required this.currentModel,
    required this.freeModels,
    required this.onSelected,
  });

  @override
  State<_ModelPickerSheet> createState() => _ModelPickerSheetState();
}

class _ModelPickerSheetState extends State<_ModelPickerSheet> {
  int _selectedTab = 0;

  @override
  void initState() {
    super.initState();
    // Auto-select tab based on current model
    if (widget.currentModel != null) {
      for (int i = 0; i < widget.providers.length; i++) {
        if (widget.providers[i].models.contains(widget.currentModel)) {
          _selectedTab = i;
          break;
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = widget.providers[_selectedTab];

    return Container(
      height: MediaQuery.of(context).size.height * 0.5,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        border: Border.all(color: AppColors.glassBorder, width: 0.5),
      ),
      child: Column(
        children: [
          const SizedBox(height: 12),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: AppColors.textTertiary,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
            child: Text(
              'Select AI Model',
              style: GoogleFonts.outfit(
                fontSize: 20,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
            ),
          ),

          // ── Provider tabs ──────────────────────────
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: List.generate(widget.providers.length, (i) {
                final p = widget.providers[i];
                final isActive = i == _selectedTab;
                return Expanded(
                  child: GestureDetector(
                    onTap: () => setState(() => _selectedTab = i),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      margin: EdgeInsets.only(right: i < 2 ? 8 : 0),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      decoration: BoxDecoration(
                        color: isActive
                            ? AppColors.electricBlue.withOpacity(0.12)
                            : AppColors.surfaceLight,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: isActive
                              ? AppColors.electricBlue.withOpacity(0.3)
                              : Colors.transparent,
                        ),
                      ),
                      child: Column(
                        children: [
                          Icon(
                            p.icon,
                            size: 20,
                            color: isActive
                                ? AppColors.textPrimary
                                : AppColors.textTertiary,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            p.name,
                            style: GoogleFonts.inter(
                              fontSize: 11,
                              fontWeight: isActive
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: isActive
                                  ? AppColors.textPrimary
                                  : AppColors.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),

          const SizedBox(height: 16),

          // ── Model list for selected provider ───────
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              itemCount: provider.models.length,
              itemBuilder: (context, index) {
                final model = provider.models[index];
                final isSelected = model == widget.currentModel;
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () => widget.onSelected(model),
                      borderRadius: BorderRadius.circular(14),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 16,
                        ),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? AppColors.electricBlue.withOpacity(0.1)
                              : AppColors.surfaceLight,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: isSelected
                                ? AppColors.electricBlue.withOpacity(0.3)
                                : AppColors.glassBorder,
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                model,
                                style: GoogleFonts.inter(
                                  fontSize: 15,
                                  fontWeight: isSelected
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: AppColors.textPrimary,
                                ),
                              ),
                            ),
                            _TierTag(free: widget.freeModels.contains(model)),
                            const SizedBox(width: 10),
                            if (isSelected)
                              Container(
                                width: 24,
                                height: 24,
                                decoration: BoxDecoration(
                                  color: AppColors.success.withOpacity(0.15),
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.check_rounded,
                                  color: AppColors.success,
                                  size: 16,
                                ),
                              )
                            else
                              const SizedBox(width: 24),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// "Premium" tag (star) shown next to premium models. Free models get no tag.
class _TierTag extends StatelessWidget {
  final bool free;
  const _TierTag({required this.free});

  @override
  Widget build(BuildContext context) {
    if (free) return const SizedBox.shrink();
    // Whitish → blue gradient pill, matching the premium end of the usage bar.
    const textColor = Color(0xFF2F4E75);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        gradient: const LinearGradient(
          colors: [Color(0xFFE8E8F0), Color(0xFF9DB6DA)],
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.star_rounded, size: 11, color: textColor),
          const SizedBox(width: 3),
          Text(
            'Premium',
            style: GoogleFonts.inter(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: textColor,
            ),
          ),
        ],
      ),
    );
  }
}
