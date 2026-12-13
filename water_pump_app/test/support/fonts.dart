import 'dart:io';

import 'package:flutter/services.dart';

/// The fonts Flutter ships for Material apps. The test font's glyphs are
/// all squares, far wider than real letters, so with it every sentence
/// wraps onto more lines than it does in the app. Roboto is about as wide
/// as the system font the app uses on the Mac.
final _fonts = Directory(
  '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts',
);

/// Whether those fonts are there to be loaded.
final haveFonts = File('${_fonts.path}/Roboto-Regular.ttf').existsSync();

/// Stands Roboto in for the Mac's system font, which tests cannot load.
Future<void> loadFonts() async {
  final loader = FontLoader('.AppleSystemUIFont');
  for (final weight in const ['Light', 'Regular', 'Medium', 'Bold']) {
    loader.addFont(
      File('${_fonts.path}/Roboto-$weight.ttf')
          .readAsBytes()
          .then(ByteData.sublistView),
    );
  }
  await loader.load();
}
