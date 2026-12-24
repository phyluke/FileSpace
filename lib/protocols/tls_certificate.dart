import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart' as crypto;

String certificateFingerprint(X509Certificate certificate) =>
    'SHA256:${base64.encode(crypto.Sha256().toSync().hashSync(certificate.der).bytes)}';

class TlsCertificateTrustException implements Exception {
  final String host;
  final int port;
  final String fingerprint;
  final String pem;
  final String subject;
  final String issuer;
  final DateTime validFrom;
  final DateTime validTo;

  const TlsCertificateTrustException({
    required this.host,
    required this.port,
    required this.fingerprint,
    required this.pem,
    required this.subject,
    required this.issuer,
    required this.validFrom,
    required this.validTo,
  });

  factory TlsCertificateTrustException.fromCertificate(
    String host,
    int port,
    X509Certificate certificate,
  ) => TlsCertificateTrustException(
    host: host,
    port: port,
    fingerprint: certificateFingerprint(certificate),
    pem: certificate.pem,
    subject: certificate.subject,
    issuer: certificate.issuer,
    validFrom: certificate.startValidity,
    validTo: certificate.endValidity,
  );

  @override
  String toString() => 'TLS_CERTIFICATE_UNTRUSTED $fingerprint';
}

String normalizeFingerprint(String? value) {
  if (value == null) return '';
  final trimmed = value.trim();
  if (trimmed.isEmpty) return '';
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('sha256:')) {
    return 'SHA256:${trimmed.substring(7).trim()}';
  }
  return trimmed;
}