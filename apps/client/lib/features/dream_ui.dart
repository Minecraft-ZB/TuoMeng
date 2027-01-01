import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../core/portraits.dart';

// Shared charcoal surfaces. The moonlit illustration keeps its own gradient.
const railBase = Color(0xff111217);
const channelBase = Color(0xff181920);
const conversationBase = Color(0xff22242c);
const raisedSurface = Color(0xff2a2c36);
const workspaceLine = Color(0xff343641);
const workspaceSubtle = Color(0xffacafbb);
const dreamActionFont='Microsoft YaHei UI';
const dreamFonts = [dreamActionFont, 'PingFang SC', 'Noto Sans CJK SC'];
const voiceGreen = Color(0xff43d694);
const linkPurple = Color(0xff6669e8);

const nightBase = channelBase;
const nightPanel = conversationBase;
const nightLine = workspaceLine;
const moonlight = Color(0xfff1f2f6);
const starlight = workspaceSubtle;
const dreamMint = Color(0xFF78E6CF);
const dreamLilac = Color(0xFFB5B7FE);
const dreamCoral = Color(0xFFFFA7B6);

class SoundGlyph extends StatelessWidget {
  const SoundGlyph({super.key, this.size = 28, this.color = dreamMint});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        for (final height in [.31, .66, 1.0, .54, .25])
          DecoratedBox(
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(size),
            ),
            child: SizedBox(width: size * .13, height: size * height),
          ),
      ],
    ),
  );
}

/// Keep the current image stream through frequent voice redraws. Switch
/// keys on account or version changes so no old frame can flash on screen.
class PortraitImage extends StatefulWidget {
  const PortraitImage({
    super.key,
    required this.photo,
    required this.placeholder,
  });
  final Portrait photo;
  final Widget placeholder;
  @override
  State<PortraitImage> createState() => _PortraitImageState();
}

class _PortraitImageState extends State<PortraitImage> {
  late var _bytes = widget.photo.load();

  @override
  void didUpdateWidget(PortraitImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.photo != widget.photo) _bytes = widget.photo.load();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    key: ValueKey(widget.photo),
    future: _bytes,
    builder: (context, snapshot) {
      if (!snapshot.hasData) return widget.placeholder;
      return Image.memory(
        snapshot.requireData,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (_, _, _) => widget.placeholder,
      );
    },
  );
}

class DreamAvatar extends StatelessWidget {
  const DreamAvatar(
    this.name, {
    super.key,
    this.size = 42,
    this.speaking = false,
    this.photo,
  });

  final String name;
  final double size;
  final bool speaking;
  final Portrait? photo;

  @override
  Widget build(BuildContext context) {
    const colors = [
      dreamMint,
      dreamLilac,
      Color(0xFF89CAFF),
      Color(0xFFFBC49C),
      Color(0xFFEDA9D1),
      Color(0xFFA7E9AF),
    ];
    final tint = speaking ? dreamMint : colors[name.hashCode % colors.length];
    return AnimatedContainer(
      duration: Duration(milliseconds: speaking ? 35 : 150),
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color.lerp(tint, Colors.white, .25)!, tint],
        ),
        boxShadow: speaking
            ? [
                BoxShadow(
                  color: dreamMint.withValues(alpha: .22),
                  spreadRadius: (size * .055).clamp(1.2, 3),
                ),
                BoxShadow(
                  color: dreamMint.withValues(alpha: .14),
                  spreadRadius: (size * .085).clamp(1.8, 5),
                  blurRadius: (size * .12).clamp(2.5, 8),
                ),
              ]
            : const [],
      ),
      child: photo == null
          ? _initial()
          : ClipOval(
              child: PortraitImage(photo: photo!, placeholder: _initial()),
            ),
    );
  }

  Widget _initial() => ExcludeSemantics(
    child: FittedBox(
      child: Text(
        name.isEmpty ? '梦' : name.characters.first.toUpperCase(),
        style: TextStyle(
          fontSize: size * .43,
          height: 1.25,
          fontWeight: FontWeight.w800,
          color: const Color(0xFF17223C),
        ),
      ),
    ),
  );
}

/// Moonlight over a forest lake. Coordinates follow the available panel so
/// the moon stays circular in both a portrait illustration and a wide banner.
class NightScene extends StatelessWidget {
  const NightScene({super.key, this.banner = false});
  final bool banner;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(painter: _NightPainter(banner), size: Size.infinite),
  );
}

class _NightPainter extends CustomPainter {
  const _NightPainter(this.banner);
  final bool banner;

