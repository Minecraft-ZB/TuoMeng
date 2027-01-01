import 'package:flutter/material.dart';
import 'dream_ui.dart';

/// Shared by the app and offline visual regression scenes.
ThemeData dreamTheme(){
    final scheme =
        ColorScheme.fromSeed(
          brightness: Brightness.dark,
          seedColor: dreamMint,
        ).copyWith(
          surface: nightPanel,
          primary: dreamMint,
          onPrimary: const Color(0xff0a2b2e),
          secondary: dreamLilac,
          onSurface: moonlight,
          onSurfaceVariant: starlight,
          surfaceContainerLowest: railBase,
          surfaceContainerLow: channelBase,
          surfaceContainer: conversationBase,
          surfaceContainerHigh: raisedSurface,
          surfaceContainerHighest: workspaceLine,
          surfaceTint: Colors.transparent,
          outlineVariant: nightLine,
          error: dreamCoral,
        );
    OutlineInputBorder outline(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: color, width: width),
        );


return ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: scheme,
        fontFamilyFallback: dreamFonts,
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            textStyle: const TextStyle(fontFamily:dreamActionFont,fontFamilyFallback: dreamFonts, fontSize: 14, fontWeight: FontWeight.w600),
            minimumSize: const Size(64,40),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            foregroundColor: moonlight,
            textStyle: const TextStyle(fontFamily:dreamActionFont,fontFamilyFallback: dreamFonts, fontSize: 14, fontWeight: FontWeight.w600),
            minimumSize: const Size(72,44),
            side: const BorderSide(color: Color(0xff525564)),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
        ),
        scrollbarTheme: const ScrollbarThemeData(
          radius: Radius.circular(6), thickness: WidgetStatePropertyAll(6),
          thumbColor: WidgetStatePropertyAll(Color(0x706c7080)),
        ),
        popupMenuTheme: const PopupMenuThemeData(
          color: raisedSurface, surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(10))),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: nightBase,
          scrolledUnderElevation: 0,
          centerTitle: false,
        ),
        dividerColor: nightLine,
        splashFactory: InkSparkle.splashFactory,
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            minimumSize: const Size(72, 44),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            textStyle: const TextStyle(
              fontFamily:dreamActionFont,
              fontFamilyFallback: dreamFonts,
              fontSize: 14,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: nightPanel,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
            side: const BorderSide(color: nightLine),
          ),
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: raisedSurface,
          contentTextStyle: const TextStyle(color: moonlight, fontSize: 14),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        scaffoldBackgroundColor: nightBase,
        cardTheme: CardThemeData(
          color: nightPanel,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: railBase,
          contentPadding: const EdgeInsets.symmetric(
            vertical: 17,
            horizontal: 16,
          ),
          border: outline(nightLine),
          enabledBorder: outline(workspaceLine),
          focusedBorder: outline(dreamMint, 1.5),
          errorBorder: outline(dreamCoral),
        ),
      );
}
