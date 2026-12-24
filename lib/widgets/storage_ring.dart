import 'dart:math' as math;

import 'package:flutter/material.dart';

class StorageRing extends StatelessWidget {
  final double freeFraction;
  final String centerTitle;
  final String centerSubtitle;
  final String centerLabel;
  final String centerSuffix;
  final double centerSuffixSize;
  final Color activeColor;
  final Color trackColor;
  final double size;
  final double strokeWidth;
  final double centerTitleSize;

  const StorageRing({
    super.key,
    required this.freeFraction,
    required this.centerTitle,
    required this.centerSubtitle,
    this.centerLabel = '',
    this.centerSuffix = '',
    this.centerSuffixSize = 17,
    this.activeColor = const Color(0xFF1A73E8),
    this.trackColor = const Color(0xFFE8EAED),
    this.size = 184,
    this.strokeWidth = 14,
    this.centerTitleSize = 38,
  });

  @override
  Widget build(BuildContext context) {
    final clampedFree = freeFraction.clamp(0.0, 1.0);

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CustomPaint(
            size: Size.square(size),
            painter: _StorageRingPainter(
              freeFraction: clampedFree,
              activeColor: activeColor,
              trackColor: trackColor,
              strokeWidth: strokeWidth,
            ),
          ),
          Padding(
            padding: EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _RingCenterText(
                  title: centerTitle,
                  suffix: centerSuffix,
                  titleSize: centerTitleSize,
                  suffixSize: centerSuffixSize,
                  label: centerLabel,
                  subtitle: centerSubtitle,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _RingCenterText extends StatelessWidget {
  const _RingCenterText({
    required this.title,
    required this.suffix,
    required this.titleSize,
    required this.suffixSize,
    required this.label,
    required this.subtitle,
  });

  final String title;
  final String suffix;
  final double titleSize;
  final double suffixSize;
  final String label;
  final String subtitle;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          RichText(
            textAlign: TextAlign.center,
            text: TextSpan(
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.76,
                height: 1,
              ),
              children: [
                TextSpan(text: title, style: TextStyle(fontSize: titleSize)),
                if (suffix.isNotEmpty)
                  TextSpan(
                    text: suffix,
                    style: TextStyle(fontSize: suffixSize, letterSpacing: 0),
                  ),
              ],
            ),
          ),
          if (label.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              label.toUpperCase(),
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFFE0F7FA),
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: .66,
              ),
            ),
          ],
          const SizedBox(height: 3),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              fontFamily: 'monospace',
              height: 1.16,
            ),
          ),
        ],
      );
}

class _StorageRingPainter extends CustomPainter {
  final double freeFraction;
  final Color activeColor;
  final Color trackColor;
  final double strokeWidth;

  const _StorageRingPainter({
    required this.freeFraction,
    required this.activeColor,
    required this.trackColor,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) * (76 / 180);
    final rect = Rect.fromCircle(center: center, radius: radius);

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    final usedPaint = Paint()
      ..color = activeColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.drawCircle(center, radius, trackPaint);

    if (freeFraction > 0) {
      const startAngle = -math.pi / 2;
      final sweepAngle = 2 * math.pi * freeFraction.clamp(0.0, 1.0);
      canvas.drawArc(rect, startAngle, sweepAngle, false, usedPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _StorageRingPainter oldDelegate) {
    return oldDelegate.freeFraction != freeFraction ||
        oldDelegate.activeColor != activeColor ||
        oldDelegate.trackColor != trackColor ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}
