import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../l10n/l10n.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'browser_store.dart';
import '../plugins/islands/island_platform.dart';
import 'web_file_chooser.dart';
import 'web_view_guard.dart';
import 'web_view_page.dart' show WebKeyboard;

/// A browser in the app: one page per tab, an address bar over it and a tab
/// strip under it.
///
/// 当前浏览器页面的 state，给 loopback HTTP 桥（[BrowserBridge]）用。
/// 浏览器在 shell 里常驻，所以建好之后一直在，直到 App 退出。
BrowserPageState? activeBrowser;

/// The shell keeps this mounted and only hides it ([browserVisibleProvider]),
/// so leaving for the chat keeps every tab's page — scroll position, forms,
/// running scripts — and coming back costs nothing. Back presses reach it
/// through [BrowserPageState.handleBack]. Its WebViews go through
/// [WebViewGuard] like every other one: a crashed renderer closes this
/// browser's pages, not the app.
class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key, this.initialUrl, required this.onLeave});

  /// Opened on this address instead of the start page.
  final String? initialUrl;

  /// Back found nothing left to do here: the host hides the browser and shows
  /// the chat again.
  final VoidCallback onLeave;

  @override
  State<BrowserPage> createState() => BrowserPageState();
}

class BrowserPageState extends State<BrowserPage> {
  final List<_BrowserTab> _tabs = [];
  int _active = 0;

  /// The address bar's own field, reused for every edit. The node is never
  /// disposed from inside its own focus callback (that is what froze the page
  /// when back left the bar).
  final _address = TextEditingController();
  final _addressFocus = FocusNode();
  bool _editing = false;

  /// The app's look, read once per build of the tree rather than in
  /// [initState] where there is no [Theme] yet.
  bool _dark = false;
  int _textZoom = 100;

  /// 键盘滑出时页面不跟着逐帧重排：WebView 的 surface 每重排一次都是整块
  /// 重新布局，逐帧变化就是过渡动画掉帧。见 [WebKeyboard]。
  final _keyboard = WebKeyboard();
  double _keyboardRaw = 0;
  Timer? _keyboardRest;

  /// 收藏与历史：存在 SharedPreferences 里（[BrowserStore]），活过重启。
  List<BrowserBookmark> _bookmarks = const [];
  List<BrowserVisit> _history = const [];

  /// 页面内查找。
  StreamSubscription<IslandPlatformEvent>? _webEvents;

  bool _finding = false;
  final _findController = TextEditingController();
  String _findMessage = '';

  _BrowserTab? get _tab => _active >= 0 && _active < _tabs.length ? _tabs[_active] : null;

