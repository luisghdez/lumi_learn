import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:lumi_learn_app/application/services/api_config.dart';

class NotifService {
  NotifService({String? origin, http.Client Function()? clientFactory})
    : _origin = origin ?? ApiConfig.origin,
      _clientFactory = clientFactory ?? http.Client.new;

  final String _origin;
  final http.Client Function() _clientFactory;

  Future<bool> sendFcmTokenToServer(String idToken, String token) =>
      _write(idToken, token, remove: false);

  Future<bool> removeFcmTokenFromServer(String idToken, String token) =>
      _write(idToken, token, remove: true);

  Future<bool> _write(
    String idToken,
    String token, {
    required bool remove,
  }) async {
    final client = _clientFactory();
    try {
      final request =
          http.Request(
              remove ? 'DELETE' : 'PATCH',
              Uri.parse('$_origin/users/token'),
            )
            ..headers.addAll({
              'Authorization': 'Bearer $idToken',
              'Content-Type': 'application/json',
            })
            ..body = jsonEncode({'fcmToken': token});
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 4));
      await response.stream.drain<void>().timeout(const Duration(seconds: 4));
      return response.statusCode >= 200 && response.statusCode < 300;
    } finally {
      client.close();
    }
  }
}
