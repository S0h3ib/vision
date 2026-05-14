import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hand_landmarker/hand_landmarker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:tflite_flutter/tflite_flutter.dart';

enum QuizShapeType { circle, square, triangle, star, line }

extension QuizShapeTypeX on QuizShapeType {
  String get label {
    switch (this) {
      case QuizShapeType.circle:
        return 'Circle';
      case QuizShapeType.square:
        return 'Square';
      case QuizShapeType.triangle:
        return 'Triangle';
      case QuizShapeType.star:
        return 'Star';
      case QuizShapeType.line:
        return 'Line';
    }
  }

  IconData get icon {
    switch (this) {
      case QuizShapeType.circle:
        return Icons.circle_outlined;
      case QuizShapeType.square:
        return Icons.crop_square_rounded;
      case QuizShapeType.triangle:
        return Icons.change_history_rounded;
      case QuizShapeType.star:
        return Icons.star_border_rounded;
      case QuizShapeType.line:
        return Icons.horizontal_rule_rounded;
    }
  }

  bool get isClosed => this != QuizShapeType.line;
}

class QuizLevel {
  final int index;
  final int passScore;
  final List<QuizShapeType> targets;

  const QuizLevel({
    required this.index,
    required this.passScore,
    required this.targets,
  });
}

class _CursorState {
  final Offset position;
  final bool isDrawing;
  final Color color;

  const _CursorState({
    required this.position,
    required this.isDrawing,
    required this.color,
  });
}

class _ShapeRecognitionResult {
  final QuizShapeType bestShape;
  final Map<QuizShapeType, double> scores;

  const _ShapeRecognitionResult({
    required this.bestShape,
    required this.scores,
  });

  double confidenceFor(QuizShapeType shape) => scores[shape] ?? 0.0;
}

class _ShapeMatcher {
  static const int _samplePoints = 64;
  static const double _scoreDistanceNormalizer = 1.1;
  static const int _closedShiftStep = 4;

  late final Map<QuizShapeType, List<Offset>> _templates;

  _ShapeMatcher() {
    _templates = _buildTemplates();
  }

  _ShapeRecognitionResult recognize(List<Offset> rawPoints) {
    final processed = _normalize(rawPoints);
    if (processed == null) {
      final empty = <QuizShapeType, double>{
        for (final shape in QuizShapeType.values) shape: 0.0,
      };
      return _ShapeRecognitionResult(
        bestShape: QuizShapeType.line,
        scores: empty,
      );
    }

    final closure = (processed.first - processed.last).distance;
    final corners = _estimateCorners(processed);

    final scores = <QuizShapeType, double>{};
    for (final shape in QuizShapeType.values) {
      final template = _templates[shape]!;
      final distance = _distanceToTemplate(
        processed,
        template,
        closedShape: shape.isClosed,
      );
      final baseScore = (1.0 - (distance / _scoreDistanceNormalizer)).clamp(
        0.0,
        1.0,
      );
      final prior = _shapePrior(shape, closure: closure, corners: corners);
      scores[shape] = (baseScore * 0.75 + prior * 0.25).clamp(0.0, 1.0);
    }

    final best = scores.entries.reduce((a, b) => a.value >= b.value ? a : b);
    return _ShapeRecognitionResult(bestShape: best.key, scores: scores);
  }

  double _shapePrior(
    QuizShapeType shape, {
    required double closure,
    required int corners,
  }) {
    final closureScore = shape.isClosed
        ? (1.0 - (closure / 0.7)).clamp(0.0, 1.0)
        : ((closure - 0.25) / 0.75).clamp(0.0, 1.0);

    final cornerScore = switch (shape) {
      QuizShapeType.circle => (1.0 - (corners / 8.0)).clamp(0.0, 1.0),
      QuizShapeType.line => (1.0 - (corners / 6.0)).clamp(0.0, 1.0),
      QuizShapeType.triangle => (1.0 - ((corners - 3).abs() / 4.0)).clamp(
        0.0,
        1.0,
      ),
      QuizShapeType.square => (1.0 - ((corners - 4).abs() / 4.0)).clamp(
        0.0,
        1.0,
      ),
      QuizShapeType.star => (1.0 - ((corners - 9).abs() / 7.0)).clamp(0.0, 1.0),
    };

    return (closureScore * 0.45 + cornerScore * 0.55).clamp(0.0, 1.0);
  }

  double _distanceToTemplate(
    List<Offset> candidate,
    List<Offset> template, {
    required bool closedShape,
  }) {
    if (!closedShape) {
      final forward = _pathDistance(candidate, template);
      final reverse = _pathDistanceReversed(candidate, template);
      return math.min(forward, reverse);
    }

    var best = double.infinity;
    for (var shift = 0; shift < candidate.length; shift += _closedShiftStep) {
      final forward = _pathDistanceShifted(
        candidate,
        template,
        shift: shift,
        reversed: false,
      );
      final reverse = _pathDistanceShifted(
        candidate,
        template,
        shift: shift,
        reversed: true,
      );
      if (forward < best) best = forward;
      if (reverse < best) best = reverse;
    }
    return best;
  }

  double _pathDistance(List<Offset> a, List<Offset> b) {
    var sum = 0.0;
    final n = math.min(a.length, b.length);
    for (var i = 0; i < n; i++) {
      sum += (a[i] - b[i]).distance;
    }
    return sum / n;
  }

  double _pathDistanceReversed(List<Offset> a, List<Offset> b) {
    var sum = 0.0;
    final n = math.min(a.length, b.length);
    for (var i = 0; i < n; i++) {
      sum += (a[i] - b[n - 1 - i]).distance;
    }
    return sum / n;
  }

  double _pathDistanceShifted(
    List<Offset> a,
    List<Offset> b, {
    required int shift,
    required bool reversed,
  }) {
    var sum = 0.0;
    final n = math.min(a.length, b.length);
    for (var i = 0; i < n; i++) {
      var index = reversed ? (shift - i) : (i + shift);
      index %= n;
      if (index < 0) {
        index += n;
      }
      sum += (a[i] - b[index]).distance;
    }
    return sum / n;
  }