  @override
  void initState() {
    super.initState();
    activeBrowser = this;
    unawaited(WebKeyboard.restore());
    unawaited(_loadStored());
    // 原生长按菜单点了「在新标签页打开」：开个新标签去加载。
    _webEvents = IslandPlatform.instance.events.listen((event) {
      if (event is IslandOpenLink && mounted) unawaited(_openInNewTab(event.url));
    });
    _addressFocus.addListener(_onAddressFocus);
    _addTab();
    final start = widget.initialUrl;
    if (start != null && start.trim().isNotEmpty) {
      // After the first frame: a load in initState would setState while the
      // tree is still being built.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final tab = _tabs.firstOrNull;
        if (mounted && tab != null) unawaited(_open(tab, start));
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dark = Theme.of(context).brightness == Brightness.dark;
    _textZoom = MediaQuery.textScalerOf(context).scale(100).round().clamp(50, 300);
    _syncKeyboard();
  }

  /// 每次 viewInsets 变化只决定一次布局高度：打开时直接跳到上次记住的高度，
  /// 关闭时立刻归零，报告停止后再定稿（[WebKeyboard]）。
  void _syncKeyboard() {
    final media = MediaQuery.of(context);
    final raw = media.viewInsets.bottom;
    if (raw == _keyboardRaw) return;
    _keyboardRaw = raw;
    final changed = _keyboard.report(raw, media.size.width);
    _keyboardRest?.cancel();
    _keyboardRest = Timer(WebKeyboard.rest, () {
      if (mounted && _keyboard.settle(_keyboardRaw, MediaQuery.of(context).size.width)) setState(() {});
    });
    if (changed && mounted) setState(() {});
  }

  /// 读取收藏、历史，以及上次开着的标签页。
  Future<void> _loadStored() async {
    final bookmarks = await BrowserStore.bookmarks();
    final history = await BrowserStore.history();
    final tabs = await BrowserStore.tabs();
    if (!mounted) return;
    setState(() {
      _bookmarks = bookmarks;
      _history = history;
    });
    // 上次的标签页恢复成「待打开」：点开才真的加载，不替用户烧流量。
    if (tabs.isEmpty || _tabs.length != 1 || _tabs.first.controller != null || _tabs.first.url != null) return;
    setState(() {
      _tabs.first.url = tabs.first;
      for (final url in tabs.skip(1)) {
        _tabs.add(_BrowserTab(onChanged: () => setState(() {}))..url = url);
      }
      _active = 0;
    });
  }

  void _persistTabs() {
    final urls = <String>[];
    for (final tab in _tabs) {
      final url = tab.url;
      if (url != null && url.isNotEmpty) urls.add(url);
    }
    unawaited(BrowserStore.saveTabs(urls));
  }

  void _recordVisit(_BrowserTab tab, String url) {
    if (url.isEmpty || url.startsWith('about:')) return;
    setState(() {
      _history = BrowserStore.pushVisit(
        _history,
        BrowserVisit(url: url, title: tab.title, at: DateTime.now().millisecondsSinceEpoch),
      );
    });
    unawaited(BrowserStore.saveHistory(_history));
  }

  void _clearHistory() {
    setState(() => _history = const []);
    unawaited(BrowserStore.saveHistory(const []));
  }

  BrowserBookmark? get _bookmarkHere {
    final url = _tab?.url;
    if (url == null || url.isEmpty) return null;
    for (final item in _bookmarks) {
      if (item.url == url) return item;
    }
    return null;
  }

  void _toggleBookmark() {
    final tab = _tab;
    final url = tab?.url;
    if (url == null || url.isEmpty) return;
    final next = _bookmarkHere != null
        ? [for (final item in _bookmarks) if (item.url != url) item]
        : [
            BrowserBookmark(url: url, title: tab?.title ?? '', at: DateTime.now().millisecondsSinceEpoch),
            ..._bookmarks,
          ];
    setState(() => _bookmarks = next);
    unawaited(BrowserStore.saveBookmarks(next));
  }

  Future<void> _openInNewTab(String url) async {
    _addTab();
    final tab = _tab;
    if (tab != null) await _open(tab, url);
  }

  Future<void> _sharePage() async {
    final tab = _tab;
    final url = tab?.url;
    if (url == null || url.isEmpty) return;
    final title = tab?.title ?? '';
    try {
      await SharePlus.instance.share(ShareParams(text: title.isEmpty ? url : '$title\n$url'));
    } catch (_) {}
  }

  Future<void> _openInSystemBrowser() async {
    final url = _tab?.url;
    if (url == null || url.isEmpty) return;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((_) => false);
  }

  void _startFind() {
    setState(() {
      _finding = true;
      _findMessage = '';
    });
  }

  void _closeFind() {
    setState(() {
      _finding = false;
      _findMessage = '';
    });
  }

  Future<void> _runFind(String raw) async {
    final query = raw.trim();
    if (query.isEmpty) {
      if (mounted) setState(() => _findMessage = '');
      return;
    }
    final controller = _tab?.controller;
    if (controller == null) return;
    var found = false;
    try {
      final hit = await controller.runJavaScriptReturningResult(
        'window.find(${jsonEncode(query)}, false, false, true)',
      );
      found = hit == true || hit.toString() == 'true';
    } catch (_) {}
    if (!mounted) return;
    setState(() => _findMessage = found ? '' : context.l10n.browserFindNoMatch);
  }

  Future<void> _showHistory(BuildContext context) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => _HistorySheet(
        history: _history,
        onClear: () {
          _clearHistory();
          Navigator.of(sheet).pop();
        },
      ),
    );
    final tab = _tab;
    if (picked != null && picked.isNotEmpty && tab != null) unawaited(_navigate(tab, picked));
  }

  @override
  void dispose() {
    if (identical(activeBrowser, this)) activeBrowser = null;
    for (final tab in _tabs) {
      tab.guard.dispose();
      unawaited(tab.guard.destroy());
    }
    _keyboardRest?.cancel();
    unawaited(_webEvents?.cancel());
    _address.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  void _addTab() {
    setState(() {
      _tabs.add(_BrowserTab(onChanged: () => setState(() {})));
      _active = _tabs.length - 1;
    });
    _persistTabs();
  }

  void _selectTab(int index) => setState(() => _active = index.clamp(0, _tabs.length - 1));

  void _closeTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs.removeAt(index);
    tab.guard.dispose();
    unawaited(tab.guard.destroy());
    setState(() => _active = _tabs.isEmpty ? 0 : _active.clamp(0, _tabs.length - 1));
    _persistTabs();
  }

  /// A new WebView for [tab], landing on [target].
  Future<void> _open(_BrowserTab tab, String target) async {
    final url = _normalize(target);
    final previous = tab.controller;
    tab
      ..generation += 1
      ..url = url
      ..title = ''
      ..progress = 0
      ..loading = true
      ..error = null
      ..gone = false
      ..canGoBack = false
      ..canGoForward = false;
    if (mounted) setState(() {});
    if (previous != null) unawaited(tab.guard.destroy());
    tab.files.invalidate();

    final controller = WebViewController();
    tab.controller = controller;
    await Future.wait(
      [
        controller.setJavaScriptMode(JavaScriptMode.unrestricted),
        tab.files.attach(controller),
        controller.setNavigationDelegate(
          NavigationDelegate(
            // 微信 / 支付宝 / 淘宝这类页面用自定义 scheme 拉 App：交给系统，
            // WebView 自己加载不了，只会报 ERR_UNKNOWN_URL_SCHEME。
            onNavigationRequest: _onNavigationRequest,
            onPageStarted: (_) {
              if (!mounted || tab.controller != controller) return;
              tab.files.invalidate();
              tab
                ..loading = true
                ..progress = 0
                ..error = null;
              if (mounted) setState(() {});
            },
            onProgress: (progress) {
              if (!mounted || tab.controller != controller) return;
              // 每 1% 重建整个页面会让加载中的滚动很卡；10% 一跳够用了。
              if (progress != 100 && (progress - tab.progress).abs() < 10) return;
              tab.progress = progress;
              if (mounted) setState(() {});
            },
            onUrlChange: (change) {
              if (!mounted || tab.controller != controller) return;
              final url = change.url;
              if (url == null || url.isEmpty) return;
              tab.url = url;
              if (mounted) setState(() {});
            },
            onPageFinished: (url) {
              if (!mounted || tab.controller != controller) return;
              tab
                ..loading = false
                ..progress = 100
                ..url = url;
              _recordVisit(tab, url);
              unawaited(_refreshHistory(tab, controller));
              unawaited(_readTitle(tab, controller));
              if (mounted) setState(() {});
            },
            onWebResourceError: (error) {
              if (!mounted || tab.controller != controller) return;
              if (!(error.isForMainFrame ?? true)) return;
              tab
                ..loading = false
                ..error = error.description;
              if (mounted) setState(() {});
            },
          ),
        ),
      ].map((future) => future.catchError((_) {})),
    );
    if (!mounted || tab.controller != controller) return;
    // After the navigation delegate: the guard wraps the client it set.
    await tab.guard.attach(controller, dark: _dark, textZoom: _textZoom);
    if (!mounted || tab.controller != controller) return;
    await controller.loadRequest(Uri.parse(url)).catchError((_) {});
    _persistTabs();
  }

  /// 在 [tab] 现有的 WebView 里导航。新建 WebView 会丢掉页面自己的状态和还没落盘的
  /// cookie，所以只有没有活 WebView 的标签（新建、渲染器崩溃、加载出错）才走
  /// [_open] 重新造一个。
  Future<void> _navigate(_BrowserTab tab, String target) async {
    final url = _normalize(target);
    final controller = tab.controller;
    if (controller == null || tab.gone) {
      await _open(tab, url);
      return;
    }
    tab
      ..url = url
      ..title = ''
      ..progress = 0
      ..loading = true
      ..error = null;
    if (mounted) setState(() {});
    await controller.loadRequest(Uri.parse(url)).catchError((_) {});
    _persistTabs();
  }

  /// 页面里的链接分两类：网页继续在本 WebView 里打开；其他 scheme（weixin://、
  /// alipays://、tel:、mailto:、intent:// …）交给系统拉起对应 App —— 这些 URL
  /// WebView 自己加载不了，只会报 ERR_UNKNOWN_URL_SCHEME。
  NavigationDecision _onNavigationRequest(NavigationRequest request) {
    final uri = Uri.tryParse(request.url);
    final scheme = uri?.scheme.toLowerCase() ?? '';
    if (scheme.isEmpty ||
        scheme == 'http' ||
        scheme == 'https' ||
        scheme == 'about' ||
        scheme == 'data' ||
        scheme == 'blob' ||
        scheme == 'file') {
      return NavigationDecision.navigate;
    }
    if (uri != null) {
      unawaited(launchUrl(uri, mode: LaunchMode.externalApplication).catchError((_) => false));
    }
    return NavigationDecision.prevent;
  }

  Future<void> _refreshHistory(_BrowserTab tab, WebViewController controller) async {
    try {
      final back = await controller.canGoBack();
      final forward = await controller.canGoForward();
      if (!mounted || tab.controller != controller) return;
      tab
        ..canGoBack = back
        ..canGoForward = forward;
      if (mounted) setState(() {});
    } catch (_) {}
  }

  Future<void> _readTitle(_BrowserTab tab, WebViewController controller) async {
    String? title;
    try {
      title = await controller.getTitle();
    } catch (_) {
      return;
    }
    if (!mounted || tab.controller != controller) return;
    tab.title = title?.trim() ?? '';
    if (tab.title.isNotEmpty && _history.isNotEmpty && _history.first.url == tab.url) {
      final updated = [
        BrowserVisit(url: _history.first.url, title: tab.title, at: _history.first.at),
        ..._history.skip(1),
      ];
      _history = updated;
      unawaited(BrowserStore.saveHistory(updated));
    }
    if (mounted) setState(() {});
  }

  void _editAddress() {
    final text = _tab?.url ?? '';
    _address
      ..text = text
      ..selection = TextSelection(baseOffset: 0, extentOffset: text.length);
    setState(() => _editing = true);
    _addressFocus.requestFocus();
  }

  /// The field lost focus (a tap on the page, or back leaving the bar): show
  /// the address again. The node stays alive — disposing it here would run
  /// inside its own listener.
  void _onAddressFocus() {
    if (_addressFocus.hasFocus || !mounted || !_editing) return;
    setState(() => _editing = false);
  }

  void _leaveAddress() {
    if (!_editing) return;
    _addressFocus.unfocus();
    if (mounted) setState(() => _editing = false);
  }

  void _submitAddress(String value) {
    final tab = _tab;
    _leaveAddress();
    if (tab == null || value.trim().isEmpty) return;
    unawaited(_navigate(tab, value));
  }

  /// 在当前标签打开 [url]。给 agent 的浏览器工具用（见 BrowserBridge）。
  Future<void> openUrl(String url) async {
    final tab = _tab;
    if (tab == null) return;
    await _navigate(tab, url);
  }

  /// 当前标签的地址、标题与标签数。
  Map<String, Object?> current() {
    final tab = _tab;
    return <String, Object?>{
      'url': tab?.url,
      'title': tab?.title ?? '',
      'tabs': _tabs.length,
      'loading': tab?.loading ?? false,
    };
  }

  /// 当前页面能看到的正文（截断），读不到就是空串。
  Future<String> readText() async {
    final controller = _tab?.controller;
    if (controller == null) return '';
    Object? raw;
    try {
      raw = await controller.runJavaScriptReturningResult(
        'document.body ? document.body.innerText.slice(0, 20000) : ""',
      );
    } catch (_) {
      return '';
    }
    final text = raw.toString();
    if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
      try {
        return jsonDecode(text) as String;
      } on FormatException {
        return text.substring(1, text.length - 1);
      }
    }
    return text;
  }

  /// One press of back, in this order: leave the address bar, go back in the
  /// page, close a tab, and finally [BrowserPage.onLeave] — the chat again.
  ///
  /// The page is asked live rather than from the cached flag: a site that
  /// navigates with pushState never "finishes loading", so a cached
  /// `canGoBack` stays true and every press would re-run the same no-op.
  Future<void> handleBack() async {
    if (_editing) {
      _leaveAddress();
      return;
    }
    final current = _tab;
    final controller = current?.controller;
    if (current != null && controller != null && !current.gone) {
      var canGoBack = false;
      try {
        canGoBack = await controller.canGoBack();
      } catch (_) {}
      if (!mounted) return;
      if (canGoBack) {
        await controller.goBack().catchError((_) {});
        return;
      }
    }
    if (_tabs.length > 1) {
      _closeTab(_active);
      return;
    }
    if (mounted) widget.onLeave();
  }

  @override
  Widget build(BuildContext context) {
    final tab = _tab;
    final colors = Theme.of(context).colorScheme;
    final loading = tab?.loading ?? false;
    return Scaffold(
        backgroundColor: colors.surface,
        // 键盘滑出时整页不跟着逐帧变高变矮（[WebKeyboard]），只按它记住的
        // 最终高度让出一次位置：WebView 的 surface 每重排一次都要整块重画。
        resizeToAvoidBottomInset: false,
        body: Padding(
          padding: EdgeInsets.only(bottom: _keyboard.height),
          child: Column(
          children: [
            SafeArea(
              bottom: false,
              child: _AddressBar(
                url: tab?.url,
                loading: loading,
                editing: _editing ? _addressFocus : null,
                address: _address,
                onEdit: _editAddress,
                onSubmit: _submitAddress,
                onCancel: _leaveAddress,
                onBack: tab != null && tab.canGoBack ? () => unawaited(tab.controller?.goBack()) : null,
                onForward: tab != null && tab.canGoForward ? () => unawaited(tab.controller?.goForward()) : null,
                bookmarked: _bookmarkHere != null,
                onBookmark: (tab?.url ?? '').isEmpty ? null : _toggleBookmark,
                onHistory: () => unawaited(_showHistory(context)),
                onShare: (tab?.url ?? '').isEmpty ? null : () => unawaited(_sharePage()),
                onExternal: (tab?.url ?? '').isEmpty ? null : () => unawaited(_openInSystemBrowser()),
                onFind: tab?.controller == null ? null : _startFind,
                onReload: tab == null || tab.gone
                    ? null
                    // 停止 is the page's own window.stop(): the controller has
                    // no stop of its own.
                    : () => unawaited(
                        loading ? tab.controller?.runJavaScript('window.stop()') : tab.controller?.reload(),
                      ),
                onNewTab: _addTab,
              ),
            ),
            if (_finding)
              _FindBar(
                controller: _findController,
                message: _findMessage,
                onSubmit: (value) => unawaited(_runFind(value)),
                onClose: _closeFind,
              ),
            if (loading)
              LinearProgressIndicator(
                value: (tab?.progress ?? 0) <= 0 || (tab?.progress ?? 0) >= 100 ? null : (tab!.progress / 100),
                minHeight: 2,
                backgroundColor: Colors.transparent,
              ),
            Expanded(child: _pages()),
            _TabStrip(
              tabs: _tabs,
              active: _active,
              onSelect: _selectTab,
              onClose: _closeTab,
              onNew: _addTab,
            ),
          ],
        ),
        ),
    );
  }

  Widget _pages() {
    if (_tabs.isEmpty) return const SizedBox.shrink();
    return IndexedStack(
      index: _active.clamp(0, _tabs.length - 1),
      children: [for (final tab in _tabs) KeyedSubtree(key: ValueKey(tab.id), child: _page(tab))],
    );
  }

  Widget _page(_BrowserTab tab) {
    final controller = tab.controller;
    if (controller == null) {
      final pending = tab.url;
      if (pending != null && pending.isNotEmpty) {
        return _RestoredTab(url: pending, onOpen: () => unawaited(_open(tab, pending)));
      }
      return _StartPage(
        onOpen: (url) => unawaited(_open(tab, url)),
        bookmarks: _bookmarks,
        history: _history,
        onClearHistory: _clearHistory,
      );
    }
    if (tab.gone) return _Gone(onReopen: () => unawaited(_open(tab, tab.url ?? '')));
    if (tab.error case final error?) return _LoadError(detail: error, onRetry: () => unawaited(_open(tab, tab.url ?? '')));
    // 单独一层：页面滚动时不必跟着地址栏和标签条一起重绘。
    return RepaintBoundary(
      child: WebViewWidget(key: ValueKey('${tab.id}-${tab.generation}'), controller: controller),
    );
  }
}

