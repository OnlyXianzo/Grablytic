import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';

extension GrablyticTextStyles on TextTheme {
  TextStyle get pageHeading => headlineMedium!.copyWith(
    fontWeight: FontWeight.w700,
    height: 1.25,
    letterSpacing: -0.6,
  );
  TextStyle get brandTitle => pageHeading.copyWith(fontSize: 21);
  TextStyle get sectionHeading => titleMedium!.copyWith(
    fontSize: 18,
    fontWeight: FontWeight.w600,
    height: 1.3,
  );
  TextStyle get componentTitle => titleSmall!.copyWith(
    fontSize: 15,
    fontWeight: FontWeight.w600,
    height: 1.4,
  );
  TextStyle get contentBody => bodyMedium!.copyWith(fontSize: 15);
  TextStyle get supporting => bodySmall!.copyWith(height: 1.4);
  TextStyle get metadata => labelMedium!.copyWith(fontWeight: FontWeight.w400);

  TextStyle get mono => const TextStyle(
    fontFamily: 'JetBrainsMonoNL',
    fontSize: 12,
    fontWeight: FontWeight.w400,
    height: 1.4,
    letterSpacing: 0,
    fontFeatures: [FontFeature.tabularFigures()],
  );
}
