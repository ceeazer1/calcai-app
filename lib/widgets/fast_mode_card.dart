import 'package:flutter/material.dart';
import '../theme/app_colors.dart';

String? fastModeProvider(String model) => switch (model) {
  'gpt-6-astra' ||
  'gpt-6.1-sol' ||
  'gpt-6-luna' ||
  'gpt-5.6-sol' ||
  'gpt-5.6-terra' ||
  'gpt-5.6-luna' => 'openai',
  'claude-opus-5-5' || 'claude-opus-5' || 'claude-opus-4-8' => 'anthropic',
  _ => null,
};

class FastModeButton extends StatelessWidget {
  const FastModeButton({
    super.key,
    required this.enabled,
    required this.available,
    required this.costLabel,
    required this.onChanged,
    this.onRetry,
    this.saving = false,
  });

  final bool enabled, available, saving;
  final String costLabel;
  final ValueChanged<bool>? onChanged;
  final VoidCallback? onRetry;

  Future<void> _onPressed(BuildContext context) async {
    final update = onChanged;
    if (enabled) {
      update?.call(false);
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Fast mode'),
        content: Text(costLabel),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(available ? 'Cancel' : 'Close'),
          ),
          if (available)
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Turn on'),
            )
          else if (onRetry != null)
            TextButton(
              onPressed: () {
                Navigator.pop(context, false);
                onRetry?.call();
              },
              child: const Text('Retry'),
            ),
        ],
      ),
    );
    if (context.mounted && confirm == true) update?.call(true);
  }

  @override
  Widget build(BuildContext context) {
    return IconButton.filledTonal(
      tooltip: enabled ? 'Fast mode on' : 'Fast mode',
      isSelected: enabled,
      style: IconButton.styleFrom(
        foregroundColor: enabled
            ? AppColors.electricBlue
            : AppColors.textPrimary,
        backgroundColor: enabled
            ? AppColors.electricBlue.withValues(alpha: 0.18)
            : AppColors.surfaceHighlight,
        minimumSize: const Size.square(44),
      ),
      onPressed: saving || onChanged == null ? null : () => _onPressed(context),
      icon: saving
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.bolt_rounded, size: 22),
    );
  }
}