/// One tab: its WebView and what the bar over it shows.
class _BrowserTab {
  _BrowserTab({required this.onChanged}) {
    guard = WebViewGuard(onGone: _onGone);
  }

  final VoidCallback onChanged;
  final int id = _nextId++;

  /// Made in the constructor body: its callback is this tab's own method.
  late final WebViewGuard guard;
  final WebFileChooser files = WebFileChooser();

  static int _nextId = 0;

  WebViewController? controller;
  String? url;
  String title = '';
  int progress = 0;
  int generation = 0;
  bool loading = false;
  bool canGoBack = false;
  bool canGoForward = false;
  bool gone = false;
  String? error;

  /// The renderer is gone: this page says so until it is reopened.
  void _onGone(bool crashed) {
    gone = true;
    loading = false;
    onChanged();
  }
}

/// The bar over the page: back · forward · the address · reload · new tab.
class _AddressBar extends StatelessWidget {
  const _AddressBar({
    required this.url,
    required this.loading,
    required this.editing,
    required this.address,
    required this.onEdit,
    required this.onSubmit,
    required this.onCancel,
    required this.onBack,
    required this.onForward,
    required this.onReload,
    required this.onNewTab,
    required this.bookmarked,
    required this.onBookmark,
    required this.onHistory,
    required this.onShare,
    required this.onExternal,
    required this.onFind,
  });

