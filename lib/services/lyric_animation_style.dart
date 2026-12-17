/// Lyrics animation style (relying on folia-major’s multi-style lyrics animation system and
/// rewriting it in pure Flutter).
///
/// Each style corresponds to an independent look and feel:
/// - [classic] Monet classic: sweep word by word + current word bounce + distance attenuation + spring scrolling
/// - [typewriter] Typewriter: type out word by word, with a flashing cursor on the right side of the current word, no glow, no amplification,
/// Completely different from the "classic sweep" (zoom emphasis) movement form
/// - [meteor] Meteor Fall: The whole sentence lights up together first, and the sung words are slowly spinning out of place and floating towards
/// bottom of the screen, and randomly stacked at the bottom (the falling layer covers the entire lyrics viewport)
/// - [pv] Lumiere text PV: single line giant text + breath shaking + four-point flash point,
/// Bezier fly-in + particle trail + collapse and disaggregation when cutting
/// - [echo] Lumiere Lyrics Echo: Sweep + Lyrics blast out hollow word fragments and drift background
/// - [drop] Gravity Fall: The sung words fall from a height into place, splashing halos and debris when they hit the ground.
/// - [burst] Left and right ejection: Characters are ejected alternately from left/right at high speed, with smear and overshoot rebound.
/// - [cube] Three-dimensional screw-in: the word block is screwed in around the vertical axis (with thickness and projection), and the characters continue to rotate
/// - [punch] Impact word blast: The sung word shrinks from twice its size to the right position, exploding a shock wave ring
/// - [wave] Water wave reflection: up and down word by word, there is a mirror reflection below the line fading out with the wave
///
/// The last six types (meteor / drop~wave) are all composed of `lyrics_view_widget.dart`
/// `_MotionLinePainter` **Word-by-word redraw**, the same method as "Text PV/Echo Fragment";
/// When you just apply a Transform to the entire row, they become indistinguishable from each other (which is why they were redone).
/// - [mixed] Hybrid mode: an independent style, but no single form of its own - **each lyric
/// Only present the current sentence (text PV stage), and randomly obtain a complete style in the pool**
/// (See [kLyricMixedStylePool]), one sentence at a time
///
/// The style is persisted in PreferencesService (only the name string is stored to avoid circular
/// dependencies).
library;

import 'dart:math' as math;

enum LyricAnimationStyle {
  classic,
  typewriter,

  /// Meteor Fall: The whole sentence lights up together first, and the sung words are out of place,
  /// slowly rotating + swinging left and right, floating to the bottom of the screen and stacked
  /// randomly (only remaining traces are left in the line, and the falling and stacking are
  /// completed by the falling layer covering the viewport).
  meteor,

  pv,
  echo,

  /// Gravity Fall: The sung words fall from above, and the halo + debris fall to the ground (see
  /// [_MotionLinePainter]).
  drop,

  /// Left and right ejection: Odd and even characters pop up from the left/right at high speed
  /// respectively, with smear + overshoot rebound.
  burst,

  /// Three-dimensional screw-in: The text blocks with thickness and projection are screwed in
  /// around the vertical axis, and the characters continue to rotate (3D text blocks).
  cube,

  /// Impact explosion: The sung words shrink from 2.4 times to the position and explode the shock
  /// wave ring, and the unsung words retreat to the distant view.
  punch,

  /// Ripple float: literally float + mirror reflection.
  wave,

  /// Mixed mode: It is an independent style in itself. The look and feel is "single sentence stage
  /// + a random style for each sentence".
  mixed;

  /// Restored by persistent string; unknown values (including remnants of old versions) and users
  /// that have never been set fall back to [mixed] (default style).
  ///
  /// Smooth mapping of historical names to avoid loss of old user settings:
  /// - `glow` → [typewriter] (old "glow sweep" has been replaced by typewriter)
  /// - `immersive` → [meteor] (The old "Immersive Giant Screen" has been completely replaced by Meteor Fall)
  /// - `fade`  → [drop]
  /// - `slide` → [burst]
  /// - `rotate`→ [cube]
  /// - `zoom`  → [punch]
  /// These old styles have been completely reworked (the look and feel are completely different from the old versions), and the names are retained just to not jump back to the default.
  static LyricAnimationStyle fromName(String? name) {
    switch (name) {
      case 'glow':
        return typewriter;
      case 'immersive':
        return meteor;
      case 'fade':
        return drop;
      case 'slide':
        return burst;
      case 'rotate':
        return cube;
      case 'zoom':
        return punch;
    }
    for (final s in values) {
      if (s.name == name) return s;
    }
    return mixed;
  }
}

/// Mixed-mode sentence-by-sentence style pool: excluding [LyricAnimationStyle.mixed] itself to
/// avoid self-references.
///
/// The number of sentences in a song is usually greater than the length of Chi, so the style will
/// inevitably be repeated several times in the same song - this is intentional: too long Chi will
/// make two adjacent sentences have the same look and feel, and lose the recognition of "each
/// sentence is unique".
const List<LyricAnimationStyle> kLyricMixedStylePool = [
  LyricAnimationStyle.classic,
  LyricAnimationStyle.typewriter,
  LyricAnimationStyle.meteor,
  LyricAnimationStyle.pv,
  LyricAnimationStyle.echo,
  LyricAnimationStyle.drop,
  LyricAnimationStyle.burst,
  LyricAnimationStyle.cube,
  LyricAnimationStyle.punch,
  LyricAnimationStyle.wave,
];

/// Generate a mixed-mode **verse-by-sentence style plan**: the i-th lyric corresponds to the i-th
/// style in the return value, and is fixed throughout the entire song (same lyrics, same plan).
///
/// The arrangement method is **shuffling and rotating** instead of independent random drawing: in
/// each round, the entire style pool is shuffled and dealt in sequence, and then shuffled again ⇒
/// In any consecutive [kLyricMixedStylePool.length] sentence, **each style appears once** (the
/// user's appeal is "every sentence is different"; pure random sampling will miss most of the
/// styles in short songs, and the same style will be drawn out in long songs). Repeat after more
/// than one round.
///
/// ⚠️ It must be scheduled once and then read only, and re-rolling is prohibited during line
/// breaks/frame-by-frame: Each re-roll will change the font size and line height of the sentence. ⇒
/// The measurement signature is invalid. ⇒ The entire list will be re-layout, and the change in
/// line height will push the scroll target away, which is manifested as "reloading to the first
/// line after a sentence + transition lag". After scheduling, the style of the same sentence
/// remains constant, and the look and feel is still "one random type for each sentence", but there
/// is zero rearrangement overhead.
List<LyricAnimationStyle> buildMixedStylePlan(int count, math.Random rng) {
  final pool = kLyricMixedStylePool;
  if (count <= 0) return const [];
  final plan = <LyricAnimationStyle>[];
  LyricAnimationStyle? prev;
  while (plan.length < count) {
    final bag = List<LyricAnimationStyle>.of(pool)..shuffle(rng);
    // The head of the new round should not be the same as the tail of the previous round, otherwise the seams will look "not changed".
    if (prev != null && bag.first == prev && bag.length > 1) {
      final first = bag[0];
      bag[0] = bag[1];
      bag[1] = first;
    }
    for (final style in bag) {
      if (plan.length >= count) break;
      plan.add(style);
      prev = style;
    }
  }
  return plan;
}
