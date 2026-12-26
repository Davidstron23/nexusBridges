import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

const Duration stillBackdropDelay = Duration(milliseconds: 500);

class StillBackdrop extends StatelessWidget {
  const StillBackdrop({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => StillBackdropBoundary(
    covered: ModalRoute.isCurrentOf(context) == false,
    pixelRatio: MediaQuery.devicePixelRatioOf(context),
    child: child,
  );
}

class StillBackdropBoundary extends SingleChildRenderObjectWidget {
  const StillBackdropBoundary({
    required this.covered,
    required this.pixelRatio,
    required super.child,
    super.key,
  });

  final bool covered;
  final double pixelRatio;

  @override
  RenderStillBackdrop createRenderObject(BuildContext context) =>
      RenderStillBackdrop(covered: covered, pixelRatio: pixelRatio);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderStillBackdrop renderObject,
  ) {
    renderObject
      ..covered = covered
      ..pixelRatio = pixelRatio;
  }
}

class RenderStillBackdrop extends RenderProxyBox {
  RenderStillBackdrop({required this._covered, required this._pixelRatio});

  bool _covered;
  set covered(bool value) {
    if (value == _covered) return;
    _covered = value;
    markNeedsCompositedLayerUpdate();
  }

  double _pixelRatio;
  set pixelRatio(double value) {
    if (value == _pixelRatio) return;
    _pixelRatio = value;
    markNeedsPaint();
  }

  @override
  bool get isRepaintBoundary => true;

  bool get showsImage => (layer as _StillLayer?)?._still != null;

  @override
  OffsetLayer updateCompositedLayer({
    required covariant OffsetLayer? oldLayer,
  }) {
    final layer = oldLayer is _StillLayer ? oldLayer : _StillLayer();
    layer.configure(
      covered: _covered,
      bounds: Offset.zero & size,
      pixelRatio: _pixelRatio,
    );
    return layer;
  }
}

class _StillLayer extends OffsetLayer {
  bool _covered = false;
  Rect _bounds = Rect.zero;
  double _pixelRatio = 1;
  Timer? _timer;
  ui.Picture? _still;
  bool _due = false;
  bool _capturing = false;

  void configure({
    required bool covered,
    required Rect bounds,
    required double pixelRatio,
  }) {
    if (covered == _covered && bounds == _bounds && pixelRatio == _pixelRatio) {
      return;
    }
    _covered = covered;
    _bounds = bounds;
    _pixelRatio = pixelRatio;
    _release();
    markNeedsAddToScene();
  }

  void _release() {
    _timer?.cancel();
    _timer = null;
    _still?.dispose();
    _still = null;
    _due = false;
  }

  void _onCalm() {
    _timer = null;
    _due = true;
    markNeedsAddToScene();
    SchedulerBinding.instance.scheduleFrame();
  }

  ui.Picture _capture() {
    final image = toImageSync(_bounds, pixelRatio: _pixelRatio);
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..scale(1 / _pixelRatio)
      ..drawImage(image, Offset.zero, Paint());
    image.dispose();
    return recorder.endRecording();
  }

  @override
  void addToScene(ui.SceneBuilder builder) {
    final due = _due && !_bounds.isEmpty && supportsRasterization();
    _release();
    if (!due) {
      if (_covered && !_capturing) _timer = Timer(stillBackdropDelay, _onCalm);
      super.addToScene(builder);
      return;
    }
    _capturing = true;
    final still = _capture();
    _capturing = false;
    _still = still;
    engineLayer = builder.pushOffset(
      offset.dx,
      offset.dy,
      oldLayer: engineLayer as ui.OffsetEngineLayer?,
    );
    builder
      ..addPicture(Offset.zero, still)
      ..pop();
  }

  @override
  void attach(covariant Object owner) {
    super.attach(owner);
    if (_covered) markNeedsAddToScene();
  }

  @override
  void detach() {
    _release();
    super.detach();
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }
}
