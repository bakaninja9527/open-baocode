/// Locale used when recording the bundled, offline welcome example.
abstract final class Story {
  static String locale = 'en';
  static bool get zh => locale == 'zh';
  static String t(String en, String zh) => Story.zh ? zh : en;
}
