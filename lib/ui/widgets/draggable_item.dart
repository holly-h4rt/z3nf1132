import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/drag_payload.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/webdav_debug_log.dart';

/// An independent drag and drop component that does not listen to any provider to avoid rebuilding
/// and interrupting long press gestures.
class DraggableItem extends StatefulWidget {
  final Widget child;
  final Widget feedback;
  final DragPayload data;

  /// How long do you have to press and hold for "drag and drop sorting"?
  ///
  /// ## Why change back to 500ms (2026-11-28 Round 14)
  ///
  /// This value was previously raised from 600ms to **1000ms** on the grounds that "the longer the
  /// dead line is, the less likely it is to be misjudged when the main thread is paused." **This
  /// choice is directly falsified by the real machine logs**:
  ///
  /// In the fourteenth round of logs, the user’s actual long press gesture was only twice:
  /// * `Long press gesture #6, press 528ms, maximum displacement 9.8px`
  /// * `Long press gesture #8 Press 808ms, maximum displacement 3.8px` (almost completely still)
  ///
  /// ⇒ When the dead line is set to 1000ms, **long pressing the browsing item 100% cannot reach the dead line**,
  /// `DelayedMultiDragGestureRecognizer` never resolve(accepted)
  /// ⇒ `onDragStarted` does not trigger ⇒ `onLongPress` does not trigger
  /// ⇒ Nothing happens when the user presses for a long time, and there is no long press log on the App side.
  ///
  /// This is the **definite reason** for "completely unresponsive when long pressing" (the long
  /// press callback on the App side is 0 times, which is completely consistent with this).
  ///
  /// Now change back to the Flutter framework's own `kLongPressTimeout` (500ms), which is
  /// consistent with the dead line of `LongPressGestureRecognizer` ⇒ The two types of long press
  /// behaviors are aligned. The risk of "misjudgment caused by main thread pause" is taken care of
  /// elsewhere: the long press action is only triggered once in `onDragStarted`, and repeated
  /// triggering has been removed in the eleventh round.
  final Duration delay;
  final VoidCallback? onLongPress;
  final VoidCallback? onDragStarted;

  const DraggableItem({
    super.key,
    required this.child,
    required this.feedback,
    required this.data,
    this.delay = const Duration(milliseconds: 500),
    this.onLongPress,
    this.onDragStarted,
  });

  @override
  State<DraggableItem> createState() => _DraggableItemState();
}

class _DraggableItemState extends State<DraggableItem> {
  bool _hasMoved = false;

