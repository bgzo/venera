import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/network/bangumi.dart';
import 'package:venera/utils/translations.dart';

const _linksTableSql = '''
  CREATE TABLE IF NOT EXISTS bangumi_links (
    comic_id TEXT NOT NULL,
    source_key TEXT NOT NULL,
    subject_id INTEGER NOT NULL,
    subject_name TEXT NOT NULL,
    subject_name_cn TEXT NOT NULL,
    series_status INTEGER NOT NULL DEFAULT 0,
    total_eps INTEGER NOT NULL DEFAULT 0,
    total_volumes INTEGER NOT NULL DEFAULT 0,
    collection_type INTEGER NOT NULL DEFAULT 1,
    ep_status INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (comic_id, source_key)
  );
''';

/// User-facing text for errors returned by [BangumiClient].
String bangumiErrorText(Object error) {
  if (error is! BangumiException) {
    return error.toString();
  }
  return switch (error.kind) {
    BangumiErrorKind.auth => 'Bangumi token is invalid or expired'.tl,
    BangumiErrorKind.permission => 'Bangumi permission denied'.tl,
    BangumiErrorKind.notFound => 'Not found on Bangumi'.tl,
    BangumiErrorKind.rateLimit =>
      'Too many requests. Please try again later.'.tl,
    BangumiErrorKind.storage =>
      'Bangumi storage is unavailable. Restart the app and try again.'.tl,
    BangumiErrorKind.other => error.message,
  };
}

/// Why an automatic progress sync was skipped.
enum BangumiSyncSkip {
  /// The source chapter list could not be loaded, so no episode number exists.
  chaptersUnavailable,

  /// Bangumi already has a higher episode number; the user must decide.
  remoteAhead,
}

/// Current reading progress for a history record.
///
/// Flat chapter lists use the current chapter index. Grouped chapter lists use
/// the number of distinct chapters read, because the flat index cannot be
/// recovered without the chapter structure.
int historyProgress(History history) =>
    history.group == null ? history.ep : history.readEpisode.length;

final _volumeTitlePattern = RegExp(
  r'\d+(?:\.\d+)?\s*[卷册冊]|[卷册冊]\s*\d+|vol(?:ume)?\.?\s*\d+',
  caseSensitive: false,
);

final _partTitlePattern = RegExp(
  r'第\s*(\d+(?:\.\d+)?)\s*[-~～—–－至到]\s*\d+(?:\.\d+)?\s*[话話回集章]',
);

final _chapterMarkerPattern = RegExp(r'第?\s*(\d+(?:\.\d+)?)\s*[话話回集章]');

final _rangePattern = RegExp(r'(\d+(?:\.\d+)?)\s*[-~～—–－至到]\s*(\d+(?:\.\d+)?)');

final _numberPattern = RegExp(r'\d+(?:\.\d+)?');

/// Episode number encoded in a chapter title, or null for volume entries and
/// titles without a number.
///
/// `81.3` -> 81, `01-06` -> 6, `第1-2话` -> 1, `第123话` -> 123,
/// `第12卷` -> null.
///
/// `第N-M话` is read as chapter N part M even when the separator is `至` or
/// `到`, so the same range written with different punctuation cannot disagree.
///
/// Numbers without a chapter marker are rejected when they are too long to be
/// a chapter, e.g. a date like `2023.10.1`, so a dated title cannot complete a
/// subject early.
int? episodeNumberFromTitle(String title) {
  if (_volumeTitlePattern.hasMatch(title)) {
    return null;
  }
  // `第1-2话` is chapter 1 part 2, not the range 1 to 2.
  var number = _partTitlePattern.firstMatch(title)?.group(1);
  number ??= _chapterMarkerPattern.firstMatch(title)?.group(1);
  if (number == null) {
    final range = _rangePattern.firstMatch(title);
    final bare = _numberPattern.firstMatch(title)?.group(0);
    if (range != null && !_looksLikeDate(range.group(1)!)) {
      number = range.group(2);
    } else if (bare != null && !_looksLikeDate(bare)) {
      number = bare;
    }
  }
  if (number == null) {
    return null;
  }
  return double.tryParse(number)?.toInt();
}