  List<Offset>? _normalize(List<Offset> points) {
    if (points.length < 10) return null;

    final resampled = _resample(points, _samplePoints);
    final centroid = _centroid(resampled);
    final indicative = math.atan2(
      centroid.dy - resampled.first.dy,
      centroid.dx - resampled.first.dx,
    );
    final rotated = _rotateBy(resampled, -indicative);
    final scaled = _scaleToUnit(rotated);
    if (scaled == null) return null;
    final translated = _translateToOrigin(scaled);
    return translated;
  }

  List<Offset> _resample(List<Offset> points, int count) {
    final cumulative = <double>[0.0];
    for (var i = 1; i < points.length; i++) {
      cumulative.add(cumulative.last + (points[i] - points[i - 1]).distance);
    }

    final totalLength = cumulative.last;
    if (totalLength <= 1e-6) {
      return List<Offset>.filled(count, points.first);
    }

    final resampled = <Offset>[];
    var segment = 1;

    for (var i = 0; i < count; i++) {
      final target = totalLength * (i / (count - 1));
      while (segment < cumulative.length - 1 && cumulative[segment] < target) {
        segment++;
      }

      final startDistance = cumulative[segment - 1];
      final endDistance = cumulative[segment];
      final localLength = endDistance - startDistance;
      final t = localLength <= 1e-6
          ? 0.0
          : (target - startDistance) / localLength;

      final a = points[segment - 1];
      final b = points[segment];
      resampled.add(Offset(a.dx + (b.dx - a.dx) * t, a.dy + (b.dy - a.dy) * t));
    }

    return resampled;
  }

  Offset _centroid(List<Offset> points) {
    var x = 0.0;
    var y = 0.0;
    for (final p in points) {
      x += p.dx;
      y += p.dy;
    }
    final n = points.length.toDouble();
    return Offset(x / n, y / n);
  }

  List<Offset> _rotateBy(List<Offset> points, double angle) {
    final cosA = math.cos(angle);
    final sinA = math.sin(angle);
    final center = _centroid(points);

    return points.map((p) {
      final dx = p.dx - center.dx;
      final dy = p.dy - center.dy;
      return Offset(
        dx * cosA - dy * sinA + center.dx,
        dx * sinA + dy * cosA + center.dy,
      );
    }).toList();
  }

  List<Offset>? _scaleToUnit(List<Offset> points) {
    var minX = double.infinity;
    var maxX = -double.infinity;
    var minY = double.infinity;
    var maxY = -double.infinity;

    for (final p in points) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }

    final width = maxX - minX;
    final height = maxY - minY;
    final maxDim = math.max(width, height);
    if (maxDim <= 1e-6) return null;

    return points
        .map((p) => Offset((p.dx - minX) / maxDim, (p.dy - minY) / maxDim))
        .toList();
  }

  List<Offset> _translateToOrigin(List<Offset> points) {
    final c = _centroid(points);
    return points.map((p) => Offset(p.dx - c.dx, p.dy - c.dy)).toList();
  }

  int _estimateCorners(List<Offset> points) {
    if (points.length < 9) return 0;

    var corners = 0;
    for (var i = 3; i < points.length - 3; i += 2) {
      final a = points[i - 3];
      final b = points[i];
      final c = points[i + 3];

      final v1 = Offset(a.dx - b.dx, a.dy - b.dy);
      final v2 = Offset(c.dx - b.dx, c.dy - b.dy);
      final len1 = v1.distance;
      final len2 = v2.distance;
      if (len1 <= 1e-6 || len2 <= 1e-6) continue;

      final dot = v1.dx * v2.dx + v1.dy * v2.dy;
      final cosValue = (dot / (len1 * len2)).clamp(-1.0, 1.0);
      final angle = math.acos(cosValue);
      if (angle < 2.4 && angle > 0.35) {
        corners++;
      }
    }
    return corners;
  }

  Map<QuizShapeType, List<Offset>> _buildTemplates() {
    final templates = <QuizShapeType, List<Offset>>{};
    for (final shape in QuizShapeType.values) {
      templates[shape] = _normalize(_rawTemplate(shape))!;
    }
    return templates;
  }

  List<Offset> _rawTemplate(QuizShapeType shape) {
    switch (shape) {
      case QuizShapeType.circle:
        return _buildCircleRaw();
      case QuizShapeType.square:
        return _buildSquareRaw();
      case QuizShapeType.triangle:
        return _buildTriangleRaw();
      case QuizShapeType.star:
        return _buildStarRaw();
      case QuizShapeType.line:
        return _buildLineRaw();
    }
  }

  List<Offset> _buildCircleRaw() {
    const samples = 120;
    return List<Offset>.generate(samples + 1, (i) {
      final t = (2 * math.pi * i) / samples;
      return Offset(math.cos(t), math.sin(t));
    });
  }

  List<Offset> _buildSquareRaw() {
    final anchors = <Offset>[
      const Offset(-1, -1),
      const Offset(1, -1),
      const Offset(1, 1),
      const Offset(-1, 1),
      const Offset(-1, -1),
    ];
    return _polyline(anchors, 24);
  }

  List<Offset> _buildTriangleRaw() {
    final anchors = <Offset>[
      const Offset(0, -1.1),
      const Offset(1, 0.8),
      const Offset(-1, 0.8),
      const Offset(0, -1.1),
    ];
    return _polyline(anchors, 28);
  }

  List<Offset> _buildStarRaw() {
    final anchors = <Offset>[];
    for (var i = 0; i < 10; i++) {
      final radius = i.isEven ? 1.0 : 0.45;
      final angle = -math.pi / 2 + i * (math.pi / 5);
      anchors.add(Offset(math.cos(angle) * radius, math.sin(angle) * radius));
    }
    anchors.add(anchors.first);
    return _polyline(anchors, 16);
  }

  List<Offset> _buildLineRaw() {
    const samples = 96;
    return List<Offset>.generate(samples, (i) {
      final t = i / (samples - 1);
      return Offset(-1 + (2 * t), 0);
    });
  }

  List<Offset> _polyline(List<Offset> anchors, int pointsPerSegment) {
    final points = <Offset>[];
    for (var i = 0; i < anchors.length - 1; i++) {
      final a = anchors[i];
      final b = anchors[i + 1];
      for (var j = 0; j < pointsPerSegment; j++) {
        final t = j / pointsPerSegment;
        points.add(Offset(a.dx + (b.dx - a.dx) * t, a.dy + (b.dy - a.dy) * t));
      }
    }
    points.add(anchors.last);
    return points;
  }
}

