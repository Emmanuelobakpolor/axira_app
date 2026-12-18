import 'dart:convert';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../firebase_options.dart';
import 'auth_service.dart';

class AppNotification {
  final String id;
  final String title;
  final String body;
  final String type;
  final DateTime createdAt;
  bool isRead;

  AppNotification({
    required this.id,
    required this.title,
    required this.body,
    required this.type,
    required this.createdAt,
    this.isRead = false,
  });

  factory AppNotification.fromRemoteMessage(RemoteMessage message) {
    final data = message.data;
    final title = message.notification?.title ?? data['title'] ?? 'Axira update';
    final body = message.notification?.body ?? data['body'] ?? 'You have a new update.';
    final type = data['type'] ?? 'general';

    return AppNotification(
      // Prefer the backend's id so this matches the row from notifications/me/.
      id: data['notification_id']?.toString() ??
          message.messageId ??
          DateTime.now().microsecondsSinceEpoch.toString(),
      title: title,
      body: body,
      type: type,
      createdAt: DateTime.now(),
      isRead: false,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'body': body,
        'type': type,
        'createdAt': createdAt.toIso8601String(),
        'isRead': isRead,
      };

  factory AppNotification.fromJson(Map<String, dynamic> json) => AppNotification(
        id: json['id'] as String? ?? DateTime.now().microsecondsSinceEpoch.toString(),
        title: json['title'] as String? ?? 'Axira update',
        body: json['body'] as String? ?? '',
        type: json['type'] as String? ?? 'general',
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
        isRead: json['isRead'] as bool? ?? false,
      );
}

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  await NotificationService.instance.handleIncomingRemoteMessage(message);
}

const _kBaseUrl = 'https://web-production-b557d.up.railway.app/api';

class RemoteNotificationPayload {
  final String title;
  final String body;
  final String type;

  RemoteNotificationPayload({
    required this.title,
    required this.body,
    required this.type,
  });
}

class NotificationService {
  static final NotificationService _instance = NotificationService._internal();
  factory NotificationService() => _instance;
  NotificationService._internal();

  static NotificationService get instance => _instance;

