import 'dart:async';

typedef TokenWrite = Future<bool> Function(String idToken, String deviceToken);

/// Serializes registration, refresh and logout for one device. The captured
/// Firebase ID token always belongs to the session that initiated the write.
class NotificationTokenCoordinator {
  NotificationTokenCoordinator({
    required this.currentUid,
    required this.idTokenFor,
    required this.deviceToken,
    required this.link,
    required this.unlink,
    required this.invalidateDeviceToken,
    this.retryDelays = const [
      Duration(milliseconds: 250),
      Duration(seconds: 1),
    ],
    this.operationTimeout = const Duration(seconds: 4),
    this.onError,
  });

  final String? Function() currentUid;
  final Future<String?> Function(String uid) idTokenFor;
  final Future<String?> Function() deviceToken;
  final TokenWrite link;
  final TokenWrite unlink;
  final Future<void> Function() invalidateDeviceToken;
  final List<Duration> retryDelays;
  final Duration operationTimeout;
  final void Function(Object error)? onError;

  Future<void> _tail = Future.value();
  int _epoch = 0;
  String? _uid;
  bool _ready = false;
  String? _linkedToken;
  String? _attemptedToken;

  void authChanged(String? uid) {
    if (_uid == uid) return;
    _epoch++;
    _uid = uid;
    _ready = false;
    _linkedToken = null;
    _attemptedToken = null;
  }

  bool _active(String uid, int epoch) =>
      _ready && _uid == uid && _epoch == epoch && currentUid() == uid;

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _tail.then((_) => task()).catchError((Object error) {
      onError?.call(error);
    });
    _tail = next;
    return next;
  }

  /// Called only after the user's backend profile exists.
  Future<void> profileReady(String uid) {
    if (_uid != uid || currentUid() != uid) return Future.value();
    _ready = true;
    return _register(uid, _epoch);
  }

  Future<void> refreshed(String token) {
    final uid = _uid;
    if (uid == null || !_active(uid, _epoch)) return Future.value();
    return _register(uid, _epoch, token: token);
  }

  Future<void> _register(String uid, int epoch, {String? token}) {
    return _enqueue(() async {
      for (var attempt = 0; attempt <= retryDelays.length; attempt++) {
        if (!_active(uid, epoch)) return;
        try {
          final value = token ?? await deviceToken().timeout(operationTimeout);
          if (value == null || value.isEmpty || !_active(uid, epoch)) return;
          if (_linkedToken == value) return;
          final auth = await idTokenFor(uid).timeout(operationTimeout);
          if (auth == null || !_active(uid, epoch)) return;
          _attemptedToken = value;
          final success = await link(auth, value).timeout(operationTimeout);
          if (success) {
            if (_active(uid, epoch)) _linkedToken = value;
            return;
          }
        } catch (error) {
          onError?.call(error);
        }
        if (!_active(uid, epoch)) return;
        if (attempt < retryDelays.length)
          await Future<void>.delayed(retryDelays[attempt]);
      }
    });
  }

  /// Called before Firebase sign-out. Cancel pending registration immediately,
  /// then let any in-flight write finish before unlinking. Invalidate the local
  /// device token as defense in depth if the server is unreachable or old.
  Future<void> signingOut(String uid) {
    final previousToken = _uid == uid ? _linkedToken : null;
    final attemptedToken = _uid == uid ? _attemptedToken : null;
    authChanged(null);
    final cleanup = _enqueue(() async {
      if (currentUid() != uid) return;
      try {
        final auth = await idTokenFor(uid).timeout(operationTimeout);
        final latest = await deviceToken().timeout(operationTimeout);
        if (auth != null && currentUid() == uid) {
          for (final token in {
            previousToken,
            attemptedToken,
            latest,
          }.whereType<String>()) {
            if (token.isNotEmpty)
              await unlink(auth, token).timeout(operationTimeout);
          }
        }
      } catch (error) {
        onError?.call(error);
      } finally {
        if (currentUid() == uid || currentUid() == null) {
          try {
            await invalidateDeviceToken().timeout(operationTimeout);
          } catch (error) {
            onError?.call(error);
          }
        }
      }
    });
    // Do not trap the user in their account on a networking/plugin failure.
    return cleanup.timeout(const Duration(seconds: 8), onTimeout: () {});
  }
}
