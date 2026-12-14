import 'package:flutter/material.dart';

const kAccent = Color(0xFF0A84FF);
const kGroupedBackground = Color(0xFFF2F2F7);
const kCardBackground = Colors.white;

ThemeData buildAppTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: kAccent,
    brightness: Brightness.light,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: kGroupedBackground,
    appBarTheme: const AppBarTheme(
      backgroundColor: kGroupedBackground,
      surfaceTintColor: Colors.transparent,
      centerTitle: true,
      elevation: 0,
    ),
    cardTheme: const CardThemeData(
      color: kCardBackground,
      elevation: 0,
      margin: EdgeInsets.zero,
    ),
    dividerTheme: const DividerThemeData(space: 1, thickness: 0.5),
    listTileTheme: const ListTileThemeData(
      tileColor: kCardBackground,
      minVerticalPadding: 10,
    ),
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(),
      isDense: true,
    ),
  );
}

ThemeData buildDarkAppTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: kAccent,
    brightness: Brightness.dark,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    appBarTheme: const AppBarTheme(
      surfaceTintColor: Colors.transparent,
      centerTitle: true,
      elevation: 0,
    ),
    cardTheme: const CardThemeData(
      elevation: 0,
      margin: EdgeInsets.zero,
    ),
    dividerTheme: const DividerThemeData(space: 1, thickness: 0.5),
  );
}
