import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:get/get.dart';

import 'api.dart';
import 'panel_controller.dart';
import 'views/login_view.dart';
import 'views/stores_view.dart';

void main() {
  Get.put(PanelController(PanelApi()));
  runApp(const PanelApp());
}

class PanelApp extends StatelessWidget {
  const PanelApp({super.key});

  static ThemeData _theme(Brightness brightness) {
    final colors = ColorScheme.fromSeed(
        seedColor: const Color(0xFF0F6B52), brightness: brightness);
    return ThemeData(
      colorScheme: colors,
      fontFamily: 'Cairo',
      scaffoldBackgroundColor: colors.surfaceContainerLow,
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: colors.surface,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: colors.surface,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: colors.outlineVariant),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => GetMaterialApp(
        title: 'لوحة تحكم المتاجر',
        debugShowCheckedModeBanner: false,
        theme: _theme(Brightness.light),
        darkTheme: _theme(Brightness.dark),
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: GetBuilder<PanelController>(
          builder: (controller) => switch (controller.signedIn) {
            null => const Scaffold(body: Center(child: CircularProgressIndicator())),
            false => const LoginView(),
            true => const StoresView(),
          },
        ),
      );
}