class _TfLiteShapeClassifier {
  _TfLiteShapeClassifier({required _ShapeMatcher fallbackMatcher})
    : _fallbackMatcher = fallbackMatcher;

  final _ShapeMatcher _fallbackMatcher;

  static const String _modelAsset =
      'assets/models/vision_brush_shape_model.tflite';
  static const String _labelAsset = 'assets/models/lable.txt';

  static const List<QuizShapeType> _defaultLabelOrder = [
    QuizShapeType.circle,
    QuizShapeType.square,
    QuizShapeType.triangle,
    QuizShapeType.star,
    QuizShapeType.line,
  ];

  Interpreter? _interpreter;
  List<int>? _inputShape;
  List<int>? _outputShape;
  TensorType? _inputType;
  TensorType? _outputType;
  List<QuizShapeType> _labelOrder = List<QuizShapeType>.of(_defaultLabelOrder);

  bool _isLoaded = false;
  String? _errorMessage;

  bool get isLoaded => _isLoaded;
  String? get errorMessage => _errorMessage;
  List<int>? get inputShape => _inputShape;
  List<int>? get outputShape => _outputShape;

  Future<bool> load() async {
    try {
      final options = InterpreterOptions()..threads = 2;
      _interpreter = await Interpreter.fromAsset(_modelAsset, options: options);

      final input = _interpreter!.getInputTensor(0);
      final output = _interpreter!.getOutputTensor(0);
      _inputShape = List<int>.from(input.shape);
      _outputShape = List<int>.from(output.shape);
      _inputType = input.type;
      _outputType = output.type;

      await _loadLabelsFromAsset();

      _isLoaded = true;
      _errorMessage = null;
      return true;
    } catch (e) {
      _isLoaded = false;
      _errorMessage = e.toString();
      _interpreter?.close();
      _interpreter = null;
      return false;
    }
  }

  void close() {
    _interpreter?.close();
    _interpreter = null;
  }

  _ShapeRecognitionResult recognize(List<Offset> rawPoints) {
    final fallback = _fallbackMatcher.recognize(rawPoints);
    final interpreter = _interpreter;
    final inputShape = _inputShape;
    final outputShape = _outputShape;
    final inputType = _inputType;
    final outputType = _outputType;

    if (!_isLoaded ||
        interpreter == null ||
        inputShape == null ||
        outputShape == null ||
        inputType == null ||
        outputType == null) {
      return fallback;
    }

    final input = _buildInputTensor(
      rawPoints,
      shape: inputShape,
      type: inputType,
    );
    if (input == null) {
      return fallback;
    }

    final output = _createTensorBuffer(outputShape, outputType);
    try {
      interpreter.run(input, output);
    } catch (_) {
      return fallback;
    }

    final flatOutput = <double>[];
    _flattenNumeric(output, flatOutput);
    if (flatOutput.isEmpty) {
      return fallback;
    }

    final normalized = _normalizeScores(
      flatOutput,
      expectedLength: _labelOrder.length,
    );
    if (normalized == null) {
      return fallback;
    }

    final scores = <QuizShapeType, double>{
      for (final shape in QuizShapeType.values) shape: 0.0,
    };

    final count = math.min(_labelOrder.length, normalized.length);
    for (var i = 0; i < count; i++) {
      scores[_labelOrder[i]] = normalized[i].clamp(0.0, 1.0);
    }

    final best = scores.entries.reduce((a, b) => a.value >= b.value ? a : b);
    return _ShapeRecognitionResult(bestShape: best.key, scores: scores);
  }

  Future<void> _loadLabelsFromAsset() async {
    try {
      final raw = await rootBundle.loadString(_labelAsset);
      final lines = raw
          .split(RegExp(r'[\r\n]+'))
          .map((line) => line.trim().toLowerCase())
          .where((line) => line.isNotEmpty && line.length < 60)
          .toList();

      final labels = <QuizShapeType>[];
      for (final line in lines) {
        final mapped = _mapLabel(line);
        if (mapped != null && !labels.contains(mapped)) {
          labels.add(mapped);
        }
      }

      if (labels.length >= QuizShapeType.values.length) {
        _labelOrder = labels.take(QuizShapeType.values.length).toList();
      }
    } catch (_) {
      // Keep default order when labels file is missing or invalid.
    }
  }

  QuizShapeType? _mapLabel(String label) {
    if (label.contains('circle')) return QuizShapeType.circle;
    if (label.contains('square')) return QuizShapeType.square;
    if (label.contains('triangle')) return QuizShapeType.triangle;
    if (label.contains('star')) return QuizShapeType.star;
    if (label.contains('line')) return QuizShapeType.line;
    return null;
  }

  dynamic _buildInputTensor(
    List<Offset> rawPoints, {
    required List<int> shape,
    required TensorType type,
  }) {
    if (shape.isEmpty) return null;

    if (shape.length == 2) {
      // [1, N] flattened sequence
      final length = shape[1];
      if (length <= 1) return null;
      final points = _normalizedPoints(
        rawPoints,
        math.max(2, (length / 2).ceil()),
      );
      if (points == null) return null;

      final flat = List<dynamic>.generate(length, (i) {
        if (i >= points.length * 2) return _castValue(0.0, type);
        final point = points[i ~/ 2];
        final value = i.isEven ? point.dx : point.dy;
        return _castValue(value, type);
      });
      return [flat];
    }

    if (shape.length == 3) {
      // [1, N, 2] or [1, 2, N]
      if (shape[1] > 2 && shape[2] <= 4) {
        final seqLen = shape[1];
        final featureDim = shape[2];
        final points = _normalizedPoints(rawPoints, seqLen);
        if (points == null) return null;

        return [
          List<dynamic>.generate(seqLen, (i) {
            final p = points[i];
            return List<dynamic>.generate(featureDim, (j) {
              if (j == 0) return _castValue(p.dx, type);
              if (j == 1) return _castValue(p.dy, type);
              return _castValue(0.0, type);
            });
          }),
        ];
      }

      if (shape[1] == 2 && shape[2] > 2) {
        final seqLen = shape[2];
        final points = _normalizedPoints(rawPoints, seqLen);
        if (points == null) return null;
        final xs = points.map((p) => _castValue(p.dx, type)).toList();
        final ys = points.map((p) => _castValue(p.dy, type)).toList();
        return [
          [xs, ys],
        ];
      }

      return null;
    }

    if (shape.length == 4) {
      // [1, H, W, C] image-like input
      final height = shape[1];
      final width = shape[2];
      final channels = shape[3];
      if (height <= 0 || width <= 0 || channels <= 0) return null;

      final points = _normalizedPoints(rawPoints, 96);
      if (points == null) return null;
      final raster = _rasterizeStroke(points, width: width, height: height);

      return [
        List<dynamic>.generate(height, (y) {
          return List<dynamic>.generate(width, (x) {
            final pixel = raster[y][x];
            if (channels == 1) {
              return [_castValue(pixel, type)];
            }
            return List<dynamic>.generate(
              channels,
              (_) => _castValue(pixel, type),
            );
          });
        }),
      ];
    }

    return null;
  }

