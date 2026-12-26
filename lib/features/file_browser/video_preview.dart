import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/theme/lumina_theme.dart';
import '../../core/widgets/hud_language.dart';
import '../compare_viewer/video_player_controls.dart';

class VideoPreview extends StatefulWidget {
  const VideoPreview({super.key, required this.path, required this.name});
  final String path, name;
  @override
  State<VideoPreview> createState() => _VideoPreviewState();
}

class _VideoPreviewState extends State<VideoPreview> {
  Player? player;
  VideoController? controller;
  final subscriptions = <StreamSubscription<dynamic>>[];
  bool full = false, failed = false, ready = false;
  double? drag;
  double lastVolume = 75;
  Timer? watchdog;

  @override
  void initState() {
    super.initState();
    try {
      MediaKit.ensureInitialized();
      final p = player = Player();
      controller = VideoController(p);
      for (final stream in <Stream<dynamic>>[
        p.stream.position,
        p.stream.duration,
        p.stream.playing,
        p.stream.completed,
        p.stream.volume,
        p.stream.width,
        p.stream.height,
      ]) {
        subscriptions.add(
          stream.listen((_) {
            if (!mounted) return;
            if ((p.state.width ?? 0) > 0) {
              watchdog?.cancel();
              ready = true;
            }
            setState(() {});
          }),
        );
      }
      subscriptions.add(
        p.stream.error.listen((_) {
          if (!ready) _fail();
        }),
      );
      watchdog = Timer(const Duration(seconds: 15), () {
        if (!ready) _fail();
      });
      _run(() async {
        await p.setVolume(lastVolume);
        if (mounted && !failed) {
          await p.open(Media(Uri.file(widget.path).toString()));
        }
      });
    } catch (_) {
      failed = true;
    }
  }

  void _fail() {
    if (!mounted || failed) return;
    setState(() => failed = true);
    unawaited(player?.stop().catchError((Object _) {}));
  }

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      _fail();
    }
  }

  void toggle() {
    if (!ready || failed) return;
    final p = player!;
    _run(() async {
      if (p.state.completed) {
        await p.seek(Duration.zero);
        if (mounted) await p.play();
      } else {
        await p.playOrPause();
      }
    });
  }

  void stepSeconds(int delta) {
    if (!ready || failed || player == null) return;
    final p = player!;
    final maxMs = p.state.duration.inMilliseconds;
    if (maxMs <= 0) return;
    final nextMs = (p.state.position.inMilliseconds + delta * 1000).clamp(
      0,
      maxMs,
    );
    _run(() => p.seek(Duration(milliseconds: nextMs)));
  }

  void fullscreen() {
    setState(() => full = !full);
    unawaited(
      full ? defaultEnterNativeFullscreen() : defaultExitNativeFullscreen(),
    );
  }

  @override
  void dispose() {
    watchdog?.cancel();
    for (final s in subscriptions) {
      unawaited(s.cancel());
    }
    if (full) unawaited(defaultExitNativeFullscreen());
    unawaited(player?.dispose());
    super.dispose();
  }

  Widget _buildHeader(BuildContext context, bool isDark) {
    final borderColor = isDark
        ? Colors.white.withValues(alpha: 0.10)
        : Colors.black.withValues(alpha: 0.08);
    final headerBg =
        isDark ? const Color(0xFF14171F) : const Color(0xFFF6F7FA);
    final w = player?.state.width ?? 0;
    final h = player?.state.height ?? 0;

    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: headerBg,
        border: Border(bottom: BorderSide(color: borderColor, width: 1)),
      ),
      child: Row(
        children: [
          const LuminaHeaderIcon(
            icon: Icons.movie_outlined,
            size: 28,
            iconSize: 15,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              widget.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 13.5,
              ),
            ),
          ),
          if (w > 0 && h > 0) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.06)
                    : Colors.black.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: borderColor),
              ),
              child: Text(
                '$w×$h',
                style: TextStyle(
                  fontFamily: 'Consolas',
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: isDark ? Colors.white70 : const Color(0xFF475569),
                ),
              ),
            ),
          ],
          const SizedBox(width: 6),
          IconButton(
            tooltip: context.hud('关闭预览', 'Close preview'),
            visualDensity: VisualDensity.compact,
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close_rounded, size: 19),
          ),
        ],
      ),
    );
  }

  Widget _buildControls(Player p) {
    final state = p.state;
    final length = state.duration.inMilliseconds;
    final pos = (drag ?? state.position.inMilliseconds.toDouble()).clamp(
      0.0,
      length > 0 ? length.toDouble() : 1.0,
    );
    final volume = state.volume.clamp(0.0, 100.0);
    final playing = state.playing && !state.completed;

    void setVolume(double v) {
      if (v > 0) lastVolume = v;
      _run(() => p.setVolume(v));
    }

    return LuminaVideoControlBar(
      positionMs: pos.round(),
      durationMs: length,
      playing: playing,
      volume: volume,
      fullscreen: full,
      enabled: ready && !failed,
      darkOverlay: full,
      onTogglePlay: toggle,
      onSeekChanged: (v) => setState(() => drag = v),
      onSeekEnd: (v) {
        setState(() => drag = null);
        _run(() => p.seek(Duration(milliseconds: v.round())));
      },
      onVolumeChanged: setVolume,
      onToggleMute: () => setVolume(volume <= 0.5 ? lastVolume : 0),
      onToggleFullscreen: fullscreen,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final compact = MediaQuery.sizeOf(context).width < 640;

    return PopScope(
      canPop: !full,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && full) fullscreen();
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.space): toggle,
          const SingleActivator(LogicalKeyboardKey.keyF): fullscreen,
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
              stepSeconds(-5),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
              stepSeconds(5),
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (full) {
              fullscreen();
            } else {
              Navigator.pop(context);
            }
          },
        },
        child: Focus(
          autofocus: true,
          child: Dialog(
            backgroundColor: full
                ? const Color(0xFF08090D)
                : (isDark ? const Color(0xFF101218) : Colors.white),
            insetPadding: full
                ? EdgeInsets.zero
                : EdgeInsets.all(compact ? 10 : 22),
            shape: full
                ? const RoundedRectangleBorder()
                : RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                    side: BorderSide(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.12)
                          : Colors.black.withValues(alpha: 0.10),
                    ),
                  ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                if (!full) _buildHeader(context, isDark),
                Expanded(
                  child: Container(
                    color: const Color(0xFF08090D),
                    child: failed
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.error_outline_rounded,
                                  size: 36,
                                  color: LuminaColors.dangerRed.withValues(
                                    alpha: 0.85,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  context.hud(
                                    '视频无法播放，请检查文件或解码器',
                                    'Cannot play video. Check the file or decoder.',
                                  ),
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: toggle,
                            onDoubleTap: fullscreen,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                Video(
                                  controller: controller!,
                                  controls: NoVideoControls,
                                  fill: const Color(0xFF08090D),
                                ),
                                if (!ready)
                                  const Center(
                                    child: CircularProgressIndicator(
                                      color: LuminaColors.accentCyan,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                  ),
                ),
                if (!failed && player != null)
                  _buildControls(player!)
                else if (full)
                  Container(
                    color: const Color(0xFF10131A),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    alignment: Alignment.centerRight,
                    child: IconButton(
                      tooltip: context.hud('退出全屏', 'Exit fullscreen'),
                      onPressed: fullscreen,
                      icon: const Icon(
                        Icons.fullscreen_exit_rounded,
                        color: Colors.white,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
