import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../performance/refresh_rate.dart';

/// Whether the built-in browser is showing over the chat.
///
/// The browser is not a pushed route: it stays mounted in the shell's Stack and
/// this only hides it, so leaving for the chat keeps every tab's page — its
/// scroll position, forms and running scripts — and coming back costs nothing.
class BrowserVisibleController extends Notifier<bool> {
  @override
  bool build() => false;

  /// 浏览器可见时把窗口按在最高刷新率：WebView 的滚动不经过 Flutter 手势，
  /// auto 的「有帧才投票」可能跟不上，页面就被系统降回 60 Hz。
  void show() {
    if (state) return;
    RefreshRateService.instance.pin();
    state = true;
  }

  void hide() {
    if (!state) return;
    RefreshRateService.instance.unpin();
    state = false;
  }
}

final browserVisibleProvider = NotifierProvider<BrowserVisibleController, bool>(BrowserVisibleController.new);
