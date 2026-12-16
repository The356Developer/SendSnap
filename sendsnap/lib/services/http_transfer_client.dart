import 'dart:async';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../models/air_session.dart';
import '../models/device.dart';
import '../models/transfer.dart';

class HttpTransferClient {
  Dio _dio = _createTransferDio();
  Dio _pingDio = _createPingDio();

  static Dio _createTransferDio() => Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(minutes: 60), // Allow long transfers
        sendTimeout: const Duration(minutes: 60),
      ));

  static Dio _createPingDio() => Dio(BaseOptions(
        connectTimeout: const Duration(milliseconds: 1200),
        receiveTimeout: const Duration(milliseconds: 1200),
        sendTimeout: const Duration(milliseconds: 1200),
      ));

  /// Flushes pooled HTTP sockets after a network route switch (LAN <-> Direct Wi-Fi / Hotspot)
  /// so subsequent requests never hang on dead keep-alive connections.
  void resetConnections() {
    try {
      _dio.close(force: true);
    } catch (_) {}
    try {
      _pingDio.close(force: true);
    } catch (_) {}
    _dio = _createTransferDio();
    _pingDio = _createPingDio();
  }

  /// Fast raw TCP reachability probe before doing HTTP `/api/v1/info`.
  /// Fails within [connectTimeout] (~350ms) when a port is closed or unreachable.
  Future<NearbyDevice?> fastProbe(
    String ip,
    int port, {
    Duration connectTimeout = const Duration(milliseconds: 350),
  }) async {
    Socket? socket;
    try {
      socket = await Socket.connect(ip, port, timeout: connectTimeout);
      socket.destroy();
      socket = null;
      return await ping(ip, port);
    } catch (_) {
      socket?.destroy();
      return null;
    }
  }

  /// Tests connectivity to a target device IP and port.
  Future<NearbyDevice?> ping(String ip, int port, {Duration? timeout}) async {
    try {
      final effectiveTimeout = timeout ?? const Duration(milliseconds: 1200);
      final response = await _pingDio
          .get(
            'http://$ip:$port/api/v1/info',
            options: Options(
              responseType: ResponseType.json,
              receiveTimeout: effectiveTimeout,
              sendTimeout: effectiveTimeout,
            ),
          )
          .timeout(effectiveTimeout + const Duration(milliseconds: 300));
      if (response.statusCode == 200 && response.data is Map) {
        final data = response.data as Map<String, dynamic>;
        return NearbyDevice(
          id: data['id'] as String? ?? 'remote-$ip',
          name: data['name'] as String? ?? 'Device ($ip)',
          ip: ip,
          port: (data['port'] as num?)?.toInt() ?? port,
          deviceType: data['deviceType'] as String? ?? 'unknown',
          serviceId: data['serviceId'] as String? ?? 'com.the356company.sendsnap',
          lastSeen: DateTime.now(),
        );
      }
    } catch (e) {
      debugPrint('[HttpClient] Ping to $ip:$port failed: $e');
    }
    return null;
  }

  /// Repeatedly probes an IP after establishing a fresh Direct Wi-Fi / hotspot route.
  Future<NearbyDevice?> pingWithRetry(
    String ip,
    int port, {
    int maxAttempts = 8,
    Duration retryDelay = const Duration(milliseconds: 450),
  }) async {
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      final device = await ping(ip, port, timeout: const Duration(milliseconds: 1200));
      if (device != null) return device;
      if (attempt < maxAttempts - 1) {
        await Future.delayed(retryDelay);
      }
    }
    return null;
  }

  /// Initiates a transfer session with the target device, retrying transient socket/ARP drops.
  Future<bool> prepareTransfer({
    required NearbyDevice target,
    required NearbyDevice sender,
    required String sessionId,
    required List<FileTransfer> files,
    int maxAttempts = 3,
  }) async {
    final payload = {
      'sessionId': sessionId,
      'sender': sender.toJson(),
      'files': files
          .map((f) => {
                'id': f.id,
                'name': f.fileName,
                'size': f.fileSize,
              })
          .toList(),
    };

    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        final response = await _dio.post(
          'http://${target.ip}:${target.port}/api/v1/prepare',
          data: payload,
          options: Options(
            contentType: Headers.jsonContentType,
            receiveTimeout: const Duration(seconds: 8),
            sendTimeout: const Duration(seconds: 8),
            validateStatus: (code) => code != null && code < 500,
          ),
        );

        if (response.statusCode == 200) {
          final data = response.data as Map<String, dynamic>?;
          return data?['status'] == 'accepted';
        }
        // Explicit 4xx rejection (e.g. 403 Forbidden on idle PC main menu) — do not retry
        if (response.statusCode != null &&
            response.statusCode! >= 400 &&
            response.statusCode! < 500) {
          return false;
        }
      } catch (e) {
        debugPrint(
          '[HttpClient] prepareTransfer attempt ${attempt + 1}/$maxAttempts error: $e',
        );
      }
      if (attempt < maxAttempts - 1) {
        await Future.delayed(Duration(milliseconds: 350 * (attempt + 1)));
      }
    }
    return false;
  }

  Stream<List<int>> _pausableFileStream(
    File file, {
    bool Function()? isPaused,
    Future<void> Function()? waitWhilePaused,
    bool Function()? isCancelled,
  }) async* {
    await for (final chunk in file.openRead()) {
      while ((isPaused?.call() ?? false) && !(isCancelled?.call() ?? false)) {
        if (waitWhilePaused != null) {
          await waitWhilePaused();
        } else {
          await Future.delayed(const Duration(milliseconds: 50));
        }
      }
      if (isCancelled?.call() ?? false) {
        break;
      }
      yield chunk;
    }
  }

  /// Streams a file to the target device with real-time speed and progress monitoring.
  /// Automatically retries transient connection drops (up to [maxRetries]) when not cancelled.
  Future<bool> uploadFile({
    required NearbyDevice target,
    required String sessionId,
    required FileTransfer fileTransfer,
    required File file,
    required Function(int sentBytes, int totalBytes, double speed) onProgress,
    CancelToken? cancelToken,
    bool Function()? isPaused,
    Future<void> Function()? waitWhilePaused,
    bool Function()? isCancelled,
    int maxRetries = 2,
  }) async {
    final fileLength = await file.length();

    for (int attempt = 0; attempt <= maxRetries; attempt++) {
      if ((isCancelled?.call() ?? false) || (cancelToken?.isCancelled ?? false)) {
        return false;
      }

      final stopwatch = Stopwatch()..start();
      DateTime lastUpdate = DateTime.now();

      try {
        final response = await _dio.post(
          'http://${target.ip}:${target.port}/api/v1/upload',
          queryParameters: {
            'sessionId': sessionId,
            'fileId': fileTransfer.id,
          },
          data: _pausableFileStream(
            file,
            isPaused: isPaused,
            waitWhilePaused: waitWhilePaused,
            isCancelled: isCancelled,
          ),
          options: Options(
            headers: {
              HttpHeaders.contentLengthHeader: fileLength,
              'X-File-Name': Uri.encodeComponent(fileTransfer.fileName),
            },
          ),
          cancelToken: cancelToken,
          onSendProgress: (sent, total) {
            final now = DateTime.now();
            if (now.difference(lastUpdate).inMilliseconds >= 100 ||
                sent == total) {
              lastUpdate = now;
              final paused = isPaused?.call() ?? false;
              final elapsedSeconds = stopwatch.elapsedMilliseconds / 1000.0;
              final speed = paused
                  ? 0.0
                  : (elapsedSeconds > 0 ? (sent / elapsedSeconds) : 0.0);
              onProgress(sent, fileLength, speed);
            }
          },
        );

        if (response.statusCode == 200) {
          return true;
        }
        // Non-transient 4xx error (e.g. 404 session gone) — stop retrying
        if (response.statusCode != null &&
            response.statusCode! >= 400 &&
            response.statusCode! < 500) {
          return false;
        }
      } catch (e) {
        if (e is DioException && e.type == DioExceptionType.cancel) {
          return false;
        }
        if ((isCancelled?.call() ?? false) ||
            (cancelToken?.isCancelled ?? false)) {
          return false;
        }
        debugPrint(
          '[HttpClient] uploadFile attempt ${attempt + 1}/${maxRetries + 1} error for ${fileTransfer.fileName}: $e',
        );
      }

      if (attempt < maxRetries) {
        await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        final alive = await ping(
          target.ip,
          target.port,
          timeout: const Duration(milliseconds: 1500),
        );
        if (alive == null) {
          // Give the link one more brief moment before retrying
          await Future.delayed(const Duration(milliseconds: 600));
        }
      }
    }

    return false;
  }

  /// Cancels an active session or specific file on the target device.
  Future<void> cancelTransfer({
    required NearbyDevice target,
    required String sessionId,
    String? fileId,
  }) async {
    try {
      await _pingDio.post(
        'http://${target.ip}:${target.port}/api/v1/cancel',
        queryParameters: {
          'sessionId': sessionId,
          if (fileId != null && fileId.isNotEmpty) 'fileId': fileId,
        },
      );
    } catch (_) {}
  }

  Future<bool> postAirGrab(NearbyDevice target, AirGrabSession session) async {
    if (!target.hasLanIp) return false;
    try {
      final response = await _pingDio.post(
        'http://${target.ip}:${target.port}/api/v1/air/grab',
        data: {
          'air': session.toJson(),
          'ttlMs': session.remainingDuration.inMilliseconds,
        },
        options: Options(contentType: Headers.jsonContentType),
      );
      return response.statusCode == 200;
    } catch (e) {
      debugPrint('[HttpClient] postAirGrab to ${target.ip} failed: $e');
      return false;
    }
  }

  Future<bool> postAirCancel(NearbyDevice target, String token) async {
    if (!target.hasLanIp) return false;
    try {
      final response = await _pingDio.post(
        'http://${target.ip}:${target.port}/api/v1/air/cancel',
        data: {'token': token},
        options: Options(contentType: Headers.jsonContentType),
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<bool> postAirClaim(
    AirGrabSession session,
    NearbyDevice claimer,
  ) async {
    if (!session.sender.hasLanIp) return false;
    try {
      final response = await _pingDio.post(
        'http://${session.sender.ip}:${session.sender.port}/api/v1/air/claim',
        data: {
          'token': session.token,
          'claimer': claimer.toJson(),
        },
        options: Options(contentType: Headers.jsonContentType),
      );
      return response.statusCode == 200;
    } catch (e) {
      debugPrint(
        '[HttpClient] postAirClaim to ${session.sender.ip} failed: $e',
      );
      return false;
    }
  }

  Future<AirGrabSession?> fetchActiveAirGrab(String ip, int port) async {
    if (ip.isEmpty || ip == '0.0.0.0') return null;
    try {
      final response = await _pingDio.get(
        'http://$ip:$port/api/v1/air/active',
        options: Options(responseType: ResponseType.json),
      );
      if (response.statusCode == 200 && response.data is Map) {
        final data = response.data as Map<String, dynamic>;
        final airData = data['air'] as Map<String, dynamic>?;
        if (airData != null) {
          final parsed = AirGrabSession.fromJson(airData);
          final ttlMs = (data['ttlMs'] as num?)?.toInt();
          final normalized = parsed.copyWith(
            sender: parsed.sender.copyWith(
              ip: ip,
              port: port,
              connectionType: 'lan',
              lastSeen: DateTime.now(),
            ),
            expiresAt: ttlMs != null
                ? DateTime.now()
                    .add(Duration(milliseconds: ttlMs.clamp(1000, 60000)))
                : null,
          );
          return normalized.isExpired ? null : normalized;
        }
      }
      return null;
    } catch (e) {
      debugPrint('[HttpClient] fetchActiveAirGrab from $ip:$port note: $e');
      return null;
    }
  }
}