  final String? url;
  final bool loading;
  final FocusNode? editing;
  final TextEditingController? address;
  final VoidCallback onEdit;
  final ValueChanged<String> onSubmit;
  final VoidCallback onCancel;
  final VoidCallback? onBack;
  final VoidCallback? onForward;
  final VoidCallback? onReload;
  final VoidCallback onNewTab;
  final bool bookmarked;
  final VoidCallback? onBookmark;
  final VoidCallback onHistory;
  final VoidCallback? onShare;
  final VoidCallback? onExternal;
  final VoidCallback? onFind;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = Theme.of(context).colorScheme;
    final focus = editing;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      child: Row(
        children: [
          GlassIconButton(
            icon: AppIcons.back,
            tooltip: l10n.browserBack,
            size: 36,
            iconSize: 18,
            onPressed: onBack,
          ),
          const SizedBox(width: 4),
          GlassIconButton(
            icon: AppIcons.forward,
            tooltip: l10n.browserForward,
            size: 36,
            iconSize: 18,
            onPressed: onForward,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: focus == null
                ? _AddressLabel(url: url, onTap: onEdit)
                : TextField(
                    controller: address,
                    focusNode: focus,
                    autofocus: true,
                    textInputAction: TextInputAction.go,
                    // 最普通的文本输入：`url` 键盘 + 关联想 + 关纠错会被 MIUI
                    // 判成敏感输入框，弹出不让打字的安全键盘。
                    keyboardType: TextInputType.text,
                    autocorrect: true,
                    enableSuggestions: true,
                    enableIMEPersonalizedLearning: true,
                    style: Theme.of(context).textTheme.bodyMedium,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: l10n.browserAddressHint,
                      filled: true,
                      fillColor: colors.surfaceContainerHighest,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(18),
                        borderSide: BorderSide.none,
                      ),
                    ),
                    onSubmitted: onSubmit,
                    onTapOutside: (_) => onCancel(),
                  ),
          ),
          const SizedBox(width: 4),
          GlassIconButton(
            icon: loading ? AppIcons.close : AppIcons.refresh,
            tooltip: loading ? l10n.browserStop : l10n.webRefresh,
            size: 36,
            iconSize: 18,
            onPressed: onReload,
          ),
          const SizedBox(width: 4),
          PopupMenuButton<String>(
            tooltip: l10n.browserMore,
            onSelected: (value) {
              switch (value) {
                case 'bookmark':
                  onBookmark?.call();
                case 'history':
                  onHistory();
                case 'share':
                  onShare?.call();
                case 'external':
                  onExternal?.call();
                case 'find':
                  onFind?.call();
                default:
                  onNewTab();
              }
            },
            itemBuilder: (context) => [
              if (onBookmark != null)
                PopupMenuItem(
                  value: 'bookmark',
                  child: Row(
                    children: [
                      Icon(bookmarked ? AppIcons.bookmarkActive : AppIcons.bookmark, size: 18),
                      const SizedBox(width: 12),
                      Text(bookmarked ? l10n.browserBookmarkRemove : l10n.browserBookmark),
                    ],
                  ),
                ),
              PopupMenuItem(
                value: 'history',
                child: Row(
                  children: [
                    const Icon(AppIcons.history, size: 18),
                    const SizedBox(width: 12),
                    Text(l10n.browserHistory),
                  ],
                ),
              ),
              if (onShare != null)
                PopupMenuItem(
                  value: 'share',
                  child: Row(
                    children: [
                      const Icon(AppIcons.share, size: 18),
                      const SizedBox(width: 12),
                      Text(l10n.browserShare),
                    ],
                  ),
                ),
              if (onExternal != null)
                PopupMenuItem(
                  value: 'external',
                  child: Row(
                    children: [
                      const Icon(AppIcons.openExternal, size: 18),
                      const SizedBox(width: 12),
                      Text(l10n.browserOpenExternal),
                    ],
                  ),
                ),
              if (onFind != null)
                PopupMenuItem(
                  value: 'find',
                  child: Row(
                    children: [
                      const Icon(AppIcons.search, size: 18),
                      const SizedBox(width: 12),
                      Text(l10n.browserFind),
                    ],
                  ),
                ),
              PopupMenuItem(
                value: 'newtab',
                child: Row(
                  children: [
                    const Icon(AppIcons.add, size: 18),
                    const SizedBox(width: 12),
                    Text(l10n.browserNewTab),
                  ],
                ),
              ),
            ],
            child: const Padding(
              padding: EdgeInsets.all(8),
              child: Icon(AppIcons.moreVertical, size: 20),
            ),
          ),
        ],
      ),
    );
  }
}