  List<Offset>? _normalizedPoints(List<Offset> rawPoints, int count) {
    if (rawPoints.length < 8 || count < 2) return null;
    final resampled = _fallbackMatcher._resample(rawPoints, count);
    final scaled = _fallbackMatcher._scaleToUnit(resampled);
    return scaled;
  }

  List<List<double>> _rasterizeStroke(
    List<Offset> points, {
    required int width,
    required int height,
  }) {
    final image = List.generate(height, (_) => List<double>.filled(width, 0.0));
    for (var i = 1; i < points.length; i++) {
      final a = points[i - 1];
      final b = points[i];
      final ax = (a.dx * (width - 1)).clamp(0.0, (width - 1).toDouble());
      final ay = (a.dy * (height - 1)).clamp(0.0, (height - 1).toDouble());
      final bx = (b.dx * (width - 1)).clamp(0.0, (width - 1).toDouble());
      final by = (b.dy * (height - 1)).clamp(0.0, (height - 1).toDouble());

      final steps = math.max((bx - ax).abs(), (by - ay).abs()).ceil();
      final maxSteps = math.max(steps, 1);
      for (var s = 0; s <= maxSteps; s++) {
        final t = s / maxSteps;
        final x = (ax + (bx - ax) * t).round().clamp(0, width - 1);
        final y = (ay + (by - ay) * t).round().clamp(0, height - 1);
        image[y][x] = 1.0;
        if (x > 0) image[y][x - 1] = math.max(image[y][x - 1], 0.55);
        if (x < width - 1) image[y][x + 1] = math.max(image[y][x + 1], 0.55);
        if (y > 0) image[y - 1][x] = math.max(image[y - 1][x], 0.55);
        if (y < height - 1) image[y + 1][x] = math.max(image[y + 1][x], 0.55);
      }
    }
    return image;
  }

  dynamic _castValue(double value, TensorType type) {
    switch (type) {
      case TensorType.float32:
      case TensorType.float64:
      case TensorType.float16:
        return value;
      case TensorType.uint8:
        return (value.clamp(0.0, 1.0) * 255).round();
      case TensorType.int8:
        return (value.clamp(0.0, 1.0) * 255 - 128).round();
      case TensorType.int16:
      case TensorType.int32:
      case TensorType.int64:
        return (value.clamp(0.0, 1.0) * 1000).round();
      case TensorType.boolean:
        return value >= 0.5;
      case TensorType.string:
        return value.toStringAsFixed(4);
      case TensorType.noType:
      case TensorType.complex64:
      case TensorType.complex128:
      case TensorType.uint64:
      case TensorType.resource:
      case TensorType.variant:
      case TensorType.uint32:
      case TensorType.uint16:
      case TensorType.int4:
        return value;
    }
  }

  dynamic _createTensorBuffer(List<int> shape, TensorType type) {
    if (shape.isEmpty) {
      return _castValue(0.0, type);
    }

    final first = shape.first;
    final rest = shape.sublist(1);
    return List<dynamic>.generate(
      first,
      (_) => _createTensorBuffer(rest, type),
      growable: false,
    );
  }

  void _flattenNumeric(dynamic value, List<double> output) {
    if (value is num) {
      output.add(value.toDouble());
      return;
    }

    if (value is List) {
      for (final element in value) {
        _flattenNumeric(element, output);
      }
    }
  }

  List<double>? _normalizeScores(
    List<double> rawScores, {
    required int expectedLength,
  }) {
    if (expectedLength <= 0 || rawScores.isEmpty) return null;

    final scores = rawScores.take(expectedLength).toList();
    while (scores.length < expectedLength) {
      scores.add(0.0);
    }

    if (scores.any((v) => !v.isFinite)) {
      return null;
    }

    final minScore = scores.reduce(math.min);
    final maxScore = scores.reduce(math.max);
    final sum = scores.fold<double>(0.0, (acc, value) => acc + value);

    if (minScore >= 0 && maxScore <= 1.0 && sum > 0.0) {
      return scores.map((v) => v / sum).toList();
    }

    final stabilized = scores.map((v) => math.exp(v - maxScore)).toList();
    final softmaxDenominator = stabilized.fold<double>(
      0.0,
      (acc, value) => acc + value,
    );
    if (softmaxDenominator <= 0.0) {
      return null;
    }
    return stabilized.map((v) => v / softmaxDenominator).toList();
  }
}

class AirQuizScreen extends StatefulWidget {
  const AirQuizScreen({super.key});

  @override
  State<AirQuizScreen> createState() => _AirQuizScreenState();
}

