import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

// Ported from Material Files project — Copyright (c) 2024 Hai Zhang ... All Rights Reserved.
// GPL-3.0 license: https://opensource.org/licenses/GPL-3.0


import '../models/remote_entry.dart';
import 'storage_provider.dart';
import 'tls_certificate.dart';

class WebDavProvider extends StorageProvider {
  @override
  final String id;

  @override
  final String label;

  final String url;
  final String username;
  final String password;
  final String basePath;
  /// Trusted certificate fingerprint for custom WebDAV TLS trust configuration.
final String? trustedCertificateFingerprint;

  late WebdavClient _client;
  final _WebDavCertificateOverrides _certificateOverrides;

  WebDavProvider({
    required this.id,
    required this.label,
    required this.url,
    required this.username,
    required this.password,
    this.basePath = '/',
    this.trustedCertificateFingerprint,
  }) : _certificateOverrides = _WebDavCertificateOverrides(
         trustedCertificateFingerprint,
       );

  String _resolvePath(String path) {
    final raw = path.isEmpty ? basePath : path;
    final normalized = raw.replaceAll('\\', '/');
    if (normalized.startsWith('/')) return normalized;
    return p.posix.join(basePath, normalized);
  }

  @override
  Future<void> connect() async {
    await _withCertificateOverrides(() async {
      _client = WebdavClient.basicAuth(url: url, user: username, pwd: password);
      await _client.ping();
    });
  }

  @override
  Future<void> disconnect() async {}

  @override
  Future<StorageSpace> getFreeSpace() async {
    return const StorageSpace(totalBytes: 0, freeBytes: 0);
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    final target = _resolvePath(path);
    final list = await _withCertificateOverrides(() => _client.readDir(target));
    final entries = <RemoteEntry>[];

    for (final item in list) {
      final name = item.name.replaceAll('/', '');
      if (name.isEmpty || name == '.' || name == '..') continue;
      final isDir = item.isDir;
      final fullPath = p.posix.join(target, name);

      entries.add(
        RemoteEntry(
          name: name,
          path: fullPath,
          kind: isDir ? EntryKind.directory : EntryKind.file,
          sizeBytes: isDir ? 0 : (item.size ?? 0),
          modified: item.modified,
        ),
      );
    }

    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  @override
  Future<void> createDirectory(String path) async {
    await _withCertificateOverrides(() => _client.mkdir(_resolvePath(path)));
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    await _withCertificateOverrides(() => _client.remove(_resolvePath(path)));
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    await _withCertificateOverrides(
      () => _client.rename(_resolvePath(oldPath), _resolvePath(newPath)),
    );
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    final response = await _withCertificateOverrides(
      () => _client.readStream(_resolvePath(path)),
    );
    yield* response.data!.stream;
  }

  @override
  bool get supportsRangeRead => true;

  @override
  Stream<List<int>> readRange(String path, int start, int length) async* {
    if (start < 0 || length < 0) {
      throw RangeError('Range start and length must be non-negative.');
    }
    if (length == 0) return;
    final base = Uri.parse(url);
    final target = _resolvePath(path);
    final basePath = base.path.endsWith('/') ? base.path : '${base.path}/';
    final relative = target.replaceFirst(RegExp(r'^/+'), '');
    final uri = base.replace(path: '$basePath$relative');
    final client = await HttpOverrides.runZoned(
      () async => HttpClient(),
      createHttpClient: _certificateOverrides.createHttpClient,
    );
    try {
      final request = await client.getUrl(uri);
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Basic ${base64Encode(utf8.encode('$username:$password'))}',
      );
      request.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=$start-${start + length - 1}',
      );
      final response = await request.close();
      if (response.statusCode != HttpStatus.partialContent) {
        if (response.statusCode == HttpStatus.ok) {
          // Some WebDAV servers ignore Range. Preserve playback correctness by
          // disk staging. This is slower for such servers, but avoids holding
          // an entire large media file in memory.
          final tempDir = await getTemporaryDirectory();
          final staged = File(
            p.join(
              tempDir.path,
              'filespace-webdav-range-${DateTime.now().microsecondsSinceEpoch}',
            ),
          );
          try {
            final sink = staged.openWrite();
            try {
              await sink.addStream(response);
            } finally {
              await sink.close();
            }
            final lengthOnDisk = await staged.length();
            if (response.contentLength >= 0 &&
                lengthOnDisk != response.contentLength) {
              throw FileSystemException('Incomplete WebDAV response.', path);
            }
            if (start >= lengthOnDisk) return;
            final end = (start + length).clamp(0, lengthOnDisk).toInt();
            await for (final chunk in staged.openRead(start, end)) {
              yield chunk;
            }
          } finally {
            try {
              await staged.delete();
            } on FileSystemException {
              // The fallback file may already have been removed externally.
            }
          }
          return;
        }
        await response.drain<void>();
        throw UnsupportedError(
          'WebDAV range request failed (HTTP ${response.statusCode}).',
        );
      }
      final range = response.headers.value('content-range');
      final match = range == null
          ? null
          : RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(range);
      final first = match == null ? null : int.parse(match.group(1)!);
      final last = match == null ? null : int.parse(match.group(2)!);
      if (first != start ||
          last == null ||
          last < start ||
          last >= start + length) {
        throw FileSystemException('Invalid WebDAV content range.', path);
      }
      var received = 0;
      await for (final chunk in response) {
        received += chunk.length;
        if (received > last - start + 1) {
          throw FileSystemException('Oversized WebDAV range response.', path);
        }
        yield chunk;
      }
      if (received != last - start + 1) {
        throw FileSystemException('Incomplete WebDAV range response.', path);
      }
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> data, {
    int? length,
  }) async {
    if (length != null) {
      await _withCertificateOverrides(
        () => _client.writeStream(_resolvePath(path), data, length),
      );
      return;
    }
    // When length is unknown, stage to a temp file then upload (fallback path).
    // safe_file_write.dart now passes item.sizeBytes when available, so this
    // fallback is only reached for entries with unknown size.
    final directory = await getTemporaryDirectory();
    final staging = File(
      p.join(
        directory.path,
        'filespace-webdav-upload-${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
    try {
      final sink = staging.openWrite();
      try {
        await sink.addStream(data);
      } finally {
        await sink.close();
      }
      await _withCertificateOverrides(
        () => _client.writeFile(staging.path, _resolvePath(path)),
      );
    } finally {
      try {
        await staging.delete();
      } on FileSystemException {
        // The staging file may already have been removed.
      }
    }
  }

  Future<T> _withCertificateOverrides<T>(Future<T> Function() action) async {
    try {
      return await HttpOverrides.runZoned(
        action,
        createHttpClient: _certificateOverrides.createHttpClient,
      );
    } catch (_) {
      final certificate = _certificateOverrides.rejectedCertificate;
      if (certificate != null &&
          certificateFingerprint(certificate) !=
              trustedCertificateFingerprint) {
        final uri = Uri.parse(url);
        throw TlsCertificateTrustException.fromCertificate(
          uri.host,
          uri.port,
          certificate,
        );
      }
      rethrow;
    }
  }
}

class _WebDavCertificateOverrides extends HttpOverrides {
  final String? trustedFingerprint;
  X509Certificate? rejectedCertificate;

  _WebDavCertificateOverrides(this.trustedFingerprint);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.badCertificateCallback = (certificate, host, port) {
      rejectedCertificate = certificate;
      return certificateFingerprint(certificate) == trustedFingerprint;
    };
    return client;
  }
}