  @override
  bool shouldRepaint(_NightPainter oldDelegate) => oldDelegate.banner != banner;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w < 1 || h < 1) return;
    final unit = math.min(w, h);
    final panoramic = w > h * 1.4;
    final lakeY = h * (banner ? .69 : .61);
    final moon = Offset(
      w *
          (banner
              ? .76
              : panoramic
              ? .61
              : .53),
      h * .33,
    );
    final radius = unit * (banner ? .17 : .157);
    final bounds = Offset.zero & size;
    final random = math.Random(86);
    canvas.save();
    canvas.clipRect(bounds);
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFF101A3A),
            Color(0xFF293A72),
            Color(0xFF6269A3),
            Color(0xFFF3B6B0),
            Color(0xFF526CAB),
            Color(0xFF101935),
            nightBase,
          ],
          stops: [0, .29, .47, .61, .62, .89, 1],
        ).createShader(bounds),
    );

    void glow(Offset center, double r, Color color) {
      final rect = Rect.fromCircle(center: center, radius: r);
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [color, color.withValues(alpha: 0)],
          ).createShader(rect),
      );
    }

    glow(moon, radius * 3.8, const Color(0x8284ADFF));
    glow(moon.translate(0, radius), radius * 2.1, const Color(0x546DECE4));

    final brush = Paint()..strokeCap = StrokeCap.round;
    for (var i = 0; i < 160; i++) {
      final star = Offset(
        random.nextDouble() * w,
        random.nextDouble() * h * .51,
      );
      final r = .28 + random.nextDouble() * .98;
      brush.color = moonlight.withValues(
        alpha: .22 + random.nextDouble() * .68,
      );
      canvas.drawCircle(star, r, brush);
      if (i % 21 == 0) {
        final length = r * 4 + 1;
        brush.strokeWidth = .9;
        canvas.drawLine(
          star.translate(0, -length),
          star.translate(0, length),
          brush,
        );
        canvas.drawLine(
          star.translate(-length * .7, 0),
          star.translate(length * .7, 0),
          brush,
        );
      }
    }
    for (final start in [Offset(.12 * w, .29 * h), Offset(.72 * w, .22 * h)]) {
      final end = start.translate(unit * .14, -unit * .092);
      canvas.drawLine(
        start,
        end,
        Paint()
          ..strokeWidth = 1.35
          ..shader = const LinearGradient(
            begin: Alignment.bottomLeft,
            end: Alignment.topRight,
            colors: [Color(0xDDEAF8FF), Color(0x00EAF8FF)],
          ).createShader(Rect.fromPoints(start, end)),
      );
      glow(start, 5, const Color(0xCAEAF8FF));
    }

    // A luminous disk, soft outer halo and a few wisps of high cloud.
    glow(moon, radius * 1.45, const Color(0xB0F5FCFF));
    canvas.drawCircle(
      moon,
      radius,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFFFFFEF), Color(0xFFDAF0FF), Color(0xFFC3CFFB)],
        ).createShader(Rect.fromCircle(center: moon, radius: radius)),
    );
    for (var i = 0; i < 7; i++) {
      final dx =
          (i.isOdd ? 1 : -1) * radius * (.83 + random.nextDouble() * .47);
      final y = moon.dy + radius * (.18 + i * .12);
      final length = radius * (.33 + random.nextDouble() * .87);
      final strip = Rect.fromCenter(
        center: Offset(moon.dx + dx, y),
        width: length * 1.9,
        height: radius * .055,
      );
      canvas.drawOval(
        strip,
        Paint()
          ..shader = const LinearGradient(
            colors: [Color(0x00FFFFFF), Color(0x95FFFFFF), Color(0x00FFFFFF)],
          ).createShader(strip),
      );
    }

    // Staggered, irregular mountain ridges.
    void ridge(List<double> heights, Color top, Color bottom) {
      final path = Path()..moveTo(0, lakeY);
      for (var i = 0; i < heights.length - 1; i++) {
        for (var j = 0; j < 14; j++) {
          final t = j / 14;
          path.lineTo(
            w * (i + t) / (heights.length - 1),
            h * (heights[i] + (heights[i + 1] - heights[i]) * t) +
                (random.nextDouble() - .5) * unit * .011,
          );
        }
      }
      path
        ..lineTo(w, heights.last * h)
        ..lineTo(w, lakeY)
        ..close();
      canvas.drawPath(
        path,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [top, bottom],
          ).createShader(Rect.fromLTRB(0, h * .4, w, lakeY)),
      );
    }

    ridge(
      [.41, .45, .4, .465, .435, .51, .47, .53, .46, .48, .4, .45, .37],
      const Color(0xFF646CA3),
      const Color(0xFFB1A0C0),
    );
    ridge(
      [.45, .49, .46, .49, .56, .54, .57, .52, .49, .44, .46, .39],
      const Color(0xFF3E5390),
      const Color(0xFF767EAE),
    );
    ridge(
      [.38, .44, .46, .52, .55, .59, .57, .56, .51, .53, .46, .44, .4],
      const Color(0xFF1D3368),
      const Color(0xFF4D6093),
    );

    final water = Rect.fromLTRB(0, lakeY, w, h);
    canvas.drawRect(
      water,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFFAAB9ED),
            Color(0xFF526CA9),
            Color(0xFF223960),
            nightBase,
          ],
          stops: [0, .18, .47, 1],
        ).createShader(water),
    );
    for (var i = 0; i < 215; i++) {
      final t = random.nextDouble();
      final y = lakeY + t * (h - lakeY) * .65;
      final x = i.isEven
          ? moon.dx + (random.nextDouble() - .5) * radius * (1 + t * 2.5)
          : random.nextDouble() * w;
      final length = random.nextDouble() * unit * .083 + 2;
      brush
        ..strokeWidth = .65 + t * 1.25
        ..color = moonlight.withValues(alpha: (i.isEven ? .64 : .17) * (1 - t));
      canvas.drawLine(
        Offset(x - length * .5, y),
        Offset(x + length * .5, y),
        brush,
      );
    }

    void pine(double x, double y, double height, Color tone) {
      final path = Path()..moveTo(x, y - height);
      for (final sign in [1, -1]) {
        path.moveTo(x, y - height);
        for (var k = 1; k <= 5; k++) {
          final edge = height * k / 5;
          path
            ..lineTo(x + sign * edge * .205, y - height + edge * .95)
            ..lineTo(x + sign * edge * .082, y - height + edge * .89);
        }
        path
          ..lineTo(x, y)
          ..close();
      }
      canvas.drawPath(path, brush..color = tone);
    }

    void shore(
      bool left,
      double extent,
      double level,
      double steepness,
      Color tone,
      int count,
    ) {
      final length = extent * w;
      final base = h * level;
      final direction = left ? 1 : -1;
      final edge = left ? 0.0 : w;
      final bank = Path()
        ..moveTo(edge, h)
        ..lineTo(edge, base);
      for (var i = 0; i <= count; i++) {
        final t = i / count;
        final x = edge + direction * length * t;
        final y =
            base +
            unit * steepness * (1 - math.pow(1 - t, 1.7)) +
            unit * .008 * math.sin(13 * t);
        bank.lineTo(x, y);
        final height = (random.nextDouble() * .081 + .015) * (1.12 - t) * unit;
        pine(x, y + 2, height, tone);
      }
      bank
        ..lineTo(edge, base + unit * (steepness + .04))
        ..close();
      canvas.drawPath(bank, brush..color = tone);
    }

    shore(true, .39, .48, .15, const Color(0xFF233A6A), 115);
    shore(false, .34, .49, .16, const Color(0xFF213662), 110);
    shore(true, .27, .56, .17, const Color(0xFF162849), 58);
    shore(false, .24, .57, .16, const Color(0xFF172749), 62);

    // Sound reflected across the lake, echoing the wordmark.
    final spacing = (panoramic ? h * .025 : unit * .014).clamp(2.4, 9.0);
    for (var i = -18; i <= 18; i++) {
      final x = moon.dx + i * spacing;
      final height =
          (1 - i.abs() / 19) * (unit * .027 + unit * .10 * random.nextDouble());
      final y = lakeY - unit * .016;
      final tint = Color.lerp(
        dreamMint,
        const Color(0xFFF9EEFF),
        (i + 18) / 36,
      )!;
      brush
        ..color = tint
        ..strokeWidth = spacing * .46;
      canvas.drawLine(
        Offset(x, y - height * .5),
        Offset(x, y + height * .5),
        brush,
      );
    }
    for (final side in [0, 1]) {
      for (var i = 0; i < 23; i++) {
        final t = random.nextDouble();
        final x = side == 0 ? t * w * .28 : w - t * w * .3;
        pine(
          x,
          h * .91,
          unit * (.38 + random.nextDouble() * .24) * (1 - t),
          const Color(0xFF0C1932),
        );
      }
    }
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x00101A32), Color(0xDD0B1120), nightBase],
          stops: [.69, .93, 1],
        ).createShader(bounds),
    );
    if (banner) {
      canvas.drawRect(
        bounds,
        Paint()
          ..shader = const LinearGradient(
            colors: [Color(0xFF142138), Color(0xEE14213C), Color(0x16162843)],
            stops: [0, .34, .83],
          ).createShader(bounds),
      );
    }
    canvas.restore();
  }
}
