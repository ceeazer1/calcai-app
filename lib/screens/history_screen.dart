import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../services/auth_service.dart';
import '../services/cloud_service.dart';
import '../theme/app_colors.dart';
import '../widgets/glass_card.dart';
import '../utils/latex_readable.dart';
import '../utils/safe_image.dart';
import '../widgets/calc_photo.dart';
import '../widgets/qa_line.dart';
import '../widgets/answer_report_dialog.dart';

/// History screen — shows all AI interactions from the calculator,
/// including camera photos and text prompts.
class HistoryScreen extends StatefulWidget {
  const HistoryScreen({
    super.key,
    this.isActive = true,
    this.reportEmailLauncher,
  });
  final bool isActive;
  final Future<bool> Function(Uri)? reportEmailLauncher;

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen>
    with WidgetsBindingObserver {
  String _selectedRange = '24h';
  String _searchQuery = '';
  final _searchController = TextEditingController();
  final _searchFocusNode = FocusNode();
  Future<void>? _refreshing;
  bool _clearingHistory = false;

  final _ranges = ['24h', '72h', '1w', '2w', '1mo', '6mo', 'all'];

  String _rangeLabel(String r) {
    switch (r) {
      case '24h':
        return '24h';
      case '72h':
        return '3d';
      case '1w':
        return '1w';
      case '2w':
        return '2w';
      case '1mo':
        return '1mo';
      case '6mo':
        return '6mo';
      case 'all':
        return 'All';
      default:
        return r;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadHistory());
  }

  @override
  void didUpdateWidget(HistoryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadHistory());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _loadHistory();
  }

  Future<void> _loadHistory() {
    if (!mounted || !widget.isActive) return Future.value();
    return _refreshing ??= _fetchHistory().whenComplete(
      () => _refreshing = null,
    );
  }