class _AirQuizScreenState extends State<AirQuizScreen>
    with TickerProviderStateMixin {
  CameraController? _cameraController;
  List<CameraDescription> _availableCameras = [];
  CameraLensDirection _activeLensDirection = CameraLensDirection.front;
  bool _cameraReady = false;
  bool _switchingCamera = false;

  HandLandmarkerPlugin? _handLandmarker;
  bool _processingFrame = false;

  bool _handVisible = false;
  bool _isDrawingGesture = false;
  Offset? _smoothedIndexTip;

  final GlobalKey _canvasKey = GlobalKey();
  final ValueNotifier<int> _canvasRevision = ValueNotifier<int>(0);
  final ValueNotifier<_CursorState?> _cursorState =
      ValueNotifier<_CursorState?>(null);

  final List<Offset> _attemptPoints = [];
  Path _attemptPath = Path();
  bool _segmentOpen = false;

  late AnimationController _pulseController;
  late Animation<double> _pulseAnim;

  final _shapeMatcher = _ShapeMatcher();
  late final _TfLiteShapeClassifier _tfliteClassifier;
  final Color _brushColor = const Color(0xFF00F5A0);
  final double _brushSize = 6.0;
  bool _modelReady = false;
  String _modelStatus = 'Loading model...';

  int _levelIndex = 0;
  int _promptIndex = 0;
  int _totalScore = 0;
  int _levelScore = 0;
  int _combo = 0;
  int _attemptsForPrompt = 0;
  bool _gameCompleted = false;

  QuizShapeType? _lastDetectedShape;
  double _lastConfidence = 0.0;
  String _feedbackMessage = 'Pinch thumb + index and draw the target shape.';
  Color _feedbackColor = Colors.white70;

  static const List<QuizLevel> _levels = [
    QuizLevel(
      index: 1,
      passScore: 110,
      targets: [QuizShapeType.circle, QuizShapeType.line],
    ),
    QuizLevel(
      index: 2,
      passScore: 200,
      targets: [
        QuizShapeType.square,
        QuizShapeType.triangle,
        QuizShapeType.circle,
      ],
    ),
    QuizLevel(
      index: 3,
      passScore: 300,
      targets: [
        QuizShapeType.star,
        QuizShapeType.square,
        QuizShapeType.triangle,
        QuizShapeType.circle,
      ],
    ),
    QuizLevel(
      index: 4,
      passScore: 390,
      targets: [
        QuizShapeType.star,
        QuizShapeType.circle,
        QuizShapeType.square,
        QuizShapeType.triangle,
        QuizShapeType.line,
      ],
    ),
  ];

  static const double _pinchThreshold = 0.08;
  static const double _cursorSmoothingFactor = 0.45;
  static const double _minPointDistance = 1.2;
  static const int _maxAttemptPoints = 1800;

  static const int _indexMcpIdx = 5;
  static const int _indexPipIdx = 6;
  static const int _indexTipIdx = 8;
  static const int _middleMcpIdx = 9;
  static const int _middleTipIdx = 12;
  static const int _ringMcpIdx = 13;
  static const int _ringTipIdx = 16;
  static const int _thumbTipIdx = 4;
  static const double _indexUpThreshold = 0.015;
  static const double _backHandDepthThreshold = 0.004;

  QuizLevel get _currentLevel => _levels[_levelIndex];
  QuizShapeType get _currentTarget => _currentLevel.targets[_promptIndex];

  @override
  void initState() {
    super.initState();

    _tfliteClassifier = _TfLiteShapeClassifier(fallbackMatcher: _shapeMatcher);

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    )..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 0.9, end: 1.1).animate(_pulseController);

    _initShapeModel();
    _initCamera();
  }

  @override
  void dispose() {
    _pulseController.dispose();
    _cameraController?.stopImageStream();
    _cameraController?.dispose();
    _handLandmarker?.dispose();
    _tfliteClassifier.close();
    _canvasRevision.dispose();
    _cursorState.dispose();
    super.dispose();
  }

  Future<void> _initShapeModel() async {
    final loaded = await _tfliteClassifier.load();
    if (!mounted) return;

    setState(() {
      _modelReady = loaded;
      if (loaded) {
        final inputShape = _tfliteClassifier.inputShape;
        _modelStatus = inputShape == null
            ? 'Model ready'
            : 'Model ready (input: $inputShape)';
      } else {
        final error = _tfliteClassifier.errorMessage;
        _modelStatus = error == null
            ? 'Model failed, fallback active'
            : 'Model failed, fallback active (${error.split('\n').first})';
      }
    });
  }

  Future<void> _initCamera() async {
    final status = await Permission.camera.request();
    if (!status.isGranted) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Camera permission denied')));
      return;
    }

    _availableCameras = await availableCameras();
    if (_availableCameras.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('No cameras available')));
      return;
    }

    final preferred =
        _cameraForLens(_activeLensDirection) ?? _availableCameras.first;
    await _startCamera(preferred);
  }

  CameraDescription? _cameraForLens(CameraLensDirection lensDirection) {
    for (final camera in _availableCameras) {
      if (camera.lensDirection == lensDirection) {
        return camera;
      }
    }
    return null;
  }

  Future<void> _startCamera(CameraDescription description) async {
    _processingFrame = true;

    final oldController = _cameraController;
    if (oldController != null) {
      try {
        if (oldController.value.isStreamingImages) {
          await oldController.stopImageStream();
        }
      } catch (_) {}
      await oldController.dispose();
    }

    try {
      final controller = CameraController(
        description,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );

      await controller.initialize();
      await controller.lockCaptureOrientation(DeviceOrientation.portraitUp);

      _cameraController = controller;
      _activeLensDirection = description.lensDirection;
      _cameraReady = true;
      _handVisible = false;
      _isDrawingGesture = false;
      _smoothedIndexTip = null;
      _cursorState.value = null;
      _segmentOpen = false;
      _clearAttempt();

      _handLandmarker ??= HandLandmarkerPlugin.create(
        numHands: 1,
        minHandDetectionConfidence: 0.4,
        delegate: HandLandmarkerDelegate.gpu,
      );

      await controller.startImageStream(_onCameraImage);
      if (mounted) {
        setState(() {});
      }
    } finally {
      _processingFrame = false;
    }
  }

  Future<void> _toggleCamera() async {
    if (_switchingCamera || _availableCameras.isEmpty) return;

    final targetLensDirection =
        _activeLensDirection == CameraLensDirection.front
        ? CameraLensDirection.back
        : CameraLensDirection.front;
    final targetCamera = _cameraForLens(targetLensDirection);
    if (targetCamera == null) return;

    setState(() {
      _switchingCamera = true;
      _cameraReady = false;
    });

    try {
      await _startCamera(targetCamera);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to switch camera: $e')));
    } finally {
      if (mounted) {
        setState(() => _switchingCamera = false);
      }
    }
  }

  Size? _portraitPreviewSize() {
    final previewSize = _cameraController?.value.previewSize;
    if (previewSize == null) return null;
    return Size(previewSize.height, previewSize.width);
  }

  double _clamp01(double v) => v.clamp(0.0, 1.0).toDouble();

  Offset _mapLandmarkToPreviewSpace(double lx, double ly) {
    final controller = _cameraController;
    if (controller == null) {
      return Offset(_clamp01(lx), _clamp01(ly));
    }

    final sensorOrientation = controller.description.sensorOrientation;
    final isFrontCamera =
        controller.description.lensDirection == CameraLensDirection.front;

    double px;
    double py;
    if (sensorOrientation == 90) {
      px = 1.0 - ly;
      py = lx;
    } else if (sensorOrientation == 270) {
      px = ly;
      py = 1.0 - lx;
    } else if (sensorOrientation == 180) {
      px = lx;
      py = 1.0 - ly;
    } else {
      px = 1.0 - lx;
      py = ly;
    }

    if (isFrontCamera) {
      px = 1.0 - px;
    }

    return Offset(_clamp01(px), _clamp01(py));
  }

  Offset _mapPreviewPointToViewport(Offset point, Size viewportSize) {
    final previewSize = _portraitPreviewSize();
    if (previewSize == null ||
        viewportSize.width <= 0 ||
        viewportSize.height <= 0) {
      return Offset(_clamp01(point.dx), _clamp01(point.dy));
    }

    final scale = math.max(
      viewportSize.width / previewSize.width,
      viewportSize.height / previewSize.height,
    );
    final scaledPreview = Size(
      previewSize.width * scale,
      previewSize.height * scale,
    );
    final cropX = (scaledPreview.width - viewportSize.width) / 2;
    final cropY = (scaledPreview.height - viewportSize.height) / 2;

    final x = point.dx * scaledPreview.width - cropX;
    final y = point.dy * scaledPreview.height - cropY;
    return Offset(
      _clamp01(x / viewportSize.width),
      _clamp01(y / viewportSize.height),
    );
  }

  void _onCameraImage(CameraImage image) {
    if (_processingFrame ||
        _handLandmarker == null ||
        _cameraController == null) {
      return;
    }
    _processingFrame = true;

    try {
      final hands = _handLandmarker!.detect(
        image,
        _cameraController!.description.sensorOrientation,
      );
      _onHandResult(hands);
    } catch (_) {
    } finally {
      _processingFrame = false;
    }
  }

  void _onHandResult(List<Hand> hands) {
    if (!mounted) return;

    if (hands.isEmpty) {
      final wasHandVisible = _handVisible;
      final wasDrawing = _isDrawingGesture;
      _handVisible = false;
      _isDrawingGesture = false;
      _smoothedIndexTip = null;
      _segmentOpen = false;
      _cursorState.value = null;
      if (wasHandVisible || wasDrawing) {
        setState(() {});
      }
      return;
    }

    final hand = hands.first;
    final landmarks = hand.landmarks;
    final indexMcp = landmarks[_indexMcpIdx];
    final indexPip = landmarks[_indexPipIdx];
    final indexTip = landmarks[_indexTipIdx];
    final middleMcp = landmarks[_middleMcpIdx];
    final middleTip = landmarks[_middleTipIdx];
    final ringMcp = landmarks[_ringMcpIdx];
    final ringTip = landmarks[_ringTipIdx];
    final thumbTip = landmarks[_thumbTipIdx];

    final renderBox =
        _canvasKey.currentContext?.findRenderObject() as RenderBox?;
    final viewportSize = renderBox?.size ?? Size.zero;

    final indexMcpViewport = _mapPreviewPointToViewport(
      _mapLandmarkToPreviewSpace(indexMcp.x, indexMcp.y),
      viewportSize,
    );
    final indexPipViewport = _mapPreviewPointToViewport(
      _mapLandmarkToPreviewSpace(indexPip.x, indexPip.y),
      viewportSize,
    );
    final indexViewport = _mapPreviewPointToViewport(
      _mapLandmarkToPreviewSpace(indexTip.x, indexTip.y),
      viewportSize,
    );
    final thumbViewport = _mapPreviewPointToViewport(
      _mapLandmarkToPreviewSpace(thumbTip.x, thumbTip.y),
      viewportSize,
    );

    final previousSmoothed = _smoothedIndexTip;
    final smoothed = previousSmoothed == null
        ? indexViewport
        : Offset.lerp(previousSmoothed, indexViewport, _cursorSmoothingFactor)!;
    _smoothedIndexTip = smoothed;

    final pinchDistance = (indexViewport - thumbViewport).distance;
    final pinching = pinchDistance < _pinchThreshold;

    final indexUp =
        indexViewport.dy + _indexUpThreshold < indexPipViewport.dy &&
        indexPipViewport.dy + _indexUpThreshold < indexMcpViewport.dy;
    final tipsAvgZ = (indexTip.z + middleTip.z + ringTip.z) / 3.0;
    final knucklesAvgZ = (indexMcp.z + middleMcp.z + ringMcp.z) / 3.0;
    final backOfHandFacing = tipsAvgZ > knucklesAvgZ + _backHandDepthThreshold;

    final useIndexUpGesture = _activeLensDirection == CameraLensDirection.back;
    final drawingGestureActive = useIndexUpGesture
        ? (indexUp && backOfHandFacing)
        : pinching;

    final wasHandVisible = _handVisible;
    final wasDrawing = _isDrawingGesture;
    _handVisible = true;
    _isDrawingGesture = drawingGestureActive;

    if (drawingGestureActive && !wasDrawing) {
      _segmentOpen = false;
    }
    if (!drawingGestureActive && wasDrawing) {
      _segmentOpen = false;
    }

    _cursorState.value = _CursorState(
      position: smoothed,
      isDrawing: drawingGestureActive,
      color: _brushColor,
    );

    if (drawingGestureActive &&
        renderBox != null &&
        !_gameCompleted &&
        _attemptPoints.length < _maxAttemptPoints) {
      final canvasPoint = Offset(
        smoothed.dx * renderBox.size.width,
        smoothed.dy * renderBox.size.height,
      );
      _addPointToAttempt(canvasPoint);
    }

    if (!wasHandVisible || wasDrawing != _isDrawingGesture) {
      setState(() {});
    }
  }

  void _addPointToAttempt(Offset point) {
    if (_attemptPoints.isNotEmpty) {
      final last = _attemptPoints.last;
      if ((point - last).distance < _minPointDistance) {
        return;
      }
    }

    if (!_segmentOpen) {
      _attemptPath.moveTo(point.dx, point.dy);
      _segmentOpen = true;
    } else {
      _attemptPath.lineTo(point.dx, point.dy);
    }

    _attemptPoints.add(point);
    _markCanvasDirty();
  }

  void _clearAttempt() {
    _attemptPoints.clear();
    _attemptPath = Path();
    _segmentOpen = false;
    _markCanvasDirty();
  }

  void _markCanvasDirty() {
    _canvasRevision.value = _canvasRevision.value + 1;
  }

  double _requiredConfidence(QuizShapeType shape) {
    switch (shape) {
      case QuizShapeType.circle:
        return 0.62;
      case QuizShapeType.square:
        return 0.62;
      case QuizShapeType.triangle:
        return 0.62;
      case QuizShapeType.star:
        return 0.58;
      case QuizShapeType.line:
        return 0.66;
    }
  }

  int _roundPoints(double confidence) {
    final base = (confidence * 100).round();
    final comboBonus = _combo * 12;
    return 20 + base + comboBonus;
  }

  void _submitAttempt() {
    if (_gameCompleted) {
      _restartGame();
      return;
    }

    if (_attemptPoints.length < 20) {
      setState(() {
        _feedbackColor = Colors.orangeAccent;
        _feedbackMessage = 'Draw a longer shape before submitting.';
      });
      return;
    }

    final result = _tfliteClassifier.recognize(_attemptPoints);
    final engineLabel = _modelReady ? 'TFLite' : 'fallback';
    final target = _currentTarget;
    final targetConfidence = result.confidenceFor(target);
    final detected = result.bestShape;
    final required = _requiredConfidence(target);
    final matched = detected == target && targetConfidence >= required;

    setState(() {
      _attemptsForPrompt++;
      _lastDetectedShape = detected;
      _lastConfidence = targetConfidence;

      if (matched) {
        final gained = _roundPoints(targetConfidence);
        _totalScore += gained;
        _levelScore += gained;
        _combo++;
        _feedbackColor = const Color(0xFF00F5A0);
        _feedbackMessage =
            'Nice! ${target.label} matched ${(targetConfidence * 100).round()}% (+$gained)';

        if (_promptIndex < _currentLevel.targets.length - 1) {
          _promptIndex++;
          _attemptsForPrompt = 0;
        } else {
          _resolveLevelEnd();
        }
      } else {
        _combo = 0;
        _feedbackColor = const Color(0xFFFFB142);
        _feedbackMessage =
            'Not a match. $engineLabel saw ${detected.label.toLowerCase()} '
            '(${(result.confidenceFor(detected) * 100).round()}%). Try again.';
      }
    });

    _clearAttempt();
  }

  void _resolveLevelEnd() {
    final level = _currentLevel;
    if (_levelScore >= level.passScore) {
      if (_levelIndex >= _levels.length - 1) {
        _gameCompleted = true;
        _feedbackColor = const Color(0xFF55EFC4);
        _feedbackMessage = 'All levels completed. Tap Submit to restart.';
      } else {
        final clearedLevel = level.index;
        _levelIndex++;
        _promptIndex = 0;
        _levelScore = 0;
        _combo = 0;
        _attemptsForPrompt = 0;
        _feedbackColor = const Color(0xFF74B9FF);
        _feedbackMessage =
            'Level $clearedLevel cleared. Level ${_levels[_levelIndex].index} unlocked.';
      }
    } else {
      final missing = level.passScore - _levelScore;
      _promptIndex = 0;
      _levelScore = 0;
      _combo = 0;
      _attemptsForPrompt = 0;
      _feedbackColor = const Color(0xFFFF7675);
      _feedbackMessage =
          'Level ${level.index} failed (need $missing more points). Retry the level.';
    }
  }

  void _skipTarget() {
    if (_gameCompleted) return;

    setState(() {
      _combo = 0;
      _attemptsForPrompt = 0;
      _feedbackColor = Colors.white70;
      _feedbackMessage = 'Target skipped. Score unchanged.';

      if (_promptIndex < _currentLevel.targets.length - 1) {
        _promptIndex++;
      } else {
        _resolveLevelEnd();
      }
    });
    _clearAttempt();
  }

  void _retryLevel() {
    setState(() {
      _promptIndex = 0;
      _levelScore = 0;
      _combo = 0;
      _attemptsForPrompt = 0;
      _feedbackColor = Colors.white70;
      _feedbackMessage = 'Level restarted. Draw the target shape.';
    });
    _clearAttempt();
  }

  void _restartGame() {
    setState(() {
      _gameCompleted = false;
      _levelIndex = 0;
      _promptIndex = 0;
      _totalScore = 0;
      _levelScore = 0;
      _combo = 0;
      _attemptsForPrompt = 0;
      _lastDetectedShape = null;
      _lastConfidence = 0.0;
      _feedbackColor = Colors.white70;
      _feedbackMessage = 'Game restarted. Draw the target shape.';
    });
    _clearAttempt();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            if (_cameraReady && _cameraController != null)
              Positioned.fill(child: _buildCameraPreview())
            else
              _buildLoadingCamera(),
            Positioned.fill(
              child: RepaintBoundary(
                key: _canvasKey,
                child: ValueListenableBuilder<int>(
                  valueListenable: _canvasRevision,
                  builder: (context, revision, _) => CustomPaint(
                    painter: _AttemptPainter(
                      path: _attemptPath,
                      color: _brushColor,
                      width: _brushSize,
                      revision: revision,
                    ),
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: ValueListenableBuilder<_CursorState?>(
                valueListenable: _cursorState,
                builder: (context, cursor, _) {
                  if (cursor == null) return const SizedBox.shrink();
                  return LayoutBuilder(
                    builder: (context, constraints) {
                      final dx = cursor.position.dx * constraints.maxWidth;
                      final dy = cursor.position.dy * constraints.maxHeight;
                      return Stack(
                        children: [
                          Positioned(
                            left: dx - 18,
                            top: dy - 18,
                            child: AnimatedBuilder(
                              animation: _pulseAnim,
                              builder: (context, child) => Transform.scale(
                                scale: cursor.isDrawing
                                    ? _pulseAnim.value
                                    : 1.0,
                                child: Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: cursor.isDrawing
                                          ? cursor.color
                                          : Colors.white54,
                                      width: 2.5,
                                    ),
                                    color: cursor.isDrawing
                                        ? cursor.color.withValues(alpha: 0.24)
                                        : Colors.transparent,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Positioned(
                            left: dx - 5,
                            top: dy - 5,
                            child: Container(
                              width: 10,
                              height: 10,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: cursor.isDrawing
                                    ? cursor.color
                                    : Colors.white,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
            Positioned(top: 0, left: 0, right: 0, child: _buildTopBar()),
            _buildGamePanel(),
            _buildBottomControls(),
          ],
        ),
      ),
    );
  }

  Widget _buildCameraPreview() {
    final controller = _cameraController;
    final previewSize = _portraitPreviewSize();
    if (controller == null || previewSize == null) {
      return const SizedBox.shrink();
    }

    return ClipRect(
      child: FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(
          width: previewSize.width,
          height: previewSize.height,
          child: CameraPreview(controller),
        ),
      ),
    );
  }

  Widget _buildLoadingCamera() {
    return Container(
      color: const Color(0xFF0A0E27),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: Color(0xFF00F5A0)),
            SizedBox(height: 20),
            Text('Starting camera...', style: TextStyle(color: Colors.white70)),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black.withValues(alpha: 0.72), Colors.transparent],
        ),
      ),
      child: Row(
        children: [
          _iconButton(
            icon: Icons.arrow_back_rounded,
            onTap: () => Navigator.of(context).pop(),
          ),
          const SizedBox(width: 12),
          const Text(
            'Air Drawing Quiz',
            style: TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
          const Spacer(),
          Opacity(
            opacity: _switchingCamera ? 0.6 : 1.0,
            child: _iconButton(
              icon: Icons.cameraswitch_rounded,
              onTap: _switchingCamera ? () {} : _toggleCamera,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGamePanel() {
    final level = _currentLevel;
    final target = _currentTarget;
    final progress =
        (level.passScore == 0 ? 0.0 : (_levelScore / level.passScore))
            .clamp(0.0, 1.0)
            .toDouble();

    return Positioned(
      top: 74,
      left: 14,
      right: 14,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white.withValues(alpha: 0.15)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _statChip(
                  icon: Icons.layers_rounded,
                  label: 'Level ${level.index}/${_levels.length}',
                ),
                const SizedBox(width: 8),
                _statChip(
                  icon: Icons.flag_rounded,
                  label:
                      'Round ${_promptIndex + 1}/${_currentLevel.targets.length}',
                ),
                const Spacer(),
                _statChip(
                  icon: target.icon,
                  label: target.label,
                  color: const Color(0xFF00F5A0),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Text(
                  'Total Score: $_totalScore',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                Text(
                  'Level Score: $_levelScore / ${level.passScore}',
                  style: const TextStyle(color: Colors.white70),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 7,
                backgroundColor: Colors.white12,
                valueColor: const AlwaysStoppedAnimation<Color>(
                  Color(0xFF00F5A0),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  'Combo x$_combo',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const SizedBox(width: 14),
                Text(
                  'Attempts: $_attemptsForPrompt',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const Spacer(),
                Text(
                  _modelReady ? 'Engine: TFLite' : 'Engine: Fallback',
                  style: TextStyle(
                    color: _modelReady
                        ? const Color(0xFF55EFC4)
                        : Colors.orangeAccent,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 10),
                if (_lastDetectedShape != null)
                  Text(
                    'AI: ${_lastDetectedShape!.label} ${(_lastConfidence * 100).round()}%',
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _modelStatus,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.68),
                fontSize: 11,
              ),
            ),
            if (_gameCompleted) ...[
              const SizedBox(height: 8),
              const Text(
                'Campaign complete. Tap Submit to restart.',
                style: TextStyle(
                  color: Color(0xFF55EFC4),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBottomControls() {
    return Positioned(
      bottom: 0,
      left: 0,
      right: 0,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 20),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: [Colors.black.withValues(alpha: 0.82), Colors.transparent],
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: _feedbackColor.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(28),
                border: Border.all(
                  color: _feedbackColor.withValues(alpha: 0.6),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _gameCompleted
                        ? Icons.emoji_events_rounded
                        : Icons.psychology,
                    color: _feedbackColor,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      _feedbackMessage,
                      style: TextStyle(
                        color: _feedbackColor,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _actionButton(
                    icon: Icons.delete_outline_rounded,
                    label: 'Clear',
                    color: Colors.redAccent,
                    onTap: _clearAttempt,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _actionButton(
                    icon: Icons.skip_next_rounded,
                    label: 'Skip',
                    color: const Color(0xFFFFB142),
                    onTap: _skipTarget,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _actionButton(
                    icon: Icons.check_circle_outline_rounded,
                    label: _gameCompleted ? 'Restart' : 'Submit',
                    color: const Color(0xFF00F5A0),
                    onTap: _submitAttempt,
                    strong: true,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (!_gameCompleted)
              Text(
                'Required confidence for ${_currentTarget.label}: '
                '${(_requiredConfidence(_currentTarget) * 100).round()}%',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.72),
                  fontSize: 12,
                ),
              )
            else
              TextButton.icon(
                onPressed: _retryLevel,
                icon: const Icon(Icons.replay_rounded, color: Colors.white70),
                label: const Text(
                  'Replay Current Level',
                  style: TextStyle(color: Colors.white70),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _iconButton({required IconData icon, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.15),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: Colors.white, size: 20),
      ),
    );
  }

  Widget _actionButton({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
    bool strong = false,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 46,
        decoration: BoxDecoration(
          color: strong ? color : color.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: color.withValues(alpha: 0.55), width: 1.3),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: strong ? Colors.black : color, size: 18),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(
                color: strong ? Colors.black : color,
                fontWeight: FontWeight.w700,
                fontSize: 13,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _statChip({
    required IconData icon,
    required String label,
    Color color = Colors.white70,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 14),
          const SizedBox(width: 5),
          Text(label, style: TextStyle(color: color, fontSize: 11.5)),
        ],
      ),
    );
  }
}

class _AttemptPainter extends CustomPainter {
  final Path path;
  final Color color;
  final double width;
  final int revision;

  const _AttemptPainter({
    required this.path,
    required this.color,
    required this.width,
    required this.revision,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_AttemptPainter oldDelegate) {
    return revision != oldDelegate.revision ||
        color != oldDelegate.color ||
        width != oldDelegate.width;
  }
}
