import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:webdav_client_plus/webdav_client_plus.dart';

import '../models/remote_entry.dart';
import 'storage_provider.dart';
import 'tls_certificate.dart';

class WebDavProvider implements StorageProvider {
  @override
  final String id;

  @override
  final String label;

  final String url;
  final String username;
  final String password;
  final String basePath;
  final String? trustedCertificateFingerprint;

  late WebdavClient _client;

  WebDavProvider({
    required this.id,
    required this.label,
    required this.url,
    required this.username,
    required this.password,
    this.basePath = '/',
    this.trustedCertificateFingerprint,
  });

  String _resolvePath(String path) {
    final raw = path.isEmpty ? basePath : path;
    final normalized = raw.replaceAll('\\', '/');
    if (normalized.startsWith('/')) return normalized;
    return p.posix.join(basePath, normalized);
  }

  @override
  Future<void> connect() async {
    final overrides = _WebDavCertificateOverrides(trustedCertificateFingerprint);
    _client = WebdavClient.basicAuth(url: url, user: username, pwd: password);
    try {
      await HttpOverrides.runZoned(
        () => _client.ping(),
        createHttpClient: overrides.createHttpClient,
      );
    } catch (_) {
      final certificate = overrides.rejectedCertificate;
      if (certificate != null &&
          certificateFingerprint(certificate) != trustedCertificateFingerprint) {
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

  @override
  Future<void> disconnect() async {}

  @override
  Future<StorageSpace> getFreeSpace() async {
    return const StorageSpace(totalBytes: 0, freeBytes: 0);
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String path) async {
    final target = _resolvePath(path);
    final list = await _client.readDir(target);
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
    await _client.mkdir(_resolvePath(path));
  }

  @override
  Future<void> delete(String path, {bool recursive = true}) async {
    await _client.remove(_resolvePath(path));
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    await _client.rename(_resolvePath(oldPath), _resolvePath(newPath));
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    final bytes = await _client.read(_resolvePath(path));
    if (bytes.isNotEmpty) {
      yield bytes;
    }
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> data, {
    int? length,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in data) {
      builder.add(chunk);
    }
    await _client.write(_resolvePath(path), builder.takeBytes());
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
