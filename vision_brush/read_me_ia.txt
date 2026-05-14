VISION BRUSH - IA/AI NOTES
==========================

Date: 2026-03-02
Project: vision_brush
File: read_me_ia.txt

1) IA used in drawing features
------------------------------
A) Hand tracking AI (on-device)
- Library: hand_landmarker (MediaPipe Tasks)
- Output: 21 hand landmarks (x, y, z) per frame
- Usage: Detect drawing gesture and cursor position in air
- Runtime: Local device (GPU delegate enabled)

B) Shape recognition AI for Air Quiz (on-device)
- Model file: assets/models/vision_brush_shape_model.tflite
- Runtime library: tflite_flutter
- Screen: lib/screens/air_quiz_screen.dart
- Class: _TfLiteShapeClassifier
- Purpose: classify the drawn stroke into shape classes

2) Model loading and fallback behavior
--------------------------------------
- App tries to load `vision_brush_shape_model.tflite` at quiz startup.
- If model loads successfully:
  - Quiz uses TFLite inference engine.
- If model fails to load or inference fails:
  - Quiz automatically falls back to local heuristic matcher (_ShapeMatcher).
- UI displays current engine status: `Engine: TFLite` or `Engine: Fallback`.

3) Preprocessing before model inference
---------------------------------------
The stroke is preprocessed on-device before inference:
- resampling to fixed-length point sequence
- normalization to [0..1] coordinates
- adaptation to model input tensor shape

Supported input tensor patterns in current code:
- [1, N]
- [1, N, 2]
- [1, 2, N]
- [1, H, W, C] (stroke rasterized to image)

4) Output post-processing
-------------------------
- First output tensor is read and flattened.
- Scores are normalized (probability-like normalization or softmax when needed).
- Score indices are mapped to shape labels.
- Predicted shape = class with highest score.

5) Label mapping
----------------
- Primary labels source: assets/models/lable.txt
- If labels file is invalid/missing, default order is used:
  1. circle
  2. square
  3. triangle
  4. star
  5. line

Note:
- `lable.txt` spelling is kept as-is to match existing project file name.

6) Scoring and levels
---------------------
- Submit compares target shape vs predicted shape + confidence threshold.
- Score includes confidence-based points + combo bonus.
- Levels unlock based on pass score.

7) Privacy / data flow
----------------------
- No cloud AI is used for shape classification.
- No camera frames are sent to external servers by quiz logic.
- Inference runs fully on-device.

8) Tuning points
----------------
In lib/screens/air_quiz_screen.dart:
- _requiredConfidence(...) : strictness per shape
- _roundPoints(...) : score curve
- _levels : difficulty and progression
- _cursorSmoothingFactor / _minPointDistance : draw smoothness vs responsiveness