  Future<void> _fetchHistory() async {
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    if (auth.token != null && auth.primaryMac != null) {
      await cloud.refreshHistory(auth.token!, auth.primaryMac!, limit: 200);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  /// Confirms, then permanently deletes all activity for this device.
  Future<void> _confirmClearHistory() async {
    if (_clearingHistory) return;
    final auth = context.read<AuthService>();
    final cloud = context.read<CloudService>();
    final token = auth.token;
    final mac = auth.primaryMac;
    if (token == null || mac == null || cloud.isHistoryClearing) return;
    if (cloud.history.isEmpty) return;

    setState(() => _clearingHistory = true);
    try {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: AppColors.glassBorder),
          ),
          title: Text(
            'Clear history?',
            style: GoogleFonts.outfit(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          content: Text(
            'This permanently deletes every saved prompt and photo for this '
            'device. It cannot be undone.',
            style: GoogleFonts.inter(
              color: AppColors.textSecondary,
              fontSize: 14,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(
                'Cancel',
                style: GoogleFonts.inter(color: AppColors.textSecondary),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                'Clear',
                style: GoogleFonts.inter(
                  color: AppColors.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
      if (ok != true ||
          !mounted ||
          auth.token != token ||
          auth.primaryMac != mac) {
        return;
      }

      final cleared = await cloud.clearHistory(token, mac);
      if (!mounted || auth.token != token || auth.primaryMac != mac) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            cleared ? 'History cleared' : 'Could not clear history',
          ),
          backgroundColor: AppColors.surfaceLight,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _clearingHistory = false);
    }
  }

  // Returns the earliest allowed timestamp for the selected range.
  DateTime? _cutoff() {
    final now = DateTime.now();
    switch (_selectedRange) {
      case '24h':
        return now.subtract(const Duration(hours: 24));
      case '72h':
        return now.subtract(const Duration(hours: 72));
      case '1w':
        return now.subtract(const Duration(days: 7));
      case '2w':
        return now.subtract(const Duration(days: 14));
      case '1mo':
        return now.subtract(const Duration(days: 30));
      case '6mo':
        return now.subtract(const Duration(days: 180));
      case 'all':
        return null; // no time limit
      default:
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final clearing = context.select<CloudService, bool>(
      (cloud) => cloud.isHistoryClearing,
    );
    return Container(
      decoration: const BoxDecoration(gradient: AppColors.backgroundGradient),
      child: SafeArea(
        child: Column(
          children: [
            // ── Header ────────────────────────────────────
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
              child: Row(
                children: [
                  Text(
                    'History',
                    style: GoogleFonts.outfit(
                      fontSize: 28,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: _clearingHistory || clearing
                        ? null
                        : _confirmClearHistory,
                    tooltip: 'Clear history',
                    icon: const Icon(
                      Icons.delete_outline_rounded,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  IconButton(
                    onPressed: _loadHistory,
                    tooltip: 'Refresh history',
                    icon: const Icon(
                      Icons.refresh_rounded,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),

            // ── Search bar ────────────────────────────────
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
              child: Container(
                height: 44,
                decoration: BoxDecoration(
                  color: AppColors.surfaceLight,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.glassBorder, width: 0.5),
                ),
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  onChanged: (v) => setState(() => _searchQuery = v),
                  style: GoogleFonts.inter(
                    fontSize: 14,
                    color: AppColors.textPrimary,
                  ),
                  decoration: InputDecoration(
                    hintText: 'Search prompts...',
                    hintStyle: GoogleFonts.inter(
                      fontSize: 14,
                      color: AppColors.textTertiary,
                    ),
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      color: AppColors.textTertiary,
                      size: 20,
                    ),
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 12),
                  ),
                ),
              ),
            ),

            // ── Time range chips (horizontally scrollable) ──
            SizedBox(
              height: 52,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
                children: _ranges.map((range) {
                  final isSelected = range == _selectedRange;
                  return Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: GestureDetector(
                      onTap: () => setState(() => _selectedRange = range),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: isSelected
                              ? AppColors.electricBlue.withOpacity(0.15)
                              : AppColors.surfaceLight,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: isSelected
                                ? AppColors.electricBlue.withOpacity(0.3)
                                : Colors.transparent,
                          ),
                        ),
                        child: Text(
                          _rangeLabel(range),
                          style: GoogleFonts.inter(
                            fontSize: 13,
                            fontWeight: isSelected
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: isSelected
                                ? AppColors.textPrimary
                                : AppColors.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),

            // ── History list ──────────────────────────────
            Expanded(
              child: Consumer<CloudService>(
                builder: (context, cloud, _) {
                  if (cloud.isHistoryLoading &&
                      !cloud.historyLoaded &&
                      cloud.history.isEmpty) {
                    return const Center(
                      child: CircularProgressIndicator(
                        valueColor: AlwaysStoppedAnimation(
                          AppColors.textSecondary,
                        ),
                      ),
                    );
                  }

                  final cutoff = _cutoff();
                  final q = _searchQuery.toLowerCase();

                  final filtered = cloud.history.where((entry) {
                    // Time range filter using ts (Unix ms)
                    if (cutoff != null) {
                      final ts = _tsOf(entry);
                      if (ts != null && ts.isBefore(cutoff)) return false;
                    }
                    // Search filter
                    if (q.isEmpty) return true;
                    final text = _questionOf(entry).toLowerCase();
                    final resp = latexToReadable(
                      (entry['response'] ?? '').toString(),
                    ).toLowerCase();
                    return text.contains(q) || resp.contains(q);
                  }).toList();

                  if (filtered.isEmpty) {
                    final auth = context.read<AuthService>();
                    final mac = auth.primaryMac;
                    // Only a *history* failure means history failed. The shared
                    // `error` field also carries notes/model/usage errors.
                    final err = cloud.historyError;
                    return _refreshableEmpty(
                      Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 32),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                err != null
                                    ? Icons.cloud_off_rounded
                                    : Icons.history_rounded,
                                color: AppColors.textTertiary,
                                size: 48,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                err != null
                                    ? "Couldn't load history"
                                    : cloud.history.isEmpty
                                    ? 'No prompts yet'
                                    : q.isNotEmpty
                                    ? 'No matching prompts'
                                    : 'Nothing in this time range',
                                style: GoogleFonts.inter(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w500,
                                  color: AppColors.textTertiary,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                err ??
                                    (mac == null || mac.isEmpty
                                        ? 'No device paired yet'
                                        : 'Use CalcAI on your calculator to see history'),
                                textAlign: TextAlign.center,
                                style: GoogleFonts.inter(
                                  fontSize: 13,
                                  color: AppColors.textTertiary.withOpacity(
                                    0.6,
                                  ),
                                ),
                              ),
                              if (err != null) ...[
                                const SizedBox(height: 10),
                                TextButton.icon(
                                  onPressed: _loadHistory,
                                  icon: const Icon(Icons.refresh_rounded),
                                  label: const Text('Retry'),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    );
                  }

                  return Column(
                    children: [
                      if (cloud.isHistoryLoading)
                        const LinearProgressIndicator(),
                      if (cloud.historyError != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '${cloud.historyError} Showing saved activity.',
                                  style: GoogleFonts.inter(
                                    color: AppColors.textSecondary,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                              TextButton(
                                onPressed: _loadHistory,
                                child: const Text('Retry'),
                              ),
                            ],
                          ),
                        ),
                      Expanded(
                        child: RefreshIndicator(
                          onRefresh: _loadHistory,
                          color: AppColors.electricBlue,
                          backgroundColor: AppColors.surface,
                          child: ListView.builder(
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding: const EdgeInsets.fromLTRB(20, 4, 20, 100),
                            itemCount: filtered.length,
                            itemBuilder: (context, index) {
                              return _HistoryCard(
                                entry: filtered[index],
                                onTap: () =>
                                    _showDetail(context, filtered[index]),
                              );
                            },
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _refreshableEmpty(Widget child) => RefreshIndicator(
    onRefresh: _loadHistory,
    color: AppColors.electricBlue,
    backgroundColor: AppColors.surface,
    child: CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [SliverFillRemaining(hasScrollBody: false, child: child)],
    ),
  );

  void _showDetail(BuildContext context, Map<String, dynamic> entry) {
    // Clear search focus before the sheet can restore it on dismissal.
    _searchFocusNode.unfocus();
    final auth = context.read<AuthService>();
    final token = auth.token;
    final mac = auth.primaryMac;
    final isImage = _isImageEntry(entry);
    final imageUrl = safeImageUrl(entry['imageUrl']?.toString());
    final question = _questionOf(entry);
    // Logged answers are LaTeX (the calculator renders them as an image).
    // Show a readable version; this is local string work, so it costs the
    // calculator's response path nothing.
    final response = latexToReadable((entry['response'] ?? '').toString());

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => DraggableScrollableSheet(
        initialChildSize: 0.85,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        builder: (ctx, scrollCtrl) {
          final currentAuth = ctx.watch<AuthService>();
          if (token == null ||
              mac == null ||
              currentAuth.token != token ||
              currentAuth.primaryMac != mac) {
            return Material(
              child: Center(
                child: TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text(
                    'Account or calculator changed. Close this answer.',
                  ),
                ),
              ),
            );
          }
          return Container(
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(24),
              ),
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
                Expanded(
                  child: ListView(
                    controller: scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 40),
                    children: [
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () => showAnswerReportDialog(
                            ctx,
                            question: question,
                            answer: response,
                            launchEmail: widget.reportEmailLauncher,
                          ),
                          icon: const Icon(Icons.flag_outlined),
                          label: const Text('Report this answer'),
                        ),
                      ),
                      // Image
                      if (isImage && imageUrl != null) ...[
                        CalcPhoto(imageUrl: imageUrl, height: 240),
                        const SizedBox(height: 16),
                      ],

                      // Question
                      if (question.isNotEmpty) ...[
                        Text(
                          'Q',
                          style: GoogleFonts.inter(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textTertiary,
                            letterSpacing: 0.8,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          question,
                          style: GoogleFonts.inter(
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                            color: AppColors.textPrimary,
                            height: 1.5,
                          ),
                        ),
                        const SizedBox(height: 20),
                      ],

                      // Response
                      if (response.isNotEmpty) ...[
                        Text(
                          'A',
                          style: GoogleFonts.inter(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textTertiary,
                            letterSpacing: 0.8,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          response,
                          style: GoogleFonts.inter(
                            fontSize: 14,
                            color: AppColors.textSecondary,
                            height: 1.6,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ── Helpers ──────────────────────────────────────────────────────────────

bool _isImageEntry(Map<String, dynamic> e) =>
    (e['type'] ?? '').toString().contains('image');

String _questionOf(Map<String, dynamic> e) {
  // For photos the logged "prompt" is the auto tutor instruction, not the
  // student's own text — don't surface it as their prompt.
  if (_isImageEntry(e)) return '';
  return (e['question'] ?? e['prompt'] ?? '').toString();
}

DateTime? _tsOf(Map<String, dynamic> e) {
  final raw = e['ts'];
  if (raw == null) return null;
  try {
    final ms = raw is int ? raw : int.parse(raw.toString());
    return DateTime.fromMillisecondsSinceEpoch(ms);
  } catch (_) {
    return null;
  }
}

String _timeAgo(Map<String, dynamic> e) {
  final t = _tsOf(e);
  if (t == null) return '';
  final diff = DateTime.now().difference(t);
  if (diff.inMinutes < 1) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 24) return '${diff.inHours}h ago';
  return '${diff.inDays}d ago';
}

// ── History Card ──────────────────────────────────────────────────────────

class _HistoryCard extends StatelessWidget {
  final Map<String, dynamic> entry;
  final VoidCallback onTap;

  const _HistoryCard({required this.entry, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final isImage = _isImageEntry(entry);
    final imageUrl = safeImageUrl(entry['imageUrl']?.toString());
    final question = _questionOf(entry);
    // Logged answers are LaTeX (the calculator renders them as an image).
    // Show a readable version; this is local string work, so it costs the
    // calculator's response path nothing.
    final response = latexToReadable((entry['response'] ?? '').toString());
    final model = (entry['model'] ?? '').toString();

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: GlassCard(
        padding: EdgeInsets.zero,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── Image thumbnail ──────────────────────────
            if (isImage && imageUrl != null)
              CalcPhoto(
                imageUrl: imageUrl,
                height: 180,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(16),
                ),
              ),

            // ── Text content ─────────────────────────────
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Meta row: icon + time + model
                  Row(
                    children: [
                      Icon(
                        isImage
                            ? Icons.camera_alt_rounded
                            : Icons.chat_bubble_outline_rounded,
                        color: isImage
                            ? AppColors.electricBlue
                            : AppColors.textTertiary,
                        size: 13,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        _timeAgo(entry),
                        style: GoogleFonts.inter(
                          fontSize: 11,
                          color: AppColors.textTertiary,
                        ),
                      ),
                      if (model.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.surfaceHighlight,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            model,
                            style: GoogleFonts.inter(
                              fontSize: 10,
                              color: AppColors.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),

                  // The student's prompt, or "Photo" for image entries.
                  if (question.isNotEmpty || isImage) ...[
                    const SizedBox(height: 8),
                    QaLine(
                      letter: 'Q',
                      text: isImage ? 'Photo' : question,
                      maxLines: isImage ? 1 : 2,
                      textStyle: GoogleFonts.inter(
                        fontSize: 14,
                        height: 1.35,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ],

                  // Response preview
                  if (response.isNotEmpty) ...[
                    const SizedBox(height: 7),
                    QaLine(
                      letter: 'A',
                      text: response,
                      textStyle: GoogleFonts.inter(
                        fontSize: 13,
                        color: AppColors.textSecondary,
                        height: 1.45,
                      ),
                      maxLines: isImage ? 2 : 3,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
