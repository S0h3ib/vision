import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hand_landmarker/hand_landmarker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

/// Handles sequence buffering, dataset storage, and export.
class GestureDatasetRecorder {
  static const MethodChannel _androidExportChannel = MethodChannel(
    'vision_brush/export',
  );

  static const List<String> gestureLabels = <String>[
    'grab',
    'release',
    'rotate',
    'idle',
    'spawn_mode',
  ];

  static const int expectedLandmarkCount = 21;
  static const int frameLength = 63;
  static const int sequenceLength = 30;

  final Map<String, List<List<List<double>>>> _dataset = {
    for (final label in gestureLabels) label: <List<List<double>>>[],
  };

  final List<List<double>> _currentSequence = <List<double>>[];

  String _selectedGesture = gestureLabels.first;
  bool _isRecording = false;

  Map<String, List<List<List<double>>>> get dataset => _dataset;
  String get selectedGesture => _selectedGesture;
  bool get isRecording => _isRecording;
  int get currentFrameCount => _currentSequence.length;
  int get currentGestureSamples => _dataset[_selectedGesture]!.length;
  int get totalSamples =>
      _dataset.values.fold<int>(0, (sum, sequences) => sum + sequences.length);

  Map<String, int> get sampleCounts => <String, int>{
    for (final label in gestureLabels) label: _dataset[label]!.length,
  };

  void selectGesture(String gesture) {
    if (_isRecording) return;
    if (_dataset.containsKey(gesture)) {
      _selectedGesture = gesture;
    }
  }

  void startRecording() {
    _isRecording = true;
    _currentSequence.clear();
  }

  void stopRecording() {
    _isRecording = false;
    _currentSequence.clear();
  }

  void resetCurrentSequence() {
    _currentSequence.clear();
  }

  /// Converts 21 landmarks to 63 values and appends one frame.
  /// Returns true only when a full 30-frame sequence is completed and stored.
  bool addLandmarkFrame(List<Landmark> landmarks) {
    if (!_isRecording) return false;
    if (landmarks.length != expectedLandmarkCount) {
      resetCurrentSequence();
      return false;
    }

    final frame = <double>[];
    for (final landmark in landmarks) {
      frame.add(landmark.x);
      frame.add(landmark.y);
      frame.add(landmark.z);
    }

    if (frame.length != frameLength) {
      resetCurrentSequence();
      return false;
    }

    _currentSequence.add(frame);
    if (_currentSequence.length < sequenceLength) {
      return false;
    }

    _dataset[_selectedGesture]!.add(
      _currentSequence
          .map((frameValues) => List<double>.from(frameValues))
          .toList(),
    );
    _currentSequence.clear();
    return true;
  }

  /// Exports one JSON file per gesture.
  ///
  /// On Android: public Downloads/VisionBrushDatasets via MediaStore.
  /// On other platforms: app documents directory.
  Future<Map<String, String>> exportGestureFiles() async {
    if (Platform.isAndroid) {
      return _exportToAndroidDownloads();
    }

    final directory = await getApplicationDocumentsDirectory();
    final encoder = const JsonEncoder.withIndent('  ');
    final writtenFiles = <String, String>{};

    for (final label in gestureLabels) {
      final path = '${directory.path}${Platform.pathSeparator}$label.json';
      final file = File(path);
      await file.writeAsString(
        encoder.convert(_dataset[label] ?? <List<List<double>>>[]),
        flush: true,
      );
      writtenFiles[label] = file.path;
    }

    return writtenFiles;
  }

  Future<Map<String, String>> _exportToAndroidDownloads() async {
    final encoder = const JsonEncoder.withIndent('  ');
    final writtenFiles = <String, String>{};

    for (final label in gestureLabels) {
      final fileName = '$label.json';
      final jsonText = encoder.convert(
        _dataset[label] ?? <List<List<double>>>[],
      );
      final savedPath = await _androidExportChannel.invokeMethod<String>(
        'writeJsonToDownloads',
        <String, dynamic>{'fileName': fileName, 'content': jsonText},
      );

      writtenFiles[label] =
          savedPath ?? 'Downloads/VisionBrushDatasets/$fileName';
    }

    return writtenFiles;
  }
}

class GestureRecorderScreen extends StatefulWidget {
  const GestureRecorderScreen({super.key});