/// Whether [number] has more digits than a chapter number normally has.
bool _looksLikeDate(String number) => number.split('.').first.length > 3;

/// Episode number of the latest read chapter in [chapters], or null when the
/// history or every nearby title yields no number.
int? episodeNumber(History history, ComicChapters? chapters) {
  if (chapters == null) {
    return null;
  }
  final titles = chapters.titles.toList();
  final index = _flatChapterIndex(history, chapters);
  if (index == null || index < 0 || index >= titles.length) {
    return null;
  }
  final current = episodeNumberFromTitle(titles[index]);
  if (current != null) {
    return current;
  }
  // A volume entry points at the chapters it collects, so look forward. Any
  // other unnumbered entry (a side story) is safer to under-report: reporting
  // the next chapter could complete the subject early, while the next read
  // chapter catches up.
  final forward = _volumeTitlePattern.hasMatch(titles[index]);
  for (var i = 1; i < titles.length; i++) {
    final position = forward ? index + i : index - i;
    if (position < 0 || position >= titles.length) {
      break;
    }
    final number = episodeNumberFromTitle(titles[position]);
    if (number != null) {
      return number;
    }
  }
  for (var i = 1; i < titles.length; i++) {
    final position = forward ? index - i : index + i;
    if (position < 0 || position >= titles.length) {
      break;
    }
    final number = episodeNumberFromTitle(titles[position]);
    if (number != null) {
      return number;
    }
  }
  return null;
}

/// 0-based position of the current chapter in [chapters], or null when the
/// history does not fit the chapter structure.
int? _flatChapterIndex(History history, ComicChapters chapters) {
  if (history.ep < 1) {
    return null;
  }
  final group = history.group;
  if (group == null) {
    return history.ep - 1;
  }
  if (group < 1 || group > chapters.groupCount) {
    return null;
  }
  // Iterate group names so the prefix sum stays linear; elementAt on the
  // grouped map would make it quadratic in the number of groups.
  var index = 0;
  var position = 0;
  var groupLength = 0;
  for (final name in chapters.groups) {
    groupLength = chapters.getGroup(name).length;
    if (position == group - 1) {
      break;
    }
    index += groupLength;
    position++;
  }
  if (history.ep > groupLength) {
    return null;
  }
  return index + history.ep - 1;
}

/// Returns [link] with the remote collection state, or null when the local
/// copy already matches. The remote collection is the source of truth when
/// the subject page opens.
BangumiLink? reconcileLink(BangumiLink link, BangumiUserCollection remote) {
  if (link.collectionType == remote.type && link.epStatus == remote.epStatus) {
    return null;
  }
  return link.copyWith(
    collectionType: remote.type,
    epStatus: remote.epStatus,
    updatedAt: DateTime.now(),
  );
}

/// Local mapping between a comic and its Bangumi subject.
class BangumiLink {
  const BangumiLink({
    required this.comicId,
    required this.sourceKey,
    required this.subjectId,
    required this.subjectName,
    required this.subjectNameCn,
    required this.seriesStatus,
    required this.totalEps,
    required this.totalVolumes,
    required this.collectionType,
    required this.epStatus,
    required this.updatedAt,
  });

  final String comicId;
  final String sourceKey;
  final int subjectId;
  final String subjectName;
  final String subjectNameCn;
  final BangumiSeriesStatus seriesStatus;
  final int totalEps;
  final int totalVolumes;
  final BangumiCollectionType collectionType;

  /// Local episode number last handled for this link.
  ///
  /// Used to skip work for a chapter that was already synced or skipped. It is
  /// not the remote progress: when Bangumi is ahead, this stays at the local
  /// number until the user lowers the remote value.
  final int epStatus;

  final DateTime updatedAt;

  String get displayName =>
      subjectNameCn.isNotEmpty ? subjectNameCn : subjectName;

  /// Stable identity of this link inside the app.
  String get key => '$sourceKey\u0000$comicId';

