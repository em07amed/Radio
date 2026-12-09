import 'package:home_widget/home_widget.dart';

import '../main.dart';
import 'diag_log.dart';

/// Pushes "now playing" to the home-screen widget whenever it changes.
/// home_widget is a plugin, so this also works when the app was started
/// in the background (by the widget or Android Auto) with no screen open.
class WidgetSync {
  static const _provider = 'com.ezzat.radio_app.RadioWidgetProvider';
  static String _lastKey = '';

  static void start() {
    audioHandler.playbackState.listen((_) => _push());
    audioHandler.mediaItem.listen((_) => _push());
    _push();
  }

  static Future<void> _push() async {
    final s = audioHandler.current ?? favoritesService.lastStationOrNull();
    final st = audioHandler.playbackState.value;
    final title = s?.name ?? 'راديو';
    final f = s?.frequency;
    final sub = s == null
        ? 'دوس ▶ للتشغيل'
        : f != null
            ? 'FM ${f.toStringAsFixed(1)}'
            : 'WEB';
    final playing = st.playing;
    final key = '$title|$sub|$playing';
    if (key == _lastKey) return;
    _lastKey = key;
    try {
      await HomeWidget.saveWidgetData<String>('title', title);
      await HomeWidget.saveWidgetData<String>('subtitle', sub);
      await HomeWidget.saveWidgetData<bool>('playing', playing);
      await HomeWidget.updateWidget(qualifiedAndroidName: _provider);
    } catch (e) {
      DiagLog.add('widget update failed: $e');
    }
  }
}
