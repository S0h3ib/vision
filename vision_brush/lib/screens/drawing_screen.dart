import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:hand_landmarker/hand_landmarker.dart';
import 'package:image_gallery_saver/image_gallery_saver.dart';
import 'package:permission_handler/permission_handler.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Data models
// ─────────────────────────────────────────────────────────────────────────────

/// A single continuous stroke produced by the pinch gesture.
class _Stroke {
  final Color color;
  final double width;
  final Path path = Path();
  Offset? _lastPoint;
  int _pointCount = 0;

  _Stroke({required this.color, required this.width});

  Offset? get lastPoint => _lastPoint;
  int get pointCount => _pointCount;

  void addPoint(Offset point) {
    if (_pointCount == 0) {
      path.moveTo(point.dx, point.dy);
    } else {
      path.lineTo(point.dx, point.dy);
    }
    _lastPoint = point;
    _pointCount++;
  }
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

// ─────────────────────────────────────────────────────────────────────────────
// DrawingScreen
// ─────────────────────────────────────────────────────────────────────────────

class DrawingScreen extends StatefulWidget {
  const DrawingScreen({super.key});

  @override
  State<DrawingScreen> createState() => _DrawingScreenState();
}

class _DrawingScreenState extends State<DrawingScreen>
    with TickerProviderStateMixin {
  // ── Camera ──────────────────────────────────────────────────────────────────
  CameraController? _cameraController;
  List<CameraDescription> _availableCameras = [];
  CameraLensDirection _activeLensDirection = CameraLensDirection.front;
  bool _cameraReady = false;
  bool _switchingCamera = false;

  // ── Hand Landmarker ─────────────────────────────────────────────────────────
  HandLandmarkerPlugin? _handLandmarker;
  bool _processingFrame = false;

  // Normalised [0,1] positions of the index tip and thumb tip.
  bool _handVisible = false;
  bool _isPinching = false;
  Offset? _smoothedIndexTip;

  // ── Drawing state ───────────────────────────────────────────────────────────
  final List<_Stroke> _strokes = [];
  _Stroke? _currentStroke;
  final ValueNotifier<int> _canvasRevision = ValueNotifier<int>(0);
  final ValueNotifier<_CursorState?> _cursorState =
      ValueNotifier<_CursorState?>(null);

  // ── Settings ─────────────────────────────────────────────────────────────────
  Color _brushColor = const Color(0xFFA29BFE);
  double _brushSize = 6.0;

  // ── Misc ────────────────────────────────────────────────────────────────────
  final GlobalKey _canvasKey = GlobalKey();
  late AnimationController _pulseController;
  late Animation<double> _pulseAnim;

  // Pinch-distance threshold (normalised units, hand is ~0.2 wide in frame)
  static const double _pinchThreshold = 0.08;
  static const double _indexUpThreshold = 0.015;
  static const double _backHandDepthThreshold = 0.004;

  static const double _cursorSmoothingFactor = 0.45;
  static const double _minPointDistance = 1.2;

  // ── Landmark indices (MediaPipe 21-point model) ───────────────────────────
  static const int _indexMcpIdx = 5;
  static const int _indexPipIdx = 6;
  static const int _indexTipIdx = 8;
  static const int _middleMcpIdx = 9;
  static const int _middleTipIdx = 12;
  static const int _ringMcpIdx = 13;
  static const int _ringTipIdx = 16;
  static const int _thumbTipIdx = 4;

  @override
  void initState() {
    super.initState();

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    )..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 0.9, end: 1.1).animate(_pulseController);