  @override
  Widget build(BuildContext context) {
    // Note: Here we deliberately no longer use Listener to set fileDragInteracting "at the moment of pressing".
    // The file item occupies the vast majority of the browsing page area. Once pressed, it will be suppressed. Ordinary left and right sliding on the file
    // All will be accidentally killed, showing page cutting failure/extreme insensitivity (v1.1.41 problem).
    // Instead, it is set only after dragging "actually starts" (onDragStarted), and resets when it ends;
    // Ordinary taps/swipes that don't trigger dragging with a long press are completely unaffected.
    //
    // ⚠️ The outer Listener **only collects evidence** and does not perform any state intervention.
    //
    // It uses `HitTestBehavior.translucent`: it must join the hit path (so "if the finger has
    // "falling on the browse item" is definitely observable), but it does not intercept children and does not participate in the gesture arena.
    // ⇒ It will not take away InkWell's tap, nor will it affect dragging.
    //
    // Purpose: `LongPressDraggable` uses `DelayedMultiDragGestureRecognizer`,
    // It **doesn't** have callbacks like `onLongPressDown` and cannot be directly proven like a classification card
    // "The recognizer received down". Here we take a step back and do some planning at the moment of pressing:
    // * There is this ⇒ The finger does fall on this control (the hit path is established);
    // * No ⇒ The finger is not on the browse item at all.
    // Coupled with the "long press and drag to grab gesture" in `onDragStarted`, you can
    // "Not received down" and "received but not at the dead line" are completely separated.
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        WebdavDebugLog.logAlways(
          '[tap] Long press (browse item) ${widget.data.isRemote ? 'remote' : 'local'}'
          'items=${widget.data.paths.length}',
        );
      },
      child: LongPressDraggable<DragPayload>(
        data: widget.data,
        feedback: widget.feedback,
        dragAnchorStrategy: pointerDragAnchorStrategy,
        delay: widget.delay,
        // ⚠️ Explicit opaque (2026-11-28 Round 14).
        //
        // `Draggable` Default `hitTestBehavior: HitTestBehavior.deferToChild`
        // (Framework source code `widgets/drag_target.dart`) ⇒ Its `Listener` is only in
        // **The child will receive pointer down only if it is hit first**.
        //
        // The hittable children of the browse item are only icons and text (`RenderParagraph.hitTestSelf => true`),
        // The rest of the card (padding, space between icon and text) **hits nothing**
        // ⇒ The long press recognizer is not in the hit path at all ⇒ The long press never triggers.
        //
        // `opaque` Let the entire browse item (including the blank area) be counted as a hit,
        // Guaranteed `DelayedMultiDragGestureRecognizer` 100% received down.
        hitTestBehavior: HitTestBehavior.opaque,
        onDragStarted: () {
          _hasMoved = false;
          // Evidence collection: The long press recognizer captured the gesture ⇒ The tap of the child InkWell will be **reject**
          // ⇒ onTap is never triggered ⇒ The user sees "No response after clicking".
          // This log can distinguish the two causes of "robbed by long press" and "cancelled by reconstruction".
          WebdavDebugLog.logAlways(
            '[tap] Long press and drag to grab gesture items=${widget.data.paths.length}',
          );
          final provider = context.read<FileManagerProvider>();
          provider.setDragging(true);
          provider.setFileDragInteracting(true);
          // ★★ The long press action** is only triggered once here** (repaired in the eleventh round on 2026-11-28).
          //
          // `LongPressDraggable` uses `DelayedMultiDragGestureRecognizer` in
          // **When the dead line arrives** resolve(accepted) ⇒ Drag **Start immediately** ⇒
          // `onDragStarted` Trigger ⇒ **"Hold down" can also trigger long press**.
          //
          // The old implementation hangs the long press action on `onDragEnd` (`!_hasMoved`), so:
          // ① onDragStarted is triggered once (the moment the long press is recognized);
          // ② onDragEnd is triggered again when it is lifted.
          // ⇒ The file is offset back and forth by "Select → Cancel Now", and the **net effect is zero**
          // ⇒ What the user sees is "no response at all when long pressed" (100% reproduction in actual test).
          //
          // Now the action only hangs on onDragStarted, and `onDragEnd` is no longer triggered repeatedly.
          widget.onLongPress?.call();
          widget.onDragStarted?.call();
        },
        onDragUpdate: (details) {
          if (details.delta.dx.abs() > 20.0 || details.delta.dy.abs() > 20.0) {
            _hasMoved = true;
          }
        },
        onDragEnd: (details) {
          final provider = context.read<FileManagerProvider>();
          provider.setDragging(false);
          provider.setFileDragInteracting(false);
          // ⚠️ Here **no longer** triggers `widget.onLongPress`: the long press action is already
          // It has been triggered once in `onDragStarted`. Repeated triggering will cancel it out.
          // `_hasMoved` is only reserved for log judgment and will no longer participate in action decisions.
          if (!_hasMoved) {
            WebdavDebugLog.logAlways(
              '[tap] Long press and drag to end (not moved) items=${widget.data.paths.length}',
            );
          }
        },
        onDraggableCanceled: (velocity, offset) {
          final provider = context.read<FileManagerProvider>();
          provider.setDragging(false);
          provider.setFileDragInteracting(false);
        },
        childWhenDragging: Opacity(opacity: 0.35, child: widget.child),
        child: widget.child,
      ),
    );
  }
}