class _AddressLabel extends StatelessWidget {
  const _AddressLabel({required this.url, required this.onTap});

  final String? url;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final empty = url == null || url!.isEmpty;
    final secure = url != null && url!.startsWith('https://');
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        height: 38,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(color: colors.surfaceContainerHighest, borderRadius: BorderRadius.circular(18)),
        child: Row(
          children: [
            Icon(secure ? AppIcons.lock : AppIcons.web, size: 14, color: colors.onSurfaceVariant),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                empty ? context.l10n.browserAddressHint : url!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The tabs, under the page. One tab needs no strip: the bar's 新建 covers it.
class _TabStrip extends StatelessWidget {
  const _TabStrip({
    required this.tabs,
    required this.active,
    required this.onSelect,
    required this.onClose,
    required this.onNew,
  });

  final List<_BrowserTab> tabs;
  final int active;
  final ValueChanged<int> onSelect;
  final ValueChanged<int> onClose;
  final VoidCallback onNew;

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context).bottom;
    final colors = Theme.of(context).colorScheme;
    if (tabs.length <= 1) return SizedBox(height: padding);
    return Container(
      height: 44 + padding,
      padding: EdgeInsets.only(bottom: padding),
      decoration: BoxDecoration(
        color: colors.surfaceContainer,
        border: Border(top: BorderSide(color: colors.outlineVariant, width: 0.5)),
      ),
      child: Row(
        children: [
          Expanded(
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
              itemCount: tabs.length,
              itemBuilder: (context, index) {
                final tab = tabs[index];
                final selected = index == active;
                final label = tab.title.isNotEmpty ? tab.title : (tab.url ?? context.l10n.browserUntitled);
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: InkWell(
                    onTap: () => onSelect(index),
                    borderRadius: BorderRadius.circular(14),
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 160),
                      padding: const EdgeInsets.only(left: 10),
                      decoration: BoxDecoration(
                        color: selected ? colors.surfaceContainerHighest : Colors.transparent,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: selected ? colors.onSurface : colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                          InkWell(
                            onTap: () => onClose(index),
                            child: Padding(
                              padding: const EdgeInsets.all(6),
                              child: Icon(AppIcons.close, size: 13, color: colors.onSurfaceVariant),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          IconButton(
            onPressed: onNew,
            tooltip: context.l10n.browserNewTab,
            icon: const Icon(AppIcons.add, size: 18),
          ),
        ],
      ),
    );
  }
}

/// A tab that has not been anywhere yet.
class _StartPage extends StatelessWidget {
  const _StartPage({
    required this.onOpen,
    required this.bookmarks,
    required this.history,
    required this.onClearHistory,
  });

  final ValueChanged<String> onOpen;
  final List<BrowserBookmark> bookmarks;
  final List<BrowserVisit> history;
  final VoidCallback onClearHistory;

  static const _shortcuts = <(String, String)>[
    ('DeepSeek', 'https://chat.deepseek.com'),
    ('GitHub', 'https://github.com'),
    ('Bing', 'https://www.bing.com'),
    ('Wikipedia', 'https://www.wikipedia.org'),
  ];

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = Theme.of(context).colorScheme;
    final recent = history.take(12).toList();
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
      children: [
        Icon(AppIcons.web, size: 44, color: colors.onSurfaceVariant),
        const SizedBox(height: 14),
        Text(
          l10n.browserEmpty,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
        ),
        const SizedBox(height: 18),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          alignment: WrapAlignment.center,
          children: [
            for (final (name, url) in _shortcuts) ActionChip(label: Text(name), onPressed: () => onOpen(url)),
          ],
        ),
        if (bookmarks.isNotEmpty) ...[
          const SizedBox(height: 26),
          _SectionLabel(text: l10n.browserBookmarks),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final item in bookmarks)
                ActionChip(
                  avatar: const Icon(AppIcons.bookmark, size: 16),
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 200),
                    child: Text(
                      item.title.isNotEmpty ? item.title : item.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  onPressed: () => onOpen(item.url),
                ),
            ],
          ),
        ],
        if (recent.isNotEmpty) ...[
          const SizedBox(height: 26),
          Row(
            children: [
              Expanded(child: _SectionLabel(text: l10n.browserHistory)),
              TextButton(onPressed: onClearHistory, child: Text(l10n.browserHistoryClear)),
            ],
          ),
          const SizedBox(height: 4),
          for (final visit in recent)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(AppIcons.history, size: 18),
              title: Text(
                visit.title.isNotEmpty ? visit.title : visit.url,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(visit.url, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => onOpen(visit.url),
            ),
        ],
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: Theme.of(context).textTheme.labelLarge?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );
}

/// 上次开着的标签页：先占位，点开才真的加载。
class _RestoredTab extends StatelessWidget {
  const _RestoredTab({required this.url, required this.onOpen});

  final String url;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.history, size: 40, color: colors.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(url, maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(onPressed: onOpen, child: Text(context.l10n.webRefresh)),
          ],
        ),
      ),
    );
  }
}

