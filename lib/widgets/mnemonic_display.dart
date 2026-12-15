// Widget for displaying mnemonic seed phrase
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../utils/app_snackbar.dart';
import '../utils/theme.dart';

class MnemonicDisplay extends StatelessWidget {
  final String mnemonic;
  final bool showCopyButton;
  final VoidCallback? onCopied;

  const MnemonicDisplay({
    Key? key,
    required this.mnemonic,
    this.showCopyButton = true,
    this.onCopied,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final words = mnemonic.split(' ');

    return Container(
      decoration: BoxDecoration(
        color: AppTheme.backgroundColor.withOpacity(0.5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: AppTheme.primaryColor.withOpacity(0.3),
          width: 1,
        ),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Seed Phrase',
                style: Theme.of(context).textTheme.titleMedium!.copyWith(fontWeight: FontWeight.w600, color: AppTheme.textPrimary),
              ),
              if (showCopyButton)
                IconButton(
                  icon: const Icon(Icons.copy, size: 20),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: mnemonic));
                    AppSnackBar.show(
                      context,
                      'Seed phrase copied to clipboard',
                      duration: const Duration(seconds: 2),
                    );
                    onCopied?.call();
                  },
                  color: AppTheme.primaryColor,
                  tooltip: 'Copy to clipboard',
                ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: List.generate(words.length, (index) {
              return Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: AppTheme.primaryColor.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: AppTheme.primaryColor.withOpacity(0.3),
                    width: 1,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '${index + 1}.',
                      style: Theme.of(context).textTheme.labelSmall!.copyWith(color: AppTheme.textSecondary, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      words[index],
                      style: Theme.of(context).textTheme.labelSmall!.copyWith(color: AppTheme.textPrimary, fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              );
            }),
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.orange.withOpacity(0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.orange.withOpacity(0.3)),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.warning_amber_rounded,
                  size: 16,
                  color: Colors.orange,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Never share your seed phrase. Anyone with access to it can steal your funds.',
                    style: Theme.of(context).textTheme.labelSmall!.copyWith(color: AppTheme.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
