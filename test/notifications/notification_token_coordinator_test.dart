import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumi_learn_app/notifications/notification_token_coordinator.dart';

void main() {
  late String? uid;
  late String token;
  late List<String> operations;
  late NotificationTokenCoordinator coordinator;
  setUp(() {
    uid = 'a';
    token = 'device';
    operations = [];
    coordinator = NotificationTokenCoordinator(
      currentUid: () => uid,
      idTokenFor: (u) async => 'auth-$u',
      deviceToken: () async => token,
      link: (auth, device) async {
        operations.add('link:$auth:$device');
        return true;
      },
      unlink: (auth, device) async {
        operations.add('unlink:$auth:$device');
        return true;
      },
      invalidateDeviceToken: () async {
        operations.add('invalidate');
      },
      retryDelays: const [Duration.zero],
    );
  });
  test('auth before backend profile cannot upload; profile-ready uploads exactly once', () async {
    coordinator.authChanged('a');
    await coordinator.refreshed(token);
    expect(operations, isEmpty);
    await coordinator.profileReady('a');
    await coordinator.profileReady('a');
    expect(operations, ['link:auth-a:device']);
    token = 'rotated';
    await coordinator.refreshed(token);
    expect(operations.last, 'link:auth-a:rotated');
  });
  test(
    'logout invalidates token and ignores refresh until next profile is ready',
    () async {
      coordinator.authChanged('a');
      await coordinator.profileReady('a');
      await coordinator.signingOut('a');
      await coordinator.refreshed('new-token');
      expect(operations, [
        'link:auth-a:device',
        'unlink:auth-a:device',
        'invalidate',
      ]);
      uid = 'b';
      token = 'new-token';
      coordinator.authChanged('b');
      await coordinator.profileReady('a'); // stale callback
      await coordinator.profileReady('b');
      expect(operations.last, 'link:auth-b:new-token');
    },
  );
  test(
    'failed upload retries; failed logout still invalidates token',
    () async {
      var attempts = 0;
      coordinator = NotificationTokenCoordinator(
        currentUid: () => uid,
        idTokenFor: (u) async => 'auth-$u',
        deviceToken: () async => token,
        link: (a, t) async {
          attempts++;
          return attempts == 2;
        },
        unlink: (a, t) async {
          throw StateError('offline');
        },
        invalidateDeviceToken: () async {
          operations.add('invalidate');
        },
        retryDelays: const [Duration.zero],
      );
      coordinator.authChanged('a');
      await coordinator.profileReady('a');
      expect(attempts, 2);
      await coordinator.signingOut('a');
      expect(operations, ['invalidate']);
    },
  );
  test(
    'in-flight old registration settles before logout and new registration',
    () async {
      final start = Completer<void>(), finish = Completer<bool>();
      coordinator = NotificationTokenCoordinator(
        currentUid: () => uid,
        idTokenFor: (u) async => 'auth-$u',
        deviceToken: () async => token,
        link: (auth, device) async {
          operations.add('link:$auth:$device');
          if (auth == 'auth-a') {
            start.complete();
            return finish.future;
          }
          return true;
        },
        unlink: (a, t) async {
          operations.add('unlink:$a:$t');
          return true;
        },
        invalidateDeviceToken: () async {
          operations.add('invalidate');
        },
        retryDelays: const [],
      );
      coordinator.authChanged('a');
      final first = coordinator.profileReady('a');
      await start.future;
      final logout = coordinator.signingOut('a');
      final stale = coordinator.refreshed('stale');
      finish.complete(true);
      await first;
      await logout;
      await stale;
      uid = 'b';
      token = 'other';
      coordinator.authChanged('b');
      await coordinator.profileReady('b');
      expect(operations, [
        'link:auth-a:device',
        'unlink:auth-a:device',
        'invalidate',
        'link:auth-b:other',
      ]);
    },
  );
  test('switch while fetching ID token never sends stale user token', () async {
    final started = Completer<void>(), auth = Completer<String?>();
    coordinator = NotificationTokenCoordinator(
      currentUid: () => uid,
      idTokenFor: (u) async {
        if (u == 'a') {
          started.complete();
          return auth.future;
        }
        return 'auth-$u';
      },
      deviceToken: () async => token,
      link: (a, t) async {
        operations.add('link:$a:$t');
        return true;
      },
      unlink: (a, t) async => true,
      invalidateDeviceToken: () async {},
      retryDelays: const [],
    );
    coordinator.authChanged('a');
    final old = coordinator.profileReady('a');
    await started.future;
    uid = 'b';
    coordinator.authChanged('b');
    final next = coordinator.profileReady('b');
    auth.complete('auth-a');
    await old;
    await next;
    expect(operations, ['link:auth-b:device']);
  });
}