/// 页面内查找条。
class _FindBar extends StatelessWidget {
  const _FindBar({
    required this.controller,
    required this.message,
    required this.onSubmit,
    required this.onClose,
  });

  final TextEditingController controller;
  final String message;
  final ValueChanged<String> onSubmit;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: controller,
              autofocus: true,
              textInputAction: TextInputAction.search,
              style: Theme.of(context).textTheme.bodyMedium,
              decoration: InputDecoration(
                isDense: true,
                hintText: l10n.browserFindHint,
                helperText: message.isEmpty ? null : message,
                filled: true,
                fillColor: colors.surfaceContainerHighest,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide.none,
                ),
              ),
              onSubmitted: onSubmit,
            ),
          ),
          const SizedBox(width: 4),
          GlassIconButton(icon: AppIcons.close, tooltip: l10n.browserStop, size: 36, iconSize: 18, onPressed: onClose),
        ],
      ),
    );
  }
}

/// 历史记录面板：带本地过滤。
class _HistorySheet extends StatefulWidget {
  const _HistorySheet({required this.history, required this.onClear});

  final List<BrowserVisit> history;
  final VoidCallback onClear;

  @override
  State<_HistorySheet> createState() => _HistorySheetState();
}

class _HistorySheetState extends State<_HistorySheet> {
  final _query = TextEditingController();

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final needle = _query.text.trim().toLowerCase();
    final items = [
      for (final visit in widget.history)
        if (needle.isEmpty || visit.url.toLowerCase().contains(needle) || visit.title.toLowerCase().contains(needle))
          visit,
    ];
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.7,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
              child: Row(
                children: [
                  Expanded(child: Text(l10n.browserHistory, style: Theme.of(context).textTheme.titleMedium)),
                  if (widget.history.isNotEmpty)
                    TextButton(onPressed: widget.onClear, child: Text(l10n.browserHistoryClear)),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                controller: _query,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: l10n.browserFindHint,
                  prefixIcon: const Icon(AppIcons.search, size: 18),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide.none),
                  filled: true,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: items.isEmpty
                  ? Center(child: Text(l10n.browserHistoryEmpty))
                  : ListView.builder(
                      itemCount: items.length,
                      itemBuilder: (context, index) {
                        final visit = items[index];
                        return ListTile(
                          dense: true,
                          title: Text(
                            visit.title.isNotEmpty ? visit.title : visit.url,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(visit.url, maxLines: 1, overflow: TextOverflow.ellipsis),
                          onTap: () => Navigator.of(context).pop(visit.url),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Gone extends StatelessWidget {
  const _Gone({required this.onReopen});

  final VoidCallback onReopen;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(context.l10n.webPageClosed),
          const SizedBox(height: 12),
          FilledButton(onPressed: onReopen, child: Text(context.l10n.webRefresh)),
        ],
      ),
    );
  }
}

class _LoadError extends StatelessWidget {
  const _LoadError({required this.detail, required this.onRetry});

  final String detail;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(context.l10n.browserLoadFailed),
            const SizedBox(height: 8),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: onRetry, child: Text(context.l10n.webRefresh)),
          ],
        ),
      ),
    );
  }
}

/// What a typed address means: a URL, or a search.
///
/// A bare word goes to the search engine; anything with a scheme of its own
/// (or with a dot in its first segment) is a host and gets `https://` when it
/// has none.
String _normalize(String input) {
  final text = input.trim();
  if (text.isEmpty) return 'about:blank';
  final parsed = Uri.tryParse(text);
  final scheme = parsed?.scheme.toLowerCase() ?? '';
  if (scheme == 'http' || scheme == 'https' || scheme == 'file' || scheme == 'about' || scheme == 'data') {
    return text;
  }
  if (_looksLikeHost(text)) return 'https://$text';
  return 'https://www.bing.com/search?q=${Uri.encodeQueryComponent(text)}';
}

bool _looksLikeHost(String text) {
  if (text.isEmpty || text.contains(' ')) return false;
  final host = text.split('/').first.split(':').first;
  if (host.isEmpty) return false;
  if (host == 'localhost') return true;
  if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host)) return true;
  return host.contains('.');
}
