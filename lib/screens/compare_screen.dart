import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../app_theme.dart';
import '../services/auth_service.dart';
import '../services/settings_service.dart';
import '../widgets/alignment_grid_painter.dart';
import 'lock_screen.dart';

/// 画像を重ねて見比べるメイン画面。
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

  // ---- 表示コントロール ----
  double _opacity = 0.55;
  bool _showOverlay = true;
  bool _showGrid = false;
  bool _peekingBase = false; // 押している間だけ土台を表示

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

  void _loadSamples() {
    setState(() {
      _baseImage = const AssetImage('assets/samples/sample_base.jpg');
      _overlayImage = const AssetImage('assets/samples/sample_overlay.jpg');
      _resetTransform(silent: true);
      _opacity = 0.55;
      _showOverlay = true;
    });
  }

  void _resetTransform({bool silent = false}) {
    void apply() {
      _scale = 1.0;
      _rotation = 0.0;
      _offset = Offset.zero;
      _flipHorizontal = false;
    }

    if (silent) {
      apply();
    } else {
      setState(apply);
      _toast('位置・拡大率・回転をリセットしました');
    }
  }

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
      if (!mounted) return;
      setState(() {
        final provider = MemoryImage(bytes);
        if (isBase) {
          _baseImage = provider;
        } else {
          _overlayImage = provider;
        }
      });
      _toast(isBase ? '土台の画像を読み込みました' : '重ねる画像を読み込みました');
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
  }

  // ---------- ビルド ----------
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('重ね合わせ比較'),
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
            const SizedBox(height: 8),
            Expanded(child: _buildCanvas()),
            _buildControls(),
          ],
        ),
      ),
    );
  }

  /// 上部：2枚の画像サムネイルカード（土台画像／重ねる画像）
  Widget _buildImageCards() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Row(
        children: [
          Expanded(
            child: _ImageCard(
              label: '土台（古い絵）',
              provider: _baseImage,
              badge: '土台',
              color: AppColors.ink,
              onTap: () => _pickImage(isBase: true),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _ImageCard(
              label: '重ねる（新しい絵）',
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
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 土台画像
              if (_baseImage != null)
                Positioned.fill(
                  child: Image(
                    image: _baseImage!,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                  ),
                )
              else
                const _EmptyCanvasHint(
                  icon: Icons.add_photo_alternate_outlined,
                  text: '「土台」をタップして古い絵を\n読み込んでください',
                ),

              // 重ね画像（ジェスチャで拡大縮小・移動・回転）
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
                        child: Opacity(
                          opacity: _opacity,
                          child: Image(
                            image: _overlayImage!,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                          ),
                        ),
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

              // 状態チップ
              Positioned(
                left: 12,
                top: 12,
                child: _StatusChip(
                  presenting: _peekingBase || !_showOverlay
                      ? '古い絵のみ'
                      : '重ね合わせ ${(_opacity * 100).round()}%',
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
          ),
        ),
      ),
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
                onTap: _resetTransform,
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 押している間だけ古い絵を表示するボタン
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
                    '長押しで古い絵だけを見る',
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
                        label: const Text('土台の画像を選び直す'),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () => _pickImage(isBase: false),
                        icon: const Icon(Icons.layers_outlined),
                        label: const Text('重ねる画像を選び直す'),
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
            style: const TextStyle(color: Colors.white54, fontSize: 12.5, height: 1.6),
          ),
        ],
      ),
    );
  }
}
