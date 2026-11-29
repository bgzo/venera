import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/bangumi.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/network/bangumi.dart';

import '../support/app_test_harness.dart';

/// Progress as production reports it: the parsed episode number, else the
/// chapter-list index.
int episodeProgress(History history, ComicChapters? chapters) =>
    episodeNumber(history, chapters) ?? historyProgress(history);

void main() {
  setUpAll(initAppForTest);
  group('seriesStatusFromInfobox', () {
    test('completed when an end date exists', () {
      expect(
        seriesStatusFromInfobox([
          {'key': '开始', 'value': '2001-07-12'},
          {'key': '结束', 'value': '2010-06-12'},
        ]),
        BangumiSeriesStatus.completed,
      );
    });

    test('ongoing when only a start date exists', () {
      expect(
        seriesStatusFromInfobox([
          {'key': '连载开始', 'value': '2020-04-28'},
          {'key': '册数', 'value': '112卷既刊'},
        ]),
        BangumiSeriesStatus.ongoing,
      );
    });

    test('follows the explicit serialization status field', () {
      expect(
        seriesStatusFromInfobox([
          {'key': '连载状态', 'value': '已完结'},
        ]),
        BangumiSeriesStatus.completed,
      );
      expect(
        seriesStatusFromInfobox([
          {'key': '連載狀態', 'value': '連載中'},
        ]),
        BangumiSeriesStatus.ongoing,
      );
    });

    test('ongoing when volumes are marked as still publishing', () {
      expect(
        seriesStatusFromInfobox([
          {'key': '册数', 'value': '112卷既刊'},
        ]),
        BangumiSeriesStatus.ongoing,
      );
    });

    test('unknown without start or end metadata', () {
      expect(
        seriesStatusFromInfobox([
          {'key': '册数', 'value': '24'},
        ]),
        BangumiSeriesStatus.unknown,
      );
      expect(seriesStatusFromInfobox(null), BangumiSeriesStatus.unknown);
    });
  });

  group('nextAutoType', () {
    test('wish becomes reading once there is progress', () {
      expect(
        nextAutoType(BangumiCollectionType.wish, progress: 0, totalEps: 10),
        BangumiCollectionType.wish,
      );
      expect(
        nextAutoType(BangumiCollectionType.wish, progress: 1, totalEps: 10),
        BangumiCollectionType.doing,
      );
    });

    test('reading becomes completed at the last chapter', () {
      expect(
        nextAutoType(BangumiCollectionType.doing, progress: 10, totalEps: 10),
        BangumiCollectionType.done,
      );
      expect(
        nextAutoType(BangumiCollectionType.doing, progress: 9, totalEps: 10),
        BangumiCollectionType.doing,
      );
    });

    test('unknown total never auto-completes', () {
      expect(
        nextAutoType(BangumiCollectionType.doing, progress: 100, totalEps: 0),
        BangumiCollectionType.doing,
      );
    });

    test('on hold and dropped are never changed automatically', () {
      for (final type in [
        BangumiCollectionType.onHold,
        BangumiCollectionType.dropped,
      ]) {
        expect(nextAutoType(type, progress: 10, totalEps: 10), type);
      }
    });
  });

  group('manualSyncProgress', () {
    BangumiLink link({int epStatus = 0, bool epFromTitle = true}) {
      return BangumiLink(
        comicId: '1',
        sourceKey: 'source',
        subjectId: 2,
        subjectName: 'Name',
        subjectNameCn: '',
        seriesStatus: BangumiSeriesStatus.ongoing,
        totalEps: 0,
        totalVolumes: 0,
        collectionType: BangumiCollectionType.doing,
        epStatus: epStatus,
        epFromTitle: epFromTitle,
        updatedAt: DateTime(2026),
      );
    }

    test('uses the parsed title and ignores an index baseline', () {
      final base = manualSyncProgress(
        local: 72,
        localFromTitle: true,
        link: link(epStatus: 103, epFromTitle: false),
        remoteEp: 103,
      );
      expect(base.ep, 72);
      expect(base.fromTitle, isTrue);
    });

    test('reuses an index baseline when the source failed', () {
      final base = manualSyncProgress(
        local: 105,
        localFromTitle: false,
        link: link(epStatus: 103, epFromTitle: false),
        remoteEp: 103,
      );
      expect(base.ep, 103);
      expect(base.fromTitle, isFalse);
    });

    test('keeps a title-based baseline when the source failed', () {
      final base = manualSyncProgress(
        local: 105,
        localFromTitle: false,
        link: link(epStatus: 72),
        remoteEp: 72,
      );
      expect(base.ep, 72);
      expect(base.fromTitle, isTrue);
    });

    test('keeps an adopted remote progress rebase-eligible', () {
      final base = manualSyncProgress(
        local: 0,
        localFromTitle: false,
        link: null,
        remoteEp: 40,
      );
      expect(base.ep, 40);
      expect(base.fromTitle, isFalse);
    });

    test('does not trust a remote index above the local title', () {
      final base = manualSyncProgress(
        local: 72,
        localFromTitle: true,
        link: null,
        remoteEp: 103,
      );
      expect(base.ep, 103);
      expect(base.fromTitle, isFalse);
    });

    test('trusts a remote baseline within the local title', () {
      final base = manualSyncProgress(
        local: 72,
        localFromTitle: true,
        link: null,
        remoteEp: 60,
      );
      expect(base.ep, 72);
      expect(base.fromTitle, isTrue);
    });

    test('keeps title semantics for an empty title-based link', () {
      final base = manualSyncProgress(
        local: 0,
        localFromTitle: false,
        link: link(epStatus: 0),
        remoteEp: 0,
      );
      expect(base.ep, 0);
      expect(base.fromTitle, isTrue);
    });

    test('adopts remote progress above a title-based link', () {
      final base = manualSyncProgress(
        local: 72,
        localFromTitle: true,
        link: link(epStatus: 72),
        remoteEp: 80,
      );
      expect(base.ep, 80);
      expect(base.fromTitle, isTrue);
    });
  });

  group('historyProgress', () {
    History history({int ep = 0, int? group, List<String> read = const []}) {
      return History.fromMap({
        'type': 0,
        'time': 0,
        'title': 'title',
        'subtitle': '',
        'cover': '',
        'ep': ep,
        'page': 1,
        'id': '1',
        'readEpisode': read,
        'max_page': 1,
        'chapter_group': group,
      });
    }

    test('uses the chapter index for flat chapter lists', () {
      expect(historyProgress(history(ep: 12, read: ['1', '2'])), 12);
    });

    test('counts distinct chapters for grouped chapter lists', () {
      expect(
        historyProgress(history(ep: 2, group: 1, read: ['1-1', '1-2'])),
        2,
      );
    });
  });

  group('episodeNumberFromTitle', () {
    test('reads plain, decimal and range numbers', () {
      expect(episodeNumberFromTitle('第123话'), 123);
      expect(episodeNumberFromTitle('81.1'), 81);
      expect(episodeNumberFromTitle('81.3 番外'), 81);
      expect(episodeNumberFromTitle('01-06'), 6);
    });

    test('reads hyphen-separated part titles as the main chapter', () {
      expect(episodeNumberFromTitle('第1-1话'), 1);
      expect(episodeNumberFromTitle('第2-1话'), 2);
      expect(episodeNumberFromTitle('第74.2话'), 74);
    });

    test('treats 至 and 到 like a hyphen in part titles', () {
      expect(episodeNumberFromTitle('第1至2话'), 1);
      expect(episodeNumberFromTitle('第1到2话'), 1);
    });

    test('ignores volume entries', () {
      expect(episodeNumberFromTitle('12卷'), isNull);
      expect(episodeNumberFromTitle('第12卷'), isNull);
      expect(episodeNumberFromTitle('第3册'), isNull);
      expect(episodeNumberFromTitle('Vol.3'), isNull);
    });

    test('returns null without a number', () {
      expect(episodeNumberFromTitle('番外'), isNull);
    });

    test('ignores dates and years without a chapter marker', () {
      expect(episodeNumberFromTitle('2023.10.1'), isNull);
      expect(episodeNumberFromTitle('2019圣诞番外'), isNull);
      expect(episodeNumberFromTitle('2023-10-01'), isNull);
      expect(episodeNumberFromTitle('999'), 999);
    });
  });

  group('episodeProgress', () {
    History history({int ep = 1, int? group}) {
      return History.fromMap({
        'type': 0,
        'time': 0,
        'title': 'title',
        'subtitle': '',
        'cover': '',
        'ep': ep,
        'page': 1,
        'id': '1',
        'readEpisode': <String>[],
        'max_page': 1,
        'chapter_group': group,
      });
    }

    test('uses the chapter number instead of the list index', () {
      final chapters = ComicChapters({'a': '第100话', 'b': '第99话'});
      expect(episodeProgress(history(ep: 2), chapters), 99);
    });

    test('skips a volume entry and takes the next chapter', () {
      final chapters = ComicChapters({'a': '第10卷', 'b': '81.3', 'c': '81.2'});
      expect(episodeProgress(history(ep: 1), chapters), 81);
    });

    test('maps a grouped history to the flattened chapter list', () {
      final chapters = ComicChapters.grouped({
        'S1': {'a': '第1话', 'b': '第2话'},
        'S2': {'c': '第3话'},
      });
      expect(episodeProgress(history(ep: 1, group: 2), chapters), 3);
    });

    test('falls back to the history index without a chapter list', () {
      expect(episodeProgress(history(ep: 12), null), 12);
    });

    test('rejects a grouped index past the end of its group', () {
      final chapters = ComicChapters.grouped({
        'S1': {'a': '第1话'},
        'S2': {'b': '第2话'},
      });
      expect(episodeNumber(history(ep: 3, group: 1), chapters), isNull);
      expect(episodeProgress(history(ep: 3, group: 1), chapters), 0);
    });

    test('under-reports an unnumbered side story', () {
      final chapters = ComicChapters({'a': '第1话', 'b': '番外', 'c': '第2话'});
      expect(episodeProgress(history(ep: 2), chapters), 1);
    });
  });

  group('reconcileLink', () {
    BangumiLink link({
      BangumiCollectionType type = BangumiCollectionType.wish,
      int epStatus = 0,
    }) {
      return BangumiLink(
        comicId: '1',
        sourceKey: 'source',
        subjectId: 2,
        subjectName: 'Name',
        subjectNameCn: '',
        seriesStatus: BangumiSeriesStatus.ongoing,
        totalEps: 10,
        totalVolumes: 0,
        collectionType: type,
        epStatus: epStatus,
        epFromTitle: true,
        updatedAt: DateTime(2026),
      );
    }

    test('returns null when the local copy already matches', () {
      expect(
        reconcileLink(
          link(type: BangumiCollectionType.doing, epStatus: 3),
          const BangumiUserCollection(
            type: BangumiCollectionType.doing,
            epStatus: 3,
          ),
        ),
        isNull,
      );
    });

    test('adopts the remote type and progress, including a lower progress', () {
      final updated = reconcileLink(
        link(type: BangumiCollectionType.doing, epStatus: 5),
        const BangumiUserCollection(
          type: BangumiCollectionType.onHold,
          epStatus: 2,
        ),
      );
      expect(updated, isNotNull);
      expect(updated!.collectionType, BangumiCollectionType.onHold);
      expect(updated.epStatus, 2);
      expect(updated.comicId, '1');
    });
  });

  group('JSON parsing', () {
    test('subject metadata and infobox', () {
      final subject = BangumiSubject.fromJson({
        'id': 34373,
        'name': 'NARUTO -ナルト-',
        'name_cn': '火影忍者',
        'platform': '漫画',
        'eps': 700,
        'volumes': 72,
        'series': true,
        'date': '2000-03-03',
        'images': {'grid': 'https://lain.bgm.tv/grid.jpg'},
        'infobox': [
          {'key': '结束', 'value': '2014-11-10'},
        ],
      });
      expect(subject.id, 34373);
      expect(subject.displayName, '火影忍者');
      expect(subject.eps, 700);
      expect(subject.volumes, 72);
      expect(subject.series, isTrue);
      expect(subject.cover, 'https://lain.bgm.tv/grid.jpg');
      expect(subject.coverLarge, 'https://lain.bgm.tv/grid.jpg');
      expect(subject.seriesStatus, BangumiSeriesStatus.completed);
    });

    test('search result pagination', () {
      final result = BangumiSearchResult.fromJson({
        'total': 3,
        'limit': 2,
        'offset': 0,
        'data': [
          {'id': 1, 'name': 'A'},
          {'id': 2, 'name': 'B'},
        ],
      });
      expect(result.items.length, 2);
      expect(result.total, 3);
      expect(result.hasMore, isTrue);

      final lastPage = BangumiSearchResult.fromJson({
        'total': 3,
        'limit': 2,
        'offset': 2,
        'data': [
          {'id': 3, 'name': 'C'},
        ],
      });
      expect(lastPage.hasMore, isFalse);
    });

    test('user avatar', () {
      final user = BangumiUser.fromJson({
        'username': 'bool',
        'nickname': 'Bool',
        'avatar': {
          'large': 'https://lain.bgm.tv/l.jpg',
          'medium': 'https://lain.bgm.tv/m.jpg',
          'small': 'https://lain.bgm.tv/s.jpg',
        },
      });
      expect(user.displayName, 'Bool');
      expect(user.avatar, 'https://lain.bgm.tv/l.jpg');

      final empty = BangumiUser.fromJson({'username': 'bool'});
      expect(empty.avatar, '');
    });

    test('user collection', () {
      final collection = BangumiUserCollection.fromJson({
        'type': 3,
        'ep_status': 12,
      });
      expect(collection.type, BangumiCollectionType.doing);
      expect(collection.epStatus, 12);
    });
  });

  group('BangumiManager auto sync', () {
    final manager = BangumiManager();
    late Database db;
    late _FakeBangumiClient client;

    const subject = BangumiSubject(
      id: 2,
      name: 'Name',
      nameCn: '',
      platform: '漫画',
      eps: 10,
      volumes: 0,
      series: true,
      date: '',
      cover: '',
      coverLarge: '',
      seriesStatus: BangumiSeriesStatus.ongoing,
    );

    const otherSubject = BangumiSubject(
      id: 3,
      name: 'Other',
      nameCn: '',
      platform: '漫画',
      eps: 10,
      volumes: 0,
      series: true,
      date: '',
      cover: '',
      coverLarge: '',
      seriesStatus: BangumiSeriesStatus.ongoing,
    );

    const volumeSubject = BangumiSubject(
      id: 4,
      name: 'Volumes',
      nameCn: '',
      platform: '漫画',
      eps: 0,
      volumes: 5,
      series: true,
      date: '',
      cover: '',
      coverLarge: '',
      seriesStatus: BangumiSeriesStatus.ongoing,
    );

    // No total episode count, so progress is sent uncapped.
    const longSubject = BangumiSubject(
      id: 5,
      name: 'Long',
      nameCn: '',
      platform: '漫画',
      eps: 0,
      volumes: 0,
      series: true,
      date: '',
      cover: '',
      coverLarge: '',
      seriesStatus: BangumiSeriesStatus.ongoing,
    );

    setUp(() {
      manager.resetForTest();
      db = sqlite3.openInMemory();
      manager.initForTest(db);
      client = _FakeBangumiClient();
      manager.clientFactory = (_) => client;
      appdata.settings['bangumiEnabled'] = true;
      appdata.settings['bangumiAutoSync'] = true;
      appdata.implicitData['bangumiToken'] = 'token';
    });

    tearDown(() {
      manager.resetForTest();
      db.dispose();
      HistoryManager().clearHistory();
      appdata.settings['bangumiEnabled'] = false;
      appdata.settings['bangumiAutoSync'] = true;
      appdata.implicitData.remove('bangumiToken');
    });

    Future<BangumiLink> link({
      BangumiCollectionType type = BangumiCollectionType.wish,
      int epStatus = 0,
    }) async {
      final saved = await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'local',
        subject: subject,
        type: type,
        epStatus: epStatus,
      );
      client.updates.clear();
      return saved;
    }

    History history(int ep) {
      return History.fromMap({
        'type': 0,
        'time': 0,
        'title': 'title',
        'subtitle': '',
        'cover': '',
        'ep': ep,
        'page': 1,
        'id': '1',
        'readEpisode': <String>[],
        'max_page': 1,
        'chapter_group': null,
      });
    }

    /// History for a comic loaded from a chapter source, not from local files.
    History sourceHistory(int ep, {String id = '1'}) {
      return History.fromMap({
        'type': 'Komiic'.hashCode,
        'time': 0,
        'title': 'title',
        'subtitle': '',
        'cover': '',
        'ep': ep,
        'page': 1,
        'id': id,
        'readEpisode': <String>[],
        'max_page': 1,
        'chapter_group': null,
      });
    }

    test('rejects writes after the database is unavailable', () async {
      manager.resetForTest();
      await expectLater(
        manager.linkAndSync(
          comicId: '1',
          sourceKey: 'local',
          subject: subject,
          type: BangumiCollectionType.wish,
          epStatus: 0,
        ),
        throwsA(isA<BangumiException>()),
      );
    });

    test('turns the master switch off when the token is gone', () async {
      appdata.implicitData.remove('bangumiToken');
      await manager.reconcileEnabled();
      expect(appdata.settings['bangumiEnabled'], isFalse);

      // A stored token is enough to keep an enabled switch enabled.
      appdata.implicitData['bangumiToken'] = 'token';
      await manager.setEnabled(true);
      await manager.reconcileEnabled();
      expect(appdata.settings['bangumiEnabled'], isTrue);
    });

    test('clearing the token turns the master switch off', () async {
      await manager.setToken('');
      expect(appdata.settings['bangumiEnabled'], isFalse);
    });

    test('does nothing while the master switch is off', () async {
      await link();
      appdata.settings['bangumiEnabled'] = false;
      await manager.autoSyncForTest(history(1));
      await Future<void>.delayed(Duration.zero);
      expect(client.updates, isEmpty);
    });

    test('does nothing while automatic sync is off', () async {
      await link();
      appdata.settings['bangumiAutoSync'] = false;
      await manager.autoSyncForTest(history(1));
      await Future<void>.delayed(Duration.zero);
      expect(client.updates, isEmpty);
    });

    test('does not send chapter progress for volume-only links', () async {
      final saved = await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'local',
        subject: volumeSubject,
        type: BangumiCollectionType.wish,
        epStatus: 5,
      );
      expect(saved.epStatus, 0);
      expect(client.updates.single.epStatus, isNull);
    });

    test('does not send progress when the collection is wish', () async {
      final saved = await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'local',
        subject: subject,
        type: BangumiCollectionType.wish,
        epStatus: 5,
      );
      expect(saved.epStatus, 0);
      expect(client.updates.single.epStatus, 0);
    });

    test('caps a new link to the subject length', () async {
      final saved = await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'local',
        subject: subject,
        type: BangumiCollectionType.doing,
        epStatus: 500,
      );

      expect(saved.epStatus, 10);
      expect(client.updates.single.epStatus, 10);
    });

    test('resets progress when switching a link to wish', () async {
      final saved = await link(type: BangumiCollectionType.doing, epStatus: 5);
      final updated = await manager.updateLink(
        saved,
        type: BangumiCollectionType.wish,
        epStatus: 5,
      );
      expect(updated.epStatus, 0);
      expect(client.updates.single.epStatus, 0);
    });

    test('does not resend unchanged fields on save', () async {
      final saved = await link(type: BangumiCollectionType.doing, epStatus: 5);
      await manager.updateLink(
        saved,
        type: BangumiCollectionType.doing,
        epStatus: 5,
      );
      expect(client.updates, isEmpty);
    });

    test('moves wish to doing and sends the new chapter', () async {
      await link();
      await manager.autoSyncForTest(history(1));
      await Future<void>.delayed(Duration.zero);
      expect(client.updates, hasLength(1));
      expect(client.updates.single.type, BangumiCollectionType.doing);
      expect(client.updates.single.epStatus, 1);
    });

    test('completes at the last chapter and caps progress', () async {
      await link(type: BangumiCollectionType.doing, epStatus: 9);
      await manager.autoSyncForTest(history(12));
      await Future<void>.delayed(Duration.zero);
      expect(client.updates.single.type, BangumiCollectionType.done);
      expect(client.updates.single.epStatus, 10);
    });

    test('skips on hold and dropped links', () async {
      for (final type in [
        BangumiCollectionType.onHold,
        BangumiCollectionType.dropped,
      ]) {
        await link(type: type);
        await manager.autoSyncForTest(history(1));
        await Future<void>.delayed(Duration.zero);
        expect(client.updates, isEmpty);
        await manager.removeLink(manager.linkOf('1', 'local')!);
      }
    });

    test('ignores a second trigger while one sync is in flight', () async {
      await link();
      final blocker = Completer<void>();
      client.blocker = blocker;
      await manager.autoSyncForTest(history(1));
      await manager.autoSyncForTest(history(1));
      expect(client.updates, hasLength(1));
      blocker.complete();
      await Future<void>.delayed(Duration.zero);
    });

    test(
      'does not overwrite a manual change made during the request',
      () async {
        final saved = await link();
        final blocker = Completer<void>();
        client.blocker = blocker;
        await manager.autoSyncForTest(history(1));
        expect(client.updates, hasLength(1));

        client.blocker = null;
        await manager.updateLink(
          saved,
          type: BangumiCollectionType.onHold,
          epStatus: 0,
        );
        blocker.complete();
        await pumpEventQueue();

        expect(client.updates, hasLength(3));
        expect(client.updates.last.type, BangumiCollectionType.onHold);
        expect(client.updates.last.epStatus, 0);

        final latest = manager.linkOf('1', 'local')!;
        expect(latest.collectionType, BangumiCollectionType.onHold);
        expect(latest.epStatus, 0);
      },
    );

    test('converges the remote when progress changes in flight', () async {
      final saved = await link(type: BangumiCollectionType.doing);
      final blocker = Completer<void>();
      client.blocker = blocker;
      await manager.autoSyncForTest(history(1));
      expect(client.updates, hasLength(1));

      client.blocker = null;
      await manager.updateLink(
        saved,
        type: BangumiCollectionType.doing,
        epStatus: 10,
      );
      blocker.complete();
      await pumpEventQueue();

      expect(client.updates, hasLength(3));
      expect(client.updates.last.type, isNull);
      expect(client.updates.last.epStatus, 10);
      expect(manager.linkOf('1', 'local')!.epStatus, 10);
    });

    test('skips automatic progress for volume-only entries', () async {
      await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'local',
        subject: volumeSubject,
        type: BangumiCollectionType.wish,
        epStatus: 0,
      );
      client.updates.clear();

      await manager.autoSyncForTest(history(1));
      await pumpEventQueue();

      expect(client.updates, isEmpty);
    });

    test('picks up progress written during an in-flight sync', () async {
      HistoryManager().clearHistory();
      HistoryManager().addHistory(history(1));
      await link();
      final blocker = Completer<void>();
      client.blocker = blocker;
      await manager.autoSyncForTest(history(1));
      expect(client.updates, hasLength(1));

      HistoryManager().addHistory(history(2));
      client.blocker = null;
      blocker.complete();
      await pumpEventQueue();

      expect(client.updates, hasLength(2));
      expect(client.updates.last.epStatus, 2);
      expect(manager.linkOf('1', 'local')!.epStatus, 2);
      HistoryManager().clearHistory();
    });

    test('drops a stale write after the comic is relinked', () async {
      final first = await link();
      final blocker = Completer<void>();
      client.blocker = blocker;
      await manager.autoSyncForTest(history(1));
      expect(client.updates, hasLength(1));

      client.blocker = null;
      await manager.removeLink(first);
      await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'local',
        subject: otherSubject,
        type: BangumiCollectionType.wish,
        epStatus: 0,
      );
      blocker.complete();
      await pumpEventQueue();

      expect(manager.linkOf('1', 'local')!.subjectId, 3);
    });

    test('turns the switch off and reports an auth failure', () async {
      await link();
      final failure = Completer<Object>();
      manager.onAutoSyncFailed = (_, _, error) => failure.complete(error);
      client.error = BangumiException(
        'Bangumi token is invalid or expired',
        kind: BangumiErrorKind.auth,
      );

      await manager.autoSyncForTest(history(1));
      expect(
        await failure.future.timeout(const Duration(seconds: 5)),
        isA<BangumiException>(),
      );
      expect(appdata.settings['bangumiEnabled'], isFalse);
    });

    test('keeps the switch on for a transient failure', () async {
      await link();
      final failure = Completer<Object>();
      manager.onAutoSyncFailed = (_, _, error) => failure.complete(error);
      client.error = BangumiException('network down');

      await manager.autoSyncForTest(history(1));
      expect(
        await failure.future.timeout(const Duration(seconds: 5)),
        isA<BangumiException>(),
      );
      expect(appdata.settings['bangumiEnabled'], isTrue);
    });

    test('disables the master switch only for auth errors', () async {
      await manager.disableForAuthError(BangumiException('network down'));
      expect(appdata.settings['bangumiEnabled'], isTrue);

      await manager.disableForAuthError(
        BangumiException(
          'Bangumi token is invalid or expired',
          kind: BangumiErrorKind.auth,
        ),
      );
      expect(appdata.settings['bangumiEnabled'], isFalse);
    });

    test('syncFromRemote overwrites the local type and progress', () async {
      final saved = await link(type: BangumiCollectionType.doing, epStatus: 5);
      final updated = await manager.syncFromRemote(
        saved,
        const BangumiUserCollection(
          type: BangumiCollectionType.onHold,
          epStatus: 2,
        ),
      );
      expect(updated.collectionType, BangumiCollectionType.onHold);
      expect(updated.epStatus, 2);
      expect(
        manager.linkOf('1', 'local')!.collectionType,
        BangumiCollectionType.onHold,
      );
    });

    test(
      'refreshMetadata keeps progress written after the link was read',
      () async {
        final saved = await link(
          type: BangumiCollectionType.doing,
          epStatus: 1,
        );
        await manager.updateLink(
          saved,
          type: BangumiCollectionType.doing,
          epStatus: 5,
        );

        final refreshed = await manager.refreshMetadata(saved, subject);

        expect(refreshed.epStatus, 5);
        expect(manager.linkOf('1', 'local')!.epStatus, 5);
      },
    );

    test('refreshMetadata skips an unchanged subject', () async {
      final saved = await link(type: BangumiCollectionType.doing, epStatus: 5);
      var notified = 0;
      void listener() => notified++;
      manager.addListener(listener);
      addTearDown(() => manager.removeListener(listener));

      final refreshed = await manager.refreshMetadata(saved, subject);

      expect(notified, 0);
      expect(refreshed.totalEps, saved.totalEps);
      expect(refreshed.epStatus, saved.epStatus);
    });

    test('does not resurrect a link removed while loading', () async {
      final saved = await link(type: BangumiCollectionType.doing, epStatus: 5);
      await manager.removeLink(saved);

      await manager.refreshMetadata(saved, subject);
      await manager.syncFromRemote(
        saved,
        const BangumiUserCollection(
          type: BangumiCollectionType.onHold,
          epStatus: 2,
        ),
      );

      expect(manager.linkOf('1', 'local'), isNull);
    });

    test('localProgress uses the matching history source', () {
      HistoryManager().clearHistory();
      HistoryManager().addHistory(history(1));
      HistoryManager().addHistory(
        History.fromMap({
          'type': 1,
          'time': 0,
          'title': 'title',
          'subtitle': '',
          'cover': '',
          'ep': 7,
          'page': 1,
          'id': '1',
          'readEpisode': <String>[],
          'max_page': 1,
          'chapter_group': null,
        }),
      );
      expect(manager.localProgress('1', 'local'), 1);
      HistoryManager().clearHistory();
    });

    test('reuses the client until the token changes', () {
      var created = 0;
      manager.clientFactory = (_) {
        created++;
        return _FakeBangumiClient();
      };
      final first = manager.client;
      expect(identical(manager.client, first), isTrue);
      expect(created, 1);

      appdata.implicitData['bangumiToken'] = 'other';
      expect(identical(manager.client, first), isFalse);
      expect(created, 2);
    });

    test('rebases progress that was stored as a chapter index', () async {
      final saved = await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'Komiic',
        subject: longSubject,
        type: BangumiCollectionType.doing,
        epStatus: 103,
      );
      expect(saved.epFromTitle, isFalse);
      manager.chapterLoader = (_) async => ComicChapters({
        for (var i = 1; i <= 60; i++) '$i': '第$i话',
        '61': '第72.2话',
      });
      client.updates.clear();

      await manager.autoSyncForTest(sourceHistory(61));
      await pumpEventQueue();

      expect(client.updates.single.epStatus, 72);
      final latest = manager.linkOf('1', 'Komiic')!;
      expect(latest.epStatus, 72);
      expect(latest.epFromTitle, isTrue);
    });

    test('adds the chapter-title flag to an existing database', () {
      manager.resetForTest();
      final oldDb = sqlite3.openInMemory();
      addTearDown(oldDb.dispose);
      oldDb.execute('''
        CREATE TABLE bangumi_links (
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
      ''');
      oldDb.execute(
        'INSERT INTO bangumi_links VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);',
        ['1', 'Komiic', 2, 'Name', '', 1, 10, 0, 3, 103, 0],
      );

      manager.initForTest(oldDb);

      final link = manager.linkOf('1', 'Komiic')!;
      expect(link.epStatus, 103);
      expect(link.epFromTitle, isFalse);
    });

    test('corrects a remote index adopted by a new link', () async {
      // manualSyncProgress keeps the remote value but marks the link legacy.
      await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'Komiic',
        subject: longSubject,
        type: BangumiCollectionType.doing,
        epStatus: 103,
      );
      manager.chapterLoader = (_) async => ComicChapters({
        for (var i = 1; i <= 60; i++) '$i': '第$i话',
        '61': '第72.2话',
      });
      client.updates.clear();

      await manager.autoSyncForTest(sourceHistory(61));
      await pumpEventQueue();

      expect(client.updates.single.epStatus, 72);
      expect(manager.linkOf('1', 'Komiic')!.epStatus, 72);
    });

    test('never sends lower progress for a title-based link', () async {
      await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'Komiic',
        subject: longSubject,
        type: BangumiCollectionType.doing,
        epStatus: 80,
        epFromTitle: true,
      );
      manager.chapterLoader = (_) async =>
          ComicChapters({for (var i = 1; i <= 60; i++) '$i': '第$i话'});
      client.updates.clear();

      await manager.autoSyncForTest(sourceHistory(60));
      await pumpEventQueue();

      expect(client.updates, isEmpty);
      expect(manager.linkOf('1', 'Komiic')!.epStatus, 80);
    });

    test('ignores a fallback index against a title-based link', () async {
      await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'Komiic',
        subject: longSubject,
        type: BangumiCollectionType.doing,
        epStatus: 72,
        epFromTitle: true,
      );
      manager.chapterLoader = (_) async => null;
      client.updates.clear();

      await manager.autoSyncForTest(sourceHistory(103));
      await pumpEventQueue();

      expect(client.updates, isEmpty);
      final latest = manager.linkOf('1', 'Komiic')!;
      expect(latest.epStatus, 72);
      expect(latest.epFromTitle, isTrue);
    });

    test('keeps the stored progress for local files', () async {
      await link(type: BangumiCollectionType.doing, epStatus: 10);
      client.updates.clear();

      await manager.autoSyncForTest(history(5));
      await pumpEventQueue();

      expect(client.updates, isEmpty);
    });

    test('does not load chapters before any progress', () async {
      await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'Komiic',
        subject: longSubject,
        type: BangumiCollectionType.doing,
        epStatus: 0,
      );
      var loads = 0;
      manager.chapterLoader = (_) async {
        loads++;
        return ComicChapters({'a': '第1话'});
      };
      client.updates.clear();

      await manager.autoSyncForTest(sourceHistory(0));
      await pumpEventQueue();

      expect(loads, 0);
      expect(client.updates, isEmpty);
    });

    test('does not complete a subject from a dated title', () async {
      await manager.linkAndSync(
        comicId: '1',
        sourceKey: 'Komiic',
        subject: subject,
        type: BangumiCollectionType.doing,
        epStatus: 9,
        epFromTitle: true,
      );
      manager.chapterLoader = (_) async => ComicChapters({
        for (var i = 1; i <= 9; i++) '$i': '第$i话',
        '10': '2023.10.1',
        '11': '第10话',
      });
      client.updates.clear();

      await manager.autoSyncForTest(sourceHistory(10));
      await pumpEventQueue();

      expect(client.updates, isEmpty);
      expect(
        manager.linkOf('1', 'Komiic')!.collectionType,
        BangumiCollectionType.doing,
      );
    });

    test('caches chapter lists and merges concurrent loads', () async {
      HistoryManager().clearHistory();
      HistoryManager().addHistory(sourceHistory(1));
      var loads = 0;
      final gate = Completer<void>();
      manager.chapterLoader = (_) async {
        loads++;
        await gate.future;
        return ComicChapters({'a': '第42话'});
      };

      final first = manager.localEpisodeProgress('1', 'Komiic');
      final second = manager.localEpisodeProgress('1', 'Komiic');
      gate.complete();

      expect((await first).ep, 42);
      expect((await second).ep, 42);
      expect((await manager.localEpisodeProgress('1', 'Komiic')).ep, 42);
      expect(loads, 1);
      HistoryManager().clearHistory();
    });

    test('keeps a repeatedly read comic in the chapter cache', () async {
      HistoryManager().clearHistory();
      final ids = [for (var i = 0; i < 33; i++) 'comic$i'];
      for (final id in ids) {
        HistoryManager().addHistory(sourceHistory(1, id: id));
      }
      final loads = <String, int>{};
      manager.chapterLoader = (history) async {
        loads.update(history.id, (value) => value + 1, ifAbsent: () => 1);
        return ComicChapters({'a': '第1话'});
      };

      for (final id in ids.take(32)) {
        await manager.localEpisodeProgress(id, 'Komiic');
      }
      // Touch the first comic so it is no longer the oldest entry.
      await manager.localEpisodeProgress(ids.first, 'Komiic');
      await manager.localEpisodeProgress(ids.last, 'Komiic');
      expect(loads[ids.last], 1);

      await manager.localEpisodeProgress(ids.first, 'Komiic');
      expect(loads[ids.first], 1);
      await manager.localEpisodeProgress(ids[1], 'Komiic');
      expect(loads[ids[1]], 2);
    });

    test('retries a failed chapter load instead of reusing it', () async {
      HistoryManager().clearHistory();
      HistoryManager().addHistory(sourceHistory(1));
      BangumiManager.chapterFailureCacheDuration = Duration.zero;
      var loads = 0;
      manager.chapterLoader = (_) async {
        loads++;
        return loads == 1 ? null : ComicChapters({'a': '第42话'});
      };

      expect((await manager.localEpisodeProgress('1', 'Komiic')).ep, 1);
      expect((await manager.localEpisodeProgress('1', 'Komiic')).ep, 42);
      expect(loads, 2);
      HistoryManager().clearHistory();
    });

    test('only syncs the history that changed', () async {
      HistoryManager().clearHistory();
      HistoryManager().addHistory(sourceHistory(1, id: '7'));
      HistoryManager().addHistory(sourceHistory(1, id: '8'));
      for (final id in ['7', '8']) {
        await manager.linkAndSync(
          comicId: id,
          sourceKey: 'Komiic',
          subject: longSubject,
          type: BangumiCollectionType.doing,
          epStatus: 0,
        );
      }
      var loads = 0;
      manager.chapterLoader = (_) async {
        loads++;
        return ComicChapters({'a': '第1话'});
      };

      manager.historyChangedForTest();
      await pumpEventQueue();
      expect(loads, 2);

      manager.expireChapterCacheForTest();
      manager.historyChangedForTest();
      await pumpEventQueue();
      expect(loads, 2);

      manager.expireChapterCacheForTest();
      HistoryManager().addHistory(sourceHistory(2, id: '8'));
      manager.historyChangedForTest();
      await pumpEventQueue();
      expect(loads, 3);
      HistoryManager().clearHistory();
    });
  });
}

class _FakeBangumiClient extends BangumiClient {
  _FakeBangumiClient() : super('token');

  final updates = <_FakeUpdate>[];
  Completer<void>? blocker;
  Object? error;

  @override
  Future<void> updateCollection(
    int subjectId, {
    BangumiCollectionType? type,
    int? epStatus,
    int? volStatus,
  }) async {
    if (type == null && epStatus == null && volStatus == null) {
      return;
    }
    updates.add(_FakeUpdate(type, epStatus));
    final failure = error;
    if (failure != null) {
      throw failure;
    }
    final waitFor = blocker;
    if (waitFor != null) {
      await waitFor.future;
    }
  }
}

class _FakeUpdate {
  const _FakeUpdate(this.type, this.epStatus);

  final BangumiCollectionType? type;
  final int? epStatus;
}