  @override
  State<GestureRecorderScreen> createState() => _GestureRecorderScreenState();
}

class _GestureRecorderScreenState extends State<GestureRecorderScreen> {
  final GestureDatasetRecorder _recorder = GestureDatasetRecorder();

  CameraController? _cameraController;
  HandLandmarkerPlugin? _handLandmarker;
  List<CameraDescription> _availableCameras = <CameraDescription>[];
  CameraLensDirection _activeLensDirection = CameraLensDirection.front;

  bool _cameraReady = false;
  bool _processingFrame = false;
  bool _switchingCamera = false;
  bool _trackingValid = false;
  bool _exporting = false;

  String _statusMessage = 'Press Start Recording to collect a 30-frame sample.';
  String? _lastExportPath;

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  Future<void> _initCamera() async {
    final status = await Permission.camera.request();
    if (!status.isGranted) {
      _showSnackBar('Camera permission denied');
      return;
    }

    _availableCameras = await availableCameras();
    if (_availableCameras.isEmpty) {
      _showSnackBar('No cameras available');
      return;
    }

    final preferred = _availableCameras.firstWhere(
      (camera) => camera.lensDirection == CameraLensDirection.front,
      orElse: () => _availableCameras.first,
    );
    await _startCamera(preferred);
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

      _handLandmarker ??= HandLandmarkerPlugin.create(
        numHands: 1,
        minHandDetectionConfidence: 0.4,
        delegate: HandLandmarkerDelegate.gpu,
      );

      await controller.startImageStream(_onCameraImage);

      if (!mounted) {
        await controller.stopImageStream();
        await controller.dispose();
        return;
      }
      setState(() {
        _cameraController = controller;
        _activeLensDirection = description.lensDirection;
        _cameraReady = true;
        _trackingValid = false;
        _statusMessage = 'Camera ready. Select gesture and press Start.';
      });
    } catch (e) {
      _showSnackBar('Failed to start camera: $e');
    } finally {
      _processingFrame = false;
    }
  }

  Future<void> _toggleCamera() async {
    if (_switchingCamera || _availableCameras.isEmpty) return;

    final targetLens = _activeLensDirection == CameraLensDirection.front
        ? CameraLensDirection.back
        : CameraLensDirection.front;
    final target = _availableCameras.firstWhere(
      (camera) => camera.lensDirection == targetLens,
      orElse: () => _availableCameras.first,
    );

    setState(() {
      _switchingCamera = true;
      _cameraReady = false;
      _trackingValid = false;
    });

    try {
      await _startCamera(target);
    } finally {
      if (mounted) {
        setState(() => _switchingCamera = false);
      }
    }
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
      // Keep stream alive if one frame fails.
    } finally {
      _processingFrame = false;
    }
  }

  void _onHandResult(List<Hand> hands) {
    if (!mounted) return;

    if (hands.isEmpty) {
      _handleTrackingLost('Tracking lost. Sequence reset.');
      return;
    }

    final landmarks = hands.first.landmarks;
    if (landmarks.length != GestureDatasetRecorder.expectedLandmarkCount) {
      _handleTrackingLost(
        'Expected 21 landmarks, got ${landmarks.length}. Sequence reset.',
      );
      return;
    }

    if (!_trackingValid) {
      setState(() => _trackingValid = true);
    }

    if (!_recorder.isRecording) {
      return;
    }

    final sequenceSaved = _recorder.addLandmarkFrame(landmarks);
    setState(() {
      _statusMessage = sequenceSaved
          ? 'Saved sample #${_recorder.currentGestureSamples} for ${_recorder.selectedGesture}.'
          : 'Recording frame ${_recorder.currentFrameCount}/${GestureDatasetRecorder.sequenceLength}';
    });
  }

  void _handleTrackingLost(String message) {
    final hadPartialSequence = _recorder.currentFrameCount > 0;
    final shouldRebuild = hadPartialSequence || _trackingValid;
    if (!shouldRebuild || !mounted) return;

    setState(() {
      _trackingValid = false;
      if (hadPartialSequence) {
        _recorder.resetCurrentSequence();
        _statusMessage = message;
      }
    });
  }

  void _startRecording() {
    if (!_cameraReady) {
      _showSnackBar('Camera is still initializing.');
      return;
    }

    setState(() {
      _recorder.startRecording();
      _statusMessage = 'Recording started for ${_recorder.selectedGesture}.';
    });
  }

  void _stopRecording() {
    if (!_recorder.isRecording) return;
    setState(() {
      _recorder.stopRecording();
      _statusMessage = 'Recording stopped.';
    });
  }

  Future<void> _exportDataset() async {
    if (_exporting) return;

    setState(() => _exporting = true);
    try {
      final files = await _recorder.exportGestureFiles();
      if (!mounted) return;

      final examplePath = files.values.isNotEmpty ? files.values.first : '';
      setState(() {
        _lastExportPath = examplePath;
        _statusMessage = 'Export complete: ${files.length} files written.';
      });
      _showSnackBar('Dataset exported. Check: $examplePath');
    } catch (e) {
      _showSnackBar('Export failed: $e');
    } finally {
      if (mounted) {
        setState(() => _exporting = false);
      }
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    _cameraController?.stopImageStream();
    _cameraController?.dispose();
    _handLandmarker?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final progress =
        _recorder.currentFrameCount / GestureDatasetRecorder.sequenceLength;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Gesture Recorder'),
        actions: [
          IconButton(
            onPressed: _toggleCamera,
            icon: const Icon(Icons.cameraswitch_rounded),
            tooltip: 'Switch camera',
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            _buildCameraPanel(),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Main recording controls.
                    _buildControlCard(progress),
                    const SizedBox(height: 12),
                    _buildCountsCard(),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: 48,
                      child: ElevatedButton.icon(
                        onPressed: _exporting ? null : _exportDataset,
                        icon: const Icon(Icons.download_rounded),
                        label: Text(
                          _exporting
                              ? 'Exporting...'
                              : 'Export Dataset to JSON',
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      _statusMessage,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.85),
                      ),
                    ),
                    if (_lastExportPath != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        'Example export file: $_lastExportPath',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white.withValues(alpha: 0.6),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCameraPanel() {
    return Container(
      width: double.infinity,
      height: 220,
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        color: Colors.black,
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        children: [
          Positioned.fill(
            child: _cameraReady && _cameraController != null
                ? CameraPreview(_cameraController!)
                : const Center(child: CircularProgressIndicator()),
          ),
          Positioned(
            top: 10,
            left: 10,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: _recorder.isRecording ? Colors.red : Colors.grey,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _recorder.isRecording ? 'REC' : 'IDLE',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Icon(
                    _trackingValid
                        ? Icons.pan_tool_alt
                        : Icons.pan_tool_outlined,
                    color: _trackingValid
                        ? Colors.greenAccent
                        : Colors.orangeAccent,
                    size: 16,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    _trackingValid ? 'Tracking' : 'No hand',
                    style: const TextStyle(color: Colors.white),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControlCard(double progress) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white24),
        color: Colors.white.withValues(alpha: 0.05),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Gesture Label',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _recorder.selectedGesture,
            onChanged: _recorder.isRecording
                ? null
                : (value) {
                    if (value == null) return;
                    setState(() {
                      _recorder.selectGesture(value);
                      _statusMessage = 'Selected gesture: $value';
                    });
                  },
            items: GestureDatasetRecorder.gestureLabels
                .map(
                  (label) => DropdownMenuItem<String>(
                    value: label,
                    child: Text(label),
                  ),
                )
                .toList(),
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Frames: ${_recorder.currentFrameCount}/${GestureDatasetRecorder.sequenceLength}',
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: progress.clamp(0.0, 1.0),
            minHeight: 8,
          ),
          const SizedBox(height: 12),
          Text(
            'Samples for current gesture: ${_recorder.currentGestureSamples}',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: _recorder.isRecording ? null : _startRecording,
                  icon: const Icon(Icons.fiber_manual_record_rounded),
                  label: const Text('Start Recording'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _recorder.isRecording ? _stopRecording : null,
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: const Text('Stop Recording'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCountsCard() {
    final counts = _recorder.sampleCounts;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white24),
        color: Colors.white.withValues(alpha: 0.05),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Total samples: ${_recorder.totalSamples}',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 10),
          for (final label in GestureDatasetRecorder.gestureLabels)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Text(label),
                  const Spacer(),
                  Text(
                    '${counts[label]}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