  BangumiLink copyWith({
    String? subjectName,
    String? subjectNameCn,
    BangumiSeriesStatus? seriesStatus,
    int? totalEps,
    int? totalVolumes,
    BangumiCollectionType? collectionType,
    int? epStatus,
    DateTime? updatedAt,
  }) {
    return BangumiLink(
      comicId: comicId,
      sourceKey: sourceKey,
      subjectId: subjectId,
      subjectName: subjectName ?? this.subjectName,
      subjectNameCn: subjectNameCn ?? this.subjectNameCn,
      seriesStatus: seriesStatus ?? this.seriesStatus,
      totalEps: totalEps ?? this.totalEps,
      totalVolumes: totalVolumes ?? this.totalVolumes,
      collectionType: collectionType ?? this.collectionType,
      epStatus: epStatus ?? this.epStatus,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  factory BangumiLink.fromRow(Row row) {
    return BangumiLink(
      comicId: row['comic_id'] as String,
      sourceKey: row['source_key'] as String,
      subjectId: row['subject_id'] as int,
      subjectName: row['subject_name'] as String,
      subjectNameCn: row['subject_name_cn'] as String,
      seriesStatus: BangumiSeriesStatus.fromValue(row['series_status'] as int),
      totalEps: row['total_eps'] as int,
      totalVolumes: row['total_volumes'] as int,
      collectionType: BangumiCollectionType.fromValue(
        row['collection_type'] as int,
      ),
      epStatus: row['ep_status'] as int,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
    );
  }
}

class BangumiManager with ChangeNotifier {
  BangumiManager._();

  static final BangumiManager _instance = BangumiManager._();

  factory BangumiManager() => _instance;

  late Database _db;

  bool isInitialized = false;

  final _links = <String, BangumiLink>{};

  final _syncing = <String>{};

  /// Chapter lists parsed from sources, kept briefly because reading progress
  /// is written on every chapter and page turn.
  final _chapterCache = <String, _CachedChapters>{};

  final _chapterLoads = <String, Future<ComicChapters?>>{};

  /// Remote collection per subject, fetched once per app run and updated by
  /// every successful write. Progress must never be lowered, so the check
  /// needs a remote value; reusing it avoids a request on every chapter.
  final _remoteCache = <int, BangumiUserCollection?>{};

  final _remoteLoads = <int, Future<BangumiUserCollection?>>{};

  /// Last skip notice per link, so a dead source does not notify on every page
  /// turn.
  final _skipNotices = <String, String>{};

  static const _chapterCacheDuration = Duration(minutes: 5);

  static const _defaultChapterFailureCacheDuration = Duration(seconds: 30);

  static const _chapterCacheLimit = 32;

  /// Failures are cached briefly so a dead source is not hit on every page
  /// turn but recovers on its own.
  @visibleForTesting
  static Duration chapterFailureCacheDuration =
      _defaultChapterFailureCacheDuration;

  /// Test seam for the source chapter list. When set, it replaces
  /// [ComicSource.loadComicInfo].
  @visibleForTesting
  Future<ComicChapters?> Function(History history)? chapterLoader;

  /// Called after an automatic progress sync succeeds. The UI uses this for
  /// the optional sync reminder.
  void Function(BangumiLink link, int ep)? onAutoSynced;

  /// Called when an automatic progress sync fails, so failures do not stay
  /// silent.
  void Function(BangumiLink link, int ep, Object error)? onAutoSyncFailed;

  /// Called when an automatic sync is skipped for a reason the user can act
  /// on: the source failed, or Bangumi is already ahead.
  void Function(BangumiLink link, BangumiSyncSkip reason, int remoteEp)?
  onAutoSyncSkipped;

  /// Test seam for the HTTP client.
  @visibleForTesting
  BangumiClient Function(String token) clientFactory = BangumiClient.new;

  Future<void> init() async {
    if (isInitialized) {
      return;
    }
    _db = openSqliteDatabase('${App.dataPath}/bangumi.db');
    _db.execute(_linksTableSql);
    _migrateProgress();
    _loadLinks();
    HistoryManager().addListener(_onHistoryChanged);
    isInitialized = true;
    await reconcileEnabled();
    notifyListeners();
  }

  /// Drops the links loaded from the database so an imported database can
  /// replace the file in use.
  void close() {
    if (!isInitialized) {
      return;
    }
    isInitialized = false;
    HistoryManager().removeListener(_onHistoryChanged);
    _links.clear();
    _syncing.clear();
    _chapterCache.clear();
    _chapterLoads.clear();
    _remoteCache.clear();
    _remoteLoads.clear();
    _skipNotices.clear();
    _db.dispose();
  }

  void _loadLinks() {
    _links.clear();
    for (final row in _db.select('SELECT * FROM bangumi_links;')) {
      final link = BangumiLink.fromRow(row);
      _links[_key(link.comicId, link.sourceKey)] = link;
    }
  }

  /// Clears progress written before chapter titles were parsed.
  ///
  /// Those rows hold a chapter-list index rather than an episode number, so
  /// the next sync must be allowed to replace them. `user_version` makes the
  /// reset run once per database.
  void _migrateProgress() {
    final version =
        _db.select('PRAGMA user_version;').first['user_version'] as int;
    if (version >= 1) {
      return;
    }
    _db.execute('UPDATE bangumi_links SET ep_status = 0;');
    _db.execute('PRAGMA user_version = 1;');
  }

  @visibleForTesting
  void initForTest(Database db) {
    _db = db;
    _db.execute(_linksTableSql);
    _migrateProgress();
    _loadLinks();
    isInitialized = true;
  }

  @visibleForTesting
  void resetForTest() {
    _links.clear();
    _syncing.clear();
    _chapterCache.clear();
    _chapterLoads.clear();
    _remoteCache.clear();
    _remoteLoads.clear();
    _skipNotices.clear();
    chapterLoader = null;
    chapterFailureCacheDuration = _defaultChapterFailureCacheDuration;
    isInitialized = false;
    clientFactory = BangumiClient.new;
    _client = null;
    _clientToken = null;
    onAutoSynced = null;
    onAutoSyncFailed = null;
    onAutoSyncSkipped = null;
  }

  @visibleForTesting
  Future<void> autoSyncForTest(History history) => _autoSync(history);

  @visibleForTesting
  void historyChangedForTest() => _onHistoryChanged();

  @visibleForTesting
  void expireChapterCacheForTest() => _chapterCache.clear();

  @visibleForTesting
  void setRemoteCollectionForTest(
    int subjectId,
    BangumiUserCollection? remote,
  ) {
    _remoteCache[subjectId] = remote;
  }

  String get token =>
      ((appdata.implicitData['bangumiToken'] as String?) ?? '').trim();

  /// Whether the Bangumi feature is enabled and usable.
  bool get isEnabled =>
      appdata.settings['bangumiEnabled'] == true && token.isNotEmpty;

  BangumiClient? _client;
  String? _clientToken;

  /// Reuses the HTTP client until the token changes.
  BangumiClient get client {
    final currentToken = token;
    if (_client == null || _clientToken != currentToken) {
      _client = clientFactory(currentToken);
      _clientToken = currentToken;
    }
    return _client!;
  }

  /// Remote collection for [subjectId], fetched at most once per app run.
  ///
  /// Progress must never be lowered, so the sync path needs the remote value.
  /// Keeping it for the session avoids a request on every chapter.
  Future<BangumiUserCollection?> remoteCollection(int subjectId) {
    if (_remoteCache.containsKey(subjectId)) {
      return Future.value(_remoteCache[subjectId]);
    }
    final loading = _remoteLoads[subjectId];
    if (loading != null) {
      return loading;
    }
    final future = _fetchRemoteCollection(subjectId);
    _remoteLoads[subjectId] = future;
    return future;
  }

  Future<BangumiUserCollection?> _fetchRemoteCollection(int subjectId) async {
    try {
      final remote = await client.getCollection(subjectId);
      _remoteCache[subjectId] = remote;
      return remote;
    } finally {
      _remoteLoads.remove(subjectId);
    }
  }

  void _rememberRemote(
    int subjectId,
    BangumiCollectionType type,
    int epStatus,
  ) {
    _remoteCache[subjectId] = BangumiUserCollection(
      type: type,
      epStatus: epStatus,
    );
  }

  Future<void> setEnabled(bool value) async {
    if (value && token.isEmpty) {
      return;
    }
    if (appdata.settings['bangumiEnabled'] == value) {
      return;
    }
    appdata.settings['bangumiEnabled'] = value;
    await appdata.saveData();
    notifyListeners();
  }

  /// Turns the master switch off when the stored token is gone, e.g. after
  /// importing a backup that did not carry one.
  Future<void> reconcileEnabled() async {
    if (appdata.settings['bangumiEnabled'] != true || token.isNotEmpty) {
      return;
    }
    appdata.settings['bangumiEnabled'] = false;
    await appdata.saveData(false);
    notifyListeners();
  }

  /// Turns the master switch off when the token is no longer accepted, so an
  /// expired token stops retrying on every chapter.
  Future<void> disableForAuthError(Object error) async {
    if (error is! BangumiException || error.kind != BangumiErrorKind.auth) {
      return;
    }
    await setEnabled(false);
  }

  Future<void> setToken(String value) async {
    var token = value.trim();
    if (token.toLowerCase().startsWith('bearer ')) {
      token = token.substring(7).trim();
    }
    if (token.isEmpty) {
      appdata.implicitData.remove('bangumiToken');
    } else {
      appdata.implicitData['bangumiToken'] = token;
    }
    await appdata.writeImplicitData();
    await reconcileEnabled();
  }

  BangumiLink? linkOf(String comicId, String sourceKey) {
    if (!isInitialized) {
      return null;
    }
    return _links[_key(comicId, sourceKey)];
  }

  List<BangumiLink> allLinks() {
    if (!isInitialized) {
      return const [];
    }
    final links = _links.values.toList()
      ..sort((a, b) => a.displayName.compareTo(b.displayName));
    return links;
  }

  /// Episode number of the latest read chapter, or null when the source
  /// chapter list is unavailable or no nearby title carries a number.
  ///
  /// Local files are numbered by their chapter index.
  Future<int?> localEpisodeProgress(String comicId, String sourceKey) async {
    final history = HistoryManager().find(comicId, _comicType(sourceKey));
    if (history == null) {
      return null;
    }
    return _progressOf(history, await _loadChapters(history));
  }

  int? _progressOf(History history, ComicChapters? chapters) {
    if (history.type == ComicType.local) {
      return historyProgress(history);
    }
    return episodeNumber(history, chapters);
  }

  Future<ComicChapters?> _loadChapters(History history) async {
    if (history.type == ComicType.local) {
      return null;
    }
    final key = _key(history.id, history.sourceKey);
    final cached = _chapterCache[key];
    if (cached != null && !cached.isExpired) {
      return cached.chapters;
    }
    final loading = _chapterLoads[key];
    if (loading != null) {
      return loading;
    }
    final future = _fetchChapters(history, key);
    _chapterLoads[key] = future;
    try {
      return await future;
    } finally {
      _chapterLoads.remove(key);
    }
  }

  Future<ComicChapters?> _fetchChapters(History history, String key) async {
    ComicChapters? chapters;
    try {
      chapters = await _loadSourceChapters(history);
    } catch (e, s) {
      Log.warning(
        'Bangumi',
        'Failed to load chapters for ${history.id}: $e\n$s',
      );
    }
    _cacheChapters(key, chapters);
    return chapters;
  }

  Future<ComicChapters?> _loadSourceChapters(History history) async {
    final loader = chapterLoader;
    if (loader != null) {
      return loader(history);
    }
    final loadComicInfo = ComicSource.find(history.sourceKey)?.loadComicInfo;
    if (loadComicInfo == null) {
      return null;
    }
    final res = await loadComicInfo(history.id);
    return res.error ? null : res.data.chapters;
  }

  void _cacheChapters(String key, ComicChapters? chapters) {
    _chapterCache
      ..remove(key)
      ..[key] = _CachedChapters(
        chapters,
        chapters == null ? chapterFailureCacheDuration : _chapterCacheDuration,
      );
    if (_chapterCache.length <= _chapterCacheLimit) {
      return;
    }
    _chapterCache.removeWhere((_, entry) => entry.isExpired);
    while (_chapterCache.length > _chapterCacheLimit) {
      // Prior keys stay in insertion order, so the first one is the least
      // recently written.
      _chapterCache.remove(_chapterCache.keys.first);
    }
  }

  Future<BangumiLink> linkAndSync({
    required String comicId,
    required String sourceKey,
    required BangumiSubject subject,
    required BangumiCollectionType type,
    required int epStatus,
  }) async {
    _requireInitialized();
    final volumeOnly = subject.eps == 0 && subject.volumes > 0;
    var targetEp = volumeOnly || type == BangumiCollectionType.wish
        ? 0
        : type == BangumiCollectionType.done && subject.eps > 0
        ? max(epStatus, subject.eps)
        : epStatus;
    if (subject.eps > 0) {
      targetEp = min(targetEp, subject.eps);
    }
    await client.updateCollection(
      subject.id,
      type: type,
      epStatus: volumeOnly ? null : targetEp,
    );
    if (!volumeOnly) {
      _rememberRemote(subject.id, type, targetEp);
    }
    final link = BangumiLink(
      comicId: comicId,
      sourceKey: sourceKey,
      subjectId: subject.id,
      subjectName: subject.name,
      subjectNameCn: subject.nameCn,
      seriesStatus: subject.seriesStatus,
      totalEps: subject.eps,
      totalVolumes: subject.volumes,
      collectionType: type,
      epStatus: targetEp,
      updatedAt: DateTime.now(),
    );
    await _save(link);
    return link;
  }

  Future<BangumiLink> updateLink(
    BangumiLink link, {
    required BangumiCollectionType type,
    required int epStatus,
  }) async {
    _requireInitialized();
    final volumeOnly = link.totalEps == 0 && link.totalVolumes > 0;
    final targetEp = volumeOnly || type == BangumiCollectionType.wish
        ? 0
        : type == BangumiCollectionType.done && link.totalEps > 0
        ? max(epStatus, link.totalEps)
        : epStatus;
    // An explicit save always sends the value, so the user can lower a remote
    // progress that the automatic sync refuses to touch.
    await client.updateCollection(
      link.subjectId,
      type: type != link.collectionType ? type : null,
      epStatus: volumeOnly ? null : targetEp,
    );
    if (!volumeOnly) {
      _rememberRemote(link.subjectId, type, targetEp);
    }
    final updated = link.copyWith(
      collectionType: type,
      epStatus: targetEp,
      updatedAt: DateTime.now(),
    );
    await _save(updated);
    return updated;
  }

  /// Refresh stored subject metadata without touching the collection progress.
  Future<BangumiLink> refreshMetadata(
    BangumiLink link,
    BangumiSubject subject,
  ) async {
    if (!isInitialized) {
      return link;
    }
    // Progress may have advanced while the subject request was in flight.
    final current = linkOf(link.comicId, link.sourceKey);
    if (current == null) {
      // The link was removed meanwhile; do not write it back.
      return link;
    }
    final updated = current.copyWith(
      subjectName: subject.name,
      subjectNameCn: subject.nameCn,
      seriesStatus: subject.seriesStatus,
      totalEps: subject.eps,
      totalVolumes: subject.volumes,
    );
    await _save(updated);
    return updated;
  }

  /// Adopts the remote collection as the source of truth when the subject page
  /// opens, so a status changed on Bangumi wins over the local cache.
  Future<BangumiLink> syncFromRemote(
    BangumiLink link,
    BangumiUserCollection remote,
  ) async {
    if (!isInitialized) {
      return link;
    }
    if (linkOf(link.comicId, link.sourceKey) == null) {
      // The link was removed while the remote state was loading.
      return link;
    }
    final updated = reconcileLink(link, remote);
    if (updated == null) {
      return link;
    }
    await _save(updated);
    return updated;
  }

  Future<void> removeLink(BangumiLink link) async {
    if (!isInitialized) {
      return;
    }
    _db.execute(
      'DELETE FROM bangumi_links WHERE comic_id = ? AND source_key = ?;',
      [link.comicId, link.sourceKey],
    );
    _links.remove(_key(link.comicId, link.sourceKey));
    notifyListeners();
  }

  void _onHistoryChanged() {
    if (!isInitialized || _links.isEmpty) {
      return;
    }
    // cachedHistories holds at most a handful of comics changed this session;
    // the chapter cache keeps the repeated checks cheap.
    for (final history in HistoryManager().cachedHistories.values.toList()) {
      unawaited(_autoSync(history));
    }
  }

  /// Link for [history], matched by comic id and type.
  ///
  /// [History.sourceKey] falls back to `Unknown:<type>` when the source is no
  /// longer installed, so it cannot be used to find the stored link.
  BangumiLink? _linkOfHistory(History history) {
    for (final link in _links.values) {
      if (link.comicId == history.id &&
          _comicType(link.sourceKey) == history.type) {
        return link;
      }
    }
    return null;
  }

  Future<void> _autoSync(History history) async {
    if (!isEnabled || appdata.settings['bangumiAutoSync'] != true) {
      return;
    }
    if (historyProgress(history) <= 0) {
      // Nothing read yet; no need to load the chapter list.
      return;
    }
    final link = _linkOfHistory(history);
    if (link == null) {
      return;
    }
    if (link.totalEps == 0 && link.totalVolumes > 0) {
      // Volume-only entries have no chapter progress to advance.
      return;
    }
    if (link.collectionType == BangumiCollectionType.onHold ||
        link.collectionType == BangumiCollectionType.dropped) {
      return;
    }
    await _autoSyncProgress(history, link);
  }

  Future<void> _autoSyncProgress(History history, BangumiLink link) async {
    final ep = _progressOf(history, await _loadChapters(history));
    // The link or the switch may have changed while the chapter list loaded.
    if (!isEnabled || appdata.settings['bangumiAutoSync'] != true) {
      return;
    }
    final latest = _linkOfHistory(history);
    if (latest == null || latest.subjectId != link.subjectId) {
      return;
    }
    if (latest.totalEps == 0 && latest.totalVolumes > 0) {
      return;
    }
    if (latest.collectionType == BangumiCollectionType.onHold ||
        latest.collectionType == BangumiCollectionType.dropped) {
      return;
    }
    if (ep == null) {
      // No chapter list means no trustworthy number; keep the remote value.
      _notifySkip(latest, BangumiSyncSkip.chaptersUnavailable, 0);
      return;
    }
    // This local episode was already synced or skipped.
    if (ep <= latest.epStatus) {
      return;
    }
    final capped = latest.totalEps > 0 ? min(ep, latest.totalEps) : ep;
    if (capped <= 0) {
      return;
    }
    final next = nextAutoType(
      latest.collectionType,
      progress: capped,
      totalEps: latest.totalEps,
    );
    unawaited(_syncInBackground(latest, next, capped));
  }

  Future<void> _syncInBackground(
    BangumiLink link,
    BangumiCollectionType type,
    int ep,
  ) async {
    final key = _key(link.comicId, link.sourceKey);
    if (_syncing.contains(key)) {
      return;
    }
    _syncing.add(key);
    BangumiLink? saved;
    try {
      final remote = await remoteCollection(link.subjectId);
      // Do not undo a manual change or unlink that happened while the remote
      // value was loading.
      final latest = linkOf(link.comicId, link.sourceKey);
      if (latest == null || latest.subjectId != link.subjectId) {
        return;
      }
      if (remote != null && remote.epStatus > ep) {
        // Never lower progress stored on Bangumi. The user can adjust it on
        // the subject page.
        _notifySkip(latest, BangumiSyncSkip.remoteAhead, remote.epStatus);
        // Remember the local value as handled so a page turn does not retry.
        await _save(latest.copyWith(epStatus: ep, updatedAt: DateTime.now()));
        return;
      }
      if (remote != null && remote.epStatus == ep) {
        // Progress matches, but the collection type may still need to advance.
        if (type != latest.collectionType) {
          await client.updateCollection(latest.subjectId, type: type);
          _rememberRemote(latest.subjectId, type, ep);
        }
        await _save(
          latest.copyWith(
            collectionType: type,
            epStatus: ep,
            updatedAt: DateTime.now(),
          ),
        );
        _skipNotices.remove(key);
        return;
      }
      // Only send the collection type when it changes: Bangumi would create a
      // timeline entry for it on every chapter otherwise.
      await client.updateCollection(
        latest.subjectId,
        type: type != latest.collectionType ? type : null,
        epStatus: ep,
      );
      _rememberRemote(latest.subjectId, type, ep);
      _skipNotices.remove(key);
      // A manual save may have changed the link while the request was in
      // flight; keep the user's value.
      final current = linkOf(link.comicId, link.sourceKey);
      if (current == null || current.subjectId != link.subjectId) {
        return;
      }
      if (current.epStatus > ep ||
          current.collectionType != link.collectionType) {
        return;
      }
      final updated = current.copyWith(
        collectionType: type,
        epStatus: ep,
        updatedAt: DateTime.now(),
      );
      await _save(updated);
      saved = updated;
    } catch (e, s) {
      // Reading must not be interrupted by a failed background sync. The next
      // chapter retries because epStatus is only updated on success.
      Log.error(
        'Bangumi',
        'Failed to sync progress for ${link.comicId}: $e',
        s,
      );
      // An expired token would otherwise fail on every chapter.
      await disableForAuthError(e);
      onAutoSyncFailed?.call(link, ep, e);
    } finally {
      _syncing.remove(key);
    }
    if (saved != null) {
      onAutoSynced?.call(saved, ep);
      _resyncIfProgressAdvanced(link);
    }
  }

  void _notifySkip(BangumiLink link, BangumiSyncSkip reason, int remoteEp) {
    final key = _key(link.comicId, link.sourceKey);
    final signature = '$reason\u0000$remoteEp';
    if (_skipNotices[key] == signature) {
      return;
    }
    _skipNotices[key] = signature;
    onAutoSyncSkipped?.call(link, reason, remoteEp);
  }

  /// Picks up progress written while the previous request was in flight; those
  /// history events were dropped by [_syncing].
  void _resyncIfProgressAdvanced(BangumiLink link) {
    if (!isEnabled || appdata.settings['bangumiAutoSync'] != true) {
      return;
    }
    final history = HistoryManager().find(
      link.comicId,
      _comicType(link.sourceKey),
    );
    if (history != null) {
      unawaited(_autoSync(history));
    }
  }

  Future<void> _save(BangumiLink link) async {
    if (!isInitialized) {
      return;
    }
    _db.execute(
      '''
      INSERT OR REPLACE INTO bangumi_links (
        comic_id, source_key, subject_id, subject_name, subject_name_cn,
        series_status, total_eps, total_volumes, collection_type, ep_status,
        updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
      ''',
      [
        link.comicId,
        link.sourceKey,
        link.subjectId,
        link.subjectName,
        link.subjectNameCn,
        link.seriesStatus.value,
        link.totalEps,
        link.totalVolumes,
        link.collectionType.value,
        link.epStatus,
        link.updatedAt.millisecondsSinceEpoch,
      ],
    );
    _links[_key(link.comicId, link.sourceKey)] = link;
    notifyListeners();
  }

  void _requireInitialized() {
    if (!isInitialized) {
      throw BangumiException(
        'Bangumi storage is unavailable',
        kind: BangumiErrorKind.storage,
      );
    }
  }

  static String _key(String comicId, String sourceKey) =>
      '$sourceKey\u0000$comicId';

  static ComicType _comicType(String sourceKey) =>
      sourceKey == 'local' ? ComicType.local : ComicType.fromKey(sourceKey);
}

class _CachedChapters {
  _CachedChapters(this.chapters, this.duration);

  final ComicChapters? chapters;

  final Duration duration;

  final DateTime time = DateTime.now();

  bool get isExpired => DateTime.now().difference(time) >= duration;
}
