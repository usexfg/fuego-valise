import 'package:flutter/material.dart';

import 'theme.dart';

class AppSnackBar {
  const AppSnackBar._();

  static void show(
    BuildContext context,
    String message, {
    Color? color,
    Duration? duration,
  }) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: color,
        duration: duration ?? const Duration(milliseconds: 4000),
      ),
    );
  }

  static void success(BuildContext context, String message) =>
      show(context, message, color: AppTheme.successColor);

  static void error(BuildContext context, String message) =>
      show(context, message, color: AppTheme.errorColor);
}
