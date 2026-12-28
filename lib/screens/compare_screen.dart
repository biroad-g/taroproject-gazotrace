import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../app_theme.dart';
import '../services/auth_service.dart';
import '../services/settings_service.dart';
import '../utils/auto_align.dart';
import '../utils/card_detect.dart';
import '../utils/perspective.dart';
import '../widgets/alignment_grid_painter.dart';
import 'lock_screen.dart';

/// 画像を重ねて見比べるメイン画面。
/// 拡大縮小・回転・移動に加えて、4隅を指定した台形補正（射影変換）で
/// 角度の違う写真（名刺など）もピッタリ重ねられる。
class CompareScreen extends StatefulWidget {
  const CompareScreen({super.key});

  @override
  State<CompareScreen> createState() => _CompareScreenState();
}

class _CompareScreenState extends State<CompareScreen>
    with WidgetsBindingObserver {
  // ---- 画像 ----
  ImageProvider? _baseImage;
  ImageProvider? _overlayImage;
  Size _basePixelSize = Size.zero;
  Size _overlayPixelSize = Size.zero;

  // ---- 重ね画像の変換状態 ----
  double _scale = 1.0;
  double _rotation = 0.0; // ラジアン
  Offset _offset = Offset.zero;
  bool _flipHorizontal = false;

  // ジェスチャ開始時の値
  double _startScale = 1.0;
  double _startRotation = 0.0;
  Offset _startOffset = Offset.zero;
  Offset _startFocal = Offset.zero;

  // ---- 四隅補正（射影変換） ----
  bool _quadMode = false;
  List<Offset>? _srcQuadNorm; // 重ね画像の4隅（キャンバスに対する 0..1）
  List<Offset>? _dstQuadNorm; // 合わせ先の4隅（キャンバスに対する 0..1）
  // まっすぐ比較用：それぞれの写真の「用紙の四隅」（キャンバス座標 0..1）
  List<Offset>? _baseQuadNorm;
  List<Offset>? _overlayQuadNorm;
  bool _editBaseCorners = false; // ハンドルで調整する対象（false=重ね画像, true=基準画像）
  bool _rectifyMode = false; // 両方の写真を正面（長方形）に補正して重ねるモード
  bool _autoRegistered = false; // 自動照合の結果を適用中（四隅ハンドルを出さない）
  Size _canvasSize = Size.zero;

  // ---- 微調整（重ね画像を上下左右にわずかずつ動かす）----
  // 歩幅はキャンバスの短辺に対する割合。端末の大きさが変わっても
  // 「少しずつ」の体感が変わらないようにしている。
  static const List<double> _nudgeSteps = [0.003, 0.010, 0.030];
  static const List<String> _nudgeLabels = ['こまか', 'ふつう', 'おおき'];
  int _nudgeStepIndex = 1;

  // ---- 表示コントロール ----
  double _opacity = 0.55;
  bool _showOverlay = true;
  bool _showGrid = false;
  bool _peekingBase = false;
  bool _registering = false; // 自動照合の実行中

  // ---- 一致率 ----
  MatchScore? _matchScore; // 正規化相互相関による一致率
  bool _scoring = false;
  Timer? _scoreTimer; // 操作が落ち着いたら再計算する

  // ライフサイクル（バックグラウンド→復帰で再ロック）
  bool _needsRelock = false;

  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadSamples();
  }

  @override
  void dispose() {
    _scoreTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!SettingsService.instance.biometricEnabled) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _needsRelock = true;
    } else if (state == AppLifecycleState.resumed && _needsRelock) {
      _needsRelock = false;
      _relock();
    }
  }

  Future<void> _relock() async {
    final ok = await AuthService.instance.authenticate();
    if (!mounted) return;
    if (!ok) {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => const LockScreen()),
        (route) => false,
      );
    }
  }

  // ---------- 画像の読み込み ----------
  Future<void> _loadSamples() async {
    try {
      final baseData = await rootBundle.load('assets/samples/meishi_base.jpg');
      final overlayData =
          await rootBundle.load('assets/samples/meishi_overlay.jpg');
      final baseBytes = baseData.buffer.asUint8List();
      final overlayBytes = overlayData.buffer.asUint8List();

      final baseImg = await decodeImageFromList(baseBytes);
      final overlayImg = await decodeImageFromList(overlayBytes);

      if (!mounted) return;
      setState(() {
        _baseImage = MemoryImage(baseBytes);
        _overlayImage = MemoryImage(overlayBytes);
        _basePixelSize = Size(baseImg.width.toDouble(), baseImg.height.toDouble());
        _overlayPixelSize =
            Size(overlayImg.width.toDouble(), overlayImg.height.toDouble());
        _resetAllTransform(silent: true);
        _opacity = 0.55;
        _showOverlay = true;
      });
      // 読み込み後に自動照合（傾き・拡大・遠近を合わせる）
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _autoRegister(announce: true);
      });
    } catch (e) {
      // サンプルが無い場合は空のまま（ユーザーが画像を選ぶ）
      if (kDebugMode) {
        debugPrint('sample load failed: $e');
      }
      if (mounted) {
        setState(() {
          _loadError = 'サンプル画像の読み込みに失敗しました: $e';
        });
      }
    }
  }

  String? _loadError;

  Future<void> _pickImage({required bool isBase}) async {
    try {
      final XFile? file = await _picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 3000,
        maxHeight: 3000,
        imageQuality: 95,
      );
      if (file == null) return;
      final Uint8List bytes = await file.readAsBytes();
      final decoded = await decodeImageFromList(bytes);
      if (!mounted) return;
      setState(() {
        final provider = MemoryImage(bytes);
        if (isBase) {
          _baseImage = provider;
          _basePixelSize = Size(decoded.width.toDouble(), decoded.height.toDouble());
        } else {
          _overlayImage = provider;
          _overlayPixelSize =
              Size(decoded.width.toDouble(), decoded.height.toDouble());
          _clearQuad();
        }
      });
      _toast(isBase ? '基準の写真を読み込みました' : '重ねる写真を読み込みました');
      // 2枚がそろったら自動で照合する
      if (_baseImage != null && _overlayImage != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _autoRegister(announce: true);
        });
      }
    } catch (e) {
      _toast('画像を読み込めませんでした。もう一度お試しください。');
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
      );
  }

  void _clearQuad() {
    _srcQuadNorm = null;
    _dstQuadNorm = null;
    _baseQuadNorm = null;
    _overlayQuadNorm = null;
    _matchScore = null;
  }

  void _resetAllTransform({bool silent = false}) {
    void apply() {
      _scale = 1.0;
      _rotation = 0.0;
      _offset = Offset.zero;
      _flipHorizontal = false;
      _clearQuad();
      _quadMode = false;
      _rectifyMode = false;
      _autoRegistered = false;
    }

    if (silent) {
      apply();
    } else {
      setState(apply);
      _scheduleScore();
      _toast('位置・拡大率・回転・四隅補正をリセットしました');
    }
  }

  // ---------- ジェスチャ処理 ----------
  void _onScaleStart(ScaleStartDetails d) {
    _startScale = _scale;
    _startRotation = _rotation;
    _startOffset = _offset;
    _startFocal = d.focalPoint;
  }

  void _onScaleUpdate(ScaleUpdateDetails d) {
    setState(() {
      _scale = (_startScale * d.scale).clamp(0.1, 12.0);
      _rotation = _startRotation + d.rotation;
      _offset = _startOffset + (d.focalPoint - _startFocal);
    });
  }

  void _onScaleEnd(ScaleEndDetails d) {
    _startScale = _scale;
    _startRotation = _rotation;
    _startOffset = _offset;
    _scheduleScore();
  }

  /// 重ね画像を画面の上下左右へ、1 歩だけ動かす。
  /// 向き（回転）や拡大率に関係なく、見たままの方向へ動く。
  void _nudge(Offset dir) {
    if (_canvasSize == Size.zero) return;
    final step = _canvasSize.shortestSide * _nudgeSteps[_nudgeStepIndex];
    setState(() {
      _offset = _offset + dir * step;
    });
    _scheduleScore();
  }

  void _resetNudge() {
    if (_offset == Offset.zero) return;
    setState(() => _offset = Offset.zero);
    _scheduleScore();
    _toast('ずらした分を戻しました');
  }

  // ---------- 四隅補正 ----------
  Future<void> _autoFit() async {
    if (_basePixelSize == Size.zero || _overlayPixelSize == Size.zero) return;
    if (_canvasSize == Size.zero) return;

    // 画像から用紙（名刺など）の四隅を検出
    List<Offset>? baseCorners;
    List<Offset>? overlayCorners;
    try {
      final baseNative = await _decodeNative(_baseImage);
      if (baseNative != null) baseCorners = await detectCardCorners(baseNative);
      final overlayNative = await _decodeNative(_overlayImage);
      if (overlayNative != null) {
        overlayCorners = await detectCardCorners(overlayNative);
      }
    } catch (_) {
      // 検出失敗時は画像全体の四隅を使う
    }

    baseCorners ??= const [
      Offset(0, 0),
      Offset(1, 0),
      Offset(1, 1),
      Offset(0, 1),
    ];
    overlayCorners ??= const [
      Offset(0, 0),
      Offset(1, 0),
      Offset(1, 1),
      Offset(0, 1),
    ];

    final baseRect = containRect(_basePixelSize, _canvasSize);
    final overlayRect = containRect(_overlayPixelSize, _canvasSize);

    Offset toCanvas(Rect rect, Offset n) => Offset(
          rect.left + n.dx * rect.width,
          rect.top + n.dy * rect.height,
        );

    final dst = baseCorners
        .map((n) => toCanvas(baseRect, n))
        .map((p) => Offset(p.dx / _canvasSize.width, p.dy / _canvasSize.height))
        .toList();
    final src = overlayCorners
        .map((n) => toCanvas(overlayRect, n))
        .map((p) => Offset(p.dx / _canvasSize.width, p.dy / _canvasSize.height))
        .toList();

    setState(() {
      _srcQuadNorm = src;
      _dstQuadNorm = dst;
      _baseQuadNorm = dst;
      _overlayQuadNorm = src;
      _quadMode = true;
      _showOverlay = true;
      _opacity = _opacity < 0.05 ? 0.5 : _opacity;
    });
    if (_rectifyMode) {
      setState(() => _quadMode = false);
      _toast('まっすぐ比較を更新しました');
    } else {
      _toast('四隅を自動で合わせました。丸をつまんで微調整できます');
    }
    _scheduleScore();
  }

  /// 画像の明暗パターンを直接照合して、重ね画像を基準画像に自動で合わせる。
  /// 傾き・拡大・遠近のずれを射影変換として求める。
  Future<void> _autoRegister({bool announce = true}) async {
    if (_baseImage == null || _overlayImage == null) return;
    if (_canvasSize == Size.zero) return;
    if (_registering) return;

    setState(() => _registering = true);
    try {
      final baseNative = await _decodeNative(_baseImage);
      final overlayNative = await _decodeNative(_overlayImage);
      if (baseNative == null || overlayNative == null) {
        if (mounted) setState(() => _registering = false);
        _toast('画像を読み込めませんでした');
        return;
      }

      final result = await registerOverlayImages(baseNative, overlayNative);
      if (!mounted) return;

      if (result == null) {
        setState(() => _registering = false);
        _toast('自動照合できませんでした。「四隅」で手動調整してください');
        return;
      }

      // 基準画像の描画位置（contain で中央寄せ）
      final baseRect = containRect(_basePixelSize, _canvasSize);
      // base の正規化座標 → キャンバス座標
      Offset baseToCanvas(Offset n) => Offset(
            baseRect.left + n.dx * baseRect.width,
            baseRect.top + n.dy * baseRect.height,
          );
      // overlay の「画像全体」の正規化座標 → base の正規化座標（照合結果）
      final h = result.homography;

      // overlay 画像の四隅（0..1）を base 座標へ移し、さらにキャンバス座標へ
      final overlayFullQuad = kFullQuad;
      final mappedInBase =
          overlayFullQuad.map((p) => applyHomography(h, p)).toList();

      // キャンバス座標での overlay 四隅
      final mappedInCanvas = mappedInBase.map(baseToCanvas).toList();

      // overlay をどう置けばこの位置に来るか：
      // 現在の overlay の描画位置は containRect(_overlayPixelSize, _canvasSize)。
      final overlayRect = containRect(_overlayPixelSize, _canvasSize);
      Offset overlayToCanvas(Offset n) => Offset(
            overlayRect.left + n.dx * overlayRect.width,
            overlayRect.top + n.dy * overlayRect.height,
          );

      final src = overlayFullQuad.map(overlayToCanvas).toList().map((p) {
        return Offset(p.dx / _canvasSize.width, p.dy / _canvasSize.height);
      }).toList();
      final dst = mappedInCanvas
          .map((p) => Offset(p.dx / _canvasSize.width, p.dy / _canvasSize.height))
          .toList();

      // 「まっすぐ比較」用に、基準画像の用紙の四隅（キャンバス座標）も作る
      final baseQuadCanvas = result.baseQuad.map(baseToCanvas).map((p) {
        return Offset(p.dx / _canvasSize.width, p.dy / _canvasSize.height);
      }).toList();
      final overlayQuadCanvas = result.overlayQuad.map((n) {
        final p = overlayToCanvas(n);
        return Offset(p.dx / _canvasSize.width, p.dy / _canvasSize.height);
      }).toList();

      setState(() {
        _registering = false;
        _srcQuadNorm = src;
        _dstQuadNorm = dst;
        _baseQuadNorm = baseQuadCanvas;
        _overlayQuadNorm = overlayQuadCanvas;
        // base 側はそのまま。オーバーレイ側だけを射影変換で合わせる。
        _quadMode = false;
        _rectifyMode = false;
        _autoRegistered = true;
        _scale = 1.0;
        _rotation = 0.0;
        _offset = Offset.zero;
        _showOverlay = true;
        _opacity = _opacity < 0.05 ? 0.55 : _opacity;
      });
      _scheduleScore();

      if (announce) {
        _toast(result.refined
            ? '自動照合しました（傾き・拡大・遠近を合わせました）'
            : '自動照合しました');
      }
    } catch (e) {
      if (kDebugMode) debugPrint('auto register failed: $e');
      if (mounted) setState(() => _registering = false);
      _toast('自動照合できませんでした。「四隅」で手動調整してください');
    }
  }

  // ---------- 一致率（正規化相互相関） ----------

  /// 操作が落ち着いてから一致率を計算し直す（ドラッグ中に毎回計算しない）
  void _scheduleScore() {
    _scoreTimer?.cancel();
    _scoreTimer = Timer(const Duration(milliseconds: 280), () {
      if (mounted) _recomputeScore();
    });
  }

  Matrix4 _rectAffine(Rect r) {
    final m = Matrix4.identity();
    m.setEntry(0, 0, r.width);
    m.setEntry(1, 1, r.height);
    m.setEntry(0, 3, r.left);
    m.setEntry(1, 3, r.top);
    return m;
  }

  /// 「重ね画像の正規化座標 → 基準画像の正規化座標」の射影変換を求める。
  /// 画面の描画と同じ順番で行列を掛け合わせている。
  List<double>? _effectiveHomography() {
    if (_canvasSize == Size.zero) return null;
    final overlayRect = containRect(_overlayPixelSize, _canvasSize);
    final baseRect = containRect(_basePixelSize, _canvasSize);

    // 重ね画像：正規化 → キャンバス
    var h = _rectAffine(overlayRect);

    // 四隅補正／自動照合の射影変換（キャンバス座標どうし）
    if ((_quadMode || _autoRegistered) &&
        _srcQuadNorm != null &&
        _dstQuadNorm != null &&
        !_rectifyMode) {
      final src = _srcQuadNorm!
          .map((n) => Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
          .toList();
      final dst = _dstQuadNorm!
          .map((n) => Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
          .toList();
      h = homographyFromQuad(src, dst)..multiply(h);
    }

    // ジェスチャ（中心基準の拡大・回転・移動）
    final c = _canvasSize.center(Offset.zero);
    final pre = Matrix4.translationValues(c.dx, c.dy, 0);
    final post = Matrix4.translationValues(-c.dx, -c.dy, 0);
    final gesture = pre..multiply(_buildMatrix())..multiply(post);
    h = gesture..multiply(h);

    // 基準画像：まだキャンバス座標なので、正規化座標へ戻す
    if (_rectifyMode) {
      final target = _canonicalRect();
      final dstQuad = _baseQuadNorm ?? _dstQuadNorm;
      if (target != null && dstQuad != null) {
        final src = dstQuad
            .map((n) =>
                Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
            .toList();
        final dst = [
          target.topLeft,
          target.topRight,
          target.bottomRight,
          target.bottomLeft,
        ];
        h = homographyFromQuad(src, dst)..multiply(h);
      }
    }
    h = _rectAffine(baseRect)..invert()..multiply(h);

    final m = h.storage;
    final list = <double>[
      m[0], m[4], m[12],
      m[1], m[5], m[13],
      m[3], m[7], m[15],
    ];
    final s = list[8];
    if (s.abs() < 1e-12) return null;
    return [for (final v in list) v / s];
  }

  Future<void> _recomputeScore() async {
    if (_baseImage == null || _overlayImage == null) return;
    if (_basePixelSize == Size.zero || _overlayPixelSize == Size.zero) return;
    if (_scoring || _registering) return;

    final h = _effectiveHomography();
    if (h == null) return;

    setState(() => _scoring = true);
    try {
      final baseNative = await _decodeNative(_baseImage);
      final overlayNative = await _decodeNative(_overlayImage);
      if (baseNative == null || overlayNative == null) return;

      // 「キャンバス座標の四隅」を、それぞれの画像の中の座標 (0..1) に直す
      List<Offset>? toImageNorm(List<Offset>? quad, Size imageSize) {
        if (quad == null || _canvasSize == Size.zero) return null;
        final rect = containRect(imageSize, _canvasSize);
        if (rect.width <= 0 || rect.height <= 0) return null;
        return [
          for (final n in quad)
            Offset(
              (n.dx * _canvasSize.width - rect.left) / rect.width,
              (n.dy * _canvasSize.height - rect.top) / rect.height,
            ),
        ];
      }

      final bq = toImageNorm(_baseQuadNorm, _basePixelSize);
      final oq = toImageNorm(_overlayQuadNorm, _overlayPixelSize);

      final score = await computeMatchScore(
        baseNative,
        overlayNative,
        h,
        baseQuad: bq,
        overlayQuad: oq,
      );
      if (!mounted) return;
      setState(() {
        _matchScore = score;
        _scoring = false;
      });
    } catch (e) {
      if (kDebugMode) debugPrint('score failed: $e');
      if (mounted) setState(() => _scoring = false);
    }
  }

  /// ImageProvider から ui.Image を取り出す。
  Future<ui.Image?> _decodeNative(ImageProvider? provider) async {
    if (provider == null) return null;
    final completer = Completer<ui.Image?>();
    provider.resolve(ImageConfiguration.empty).addListener(
          ImageStreamListener(
            (info, _) {
              if (!completer.isCompleted) completer.complete(info.image);
            },
            onError: (_, __) {
              if (!completer.isCompleted) completer.complete(null);
            },
          ),
        );
    return completer.future;
  }

  void _onHandleDrag(int index, Offset delta) {
    final target = _editBaseCorners ? _dstQuadNorm : _srcQuadNorm;
    if (target == null || _canvasSize == Size.zero) return;
    setState(() {
      final quad = List<Offset>.from(target);
      final d = Offset(
        delta.dx / _canvasSize.width,
        delta.dy / _canvasSize.height,
      );
      quad[index] = Offset(
        (quad[index].dx + d.dx).clamp(-0.5, 1.5),
        (quad[index].dy + d.dy).clamp(-0.5, 1.5),
      );
      if (_editBaseCorners) {
        _dstQuadNorm = quad;
        _baseQuadNorm = quad;
      } else {
        _srcQuadNorm = quad;
        _overlayQuadNorm = quad;
      }
    });
    _scheduleScore();
  }

  // ---------- ビルド ----------
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('画像トレース'),
        actions: [
          IconButton(
            tooltip: _showGrid ? '補助線を消す' : '補助線を表示',
            onPressed: () => setState(() => _showGrid = !_showGrid),
            icon: Icon(
              _showGrid ? Icons.grid_on_rounded : Icons.grid_off_rounded,
              color: _showGrid ? AppColors.crimson : AppColors.ink,
            ),
          ),
          IconButton(
            tooltip: '設定',
            onPressed: _openSettingsSheet,
            icon: const Icon(Icons.settings_rounded),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            _buildImageCards(),
            if (_loadError != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  _loadError!,
                  style: const TextStyle(fontSize: 10, color: Color(0xFFAE2222)),
                ),
              ),
            const SizedBox(height: 8),
            Expanded(child: _buildCanvas()),
            _buildControls(),
          ],
        ),
      ),
    );
  }

  /// 上部：2枚の画像サムネイルカード
  Widget _buildImageCards() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Row(
        children: [
          Expanded(
            child: _ImageCard(
              label: '基準（古い写真）',
              provider: _baseImage,
              badge: '基準',
              color: AppColors.ink,
              onTap: () => _pickImage(isBase: true),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _ImageCard(
              label: '重ねる（照合する写真）',
              provider: _overlayImage,
              badge: '重ね',
              color: AppColors.vermilion,
              onTap: () => _pickImage(isBase: false),
            ),
          ),
        ],
      ),
    );
  }

  /// 中央：比較キャンバス
  Widget _buildCanvas() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xFF1E1917),
            borderRadius: BorderRadius.circular(24),
            boxShadow: [
              BoxShadow(
                color: AppColors.ink.withValues(alpha: 0.18),
                blurRadius: 22,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              _canvasSize = constraints.biggest;
              return Stack(
                fit: StackFit.expand,
                children: [
                  // 基準画像
                  if (_baseImage != null)
                    Positioned.fill(child: _buildBaseLayer())
                  else
                    const _EmptyCanvasHint(
                      icon: Icons.add_photo_alternate_outlined,
                      text: '「基準」をタップして写真を\n読み込んでください',
                    ),

                  // 重ね画像（ジェスチャ + 四隅補正）
                  if (_overlayImage != null && _showOverlay && !_peekingBase)
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onScaleStart: _onScaleStart,
                        onScaleUpdate: _onScaleUpdate,
                        onScaleEnd: _onScaleEnd,
                        child: ClipRect(
                          child: Transform(
                            alignment: Alignment.center,
                            transform: _buildMatrix(),
                            child: _buildOverlayLayer(),
                          ),
                        ),
                      ),
                    ),

                  // 補助線グリッド
                  if (_showGrid)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(
                          painter: AlignmentGridPainter(
                            color: AppColors.gold.withValues(alpha: 0.75),
                          ),
                        ),
                      ),
                    ),

                  // 四隅ハンドル
                  if (_quadMode && _dstQuadNorm != null)
                    Positioned.fill(child: _buildQuadHandles()),

                  // 四隅編集の対象切り替え
                  if (_quadMode)
                    Positioned(
                      left: 12,
                      bottom: 12,
                      child: GestureDetector(
                        onTap: () => setState(() {
                          _editBaseCorners = !_editBaseCorners;
                        }),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 7),
                          decoration: BoxDecoration(
                            color: _editBaseCorners
                                ? AppColors.ink
                                : AppColors.vermilion,
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(
                            _editBaseCorners ? '調整中：基準の四隅' : '調整中：重ねの四隅',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ),

                  // 状態チップ
                  Positioned(
                    left: 12,
                    top: 12,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _StatusChip(
                          presenting: _peekingBase || !_showOverlay
                              ? '基準のみ'
                              : _rectifyMode
                                  ? 'まっすぐ比較'
                                  : _quadMode
                              ? '四隅補正'
                              : _autoRegistered
                                          ? (_offset == Offset.zero
                                              ? '自動照合'
                                              : '自動照合＋微調整')
                                          : (_offset == Offset.zero
                                              ? '重ね合わせ'
                                              : '微調整'),
                        ),
                        const SizedBox(height: 6),
                        if (_baseImage != null && _overlayImage != null)
                          _MatchChip(
                            percent: _matchScore?.percent,
                            reliable: _matchScore?.reliable ?? false,
                            busy: _scoring || _registering,
                          ),
                      ],
                    ),
                  ),

                  // ズーム率チップ
                  Positioned(
                    right: 12,
                    top: 12,
                    child: _StatusChip(
                      presenting: '×${_scale.toStringAsFixed(2)}  '
                          '${(_rotation * 180 / math.pi).toStringAsFixed(0)}°',
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  /// まっすぐ比較モードの出力先（基準の四隅から作る長方形）
  Rect? _canonicalRect() {
    final ref = _baseQuadNorm ?? _dstQuadNorm;
    if (ref == null || _canvasSize == Size.zero) return null;
    final q = ref
        .map((n) => Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
        .toList();
    double d(Offset a, Offset b) => (a - b).distance;
    final wAvg = (d(q[0], q[1]) + d(q[3], q[2])) / 2;
    final hAvg = (d(q[0], q[3]) + d(q[1], q[2])) / 2;
    if (wAvg <= 0 || hAvg <= 0) return null;
    return containRect(Size(wAvg, hAvg), _canvasSize);
  }

  Widget _buildBaseLayer() {
    final plain = Image(
      image: _baseImage!,
      fit: BoxFit.contain,
      gaplessPlayback: true,
    );

    if (!_rectifyMode) return plain;
    final dstQuad = _baseQuadNorm ?? _dstQuadNorm;
    final target = _canonicalRect();
    if (dstQuad == null || target == null) return plain;

    final src = dstQuad
        .map((n) => Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
        .toList();
    final dst = [
      target.topLeft,
      target.topRight,
      target.bottomRight,
      target.bottomLeft,
    ];
    return Transform(
      alignment: Alignment.topLeft,
      transform: homographyFromQuad(src, dst),
      child: plain,
    );
  }

  Widget _buildOverlayLayer() {
    final child = Opacity(
      opacity: _opacity,
      child: Image(
        image: _overlayImage!,
        fit: BoxFit.contain,
        gaplessPlayback: true,
      ),
    );

    if (!_quadMode && !_autoRegistered) {
      return child;
    }
    if (_srcQuadNorm == null || _dstQuadNorm == null) {
      return child;
    }

    // まっすぐ比較：重ね画像も基準と同じ長方形に補正する
    if (_rectifyMode) {
      final target = _canonicalRect();
      final srcQuad = _overlayQuadNorm ?? _srcQuadNorm;
      if (target != null && srcQuad != null) {
        final src = srcQuad
            .map((n) =>
                Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
            .toList();
        final dst = [
          target.topLeft,
          target.topRight,
          target.bottomRight,
          target.bottomLeft,
        ];
        return Transform(
          alignment: Alignment.topLeft,
          transform: homographyFromQuad(src, dst),
          child: child,
        );
      }
    }

    final src = _srcQuadNorm!
        .map((n) => Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
        .toList();
    final dst = _dstQuadNorm!
        .map((n) => Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
        .toList();

    return Transform(
      alignment: Alignment.topLeft,
      transform: homographyFromQuad(src, dst),
      child: child,
    );
  }

  Widget _buildQuadHandles() {
    final List<Offset> active =
        (_editBaseCorners ? _dstQuadNorm : _srcQuadNorm) ?? const <Offset>[];
    final points = active
        .map((n) => Offset(n.dx * _canvasSize.width, n.dy * _canvasSize.height))
        .toList();
    const labels = ['左上', '右上', '右下', '左下'];

    return Stack(
      children: [
        // 4隅を結ぶ枠線
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(
              painter: _QuadOutlinePainter(points),
            ),
          ),
        ),
        for (var i = 0; i < points.length; i++)
          Positioned(
            left: points[i].dx - 22,
            top: points[i].dy - 22,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanUpdate: (d) => _onHandleDrag(i, d.delta),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Container(
                    width: 26,
                    height: 26,
                    decoration: BoxDecoration(
                      color: AppColors.gold,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 2.5),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.35),
                          blurRadius: 6,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: const Icon(Icons.open_with_rounded,
                        size: 14, color: AppColors.ink),
                  ),
                ),
              ),
            ),
          ),
        // ラベル
        for (var i = 0; i < points.length; i++)
          Positioned(
            left: points[i].dx + 14,
            top: points[i].dy - 10,
            child: IgnorePointer(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  labels[i],
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Matrix4 _buildMatrix() {
    final m = Matrix4.identity();
    // 画面中央を基準に：移動 → 回転 → 拡大
    m.translateByDouble(_offset.dx, _offset.dy, 0, 1);
    m.rotateZ(_rotation);
    if (_flipHorizontal) {
      m.scaleByDouble(-1.0, 1.0, 1.0, 1.0);
    }
    m.scaleByDouble(_scale, _scale, 1.0, 1.0);
    return m;
  }

  /// 下部コントロールドック
  Widget _buildControls() {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: AppColors.ink.withValues(alpha: 0.10),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 透過度スライダー
          Row(
            children: [
              const Icon(Icons.opacity_rounded,
                  size: 20, color: AppColors.crimson),
              const SizedBox(width: 8),
              const Text('透過度',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
              Expanded(
                child: Slider(
                  value: _opacity,
                  min: 0.0,
                  max: 1.0,
                  onChanged: (v) => setState(() {
                    _opacity = v;
                    _showOverlay = v > 0.001;
                  }),
                ),
              ),
              SizedBox(
                width: 40,
                child: Text(
                  '${(_opacity * 100).round()}%',
                  textAlign: TextAlign.right,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.crimson,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // 操作ボタン列
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _DockButton(
                icon: Icons.zoom_in_rounded,
                label: '拡大',
                color: AppColors.teal,
                onTap: () => setState(() {
                  _scale = (_scale * 1.15).clamp(0.1, 12.0);
                }),
              ),
              _DockButton(
                icon: Icons.zoom_out_rounded,
                label: '縮小',
                color: AppColors.teal,
                onTap: () => setState(() {
                  _scale = (_scale / 1.15).clamp(0.1, 12.0);
                }),
              ),
              _DockButton(
                icon: Icons.rotate_90_degrees_cw_rounded,
                label: '回転',
                color: AppColors.gold,
                onTap: () => setState(() {
                  _rotation += math.pi / 36; // 5度ずつ
                }),
              ),
              _DockButton(
                icon: Icons.flip_rounded,
                label: '反転',
                color: _flipHorizontal ? AppColors.vermilion : AppColors.gold,
                onTap: () => setState(() {
                  _flipHorizontal = !_flipHorizontal;
                }),
              ),
              _DockButton(
                icon: Icons.visibility_rounded,
                label: '重ね',
                color: _showOverlay ? AppColors.vermilion : AppColors.inkSoft,
                onTap: () => setState(() {
                  _showOverlay = !_showOverlay;
                }),
              ),
              _DockButton(
                icon: Icons.restart_alt_rounded,
                label: '戻す',
                color: AppColors.crimson,
                onTap: () => _resetAllTransform(),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // 四隅補正の行
          Row(
            children: [
              Expanded(
                child: _QuadButton(
                  icon: _registering
                      ? Icons.hourglass_top_rounded
                      : Icons.auto_fix_high_rounded,
                  label: _registering ? '照合中…' : '自動照合',
                  filled: true,
                  onTap: _registering ? null : () => _autoRegister(),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _QuadButton(
                  icon: Icons.straighten_rounded,
                  label: _rectifyMode ? 'まっすぐ比較 ON' : 'まっすぐ比較',
                  filled: _rectifyMode,
                  onTap: () async {
                    if (_srcQuadNorm == null || _dstQuadNorm == null) {
                      await _autoRegister(announce: false);
                    }
                    if (!mounted) return;
                    setState(() {
                      _rectifyMode = !_rectifyMode;
                      if (_rectifyMode) {
                        _quadMode = false;
                        _autoRegistered = false;
                        _showOverlay = true;
                      } else if (_srcQuadNorm != null) {
                        _autoRegistered = true;
                      }
                    });
                    _toast(_rectifyMode
                        ? '両方の写真を正面に補正して重ねました'
                        : 'まっすぐ比較を解除しました');
                    _scheduleScore();
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _QuadButton(
                  icon: _quadMode
                      ? Icons.check_circle_rounded
                      : Icons.crop_free_rounded,
                  label: _quadMode ? '四隅 手動ON' : '四隅 手動OFF',
                  filled: false,
                  onTap: () {
                    setState(() {
                      _quadMode = !_quadMode;
                      if (_quadMode) {
                        _rectifyMode = false;
                        _autoRegistered = false;
                        if (_dstQuadNorm == null) _autoFit();
                      }
                    });
                    _scheduleScore();
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // 微調整（上下左右に少しずつずらす）
          if (_overlayImage != null) _buildNudgeRow(),
          const SizedBox(height: 8),
          // 押している間だけ基準画像を表示するボタン
          GestureDetector(
            onTapDown: (_) => setState(() => _peekingBase = true),
            onTapUp: (_) => setState(() => _peekingBase = false),
            onTapCancel: () => setState(() => _peekingBase = false),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(
                color: AppColors.washi,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: AppColors.washiDark),
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.touch_app_rounded,
                      size: 16, color: AppColors.inkSoft),
                  SizedBox(width: 8),
                  Text(
                    '長押しで基準の写真だけを見る',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.inkSoft,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 重ね画像を上下左右にわずかずつ動かすボタン列
  Widget _buildNudgeRow() {
    final busy = _baseImage == null;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
      decoration: BoxDecoration(
        color: AppColors.crimson.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.crimson.withValues(alpha: 0.28)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.open_with_rounded,
                  size: 15, color: AppColors.crimson),
              const SizedBox(width: 6),
              const Text(
                '微調整｜重ねた写真をずらす',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: AppColors.crimson,
                  letterSpacing: 0.4,
                ),
              ),
              const Spacer(),
              if (_offset != Offset.zero) ...[
                Text(
                  '横${_offset.dx.round()} 縦${_offset.dy.round()}px',
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.inkSoft,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              // 1タップの歩幅（タップで こまか→ふつう→おおき と切り替え）
              Semantics(
                button: true,
                label: '1タップでずらす幅を切り替える',
                child: GestureDetector(
                  onTap: () => setState(() {
                    _nudgeStepIndex =
                        (_nudgeStepIndex + 1) % _nudgeSteps.length;
                  }),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: AppColors.washiDark),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          '歩幅',
                          style: TextStyle(
                            fontSize: 9.5,
                            color: AppColors.inkSoft,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          _nudgeLabels[_nudgeStepIndex],
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: AppColors.ink,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _NudgeButton(
                  icon: Icons.arrow_back_rounded,
                  label: '左',
                  onStep: busy ? null : () => _nudge(const Offset(-1, 0)),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _NudgeButton(
                  icon: Icons.arrow_upward_rounded,
                  label: '上',
                  onStep: busy ? null : () => _nudge(const Offset(0, -1)),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _NudgeButton(
                  icon: Icons.arrow_downward_rounded,
                  label: '下',
                  onStep: busy ? null : () => _nudge(const Offset(0, 1)),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _NudgeButton(
                  icon: Icons.arrow_forward_rounded,
                  label: '右',
                  onStep: busy ? null : () => _nudge(const Offset(1, 0)),
                ),
              ),
              const SizedBox(width: 10),
              // ずらした分を 0 に戻す
              Semantics(
                button: true,
                label: 'ずらした分を戻す',
                child: GestureDetector(
                  onTap: busy ? null : _resetNudge,
                  child: Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      color: _offset == Offset.zero
                          ? Colors.white
                          : AppColors.crimson,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: _offset == Offset.zero
                            ? AppColors.washiDark
                            : AppColors.crimson,
                      ),
                    ),
                    child: Icon(
                      Icons.restart_alt_rounded,
                      size: 21,
                      color: _offset == Offset.zero
                          ? AppColors.inkSoft
                          : Colors.white,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 設定シート（指紋認証のON/OFF）
  void _openSettingsSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final enabled = SettingsService.instance.biometricEnabled;
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 18, 24, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '設定',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.2,
                      ),
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      value: enabled,
                      activeThumbColor: AppColors.crimson,
                      title: const Text(
                        '起動時に指紋認証でロック',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      subtitle: const Text(
                        'アプリを開いたとき、指紋認証を求めます',
                        style: TextStyle(fontSize: 12, color: AppColors.inkSoft),
                      ),
                      onChanged: (v) async {
                        SettingsService.instance.setBiometricEnabled(v);
                        setSheetState(() {});
                        setState(() {});
                        if (v) {
                          final ok = await AuthService.instance.authenticate();
                          if (!ok && mounted) {
                            _toast('指紋認証を確認できませんでした');
                          }
                        }
                      },
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '※ 指紋認証は端末側の機能です。Web プレビューでは利用できません。',
                      style: TextStyle(fontSize: 11.5, color: AppColors.inkSoft),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () => _pickImage(isBase: true),
                        icon: const Icon(Icons.photo_library_outlined),
                        label: const Text('基準の写真を選び直す'),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () => _pickImage(isBase: false),
                        icon: const Icon(Icons.layers_outlined),
                        label: const Text('重ねる写真を選び直す'),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 四隅を結ぶ枠線
class _QuadOutlinePainter extends CustomPainter {
  _QuadOutlinePainter(this.points);

  final List<Offset> points;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length != 4) return;
    final paint = Paint()
      ..color = AppColors.gold
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    final path = Path()
      ..moveTo(points[0].dx, points[0].dy)
      ..lineTo(points[1].dx, points[1].dy)
      ..lineTo(points[2].dx, points[2].dy)
      ..lineTo(points[3].dx, points[3].dy)
      ..close();

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _QuadOutlinePainter oldDelegate) =>
      oldDelegate.points != points;
}

/// 微調整の矢印ボタン。押している間は少しずつ続けて動かす。
class _NudgeButton extends StatefulWidget {
  const _NudgeButton({
    required this.icon,
    required this.label,
    required this.onStep,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onStep;

  @override
  State<_NudgeButton> createState() => _NudgeButtonState();
}

class _NudgeButtonState extends State<_NudgeButton> {
  Timer? _delay;
  Timer? _repeat;
  bool _pressed = false;

  void _stop() {
    _delay?.cancel();
    _repeat?.cancel();
    _delay = null;
    _repeat = null;
    if (_pressed && mounted) setState(() => _pressed = false);
  }

  @override
  void dispose() {
    _delay?.cancel();
    _repeat?.cancel();
    super.dispose();
  }

  void _down(PointerDownEvent _) {
    final step = widget.onStep;
    if (step == null) return;
    HapticFeedback.selectionClick();
    step();
    setState(() => _pressed = true);
    _delay = Timer(const Duration(milliseconds: 420), () {
      _repeat = Timer.periodic(const Duration(milliseconds: 90), (_) => step());
    });
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onStep != null;
    return Semantics(
      button: true,
      label: '${widget.label}へずらす',
      child: Listener(
        onPointerDown: _down,
        onPointerUp: (_) => _stop(),
        onPointerCancel: (_) => _stop(),
        child: Container(
          height: 46,
          decoration: BoxDecoration(
            color: _pressed ? AppColors.crimson : Colors.white,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: _pressed ? AppColors.crimson : AppColors.crimson
                  .withValues(alpha: 0.45),
              width: 1.4,
            ),
            boxShadow: [
              BoxShadow(
                color: AppColors.ink.withValues(alpha: 0.08),
                blurRadius: 6,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                widget.icon,
                size: 22,
                color: _pressed
                    ? Colors.white
                    : (enabled ? AppColors.crimson : AppColors.inkSoft),
              ),
              const SizedBox(width: 4),
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: _pressed
                      ? Colors.white
                      : (enabled ? AppColors.ink : AppColors.inkSoft),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 四隅補正のボタン
class _QuadButton extends StatelessWidget {
  const _QuadButton({
    required this.icon,
    required this.label,
    required this.filled,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool filled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 11),
        decoration: BoxDecoration(
          color: filled ? AppColors.ink : AppColors.washi,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: filled ? AppColors.ink : AppColors.washiDark,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon,
                size: 15,
                color: filled ? Colors.white : AppColors.inkSoft),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: filled ? Colors.white : AppColors.inkSoft,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 上部サムネイルカード
class _ImageCard extends StatelessWidget {
  const _ImageCard({
    required this.label,
    required this.provider,
    required this.badge,
    required this.color,
    required this.onTap,
  });

  final String label;
  final ImageProvider? provider;
  final String badge;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 84,
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: color.withValues(alpha: 0.18)),
          boxShadow: [
            BoxShadow(
              color: AppColors.ink.withValues(alpha: 0.06),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Row(
          children: [
            Padding(
              padding: const EdgeInsets.all(8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: 52,
                  height: 68,
                  child: provider == null
                      ? Container(
                          color: AppColors.washi,
                          child: Icon(Icons.image_outlined,
                              color: AppColors.inkSoft, size: 22),
                        )
                      : Image(
                          image: provider!,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          errorBuilder: (_, __, ___) => Container(
                            color: AppColors.washi,
                            child: Icon(Icons.broken_image_outlined,
                                color: AppColors.inkSoft, size: 22),
                          ),
                        ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(right: 10),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        badge,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: color,
                          letterSpacing: 1,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 2),
                    const Row(
                      children: [
                        Icon(Icons.touch_app_rounded,
                            size: 11, color: AppColors.inkSoft),
                        SizedBox(width: 3),
                        Text(
                          'タップで変更',
                          style: TextStyle(
                              fontSize: 10, color: AppColors.inkSoft),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 状態表示チップ
class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.presenting});

  final String presenting;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        presenting,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.6,
        ),
      ),
    );
  }
}

/// 一致率チップ（正規化相互相関 0〜100%）
class _MatchChip extends StatelessWidget {
  const _MatchChip({
    required this.percent,
    required this.reliable,
    required this.busy,
  });

  /// 一致率（0〜100）。null はまだ計算前
  final double? percent;

  /// 十分に重なっているか（低いと信頼できない）
  final bool reliable;

  /// 計算中
  final bool busy;

  Color get _color {
    final p = percent;
    if (p == null) return AppColors.inkSoft;
    if (!reliable) return AppColors.inkSoft;
    if (p >= 85) return AppColors.teal;
    if (p >= 60) return AppColors.gold;
    return AppColors.vermilion;
  }

  IconData get _icon {
    final p = percent;
    if (p == null || !reliable) return Icons.help_outline_rounded;
    if (p >= 85) return Icons.check_circle_rounded;
    if (p >= 60) return Icons.adjust_rounded;
    return Icons.error_outline_rounded;
  }

  /// 一致率を言葉でも添える
  String get _verdict {
    final p = percent;
    if (p == null || !reliable) return '';
    if (p >= 85) return '同じもの';
    if (p >= 60) return 'だいたい同じ';
    if (p >= 35) return '似ている部分あり';
    return '別のもの';
  }

  String get _label {
    if (busy && percent == null) return '一致率を計算中…';
    final p = percent;
    if (p == null) return '一致率 —';
    if (!reliable) return '一致率 — （重なりが小さい）';
    return '一致率 ${p.round()}%';
  }

  @override
  Widget build(BuildContext context) {
    final c = _color;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: c.withValues(alpha: 0.45), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: AppColors.ink.withValues(alpha: 0.12),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (busy)
            SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(strokeWidth: 1.8, color: c),
            )
          else
            Icon(_icon, size: 14, color: c),
          const SizedBox(width: 6),
          Text(
            _label,
            style: TextStyle(
              color: AppColors.ink,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.3,
            ),
          ),
          if (percent != null && reliable && !busy) ...[
            const SizedBox(width: 7),
            _MatchBar(percent: percent!),
          ],
          if (_verdict.isNotEmpty && !busy) ...[
            const SizedBox(width: 7),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: c.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                _verdict,
                style: TextStyle(
                  color: c,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 一致率のバー
class _MatchBar extends StatelessWidget {
  const _MatchBar({required this.percent});

  final double percent;

  @override
  Widget build(BuildContext context) {
    final p = (percent / 100.0).clamp(0.0, 1.0);
    final color = p >= 0.85
        ? AppColors.teal
        : p >= 0.6
            ? AppColors.gold
            : AppColors.vermilion;
    return SizedBox(
      width: 54,
      height: 6,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: Stack(
          children: [
            Container(color: AppColors.washiDark),
            FractionallySizedBox(
              widthFactor: p.toDouble(),
              child: Container(color: color),
            ),
          ],
        ),
      ),
    );
  }
}

/// 下部の丸ボタン
class _DockButton extends StatelessWidget {
  const _DockButton({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: color, size: 22),
          ),
          const SizedBox(height: 4),
          Text(
            label,
            style: const TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: AppColors.inkSoft,
            ),
          ),
        ],
      ),
    );
  }
}

/// キャンバスが空のときのヒント
class _EmptyCanvasHint extends StatelessWidget {
  const _EmptyCanvasHint({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 44, color: Colors.white24),
          const SizedBox(height: 12),
          Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(
                color: Colors.white54, fontSize: 12.5, height: 1.6),
          ),
        ],
      ),
    );
  }
}
