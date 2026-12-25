import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import '../../tokens/app_colors.dart';
import '../../tokens/app_radius.dart';

/// 左滑露出一个操作按钮的列表行（例如设备列表的「移出设备」）。
///
/// 滑开只是露出按钮，**不会直接执行**：要再点一次按钮才触发 [onAction]。
/// 滑开后点行本身只收回，不触发行自己的点击。
///
/// 同一个列表的各行共用一个 [openRow]，值是当前滑开那一行的 [rowId]：滑开另一行、
/// 或由页面置为 null（例如列表滚动时），这一行自动收回。
class AppSwipeAction extends StatefulWidget {
  const AppSwipeAction({
    required this.rowId,
    required this.openRow,
    required this.actionLabel,
    required this.onAction,
    required this.child,
    this.actionKey,
    super.key,
  });

  final String rowId;
  final ValueNotifier<String?> openRow;
  final String actionLabel;
  final VoidCallback onAction;
  final Widget child;
  final Key? actionKey;

  static const double actionWidth = 88;

  /// 按钮和滑开的行之间的间隔。
  static const double gap = 8;

  @override
  State<AppSwipeAction> createState() => _AppSwipeActionState();
}

class _AppSwipeActionState extends State<AppSwipeAction>
    with SingleTickerProviderStateMixin {
  static const double _extent = AppSwipeAction.actionWidth + AppSwipeAction.gap;

  /// 松手速度超过它就按方向开合，不看滑了多远。
  static const double _flingVelocity = 300;

  late final AnimationController _slide = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );

  bool get _isOpen => widget.openRow.value == widget.rowId;

  @override
  void initState() {
    super.initState();
    widget.openRow.addListener(_settle);
  }

  @override
  void didUpdateWidget(AppSwipeAction oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.openRow != widget.openRow) {
      oldWidget.openRow.removeListener(_settle);
      widget.openRow.addListener(_settle);
    }
    if (oldWidget.openRow != widget.openRow ||
        oldWidget.rowId != widget.rowId) {
      _settle();
    }
  }

  @override
  void dispose() {
    widget.openRow.removeListener(_settle);
    _slide.dispose();
    super.dispose();
  }

  void _settle() {
    if (_isOpen) {
      _slide.forward();
    } else {
      _slide.reverse();
    }
  }

  void _setOpen(bool open) {
    if (open) {
      widget.openRow.value = widget.rowId;
    } else if (_isOpen) {
      widget.openRow.value = null;
    }
    // 值没变时监听不会触发（滑了一半又松手），这里补一次归位。
    _settle();
  }

  void _onDragStart(DragStartDetails details) {
    // 开始滑这一行，先收回别的行。
    if (!_isOpen) widget.openRow.value = null;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    _slide.value -= (details.primaryDelta ?? 0) / _extent;
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (velocity.abs() > _flingVelocity) {
      _setOpen(velocity < 0);
    } else {
      _setOpen(_slide.value > .5);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      // 读屏用户不方便左滑，直接从操作菜单里选。
      customSemanticsActions: <CustomSemanticsAction, VoidCallback>{
        CustomSemanticsAction(label: widget.actionLabel): widget.onAction,
      },
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: _onDragStart,
        onHorizontalDragUpdate: _onDragUpdate,
        onHorizontalDragEnd: _onDragEnd,
        onHorizontalDragCancel: _settle,
        child: AnimatedBuilder(
          animation: _slide,
          child: widget.child,
          builder: (context, child) {
            final revealed = _slide.value > 0;
            return Stack(
              fit: StackFit.passthrough,
              children: <Widget>[
                // 收回时整个不画：既点不到，也不会从圆角后面露出底色。
                if (revealed)
                  Positioned(
                    top: 0,
                    right: 0,
                    bottom: 0,
                    width: AppSwipeAction.actionWidth,
                    child: _action(),
                  ),
                Transform.translate(
                  offset: Offset(-_extent * _slide.value, 0),
                  child: Stack(
                    fit: StackFit.passthrough,
                    children: <Widget>[
                      child!,
                      if (revealed)
                        Positioned.fill(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _setOpen(false),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _action() {
    return Material(
      color: AppColors.danger,
      borderRadius: AppRadius.card,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: widget.actionKey,
        onTap: widget.onAction,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            // 系统字号调大时整体缩小，不截断。
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                widget.actionLabel,
                maxLines: 1,
                style: const TextStyle(
                  color: AppColors.surface,
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
