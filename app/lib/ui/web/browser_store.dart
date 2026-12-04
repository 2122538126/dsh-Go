import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 浏览器收藏夹里的一条。
class BrowserBookmark {
  const BrowserBookmark({required this.url, required this.title, this.at = 0});

  final String url;
  final String title;

  /// 收藏时间（毫秒），新的在前。
  final int at;

  Map<String, Object?> toJson() => {'url': url, 'title': title, 'at': at};

  static BrowserBookmark? fromJson(Object? json) {
    if (json is! Map) return null;
    final url = json['url'];
    if (url is! String || url.isEmpty) return null;
    return BrowserBookmark(
      url: url,
      title: json['title'] as String? ?? '',
      at: (json['at'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 浏览历史里的一条访问。
class BrowserVisit {
  const BrowserVisit({required this.url, required this.title, this.at = 0});

  final String url;
  final String title;
  final int at;

  Map<String, Object?> toJson() => {'url': url, 'title': title, 'at': at};

  static BrowserVisit? fromJson(Object? json) {
    if (json is! Map) return null;
    final url = json['url'];
    if (url is! String || url.isEmpty) return null;
    return BrowserVisit(
      url: url,
      title: json['title'] as String? ?? '',
      at: (json['at'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 浏览器自己记着的东西：收藏、历史，和上次开着的标签页。
///
/// 都存在 SharedPreferences 里，与 App 一起活过重启。没有引入数据库：
/// 这个量级（几百条）读写一次 JSON 就够了。
abstract final class BrowserStore {
  static const bookmarksKey = 'browser.bookmarks';
  static const historyKey = 'browser.history';
  static const tabsKey = 'browser.tabs';

  /// 历史最多留这么多条，超出的从最旧的开始丢。
  static const historyLimit = 300;

  static Future<List<T>> _read<T>(String key, T? Function(Object?) parse) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [for (final item in decoded) if (parse(item) case final value?) value];
    } catch (_) {
      // 坏值当作没有：下次写入会覆盖掉。
      return const [];
    }
  }

  static Future<void> _write(String key, List<Map<String, Object?>> items) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, jsonEncode(items));
    } catch (_) {}
  }

  static Future<List<BrowserBookmark>> bookmarks() =>
      _read(bookmarksKey, BrowserBookmark.fromJson);

  static Future<void> saveBookmarks(List<BrowserBookmark> items) =>
      _write(bookmarksKey, [for (final item in items) item.toJson()]);

  static Future<List<BrowserVisit>> history() => _read(historyKey, BrowserVisit.fromJson);

  static Future<void> saveHistory(List<BrowserVisit> items) =>
      _write(historyKey, [for (final item in items) item.toJson()]);

  static Future<List<String>> tabs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList(tabsKey) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  static Future<void> saveTabs(List<String> urls) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(tabsKey, urls);
    } catch (_) {}
  }

  /// 把 [visit] 放到历史最前面：同一个地址只留最新的一条。
  static List<BrowserVisit> pushVisit(List<BrowserVisit> items, BrowserVisit visit) => [
    visit,
    for (final item in items)
      if (item.url != visit.url) item,
  ].take(historyLimit).toList(growable: false);
}
