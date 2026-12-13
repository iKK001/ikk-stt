// Brand tokens from docs/public/BRAND.md (Ideen Kaffee Korner blue).
import 'package:flutter/material.dart';

const brandBlue = Color(0xFF0099CC);
const primaryBlue = Color(0xFF0086B3);
const buttonInk = Color(0xFF006688);
const iconBackgroundBlue = Color(0xFFD4EDFC);
const appBackground = Color(0xFFF6FAFE);

/// The pink of the app's icon. For the app's name in the Impressum only:
/// the interface itself stays blue.
const iconPink = Color(0xFFEC4899);

ThemeData ikkTheme() {
  final scheme = ColorScheme.fromSeed(seedColor: brandBlue).copyWith(
    primary: primaryBlue,
    primaryContainer: iconBackgroundBlue,
    surface: appBackground,
  );
  return ThemeData(colorScheme: scheme, useMaterial3: true, scaffoldBackgroundColor: appBackground);
}

/// The tick of a chosen chip in a place that is always there, so a chip
/// is as wide chosen as not chosen (use with `showCheckmark: false`).
Widget chipTick(bool chosen) => chosen ? const Icon(Icons.check, size: 18) : const SizedBox(width: 18, height: 18);
