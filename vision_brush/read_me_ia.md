VISION BRUSH - IA/AI NOTES
==========================

Date: 2026-03-02
File: read_me_ia.txt

1) AI components used
---------------------
A) Hand tracking AI (on-device)
- Library: hand_landmarker plugin (MediaPipe Tasks / Hand Landmarker)
- Purpose: Detect one hand and return 21 landmarks per frame (x, y, z)
- Runtime: On device (GPU delegate enabled)
- No cloud inference is used for hand tracking.

B) Shape checking AI (local heuristic recognizer)
- Implemented in: lib/screens/air_quiz_screen.dart
- Class: _ShapeMatcher
- Purpose: Compare air-drawn path against templates (circle, square, triangle, star, line)
- Method used:
  1. Resample stroke to fixed number of points
  2. Normalize (rotation/scale/translation)
  3. Compare to template paths with average distance
  4. Add priors (closure score + corner count estimate)
  5. Produce confidence score [0..1] per shape
- Best-confidence shape is considered AI detection result.

2) Gesture logic used in quiz mode
----------------------------------
- Front camera: draw when thumb + index are pinched.
- Back camera: draw when index-up + back-of-hand gesture is detected.
- Cursor position is smoothed using interpolation.
- Point sampling uses minimum distance to reduce jitter and lag.

3) Scoring and levels
---------------------
- Each successful submit gives points from:
  - confidence score
  - base points
  - combo bonus
- Level progression:
  - level has targets list + pass score
  - user draws target, presses Submit
  - AI checks match (shape + confidence threshold)
  - pass score unlocks next level

4) Confidence thresholds (current defaults)
-------------------------------------------
- Circle: 0.62
- Square: 0.62
- Triangle: 0.62
- Star: 0.58
- Line: 0.66

5) What is NOT used
-------------------
- No online API calls for the quiz checker
- No LLM/cloud model for shape evaluation
- No storage of camera frames to a server

6) Tuning points (if needed)
----------------------------
In lib/screens/air_quiz_screen.dart:
- _requiredConfidence(...): shape strictness
- _roundPoints(...): score curve
- _cursorSmoothingFactor: cursor smoothness
- _minPointDistance: point density / lag balance
- _levels: difficulty, targets, passScore

7) Limitations
--------------
- Shape check is lightweight local AI, not a full deep model.
- Very fast drawings, occlusions, or partial shapes can lower confidence.
- Star/triangle recognition can vary with extreme stroke order.