    _initCamera();
  }

  // ── Camera initialisation ────────────────────────────────────────────────────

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
      } catch (_) {
        // Ignore stream-stop race conditions while switching camera.
      }
      await oldController.dispose();
    }

    try {
      final controller = CameraController(
        description,
        ResolutionPreset.medium, // 640 x 480 - good balance for ML
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );

      await controller.initialize();
      await controller.lockCaptureOrientation(DeviceOrientation.portraitUp);

      _cameraController = controller;
      _activeLensDirection = description.lensDirection;
      _cameraReady = true;
      _handVisible = false;
      _isPinching = false;
      _smoothedIndexTip = null;
      _cursorState.value = null;
      _endStroke();

      if (_handLandmarker == null) {
        await _initHandLandmarker();
      }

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

    if (targetCamera == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            targetLensDirection == CameraLensDirection.back
                ? 'Back camera is not available on this device'
                : 'Front camera is not available on this device',
          ),
        ),
      );
      return;
    }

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

  // ── Hand Landmarker initialisation ──────────────────────────────────────────

  Future<void> _initHandLandmarker() async {
    _handLandmarker = HandLandmarkerPlugin.create(
      numHands: 1,
      minHandDetectionConfidence: 0.4,
      delegate: HandLandmarkerDelegate.gpu,
    );
  }

  Size? _portraitPreviewSize() {
    final previewSize = _cameraController?.value.previewSize;
    if (previewSize == null) return null;
    // The camera stream is landscape-native; in portrait we use swapped dimensions.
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

    // Base remap to portrait preview coordinates (non-mirrored space).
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

    // Front preview is already mirrored by CameraX; align landmarks to that view.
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

    // Match the same cover behavior used by the preview layer.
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

  // ── Camera frame processing ──────────────────────────────────────────────────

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
    } catch (e) {
      // Handle error silently to avoid disrupting camera stream
    } finally {
      _processingFrame = false;
    }
  }

  // ── Hand landmark result callback ────────────────────────────────────────────

  void _onHandResult(List<Hand> hands) {
    if (!mounted) return;

    if (hands.isEmpty) {
      final wasHandVisible = _handVisible;
      final wasDrawing = _isPinching;
      _handVisible = false;
      _isPinching = false;
      _smoothedIndexTip = null;
      _cursorState.value = null;
      if (wasDrawing) {
        _endStroke();
      }
      if (wasHandVisible || wasDrawing) {
        setState(() {});
      }
      return;
    }

    final hand = hands.first; // First detected hand
    final landmarks = hand.landmarks;
    final indexMcp = landmarks[_indexMcpIdx];
    final indexPip = landmarks[_indexPipIdx];
    final index = landmarks[_indexTipIdx]; // Landmark
    final middleMcp = landmarks[_middleMcpIdx];
    final middleTip = landmarks[_middleTipIdx];
    final ringMcp = landmarks[_ringMcpIdx];
    final ringTip = landmarks[_ringTipIdx];
    final thumb = landmarks[_thumbTipIdx];

    // ── Coordinate remapping ────────────────────────────────────────────────
    // On Android, the front camera sensor is physically rotated 90° CCW.
    // MediaPipe receives the raw sensor frame, so its x/y are in landscape
    // space: landmark.x goes top→bottom of portrait screen,
    //         landmark.y goes left→right of portrait screen.
    //
    // To convert landmark (lx, ly) → normalised portrait (px, py):
    //   px =        ly        (landscape-y becomes portrait-x)
    //   py = 1.0 - lx         (landscape-x, flipped, becomes portrait-y)
    //
    // The preview is also mirror-flipped for front-cam selfie feel,
    // so we additionally flip px:  px = 1.0 - ly
    //
    // Result:  px = 1.0 - ly,  py = 1.0 - lx
    final renderBox =
        _canvasKey.currentContext?.findRenderObject() as RenderBox?;
    final viewportSize = renderBox?.size ?? Size.zero;
    final indexMcpPosPreview = _mapLandmarkToPreviewSpace(
      indexMcp.x,
      indexMcp.y,
    );
    final indexPipPosPreview = _mapLandmarkToPreviewSpace(
      indexPip.x,
      indexPip.y,
    );
    final indexPosPreview = _mapLandmarkToPreviewSpace(index.x, index.y);
    final thumbPosPreview = _mapLandmarkToPreviewSpace(thumb.x, thumb.y);
    final indexMcpPosViewport = _mapPreviewPointToViewport(
      indexMcpPosPreview,
      viewportSize,
    );
    final indexPipPosViewport = _mapPreviewPointToViewport(
      indexPipPosPreview,
      viewportSize,
    );
    final indexPosViewport = _mapPreviewPointToViewport(
      indexPosPreview,
      viewportSize,
    );
    final thumbPosViewport = _mapPreviewPointToViewport(
      thumbPosPreview,
      viewportSize,
    );

    final previousSmoothed = _smoothedIndexTip;
    final smoothed = previousSmoothed == null
        ? indexPosViewport
        : Offset.lerp(
            previousSmoothed,
            indexPosViewport,
            _cursorSmoothingFactor,
          )!;
    _smoothedIndexTip = smoothed;

    final pinchDistance = (indexPosViewport - thumbPosViewport).distance;
    final pinching = pinchDistance < _pinchThreshold;
    final indexUp =
        indexPosViewport.dy + _indexUpThreshold < indexPipPosViewport.dy &&
        indexPipPosViewport.dy + _indexUpThreshold < indexMcpPosViewport.dy;
    final tipsAvgZ = (index.z + middleTip.z + ringTip.z) / 3.0;
    final knucklesAvgZ = (indexMcp.z + middleMcp.z + ringMcp.z) / 3.0;
    final backOfHandFacing = tipsAvgZ > knucklesAvgZ + _backHandDepthThreshold;
    final useIndexUpGesture = _activeLensDirection == CameraLensDirection.back;
    final drawingGestureActive = useIndexUpGesture
        ? indexUp && backOfHandFacing
        : pinching;

    final wasHandVisible = _handVisible;
    final wasDrawing = _isPinching;
    _handVisible = true;

    if (drawingGestureActive && !_isPinching) {
      _currentStroke = _Stroke(color: _brushColor, width: _brushSize);
      _strokes.add(_currentStroke!);
    } else if (!drawingGestureActive && _isPinching) {
      _endStroke();
    }
    _isPinching = drawingGestureActive;

    _cursorState.value = _CursorState(
      position: smoothed,
      isDrawing: drawingGestureActive,
      color: _brushColor,
    );

    if (_isPinching && _currentStroke != null && renderBox != null) {
      final size = renderBox.size;
      final nextPoint = Offset(
        smoothed.dx * size.width,
        smoothed.dy * size.height,
      );
      final lastPoint = _currentStroke!.lastPoint;
      if (lastPoint == null ||
          (nextPoint - lastPoint).distance >= _minPointDistance) {
        _currentStroke!.addPoint(nextPoint);
        _markCanvasDirty();
      }
    }

    if (!wasHandVisible || wasDrawing != _isPinching) {
      setState(() {});
    }
  }

  void _endStroke() {
    _currentStroke = null;
  }

  void _markCanvasDirty() {
    _canvasRevision.value = _canvasRevision.value + 1;
  }

  // ── Save to gallery ──────────────────────────────────────────────────────────

  Future<void> _saveToGallery() async {
    final status = await Permission.storage.request();
    if (!status.isGranted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Storage permission denied')),
      );
      return;
    }

    try {
      final boundary =
          _canvasKey.currentContext!.findRenderObject()
              as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 3.0);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      final pngBytes = byteData!.buffer.asUint8List();

      final result = await ImageGallerySaver.saveImage(
        Uint8List.fromList(pngBytes),
        quality: 95,
        name: 'vision_brush_${DateTime.now().millisecondsSinceEpoch}',
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result['isSuccess'] == true
                ? '🎨 Drawing saved to gallery!'
                : 'Failed to save drawing',
          ),
          backgroundColor: result['isSuccess'] == true
              ? const Color(0xFF6C5CE7)
              : Colors.red,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error saving: $e'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // ── Color picker dialog ──────────────────────────────────────────────────────

  void _showColorPicker() {
    Color tempColor = _brushColor;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1E3E),
        title: const Text(
          'Pick a colour',
          style: TextStyle(color: Colors.white),
        ),
        content: SingleChildScrollView(
          child: HueRingPicker(
            pickerColor: _brushColor,
            onColorChanged: (c) => tempColor = c,
            enableAlpha: false,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text(
              'Cancel',
              style: TextStyle(color: Colors.white54),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF6C5CE7),
            ),
            onPressed: () {
              setState(() => _brushColor = tempColor);
              Navigator.pop(ctx);
            },
            child: const Text('Select'),
          ),
        ],
      ),
    );
  }

  // ── Brush size dialog ────────────────────────────────────────────────────────

  void _showBrushSizePicker() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1A1E3E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Brush Size',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 24),
              Center(
                child: Container(
                  width: _brushSize * 4,
                  height: _brushSize * 4,
                  decoration: BoxDecoration(
                    color: _brushColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
              Slider(
                value: _brushSize,
                min: 2,
                max: 40,
                activeColor: const Color(0xFF6C5CE7),
                inactiveColor: Colors.white24,
                onChanged: (v) {
                  setLocal(() {});
                  setState(() => _brushSize = v);
                },
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: const [
                  Text('Fine', style: TextStyle(color: Colors.white54)),
                  Text('Thick', style: TextStyle(color: Colors.white54)),
                ],
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  // ── Dispose ──────────────────────────────────────────────────────────────────

  @override
  void dispose() {
    _pulseController.dispose();
    _cameraController?.stopImageStream();
    _cameraController?.dispose();
    _handLandmarker?.dispose();
    _canvasRevision.dispose();
    _cursorState.dispose();
    super.dispose();
  }

  // ── Build ────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            // ── 1. Camera preview (full screen, mirrored) ──────────────────
            if (_cameraReady && _cameraController != null)
              Positioned.fill(child: _buildCameraPreview())
            else
              _buildLoadingCamera(),

            // ── 2. Drawing canvas (transparent overlay) ───────────────────
            Positioned.fill(
              child: RepaintBoundary(
                key: _canvasKey,
                child: ValueListenableBuilder<int>(
                  valueListenable: _canvasRevision,
                  builder: (context, revision, _) => CustomPaint(
                    painter: _DrawingPainter(
                      strokes: _strokes,
                      revision: revision,
                    ),
                  ),
                ),
              ),
            ),

            // ── 3. Hand cursor overlay ────────────────────────────────────
            Positioned.fill(
              child: ValueListenableBuilder<_CursorState?>(
                valueListenable: _cursorState,
                builder: (ctx, cursor, _) {
                  if (cursor == null) return const SizedBox.shrink();

                  return LayoutBuilder(
                    builder: (ctx, constraints) {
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
                                        ? cursor.color.withValues(alpha: 0.25)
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

            // ── 4. Top bar ─────────────────────────────────────────────────
            Positioned(top: 0, left: 0, right: 0, child: _buildTopBar()),

            // ── 5. Bottom toolbar ──────────────────────────────────────────
            Positioned(bottom: 0, left: 0, right: 0, child: _buildToolbar()),

            // ── 6. Status pill ─────────────────────────────────────────────
            Positioned(
              bottom: 90,
              left: 0,
              right: 0,
              child: _buildStatusPill(),
            ),
          ],
        ),
      ),
    );
  }

  // ── Sub-widgets ──────────────────────────────────────────────────────────────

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
            CircularProgressIndicator(color: Color(0xFF6C5CE7)),
            SizedBox(height: 20),
            Text('Starting camera…', style: TextStyle(color: Colors.white70)),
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
          colors: [Colors.black.withValues(alpha: 0.7), Colors.transparent],
        ),
      ),
      child: Row(
        children: [
          // Back
          _iconButton(
            Icons.arrow_back_rounded,
            () => Navigator.of(context).pop(),
          ),
          const SizedBox(width: 12),
          const Text(
            'Vision Brush',
            style: TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
          const Spacer(),
          // Switch camera
          Opacity(
            opacity: _switchingCamera ? 0.6 : 1.0,
            child: _iconButton(
              Icons.cameraswitch_rounded,
              _switchingCamera ? () {} : _toggleCamera,
              tooltip: 'Switch camera',
            ),
          ),
          const SizedBox(width: 10),
          // Save
          _iconButton(
            Icons.save_alt_rounded,
            _saveToGallery,
            tooltip: 'Save to gallery',
          ),
        ],
      ),
    );
  }

  Widget _buildToolbar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Colors.black.withValues(alpha: 0.8), Colors.transparent],
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          // Clear
          _toolButton(
            icon: Icons.delete_outline_rounded,
            label: 'Clear',
            onTap: () {
              setState(() {
                _strokes.clear();
                _currentStroke = null;
              });
              _markCanvasDirty();
            },
            color: Colors.redAccent,
          ),

          // Colour
          GestureDetector(
            onTap: _showColorPicker,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: _brushColor,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 2.5),
                    boxShadow: [
                      BoxShadow(
                        color: _brushColor.withValues(alpha: 0.5),
                        blurRadius: 10,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Colour',
                  style: TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ],
            ),
          ),

          // Brush size
          _toolButton(
            icon: Icons.brush_rounded,
            label: 'Size',
            onTap: _showBrushSizePicker,
            color: const Color(0xFFA29BFE),
          ),

          // Save
          _toolButton(
            icon: Icons.photo_library_outlined,
            label: 'Save',
            onTap: _saveToGallery,
            color: const Color(0xFF00F5A0),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusPill() {
    String label;
    Color color;
    IconData icon;
    final useIndexUpGesture = _activeLensDirection == CameraLensDirection.back;

    if (_switchingCamera) {
      label = 'Switching camera...';
      color = Colors.orange;
      icon = Icons.cameraswitch_rounded;
    } else if (!_cameraReady) {
      label = 'Starting camera…';
      color = Colors.orange;
      icon = Icons.camera_alt_outlined;
    } else if (!_handVisible) {
      label = 'Show your hand';
      color = Colors.white54;
      icon = Icons.back_hand_outlined;
    } else if (_isPinching) {
      label = 'Drawing ✏️';
      color = _brushColor;
      icon = Icons.edit_rounded;
    } else {
      label = useIndexUpGesture
          ? 'Show back of hand + raise index'
          : 'Pinch to draw';
      color = Colors.white70;
      icon = useIndexUpGesture
          ? Icons.touch_app_outlined
          : Icons.pinch_outlined;
    }

    return Center(
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(30),
          border: Border.all(color: color.withValues(alpha: 0.6), width: 1.5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 16),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _iconButton(IconData icon, VoidCallback onTap, {String? tooltip}) {
    final btn = GestureDetector(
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
    if (tooltip != null) return Tooltip(message: tooltip, child: btn);
    return btn;
  }

  Widget _toolButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    required Color color,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.2),
              shape: BoxShape.circle,
              border: Border.all(
                color: color.withValues(alpha: 0.5),
                width: 1.5,
              ),
            ),
            child: Icon(icon, color: color, size: 22),
          ),
          const SizedBox(height: 4),
          Text(
            label,
            style: const TextStyle(color: Colors.white70, fontSize: 11),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Custom painter
// ─────────────────────────────────────────────────────────────────────────────

class _DrawingPainter extends CustomPainter {
  final List<_Stroke> strokes;
  final int revision;

  const _DrawingPainter({required this.strokes, required this.revision});

  @override
  void paint(Canvas canvas, Size size) {
    for (final stroke in strokes) {
      if (stroke.pointCount <= 0) continue;

      final paint = Paint()
        ..color = stroke.color
        ..strokeWidth = stroke.width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;

      if (stroke.pointCount == 1 && stroke.lastPoint != null) {
        canvas.drawCircle(
          stroke.lastPoint!,
          stroke.width / 2,
          Paint()
            ..color = stroke.color
            ..style = PaintingStyle.fill,
        );
        continue;
      }

      canvas.drawPath(stroke.path, paint);
    }
  }

  @override
  bool shouldRepaint(_DrawingPainter old) => revision != old.revision;
}
