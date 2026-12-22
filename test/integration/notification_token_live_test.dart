import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lumi_learn_app/application/services/notif_service.dart';
import 'package:lumi_learn_app/notifications/notification_token_coordinator.dart';

const origin = String.fromEnvironment('LUMI_ISOLATED_TEST_ORIGIN');
void main() {
  test(
    'actual client token coordinator talks to local backend and isolated Firestore',
    () async {
      expect(Uri.parse(origin).host, '127.0.0.1');
      final transport = NotifService(origin: origin);
      String? current = 'fixture-a';
      String token = 'synthetic-device';
      Future<http.Response> request(
        String method,
        String path,
        String uid, [
        Map<String, dynamic>? body,
      ]) async {
        final req = http.Request(method, Uri.parse('$origin$path'))
          ..headers.addAll({
            'Authorization': 'Bearer $uid',
            'Content-Type': 'application/json',
          });
        if (body != null) req.body = jsonEncode(body);
        return http.Response.fromStream(await req.send());
      }

      Future<Map<String, dynamic>> profile(String uid) async {
        final res = await request('GET', '/users/$uid', uid);
        expect(res.statusCode, 200, reason: res.body);
        return jsonDecode(res.body)['user'] as Map<String, dynamic>;
      }

      final c = NotificationTokenCoordinator(
        currentUid: () => current,
        idTokenFor: (uid) async => uid,
        deviceToken: () async => token,
        link: transport.sendFcmTokenToServer,
        unlink: transport.removeFcmTokenFromServer,
        invalidateDeviceToken: () async {},
        retryDelays: const [Duration.zero],
      );
      c.authChanged('fixture-a');
      await c.refreshed(token);
      expect(
        (await request('GET', '/users/fixture-a', 'fixture-a')).statusCode,
        404,
      );
      expect(
        (await request('POST', '/users/me', 'fixture-a', {
          'name': 'Synthetic A',
        })).statusCode,
        200,
      );
      await c.profileReady('fixture-a');
      expect((await profile('fixture-a'))['fcmToken'], token);
      await c.signingOut('fixture-a');
      expect((await profile('fixture-a'))['fcmToken'], isNull);
      current = 'fixture-b';
      c.authChanged(current);
      expect(
        (await request('POST', '/users/me', 'fixture-b', {
          'name': 'Synthetic B',
        })).statusCode,
        200,
      );
      await c.profileReady('fixture-b');
      expect((await profile('fixture-b'))['fcmToken'], token);
      token = 'rotated-device';
      await c.refreshed(token);
      expect((await profile('fixture-b'))['fcmToken'], token);
      // Simulate stale old device logout; backend must keep the rotated token.
      expect(
        await transport.removeFcmTokenFromServer(
          'fixture-b',
          'synthetic-device',
        ),
        isTrue,
      );
      expect((await profile('fixture-b'))['fcmToken'], token);
      await c.signingOut('fixture-b');
      expect((await profile('fixture-b'))['fcmToken'], isNull);
    },
    skip: origin.isEmpty
        ? 'Pass a loopback isolated test backend with --dart-define=LUMI_ISOLATED_TEST_ORIGIN'
        : false,
  );
}