  static const String _storageKey = 'axira_notifications';
  static const String _fcmTokenKey = 'axira_fcm_token';
  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'axira_broadcasts',
    'Axira broadcasts',
    description: 'Important announcements and updates from Axira',
    importance: Importance.high,
  );

  final FirebaseMessaging _messaging = FirebaseMessaging.instance;
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  final ValueNotifier<int> unreadCount = ValueNotifier<int>(0);

  Future<void> initialize() async {
    await _initializeLocalNotifications();

    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp();
      }
    } catch (e) {
      debugPrint('Firebase initialization failed: $e');
    }

    try {
      final settings = await _messaging.requestPermission(
        alert: true,
        announcement: false,
        badge: true,
        carPlay: false,
        criticalAlert: false,
        provisional: false,
        sound: true,
      );

      debugPrint('Notification permission: ${settings.authorizationStatus}');
    } catch (e) {
      debugPrint('Notification permission request failed: $e');
    }

    // The token is sent to the backend by registerDeviceToken(), which runs
    // once the user is signed in — at this point there may be no session yet.
    _messaging.onTokenRefresh.listen((token) => registerDeviceToken(token: token));

    FirebaseMessaging.onMessage.listen((message) async {
      await handleIncomingRemoteMessage(message);
      await _showForegroundNotification(message);
    });

    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      debugPrint('Notification opened: ${message.data}');
    });

    final initialMessage = await _messaging.getInitialMessage();
    if (initialMessage != null) {
      await handleIncomingRemoteMessage(initialMessage, fromInitialLaunch: true);
    }

    await refreshUnreadCount();
  }

  Future<void> _initializeLocalNotifications() async {
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const ios = DarwinInitializationSettings();
    await _localNotifications.initialize(
      settings: const InitializationSettings(android: android, iOS: ios),
    );

    await _localNotifications
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(_channel);
  }

  Future<void> _showForegroundNotification(RemoteMessage message) async {
    final data = message.data;
    final title = message.notification?.title ?? data['title']?.toString() ?? 'Axira update';
    final body = message.notification?.body ?? data['body']?.toString() ?? 'You have a new update.';

    await _localNotifications.show(
      id: DateTime.now().millisecondsSinceEpoch.remainder(1 << 31),
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'axira_broadcasts',
          'Axira broadcasts',
          channelDescription: 'Important announcements and updates from Axira',
          importance: Importance.high,
          priority: Priority.high,
        ),
        iOS: DarwinNotificationDetails(),
      ),
    );
  }

  /// Sends an authenticated request, refreshing the access token once on 401.
  Future<http.Response> _authed(
    Future<http.Response> Function(Map<String, String> headers) send,
  ) async {
    var res = await send(await AuthService.authHeaders());
    if (res.statusCode == 401) {
      await AuthService.refreshAccessToken();
      res = await send(await AuthService.authHeaders());
    }
    return res;
  }

  /// Links this device's FCM token to the signed-in user so broadcasts reach
  /// it. Call after sign-in / sign-up and whenever the dashboard opens.
  Future<void> registerDeviceToken({String? token}) async {
    try {
      token ??= await _messaging.getToken();
      if (token == null) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_fcmTokenKey, token);

      final res = await _authed((headers) => http.post(
            Uri.parse('$_kBaseUrl/notifications/device-token/'),
            headers: headers,
            body: jsonEncode({'token': token}),
          ));
      debugPrint('Device token registration: ${res.statusCode} ${res.body}');
    } catch (e) {
      debugPrint('Could not register FCM token to backend: $e');
    }
  }

  /// Detaches this device from the user and clears their local notifications.
  /// Call before the session is cleared on logout.
  Future<void> unregisterDeviceToken() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(_fcmTokenKey);
    try {
      if (token != null) {
        await http.delete(
          Uri.parse('$_kBaseUrl/notifications/device-token/'),
          headers: await AuthService.authHeaders(),
          body: jsonEncode({'token': token}),
        );
      }
    } catch (_) {}
    await prefs.remove(_storageKey);
    unreadCount.value = 0;
  }

  Future<List<AppNotification>> fetchServerNotifications() async {
    try {
      final res = await _authed((headers) => http.get(
            Uri.parse('$_kBaseUrl/notifications/me/'),
            headers: headers,
          ));
      if (res.statusCode != 200) {
        return const <AppNotification>[];
      }

      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final items = body['notifications'] as List? ?? const [];
      final notifications = items
          .map((e) => AppNotification(
                id: (e['id'] ?? DateTime.now().microsecondsSinceEpoch.toString()).toString(),
                title: e['title']?.toString() ?? 'Axira update',
                body: e['body']?.toString() ?? '',
                type: e['type']?.toString() ?? 'general',
                createdAt: DateTime.tryParse(e['created_at']?.toString() ?? '') ?? DateTime.now(),
                isRead: false,
              ))
          .toList();

      final local = await getNotifications();
      final merged = [...notifications, ...local];
      final unique = <String, AppNotification>{};
      for (final item in merged) {
        unique[item.id] = item;
      }

      final finalList = unique.values.toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _storageKey,
        finalList.map((item) => jsonEncode(item.toJson())).toList(),
      );
      await refreshUnreadCount();
      return finalList;
    } catch (_) {
      final notifications = await getNotifications();
      await refreshUnreadCount();
      return notifications;
    }
  }

  Future<void> handleIncomingRemoteMessage(
    RemoteMessage message, {
    bool fromInitialLaunch = false,
  }) async {
    final notification = AppNotification.fromRemoteMessage(message);
    await saveNotification(notification);

    if (fromInitialLaunch) {
      debugPrint('App launched from push notification: ${message.data}');
    }
  }

  Future<void> saveNotification(AppNotification notification) async {
    final prefs = await SharedPreferences.getInstance();
    final notifications = await getNotifications();

    final existing = notifications.where((item) => item.id == notification.id).toList();
    if (existing.isNotEmpty) {
      return;
    }

    final updated = [notification, ...notifications];
    final encoded = updated
        .take(100)
        .map((item) => jsonEncode(item.toJson()))
        .toList();
    await prefs.setStringList(_storageKey, encoded);
    await refreshUnreadCount();
  }

  Future<List<AppNotification>> getNotifications() async {
    final prefs = await SharedPreferences.getInstance();
    // Pushes received while the app was in the background are saved by a
    // separate isolate; reload so this isolate's cache sees them.
    await prefs.reload();
    final raw = prefs.getStringList(_storageKey) ?? const <String>[];
    final notifications = raw
        .map((item) => AppNotification.fromJson(jsonDecode(item) as Map<String, dynamic>))
        .toList();
    notifications.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return notifications;
  }

  Future<void> markAsRead(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final list = await getNotifications();
    final updated = list.map((item) {
      if (item.id == id) item.isRead = true;
      return item;
    }).toList();

    await prefs.setStringList(
      _storageKey,
      updated.map((item) => jsonEncode(item.toJson())).toList(),
    );
    await refreshUnreadCount();
  }

  Future<void> markAllRead() async {
    final prefs = await SharedPreferences.getInstance();
    final items = await getNotifications();
    final updated = items.map((item) {
      item.isRead = true;
      return item;
    }).toList();

    await prefs.setStringList(
      _storageKey,
      updated.map((item) => jsonEncode(item.toJson())).toList(),
    );
    await refreshUnreadCount();
  }

  Future<void> addManualNotification({
    required String title,
    required String body,
    String type = 'general',
  }) async {
    await saveNotification(
      AppNotification(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        title: title,
        body: body,
        type: type,
        createdAt: DateTime.now(),
      ),
    );
  }

  Future<void> refreshUnreadCount() async {
    final notifications = await getNotifications();
    unreadCount.value = notifications.where((item) => !item.isRead).length;
  }

  static Future<int> getUnreadCount() async {
    final notifications = await instance.getNotifications();
    return notifications.where((item) => !item.isRead).length;
  }
}
