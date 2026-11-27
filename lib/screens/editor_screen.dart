import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import '../models/lyric_line.dart';

enum VideoExportQuality {
  p320('320p', 568, 320, 800000),
  p480('480p', 854, 480, 1500000),
  p720('720p (HD)', 1280, 720, 3000000),
  p1080('1080p (FHD)', 1920, 1080, 6000000),
  p1440('1440p (2K)', 2560, 1440, 12000000),
  p2160('2160p (4K)', 3840, 2160, 25000000);

  final String label;
  final int width;
  final int height;
  final int bitrateBps;
  const VideoExportQuality(this.label, this.width, this.height, this.bitrateBps);
}

class _TimedCue {
  final String text;
  final int startMs;
  const _TimedCue({required this.text, required this.startMs});
}

class EditorScreen extends StatefulWidget {
  const EditorScreen({super.key});

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  static const MethodChannel _pickerChannel =
      MethodChannel('com.example.sync_lyrics_to_video/video_picker');

  final TextEditingController _lineController = TextEditingController();
  final FocusNode _lineFocusNode = FocusNode();
  final Stopwatch _stopwatch = Stopwatch();
  final ScrollController _lyricScrollController = ScrollController();

  Timer? _uiTimer;
  int _clockOffsetMs = 0;
  String? _videoFilePath;
  String? _videoDisplayName;
  String? _transcriptJson;
  bool _isSyncingLyrics = false;
  VideoPlayerController? _videoController;
  bool _isVideoReady = false;
  String? _videoError;
  VideoExportQuality _exportQuality = VideoExportQuality.p720;

  bool get _hasActiveVideo => _videoController != null && _isVideoReady;

  List<LyricLine> _lines = [
    LyricLine(text: 'First verse line goes here'),
    LyricLine(text: 'Second verse line goes here'),
  ];
  int _selectedIndex = 0;

  Directory get _projectDir {
    if (Platform.isAndroid) {
      return Directory('/data/user/0/com.example.sync_lyrics_to_video/files');
    }
    return Directory(Directory.systemTemp.path);
  }

  File get _indexProjectFile => File('${_projectDir.path}/lyrics_project.json');

  String _projectKeyForVideo(String? videoPath) {
    if (videoPath == null || videoPath.trim().isEmpty) {
      return 'default_unassigned';
    }
    final normalized = videoPath.trim().toLowerCase();
    final safe = normalized.replaceAll(RegExp(r'[^a-z0-9]+'), '_');
    final trimmed = safe.length > 60 ? safe.substring(safe.length - 60) : safe;
    final hash = normalized.hashCode.abs().toRadixString(16);
    return '${trimmed}_$hash';
  }

  File _projectFileForKey(String key) {
    return File('${_projectDir.path}/project_$key.json');
  }

  File get _currentProjectFile {
    return _projectFileForKey(_projectKeyForVideo(_videoFilePath));
  }

  int get _currentTimeMs {
    final baseMs = _hasActiveVideo
        ? _videoController!.value.position.inMilliseconds
        : _stopwatch.elapsedMilliseconds;
    final raw = baseMs + _clockOffsetMs;
    return raw < 0 ? 0 : raw;
  }

  String _formatClock(int ms) {
    final totalCentiseconds = (ms / 10).floor();
    final minutes = (totalCentiseconds ~/ 6000).toString().padLeft(2, '0');
    final seconds = ((totalCentiseconds % 6000) ~/ 100).toString().padLeft(2, '0');
    final centis = (totalCentiseconds % 100).toString().padLeft(2, '0');
    return '$minutes:$seconds.$centis';
  }

  @override
  void initState() {
    super.initState();
    _loadProject();
    _uiTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      final isAdvancing = _stopwatch.isRunning ||
          (_hasActiveVideo && _videoController!.value.isPlaying);
      if (isAdvancing && mounted) {
        setState(() {});
      }
    });
  }
  String _selectedAspectPreset = '9:16';
  bool _showSafeZone = true;
  int _fontPresetIndex = 0;
  int _captionColorIndex = 0;
  int _pillColorIndex = 0;
  double _overlayFontSize = 18;
  bool _audioSyncMode = false;
  static const List<double> _overlayFontPresets = [16, 18, 22, 26];

  static const List<String> _aspectPresets = ['Original', '9:16', '16:9', '1:1', '4:5'];

  static const _fontPresets = [
    {'label': 'Clean Sans', 'family': null, 'weight': FontWeight.w700, 'letterSpacing': 0.2},
    {'label': 'Street Bold', 'family': 'sans-serif-condensed', 'weight': FontWeight.w900, 'letterSpacing': 0.6},
    {'label': 'Classic Serif', 'family': 'serif', 'weight': FontWeight.w700, 'letterSpacing': 0.1},
    {'label': 'Studio Mono', 'family': 'monospace', 'weight': FontWeight.w600, 'letterSpacing': -0.2},
  ];

  static const List<Color> _captionColors = [
    Colors.white,
    Color(0xFFFFE600),
    Color(0xFF4ADE80),
    Color(0xFF38BDF8),
    Color(0xFFFF6B6B),
  ];

  static const List<Color> _pillColors = [
    Color(0xB3000000),
    Color(0x99111827),
    Color(0xA63B0764),
    Color(0x00000000),
  ];

  double _resolvedCanvasAspectRatio() {
    switch (_selectedAspectPreset) {
      case '9:16':
        return 9 / 16;
      case '16:9':
        return 16 / 9;
      case '1:1':
        return 1.0;
      case '4:5':
        return 4 / 5;
      default:
        if (_hasActiveVideo && _videoController!.value.aspectRatio > 0) {
          return _videoController!.value.aspectRatio;
        }
        return 9 / 16;
    }
  }

  TextStyle _currentOverlayTextStyle() {
    final preset = _fontPresets[_fontPresetIndex % _fontPresets.length];
    final textColor = _captionColors[_captionColorIndex % _captionColors.length];
    final ratio = _resolvedCanvasAspectRatio();
    final portraitScale = ratio < 0.75 ? 0.64 : (ratio < 1.0 ? 0.78 : 0.92);
    final scaledSize = (_overlayFontSize * portraitScale).clamp(11.0, 28.0);
    return TextStyle(
      color: textColor,
      fontSize: scaledSize,
      fontFamily: preset['family'] as String?,
      fontWeight: preset['weight'] as FontWeight,
      letterSpacing: preset['letterSpacing'] as double,
      shadows: const [
        Shadow(offset: Offset(0, 1.5), blurRadius: 4, color: Colors.black87),
      ],
    );
  }

  Future<void> _editSelectedLineText() async {
    if (_lines.isEmpty || _selectedIndex < 0 || _selectedIndex >= _lines.length) {
      return;
    }
    final targetLine = _lines[_selectedIndex];
    final controller = TextEditingController(text: targetLine.text);
    final updatedText = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Edit Line #'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'Lyric or cue text',
                hintText: 'Type lyrics, or "..." for a silent break',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: [
                ActionChip(
                  label: const Text('Insert Pause (...)'),
                  onPressed: () => Navigator.of(dialogContext).pop('...'),
                ),
                ActionChip(
                  label: const Text('Clear Text'),
                  onPressed: () => Navigator.of(dialogContext).pop(''),
                ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('Save Line'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (updatedText == null || !mounted) return;
    setState(() {
      _lines[_selectedIndex] = LyricLine(text: updatedText.trim(), timestampMs: targetLine.timestampMs);
    });
    await _saveProject();
  }

  Future<void> _seekToMs(int targetMs) async {
    final safeMs = targetMs < 0 ? 0 : targetMs;
    if (_hasActiveVideo) {
      final durationMs = _videoController!.value.duration.inMilliseconds;
      final clampedMs = durationMs > 0 && safeMs > durationMs ? durationMs : safeMs;
      await _videoController!.seekTo(Duration(milliseconds: clampedMs));
      setState(() {
        _clockOffsetMs = 0;
      });
      return;
    }
    setState(() {
      _clockOffsetMs = safeMs - _stopwatch.elapsedMilliseconds;
    });
  }

  void _scrollToSelectedLine({bool animated = true}) {
    if (!_lyricScrollController.hasClients || _lines.isEmpty) return;
    final clampedIndex = _selectedIndex < 0
        ? 0
        : (_selectedIndex >= _lines.length ? _lines.length - 1 : _selectedIndex);
    const double estimatedRowHeight = 52.0;
    final maxScroll = _lyricScrollController.position.maxScrollExtent;
    final targetOffset = (clampedIndex * estimatedRowHeight).clamp(0.0, maxScroll);
    if (animated) {
      _lyricScrollController.animateTo(
        targetOffset,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    } else {
      _lyricScrollController.jumpTo(targetOffset);
    }
  }

  void _openLyricsSheet() {
    try {
      _showLyricsBottomSheetInternal();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open lyrics sheet: $e')),
      );
    }
  }

  void _showLyricsBottomSheetInternal() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            void refreshBoth(VoidCallback fn) {
              setState(fn);
              setSheetState(() {});
            }

            return FractionallySizedBox(
              heightFactor: 0.85,
              child: Padding(
                padding: EdgeInsets.only(
                  left: 14,
                  right: 14,
                  top: 12,
                  bottom: MediaQuery.of(context).viewInsets.bottom + 12,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Lyrics & Timestamps (${_lines.length})',
                            style: Theme.of(context).textTheme.titleMedium,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _formatClock(_currentTimeMs),
                          style: Theme.of(context).textTheme.labelLarge?.copyWith(
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 6),
                        FilledButton.tonalIcon(
                          onPressed: () {
                            _toggleStopwatch();
                            refreshBoth(() {});
                            setSheetState(() {});
                          },
                          icon: Icon(
                            (_stopwatch.isRunning || (_hasActiveVideo && _videoController!.value.isPlaying))
                                ? Icons.pause
                                : Icons.play_arrow,
                            size: 18,
                          ),
                          label: Text(
                            (_stopwatch.isRunning || (_hasActiveVideo && _videoController!.value.isPlaying))
                                ? 'Pause'
                                : 'Play',
                          ),
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.of(sheetContext).pop(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _lineController,
                            focusNode: _lineFocusNode,
                            enableInteractiveSelection: true,
                            keyboardType: TextInputType.text,
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) {
                              _addLine();
                              setSheetState(() {});
                            },
                            decoration: const InputDecoration(
                              hintText: 'Add a lyric line...',
                              isDense: true,
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ElevatedButton(
                          onPressed: () {
                            _addLine();
                            setSheetState(() {});
                          },
                          child: const Text('Add'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: ListView.builder(
                        controller: _lyricScrollController,
                        physics: const ClampingScrollPhysics(),
                        itemCount: _lines.length,
                        itemBuilder: (context, index) {
          final line = _lines[index];
          final isSelected = index == _selectedIndex;
          final isNowPlaying = _activeSyncedLineIndex(_currentTimeMs) == index;
          return ListTile(
            dense: true,
            visualDensity: VisualDensity.compact,
            selected: isSelected,
            tileColor: isNowPlaying
                ? Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.35)
                : null,
                            leading: InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: () {
                                _stampLineAtIndex(index);
                                refreshBoth(() {});
                              },
                              onLongPress: () async {
                                await _editLineTimestamp(index);
                                refreshBoth(() {});
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                child: Text(
                                  line.formattedTime(),
                                  style: TextStyle(
                                    color: Theme.of(context).colorScheme.primary,
                                    fontWeight: FontWeight.w600,
                                    decoration: TextDecoration.underline,
                                  ),
                                ),
                              ),
                            ),
                            title: Text(line.text),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline),
                              tooltip: 'Delete line',
                              onPressed: () {
                                _deleteLine(index);
                                setSheetState(() {});
                              },
                            ),
                            onTap: () async {
                              final isPlayingNow = _stopwatch.isRunning ||
                                  (_hasActiveVideo && _videoController!.value.isPlaying);
                              if (isPlayingNow) {
                                _stampLineAtIndex(index);
                                refreshBoth(() {});
                                setSheetState(() {});
                                return;
                              }
                              refreshBoth(() => _selectedIndex = index);
                              _scrollToSelectedLine(animated: true);
                              final stampedMs = _lines[index].timestampMs;
                              if (stampedMs != null) {
                                await _seekToMs(stampedMs);
                                refreshBoth(() {});
                                setSheetState(() {});
                              }
                            },
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 8),
                    ElevatedButton(
                      onPressed: _lines.isEmpty
                          ? null
                          : () {
                              _stampCurrentTime();
                              setSheetState(() {});
                            },
                      child: const Text('Stamp Timestamp on Selected Line'),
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

  @override
  void dispose() {
    _uiTimer?.cancel();
    _lyricScrollController.dispose();
    _lineFocusNode.dispose();
    _lineController.dispose();
    _videoController?.dispose();
    super.dispose();
  }

  List<LyricLine> _decodeLines(dynamic rawLines) {
    if (rawLines is! List<dynamic>) return [];
    final out = <LyricLine>[];
    for (final item in rawLines) {
      if (item is Map<String, dynamic>) {
        out.add(LyricLine.fromJson(item));
      } else if (item is Map) {
        out.add(LyricLine.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    return out;
  }

  Future<void> _loadProject() async {
    try {
      final indexFile = _indexProjectFile;
      if (!await indexFile.exists()) return;
      final raw = await indexFile.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is List<dynamic>) {
        final loaded = _decodeLines(decoded);
        if (!mounted) return;
        setState(() {
          _lines = loaded;
          _selectedIndex = 0;
        });
      } else if (decoded is Map<String, dynamic>) {
        final savedVideo = (decoded['videoPath'] as String?)?.trim();
        final savedName = (decoded['videoName'] as String?)?.trim();
        final videoPath =
            (savedVideo != null && savedVideo.isNotEmpty) ? savedVideo : null;
        final videoName =
            (savedName != null && savedName.isNotEmpty) ? savedName : null;

        final perVideoFile = _projectFileForKey(_projectKeyForVideo(videoPath));
        Map<String, dynamic> projectMap = decoded;
        if (await perVideoFile.exists()) {
          final perRaw = await perVideoFile.readAsString();
          final perDecoded = jsonDecode(perRaw);
          if (perDecoded is Map<String, dynamic>) {
            projectMap = perDecoded;
          }
        }

        final loaded = _decodeLines(projectMap['lines']);
        final savedTranscript = (projectMap['transcriptJson'] as String?)?.trim();

        if (!mounted) return;
        setState(() {
          _videoFilePath = videoPath;
          _videoDisplayName = videoName;
          _lines = loaded;
          _transcriptJson =
              (savedTranscript != null && savedTranscript.isNotEmpty)
                  ? savedTranscript
                  : null;
          _selectedIndex = 0;
        });
        if (_videoFilePath != null) {
          await _loadVideoController(_videoFilePath);
        }
      }
    } catch (_) {
      // Keep default starter lines if file is unreadable
    }
  }

  Future<void> _switchToVideoProject({
    required String? newPath,
    required String? newName,
  }) async {
    final targetKey = _projectKeyForVideo(newPath);
    final targetFile = _projectFileForKey(targetKey);

    List<LyricLine> nextLines = [];
    String? nextTranscript;

    if (await targetFile.exists()) {
      try {
        final raw = await targetFile.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          nextLines = _decodeLines(decoded['lines']);
          final t = (decoded['transcriptJson'] as String?)?.trim();
          nextTranscript = (t != null && t.isNotEmpty) ? t : null;
        }
      } catch (_) {
        nextLines = [];
        nextTranscript = null;
      }
    }

    _stopwatch.stop();
    _stopwatch.reset();
    _clockOffsetMs = 0;

    if (!mounted) return;
    setState(() {
      _videoFilePath = newPath;
      _videoDisplayName = newName;
      _lines = nextLines;
      _transcriptJson = nextTranscript;
      _selectedIndex = 0;
    });

    await _saveProject();
    await _loadVideoController(_videoFilePath);
  }

  static const List<String> _supportedVideoExtensions = [
    '.mp4',
    '.mov',
    '.mkv',
    '.webm',
    '.avi',
    '.m4v',
    '.3gp',
    '.ts',
    '.flv',
    '.wmv',
  ];

  bool _isSupportedVideoPath(String path) {
    final withoutQuery = path.split('?').first.split('#').first.toLowerCase();
    return _supportedVideoExtensions.any((ext) => withoutQuery.endsWith(ext));
  }

  String _extractFileName(String path) {
    final normalized = path.replaceAll('\\', '/');
    final idx = normalized.lastIndexOf('/');
    return idx >= 0 ? normalized.substring(idx + 1) : normalized;
  }

  String _normalizeMediaPath(String raw) {
    final trimmed = raw.trim().replaceAll('"', '');
    if (trimmed.startsWith('file://')) {
      return Uri.parse(trimmed).toFilePath();
    }
    final isWindowsPath = RegExp(r'^[a-zA-Z]:\\').hasMatch(trimmed);
    if (isWindowsPath) {
      final fileName = _extractFileName(trimmed);
      return '/data/data/com.example.sync_lyrics_to_video/cache/$fileName';
    }
    return trimmed;
  }

  Future<void> _loadVideoController(String? rawPath) async {
    final previous = _videoController;
    _videoController = null;
    if (previous != null) {
      await previous.dispose();
    }
    if (!mounted) return;
    setState(() {
      _isVideoReady = false;
      _videoError = null;
    });
    if (rawPath == null || rawPath.trim().isEmpty) return;
    final rawTrimmed = rawPath.trim().replaceAll('"', '');
    final isContentUri = rawTrimmed.toLowerCase().startsWith('content://');
    if (!isContentUri && !_isSupportedVideoPath(rawTrimmed)) {
      setState(() {
        _videoError = 'Unsupported video format: $rawTrimmed';
      });
      return;
    }
    final cleanPath = isContentUri ? rawTrimmed : _normalizeMediaPath(rawTrimmed);
    if (isContentUri) {
      final controller = VideoPlayerController.contentUri(Uri.parse(rawTrimmed));
      try {
        await controller.initialize();
        await controller.setVolume(1.0);
        if (!mounted) {
          await controller.dispose();
          return;
        }
        setState(() {
          _videoController = controller;
          _isVideoReady = true;
          _videoError = null;
        });
      } catch (e) {
        await controller.dispose();
        if (!mounted) return;
        setState(() {
          _videoError = 'Could not load video/audio: $e';
        });
      }
      return;
    }
    if (cleanPath.startsWith('http://') || cleanPath.startsWith('https://')) {
      final controller = VideoPlayerController.networkUrl(Uri.parse(cleanPath));
      try {
        await controller.initialize();
        await controller.setVolume(1.0);
        if (!mounted) {
          await controller.dispose();
          return;
        }
        setState(() {
          _videoController = controller;
          _isVideoReady = true;
          _videoError = null;
        });
      } catch (e) {
        await controller.dispose();
        if (!mounted) return;
        setState(() {
          _videoError = 'Could not load video/audio: $e';
        });
      }
      return;
    }
    final fileName = _extractFileName(rawTrimmed);
    final candidates = [
      cleanPath,
      '/data/data/com.example.sync_lyrics_to_video/cache/$fileName',
      '/sdcard/Download/$fileName',
    ];
    File? resolvedFile;
    for (final candidate in candidates.toSet()) {
      final f = File(candidate);
      if (await f.exists()) {
        resolvedFile = f;
        break;
      }
    }
    if (resolvedFile == null) {
      setState(() {
        _videoError =
            'Registered video path ($rawTrimmed), but file not found on device yet. Stage $fileName into /data/data/com.example.sync_lyrics_to_video/cache/$fileName';
      });
      return;
    }
    final controller = VideoPlayerController.file(resolvedFile);
    try {
      await controller.initialize();
      await controller.setVolume(1.0);
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _videoController = controller;
        _isVideoReady = true;
        _videoError = null;
      });
    } catch (e) {
      await controller.dispose();
      if (!mounted) return;
      setState(() {
        _videoError = 'Could not load video/audio: $e';
      });
    }
  }

  Future<void> _saveProject() async {
    try {
      await _projectDir.create(recursive: true);
      final payload = {
        'videoPath': _videoFilePath,
        'videoName': _videoDisplayName,
        'transcriptJson': _transcriptJson,
        'lines': _lines.map((l) => l.toJson()).toList(),
      };
      final encoded = jsonEncode(payload);
      await _currentProjectFile.writeAsString(encoded);
      await _indexProjectFile.writeAsString(encoded);
    } catch (_) {
      // Ignore write failures silently
    }
  }

  Future<void> _pickVideoFromDevice() async {
    try {
      final res =
          await _pickerChannel.invokeMapMethod<String, dynamic>('pickVideo');
      if (res == null || !mounted) return;
      final pickedUri = (res['uri'] as String?)?.trim();
      final pickedName = (res['name'] as String?)?.trim();
      if (pickedUri == null || pickedUri.isEmpty) return;
      final displayName = (pickedName != null && pickedName.isNotEmpty)
          ? pickedName
          : pickedUri.split(RegExp(r'[/\\]')).last;

      await _switchToVideoProject(newPath: pickedUri, newName: displayName);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Selected video: ${_videoDisplayName ?? pickedUri}'),
        ),
      );
    } on PlatformException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Could not open file picker: ${e.message ?? e.code}'),
        ),
      );
    }
  }

  void _openVideoPathDialog() {
    final pathController = TextEditingController(
      text: _videoFilePath ?? '',
    );
    final pathFocusNode = FocusNode();
    showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('Lip-Synced Video Source'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ElevatedButton.icon(
                onPressed: () {
                  Navigator.of(dialogContext).pop('__PICK_DEVICE__');
                },
                icon: const Icon(Icons.folder_open),
                label: const Text('Browse Device Files'),
              ),
              const SizedBox(height: 4),
              TextField(
                controller: pathController,
                focusNode: pathFocusNode,
                enableInteractiveSelection: true,
                onSubmitted: (val) => Navigator.of(dialogContext).pop(val),
                decoration: const InputDecoration(
                  hintText: '/sdcard/Download/track_video.mp4',
                  helperText: 'Or enter a direct path / URI manually',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            if (_videoFilePath != null)
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop('__REMOVE__'),
                child: const Text('Remove'),
              ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(pathController.text),
              child: const Text('Save Path'),
            ),
          ],
        );
      },
    ).then((value) async {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        pathFocusNode.dispose();
        pathController.dispose();
      });
      if (value == null) return;
      if (value == '__PICK_DEVICE__') {
        await _pickVideoFromDevice();
        return;
      }
      if (value == '__REMOVE__') {
        await _switchToVideoProject(newPath: null, newName: null);
        return;
      }
      final cleaned = value.trim();
      final nextPath = cleaned.isEmpty ? null : cleaned;
      final nextName = cleaned.isEmpty
          ? null
          : cleaned.split(RegExp(r'[/\\]')).last;
      await _switchToVideoProject(newPath: nextPath, newName: nextName);
    });
  }

  String _normalizeMatchText(String input) {
    return input
        .toLowerCase()
        .replaceAll(RegExp(r"[^a-z0-9\s']+"), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  List<String> _tokenizeWords(String input) {
    final norm = _normalizeMatchText(input);
    if (norm.isEmpty) return const [];
    return norm.split(' ').where((w) => w.isNotEmpty).toList();
  }

  int _parseTimestampMs(Map<String, dynamic> map) {
    final msRaw = map['startMs'] ?? map['start_ms'] ?? map['timeMs'] ?? map['offsetMs'];
    if (msRaw is num) return msRaw.round();
    if (msRaw is String) {
      final parsed = num.tryParse(msRaw.trim());
      if (parsed != null) return parsed.round();
    }
    final secRaw = map['startSec'] ?? map['start_sec'] ?? map['start'];
    if (secRaw is num) return (secRaw * 1000).round();
    if (secRaw is String) {
      final parsed = double.tryParse(secRaw.trim());
      if (parsed != null) return (parsed * 1000).round();
    }
    return 0;
  }

  List<_TimedCue> _parseTranscriptCues(String rawJson) {
    final sanitized = rawJson
        .replaceAll(RegExp(r'"\s*\r?\n\s*'), '"')
        .replaceAll(RegExp(r'\r?\n\s*"'), '"')
        .trim();
    if (!sanitized.startsWith('[') && !sanitized.startsWith('{')) {
      throw const FormatException(
        'Paste JSON starting with [ or { (for example [{"word":"jeah","startMs":1200}]), or clear the box to use fallback duration.',
      );
    }
    final decoded = jsonDecode(sanitized);
    List<dynamic> items = const [];
    if (decoded is List<dynamic>) {
      items = decoded;
    } else if (decoded is Map<String, dynamic>) {
      if (decoded['words'] is List<dynamic>) {
        items = decoded['words'] as List<dynamic>;
      } else if (decoded['segments'] is List<dynamic>) {
        items = decoded['segments'] as List<dynamic>;
      } else if (decoded['cues'] is List<dynamic>) {
        items = decoded['cues'] as List<dynamic>;
      }
    }
    final cues = <_TimedCue>[];
    for (final entry in items) {
      if (entry is! Map<String, dynamic>) continue;
      final rawText = (entry['word'] ?? entry['text'] ?? entry['phrase'] ?? '')
          .toString()
          .trim();
      if (rawText.isEmpty) continue;
      final ms = _parseTimestampMs(entry);
      cues.add(_TimedCue(text: rawText, startMs: ms < 0 ? 0 : ms));
    }
    return cues;
  }

  int _alignLyricsToTranscript(List<_TimedCue> cues) {
    if (_lines.isEmpty || cues.isEmpty) return 0;

    final wordCues = <_TimedCue>[];
    for (final cue in cues) {
      final words = _tokenizeWords(cue.text);
      for (final w in words) {
        wordCues.add(_TimedCue(text: w, startMs: cue.startMs));
      }
    }
    if (wordCues.isEmpty) return 0;

    var matchedCount = 0;
    var searchStart = 0;

    for (var i = 0; i < _lines.length; i++) {
      final targetWords = _tokenizeWords(_lines[i].text);
      if (targetWords.isEmpty) continue;

      int? foundIdx;

      for (var idx = searchStart; idx < wordCues.length; idx++) {
        if (wordCues[idx].text == targetWords.first) {
          var matchedSpan = 1;
          var lookAhead = idx + 1;
          while (lookAhead < wordCues.length &&
              matchedSpan < targetWords.length) {
            if (wordCues[lookAhead].text == targetWords[matchedSpan]) {
              matchedSpan++;
            }
            lookAhead++;
          }
          final needed = targetWords.length >= 3 ? 2 : 1;
          if (matchedSpan >= needed) {
            foundIdx = idx;
            break;
          }
        }
      }

      if (foundIdx == null) {
        for (var idx = searchStart; idx < wordCues.length; idx++) {
          if (targetWords.contains(wordCues[idx].text)) {
            foundIdx = idx;
            break;
          }
        }
      }

      if (foundIdx != null) {
        _lines[i].timestampMs = wordCues[foundIdx].startMs;
        matchedCount++;
        searchStart = foundIdx;
      }
    }

    return matchedCount;
  }

  Future<void> _syncLyricsWithVideo() async {
    if (_videoFilePath == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Attach a lip-synced video first.')),
      );
      return;
    }
    if (_lines.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Paste or add lyric lines first.')),
      );
      return;
    }

    final defaultSec = (_hasActiveVideo &&
            _videoController!.value.duration.inMilliseconds > 0)
        ? (_videoController!.value.duration.inMilliseconds / 1000)
            .toStringAsFixed(1)
        : '60';

    final jsonController = TextEditingController(text: _transcriptJson ?? '');
    final jsonFocusNode = FocusNode();
    final durationController = TextEditingController(text: defaultSec);
    final durationFocusNode = FocusNode();
    final vocalStartController = TextEditingController(text: '0');
    final vocalStartFocusNode = FocusNode();

    final dialogResult = await showDialog(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('Auto-Sync Lyrics to Audio'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Aligns your exact pasted lines starting when vocals begin - '
                  'works in any language without guessing words.',
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: vocalStartController,
                  focusNode: vocalStartFocusNode,
                  enableInteractiveSelection: true,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(
                    labelText: 'First Vocal / Speech At (seconds)',
                    hintText: '0 if vocals start right away',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: durationController,
                  focusNode: durationFocusNode,
                  enableInteractiveSelection: true,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(
                    labelText: 'Target Span (seconds)',
                    hintText: 'e.g. 120',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(top: 6),
                  title: const Text(
                    'Optional: Timed Transcript JSON (Advanced)',
                    style: TextStyle(fontSize: 13),
                  ),
                  children: [
                    TextField(
                      controller: jsonController,
                      focusNode: jsonFocusNode,
                      enableInteractiveSelection: true,
                      keyboardType: TextInputType.multiline,
                      maxLines: 5,
                      decoration: const InputDecoration(
                        hintText: '[{"word":"first","startMs":1200},{"word":"verse","startMs":1650}]',
                        labelText: 'Timestamped Transcript JSON',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(dialogContext).pop({
                'json': jsonController.text,
                'duration': durationController.text,
                'vocalStart': vocalStartController.text,
              }),
              child: const Text('Sync Lines'),
            ),
          ],
        );
      },
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      jsonFocusNode.dispose();
      jsonController.dispose();
      durationFocusNode.dispose();
      durationController.dispose();
      vocalStartFocusNode.dispose();
      vocalStartController.dispose();
    });

    if (dialogResult == null || !mounted) return;

    setState(() => _isSyncingLyrics = true);
    final rawTranscript = (dialogResult['json'] ?? '').trim();

    if (rawTranscript.isNotEmpty) {
      try {
        final cues = _parseTranscriptCues(rawTranscript);
        if (cues.isEmpty) {
          setState(() => _isSyncingLyrics = false);
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('No timed words or segments found in transcript JSON.'),
            ),
          );
          return;
        }
        var matched = 0;
        setState(() {
          _transcriptJson = rawTranscript;
          matched = _alignLyricsToTranscript(cues);
          _selectedIndex = 0;
          _isSyncingLyrics = false;
        });
        await _saveProject();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Aligned $matched of ${_lines.length} pasted lines to audio transcript.',
            ),
          ),
        );
        return;
      } catch (e) {
        setState(() => _isSyncingLyrics = false);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Invalid transcript JSON: $e')),
        );
        return;
      }
    }

    final totalSec = double.tryParse((dialogResult['duration'] ?? '').trim());
    if (totalSec == null || totalSec <= 0) {
      setState(() => _isSyncingLyrics = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a valid duration greater than 0.')),
      );
      return;
    }

    final totalMs = (totalSec * 1000).round();
    final rawVocalStart = double.tryParse((dialogResult['vocalStart'] ?? '0.5').trim()) ?? 0.5;
    final vocalStartMs = rawVocalStart < 0 ? 0 : (rawVocalStart * 1000).round();
    List<String> splitLongLyricLine(String raw) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return [''];
      final lower = trimmed.toLowerCase();
      final isMarker = trimmed == '-' ||
          trimmed == '--' ||
          trimmed == '...' ||
          lower == 'pause' ||
          lower == '[pause]' ||
          lower == '(pause)';
      if (isMarker) return [trimmed];

      const maxChars = 36;
      const maxWords = 6;
      const maxMergedChars = 42;

      final words = trimmed.split(RegExp(r'\s+'));
      if (trimmed.length <= maxChars && words.length <= maxWords) {
        return [trimmed];
      }

      // Break on natural sentence/clause punctuation first, like YouTube captions.
      final clauseParts = trimmed
          .split(RegExp(r'(?<=[.!?…;:])\s+|\s*,\s+'))
          .map((p) => p.trim())
          .where((p) => p.isNotEmpty)
          .toList();

      final chunks = <String>[];
      for (final part in clauseParts.isEmpty ? [trimmed] : clauseParts) {
        final partWords = part.split(RegExp(r'\s+'));
        if (part.length <= maxChars && partWords.length <= maxWords) {
          chunks.add(part);
          continue;
        }
        var current = '';
        for (final w in partWords) {
          final candidate = current.isEmpty ? w : '$current $w';
          final currentCount = current.isEmpty ? 0 : current.split(RegExp(r'\s+')).length;
          if (candidate.length > maxChars || currentCount >= maxWords) {
            if (current.isNotEmpty) chunks.add(current);
            current = w;
          } else {
            current = candidate;
          }
        }
        if (current.isNotEmpty) chunks.add(current);
      }

      // Prevent tiny 1-word orphan tails when they fit naturally on the prior caption.
      final balanced = <String>[];
      for (final chunk in chunks) {
        final chunkWords = chunk.split(RegExp(r'\s+'));
        final isShortOrphan = chunkWords.length == 1 && chunk.length <= 5;
        if (isShortOrphan && balanced.isNotEmpty) {
          final prev = balanced.last;
          final merged = '$prev $chunk';
          final mergedWords = merged.split(RegExp(r'\s+')).length;
          if (merged.length <= maxMergedChars && mergedWords <= maxWords + 1) {
            balanced[balanced.length - 1] = merged;
            continue;
          }
        }
        balanced.add(chunk);
      }

      return balanced.isEmpty ? [trimmed] : balanced;
    }

    final expandedLines = <LyricLine>[];
    for (final existing in _lines) {
      for (final piece in splitLongLyricLine(existing.text)) {
        expandedLines.add(LyricLine(text: piece));
      }
    }

    final weights = expandedLines.map((line) {
      final words = _tokenizeWords(line.text);
      final wordWeight = words.isEmpty ? 1.0 : words.length.toDouble();
      final charWeight = line.text.trim().length / 15.0;
      final endsClause = RegExp(r'[.!?…;:]$').hasMatch(line.text.trim());
      final breathBonus = endsClause ? 0.45 : 0.0;
      return (wordWeight + charWeight + breathBonus).clamp(1.0, 12.0);
    }).toList();
    final naturalSpanMs = weights.fold<int>(
      0,
      (acc, w) => acc + (900 + (w * 260).round()).clamp(1100, 2900),
    );
    final maxAllowedEndMs = totalMs > vocalStartMs
        ? (totalMs - 350).clamp(vocalStartMs, totalMs)
        : (vocalStartMs + naturalSpanMs);
    final spanMs = (vocalStartMs + naturalSpanMs) <= maxAllowedEndMs
        ? naturalSpanMs
        : ((maxAllowedEndMs - vocalStartMs) > 0
            ? (maxAllowedEndMs - vocalStartMs)
            : naturalSpanMs);
    final totalWeight = weights.fold<double>(0.0, (acc, w) => acc + w);

    setState(() {
      _lines = expandedLines;
      var elapsedMs = 0.0;
      for (var i = 0; i < _lines.length; i++) {
        var nextMs = i == 0 ? vocalStartMs : (vocalStartMs + elapsedMs).round();
        if (totalMs > 0 && nextMs > totalMs) {
          nextMs = totalMs;
        }
        _lines[i].timestampMs = nextMs;
        if (totalWeight > 0) {
          elapsedMs += (weights[i] / totalWeight) * spanMs;
        }
      }
      _selectedIndex = 0;
      _isSyncingLyrics = false;
    });
    await _saveProject();
    if (!mounted) return;
    await _seekToMs(vocalStartMs);
    if (!mounted) return;
    final alreadyPlaying = _stopwatch.isRunning ||
        (_hasActiveVideo && _videoController!.value.isPlaying);
    if (!alreadyPlaying) {
      _toggleStopwatch();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Synced ${_lines.length} YouTube-style caption lines from ${rawVocalStart.toStringAsFixed(1)}s and started playback.',
        ),
      ),
    );
  }

  void _ensureTimestampsBeforeStart() {
    if (_lines.isEmpty) return;
    final hasAnyStamp = _lines.any((l) => l.timestampMs != null);
    if (hasAnyStamp) return;

    final videoDurationMs = (_hasActiveVideo &&
            _videoController!.value.duration.inMilliseconds > 0)
        ? _videoController!.value.duration.inMilliseconds
        : 0;
    const startMs = 500;
    final weights = _lines.map((line) {
      final words = _tokenizeWords(line.text);
      final wordWeight = words.isEmpty ? 1.0 : words.length.toDouble();
      final charWeight = line.text.trim().length / 18.0;
      return (wordWeight + charWeight).clamp(1.0, 14.0);
    }).toList();
    final naturalSpanMs = weights.fold<int>(
      0,
      (acc, w) => acc + (950 + (w * 280).round()).clamp(1150, 3100),
    );
    final maxAllowedEndMs = videoDurationMs > startMs
        ? (videoDurationMs - 400).clamp(startMs, videoDurationMs)
        : (startMs + naturalSpanMs);
    final spanMs = (startMs + naturalSpanMs) <= maxAllowedEndMs
        ? naturalSpanMs
        : ((maxAllowedEndMs - startMs) > 0
            ? (maxAllowedEndMs - startMs)
            : naturalSpanMs);
    final totalWeight = weights.fold<double>(0.0, (acc, w) => acc + w);

    var elapsedMs = 0.0;
    for (var i = 0; i < _lines.length; i++) {
      var nextMs = i == 0 ? startMs : (startMs + elapsedMs).round();
      if (videoDurationMs > 0 && nextMs > videoDurationMs) {
        nextMs = videoDurationMs;
      }
      _lines[i].timestampMs = nextMs;
      if (totalWeight > 0) {
        elapsedMs += (weights[i] / totalWeight) * spanMs;
      }
    }
    _selectedIndex = 0;
    _saveProject();
  }

  void _toggleStopwatch() {
    if (_hasActiveVideo) {
      if (_videoController!.value.isPlaying) {
        _videoController!.pause();
      } else {
        _ensureTimestampsBeforeStart();
        _videoController!.play();
      }
      setState(() {});
      return;
    }
    setState(() {
      if (_stopwatch.isRunning) {
        _stopwatch.stop();
      } else {
        _ensureTimestampsBeforeStart();
        _stopwatch.start();
      }
    });
  }

  void _resetStopwatch() {
    if (_hasActiveVideo) {
      _videoController!.pause();
      _videoController!.seekTo(Duration.zero);
      setState(() {});
      return;
    }
    setState(() {
      _stopwatch.stop();
      _stopwatch.reset();
      _clockOffsetMs = 0;
    });
  }

  void _openSetClockDialog() {
    final initialSec = (_currentTimeMs / 1000).toStringAsFixed(2);
    final timeController = TextEditingController(text: initialSec);
    final timeFocusNode = FocusNode();
    showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('Set Sync Clock (Seconds)'),
          content: TextField(
            controller: timeController,
            focusNode: timeFocusNode,
            enableInteractiveSelection: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.done,
            autofocus: true,
            onSubmitted: (val) => Navigator.of(dialogContext).pop(val),
            decoration: const InputDecoration(
              hintText: 'e.g. 12.50',
              helperText: 'Enter lip-synced video position in seconds',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(timeController.text),
              child: const Text('Apply'),
            ),
          ],
        );
      },
    ).then((value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        timeFocusNode.dispose();
        timeController.dispose();
      });
      if (value == null) return;
      final parsedSec = double.tryParse(value.trim());
      if (parsedSec == null || parsedSec < 0) return;
      final targetMs = (parsedSec * 1000).round();
      setState(() {
        _clockOffsetMs = targetMs - _stopwatch.elapsedMilliseconds;
      });
    });
  }

  void _addLine() {
    final text = _lineController.text.trim();
    if (text.isEmpty) return;
    setState(() {
      _lines.add(LyricLine(text: text));
      _selectedIndex = _lines.length - 1;
      _lineController.clear();
    });
    _lineFocusNode.requestFocus();
    _saveProject();
  }

  void _addBulkLines(String rawText) {
    final lines = rawText
        .split(RegExp(r'\r?\n'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.isEmpty) return;
    setState(() {
      // Replace existing lines for the active video project instead of stacking
      _lines = lines.map((text) => LyricLine(text: text)).toList();
      _selectedIndex = 0;
    });
    _saveProject();
  }

  void _openBulkPasteDialog() {
    final bulkController = TextEditingController();
    final bulkFocusNode = FocusNode();
    showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('Paste Full Lyrics'),
          content: TextField(
            controller: bulkController,
            focusNode: bulkFocusNode,
            enableInteractiveSelection: true,
            keyboardType: TextInputType.multiline,
            maxLines: 8,
            autofocus: true,
            decoration: const InputDecoration(
              hintText: 'Paste full lyrics here (replaces current video lines)...',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(bulkController.text),
              child: const Text('Replace Lines'),
            ),
          ],
        );
      },
    ).then((importedText) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        bulkFocusNode.dispose();
        bulkController.dispose();
      });
      if (importedText != null && importedText.trim().isNotEmpty) {
        _addBulkLines(importedText);
      }
    });
  }

  int? _parseFlexibleTimestampMs(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.contains(':')) {
      final parts = trimmed.split(':');
      if (parts.length == 2) {
        final mins = int.tryParse(parts[0].trim());
        final secs = double.tryParse(parts[1].trim());
        if (mins == null || secs == null || mins < 0 || secs < 0) return null;
        return (mins * 60000 + (secs * 1000)).round();
      }
    }
    final secVal = double.tryParse(trimmed);
    if (secVal == null || secVal < 0) return null;
    return (secVal * 1000).round();
  }

  void _resyncFollowingLines(int anchorIndex, int newAnchorMs) {
    if (anchorIndex < 0 || anchorIndex >= _lines.length) return;
    final clampedAnchorMs = newAnchorMs < 0 ? 0 : newAnchorMs;
    final videoDurationMs = (_hasActiveVideo &&
            _videoController!.value.duration.inMilliseconds > 0)
        ? _videoController!.value.duration.inMilliseconds
        : 0;

    setState(() {
      _lines[anchorIndex].timestampMs = clampedAnchorMs;
      if (anchorIndex + 1 < _lines.length) {
        final tailLines = _lines.sublist(anchorIndex + 1);
        final weights = tailLines.map((line) {
          final words = _tokenizeWords(line.text);
          final wordWeight = words.isEmpty ? 1.0 : words.length.toDouble();
          final charWeight = line.text.trim().length / 18.0;
          return (wordWeight + charWeight).clamp(1.0, 14.0);
        }).toList();
        final naturalSpanMs = weights.fold<int>(
          0,
          (acc, w) => acc + (1200 + (w * 320).round()).clamp(1500, 3800),
        );
        final maxAllowedEndMs = videoDurationMs > clampedAnchorMs
            ? (videoDurationMs - 400).clamp(clampedAnchorMs, videoDurationMs)
            : (clampedAnchorMs + naturalSpanMs);
        final spanMs = (clampedAnchorMs + naturalSpanMs) <= maxAllowedEndMs
            ? naturalSpanMs
            : ((maxAllowedEndMs - clampedAnchorMs) > 0
                ? (maxAllowedEndMs - clampedAnchorMs)
                : naturalSpanMs);
        final totalWeight = weights.fold<double>(0.0, (acc, w) => acc + w);
        var elapsed = 0.0;
        for (var offset = 0; offset < tailLines.length; offset++) {
          final lineIdx = anchorIndex + 1 + offset;
          var nextMs = (clampedAnchorMs + elapsed).round();
          if (videoDurationMs > 0 && nextMs > videoDurationMs) {
            nextMs = videoDurationMs;
          }
          _lines[lineIdx].timestampMs = nextMs;
          if (totalWeight > 0) {
            elapsed += (weights[offset] / totalWeight) * spanMs;
          }
        }
      }
      _selectedIndex = anchorIndex;
    });
  }

  Future<void> _editLineTimestamp(int index) async {
    if (index < 0 || index >= _lines.length) return;
    final line = _lines[index];
    final controller = TextEditingController(text: line.formattedTime());
    final focusNode = FocusNode();
    var cascadeFollowing = false;

    final result = await showDialog(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              title: Text('Edit Timestamp (Line ${index + 1})'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    line.text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: controller,
                    focusNode: focusNode,
                    autofocus: true,
                    enableInteractiveSelection: true,
                    keyboardType: TextInputType.datetime,
                    decoration: const InputDecoration(
                      labelText: 'Timestamp (mm:ss.cc or seconds)',
                      hintText: 'e.g. 00:01.00 or 1.0',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Sync following lines from here'),
                    subtitle: const Text('Re-paces lines after this vocal entry'),
                    value: cascadeFollowing,
                    onChanged: (val) => setDialogState(() => cascadeFollowing = val),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  onPressed: () => Navigator.of(dialogContext).pop({
                    'value': controller.text,
                    'cascade': cascadeFollowing,
                  }),
                  child: const Text('Save'),
                ),
              ],
            );
          },
        );
      },
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      focusNode.dispose();
      controller.dispose();
    });

    if (result == null || !mounted) return;
    final parsedMs = _parseFlexibleTimestampMs((result['value'] ?? '').toString());
    if (parsedMs == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a valid time like 00:01.00 or 1.5')),
      );
      return;
    }

    final shouldCascade = (result['cascade'] as bool?) ?? true;
    if (shouldCascade) {
      _resyncFollowingLines(index, parsedMs);
    } else {
      setState(() {
        line.timestampMs = parsedMs;
        _selectedIndex = index;
      });
    }
    await _saveProject();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          shouldCascade
              ? 'Updated line ${index + 1} to ${line.formattedTime()} and synced following lines.'
              : 'Updated line ${index + 1} to ${line.formattedTime()}.',
        ),
      ),
    );
  }
  void _stampLineAtIndex(int index) {
    if (_lines.isEmpty || index < 0 || index >= _lines.length) return;
    final stampMs = _currentTimeMs;
    setState(() {
      _lines[index].timestampMs = stampMs;
      if (index < _lines.length - 1) {
        _selectedIndex = index + 1;
      } else {
        _selectedIndex = index;
      }
    });
    _scrollToSelectedLine(animated: true);
    _saveProject();
  }

  void _stampCurrentTime() {
    if (_lines.isEmpty) return;
    final stampMs = _currentTimeMs;
    setState(() {
      _lines[_selectedIndex].timestampMs = stampMs;
      if (_selectedIndex < _lines.length - 1) {
        _selectedIndex++;
      }
    });
    _saveProject();
  }

  void _nudgeSelectedTimestamp(int deltaMs) {
    if (_lines.isEmpty || _selectedIndex < 0 || _selectedIndex >= _lines.length) {
      return;
    }
    final line = _lines[_selectedIndex];
    final baseMs = line.timestampMs ?? _currentTimeMs;
    final updatedMs = (baseMs + deltaMs) < 0 ? 0 : (baseMs + deltaMs);
    setState(() {
      line.timestampMs = updatedMs;
    });
    _saveProject();
  }

  void _deleteLine(int index) {
    if (index < 0 || index >= _lines.length) return;
    setState(() {
      _lines.removeAt(index);
      if (_lines.isEmpty) {
        _selectedIndex = 0;
      } else if (_selectedIndex >= _lines.length) {
        _selectedIndex = _lines.length - 1;
      }
    });
    _saveProject();
  }

  Future<void> _clearAllLines() async {
    setState(() {
      _lines = [];
      _selectedIndex = 0;
      _stopwatch.stop();
      _stopwatch.reset();
      _clockOffsetMs = 0;
    });
    await _saveProject();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Cleared all lyric lines.')),
    );
  }

  int? _activeSyncedLineIndex(int posMs) {
    final isPlaying = _stopwatch.isRunning ||
        (_hasActiveVideo && _videoController!.value.isPlaying);
    if (!isPlaying && posMs <= 0) return null;
    int? bestIndex;
    int bestStamp = -1;
    for (var i = 0; i < _lines.length; i++) {
      final stamp = _lines[i].timestampMs;
      if (stamp != null && stamp <= posMs && stamp > bestStamp) {
        bestStamp = stamp;
        bestIndex = i;
      }
    }
    if (bestIndex == null || bestStamp < 0) return null;

    int? nextStamp;
    for (var i = 0; i < _lines.length; i++) {
      final stamp = _lines[i].timestampMs;
      if (stamp != null && stamp > bestStamp) {
        if (nextStamp == null || stamp < nextStamp) {
          nextStamp = stamp;
        }
      }
    }

    final rawText = _lines[bestIndex].text.trim();
    final lowerText = rawText.toLowerCase();
    final isBreakMarker = rawText.isEmpty ||
        rawText == '-' ||
        rawText == '--' ||
        rawText == '...' ||
        lowerText == 'pause' ||
        lowerText == '[pause]' ||
        lowerText == '(pause)';
    if (isBreakMarker) {
      return null;
    }

    final textLen = rawText.length;
    final naturalHoldMs = (1100 + textLen * 55).clamp(1200, 4500).toInt();
    final int maxEndMs;
    final upcomingStamp = nextStamp;
    if (upcomingStamp != null && upcomingStamp > bestStamp) {
      final gapMs = upcomingStamp - bestStamp;
      final phraseEnd = bestStamp + naturalHoldMs;
      final beforeNext = upcomingStamp - 80;
      if (gapMs > naturalHoldMs + 900) {
        maxEndMs = phraseEnd;
      } else if (beforeNext <= bestStamp + 250) {
        maxEndMs = upcomingStamp;
      } else {
        maxEndMs = phraseEnd > beforeNext ? phraseEnd : beforeNext;
      }
    } else {
      maxEndMs = bestStamp + naturalHoldMs;
    }

    if (posMs > maxEndMs) {
      return null;
    }
    return bestIndex;
  }

  String _formatSrtTime(int ms) {
    final safe = ms < 0 ? 0 : ms;
    final hours = (safe ~/ 3600000).toString().padLeft(2, '0');
    final minutes = ((safe % 3600000) ~/ 60000).toString().padLeft(2, '0');
    final seconds = ((safe % 60000) ~/ 1000).toString().padLeft(2, '0');
    final millis = (safe % 1000).toString().padLeft(3, '0');
    return '$hours:$minutes:$seconds,$millis';
  }

  String _formatLrcTime(int ms) {
    final safe = ms < 0 ? 0 : ms;
    final minutes = (safe ~/ 60000).toString().padLeft(2, '0');
    final seconds = ((safe % 60000) ~/ 1000).toString().padLeft(2, '0');
    final hundredths = ((safe % 1000) ~/ 10).toString().padLeft(2, '0');
    return '$minutes:$seconds.$hundredths';
  }

  String _buildSrtExport() {
    final stamped = _lines.where((l) => l.timestampMs != null).toList();
    if (stamped.isEmpty) return '';
    final buffer = StringBuffer();
    for (var i = 0; i < stamped.length; i++) {
      final startMs = stamped[i].timestampMs!;
      final nextStamp = (i + 1 < stamped.length) ? stamped[i + 1].timestampMs! : null;
      final endMs = (nextStamp != null && nextStamp > startMs)
          ? nextStamp - 50
          : startMs + 2500;
      buffer.writeln('${i + 1}');
      buffer.writeln('${_formatSrtTime(startMs)} --> ${_formatSrtTime(endMs)}');
      buffer.writeln(stamped[i].text);
      buffer.writeln();
    }
    return buffer.toString().trim();
  }

  String _buildLrcExport() {
    final stamped = _lines.where((l) => l.timestampMs != null).toList();
    if (stamped.isEmpty) return '';
    return stamped
        .map((l) => '[${_formatLrcTime(l.timestampMs!)}]${l.text}')
        .join('\n');
  }

  void _openExportDialog() {
    final srtText = _buildSrtExport();
    final lrcText = _buildLrcExport();
    showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return DefaultTabController(
          length: 2,
          child: AlertDialog(
            title: const Text('Export Synced Lyrics'),
            content: SizedBox(
              width: double.maxFinite,
              height: 320,
              child: Column(
                children: [
                  const TabBar(
                    tabs: [
                      Tab(text: 'SRT'),
                      Tab(text: 'LRC'),
                    ],
                  ),
                  Expanded(
                    child: TabBarView(
                      children: [
                        _ExportPreviewTab(
                          content: srtText,
                          emptyMessage: 'No stamped lines yet for SRT export.',
                          onCopy: () {
                            Clipboard.setData(ClipboardData(text: srtText));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Copied SRT to clipboard.')),
                            );
                          },
                        ),
                        _ExportPreviewTab(
                          content: lrcText,
                          emptyMessage: 'No stamped lines yet for LRC export.',
                          onCopy: () {
                            Clipboard.setData(ClipboardData(text: lrcText));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Copied LRC to clipboard.')),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Close'),
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeIdx = _activeSyncedLineIndex(_currentTimeMs);
    final hasValidSelection =
        _lines.isNotEmpty && _selectedIndex >= 0 && _selectedIndex < _lines.length;
    final selectedLine = hasValidSelection ? _lines[_selectedIndex] : null;
    final displayOverlayText = (activeIdx != null && activeIdx < _lines.length)
        ? _lines[activeIdx].text
        : 'Press Start to preview synced lyrics overlay';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Lyrics Sync Editor'),
        actions: [
          IconButton(
            icon: const Icon(Icons.video_library_outlined),
            tooltip: 'Attach Lip-Synced Video',
            onPressed: _openVideoPathDialog,
          ),
          IconButton(
            icon: const Icon(Icons.playlist_add),
            tooltip: 'Paste Full Lyrics',
            onPressed: _openBulkPasteDialog,
          ),
          IconButton(
            icon: const Icon(Icons.delete_sweep_outlined),
            tooltip: 'Clear All Lines',
            onPressed: _lines.isEmpty ? null : _clearAllLines,
          ),
          IconButton(
            icon: const Icon(Icons.download_outlined),
            tooltip: 'Export SRT / LRC',
            onPressed: _openExportDialog,
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.videocam_outlined, size: 18),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _videoDisplayName ?? 'No video attached',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontWeight: FontWeight.w600),
                            ),
                          ),
                          TextButton(
                            onPressed: _openVideoPathDialog,
                            child: const Text('Change'),
                          ),
                        ],
                      ),
                      if (_videoError != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          _videoError!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                            fontSize: 12,
                          ),
                        ),
                      ],
                      const SizedBox(height: 6),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final ratio in _aspectPresets)
                            ChoiceChip(
                              label: Text(ratio, style: const TextStyle(fontSize: 12)),
                              selected: _selectedAspectPreset == ratio,
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) {
                                setState(() => _selectedAspectPreset = ratio);
                              },
                            ),
                          FilterChip(
                            label: const Text('Safe Zone', style: TextStyle(fontSize: 12)),
                            selected: _showSafeZone,
                            visualDensity: VisualDensity.compact,
                            onSelected: (val) {
                              setState(() => _showSafeZone = val);
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          ChoiceChip(
                            avatar: const Icon(Icons.headphones, size: 16),
                            label: const Text('Audio Sync', style: TextStyle(fontSize: 12)),
                            selected: _audioSyncMode,
                            visualDensity: VisualDensity.compact,
                            onSelected: (selected) {
                              setState(() => _audioSyncMode = selected);
                            },
                          ),
                          ChoiceChip(
                            avatar: const Icon(Icons.ondemand_video, size: 16),
                            label: const Text('Video Preview', style: TextStyle(fontSize: 12)),
                            selected: !_audioSyncMode,
                            visualDensity: VisualDensity.compact,
                            onSelected: (selected) {
                              if (selected) setState(() => _audioSyncMode = false);
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      if (_audioSyncMode)
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Icon(Icons.graphic_eq, size: 18),
                                  const SizedBox(width: 6),
                                  const Expanded(
                                    child: Text(
                                      'Audio Sync Mode — sync lyrics to audio first, then switch to Video Preview.',
                                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                displayOverlayText,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13, fontStyle: FontStyle.italic),
                              ),
                            ],
                          ),
                        )
                      else
                        Container(
                        height: 210,
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: const Color(0xFF0B0D10),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: Colors.white12),
                        ),
                        alignment: Alignment.center,
                        child: AspectRatio(
                          aspectRatio: _resolvedCanvasAspectRatio(),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: Container(
                              color: Colors.black87,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  if (_hasActiveVideo)
                                    FittedBox(
                                      fit: BoxFit.cover,
                                      child: SizedBox(
                                        width: _videoController!.value.size.width > 0
                                            ? _videoController!.value.size.width
                                            : 1080,
                                        height: _videoController!.value.size.height > 0
                                            ? _videoController!.value.size.height
                                            : 1920,
                                        child: VideoPlayer(_videoController!),
                                      ),
                                    ),
                                  if (_showSafeZone)
                                    IgnorePointer(
                                      child: Container(
                                        margin: const EdgeInsets.fromLTRB(12, 12, 34, 34),
                                        decoration: BoxDecoration(
                                          border: Border.all(
                                            color: Colors.white24,
                                            width: 1,
                                          ),
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                      ),
                                    ),
                                  Align(
                                    alignment: const Alignment(0, 0.58),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 6),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: _pillColors[_pillColorIndex % _pillColors.length],
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                        child: Text(
                                          displayOverlayText,
                                          textAlign: TextAlign.center,
                                          maxLines: 3,
                                          overflow: TextOverflow.clip,
                                          style: _currentOverlayTextStyle(),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            ActionChip(
                              avatar: const Icon(Icons.font_download_outlined, size: 16),
                              label: Text(
                                _fontPresets[_fontPresetIndex % _fontPresets.length]['label'] as String,
                                style: const TextStyle(fontSize: 12),
                              ),
                              onPressed: () {
                                setState(() {
                                  _fontPresetIndex = (_fontPresetIndex + 1) % _fontPresets.length;
                                });
                              },
                            ),
                            const SizedBox(width: 6),
                            ActionChip(
                              avatar: Icon(
                                Icons.format_color_text,
                                size: 16,
                                color: _captionColors[_captionColorIndex % _captionColors.length],
                              ),
                              label: const Text('Text Color', style: TextStyle(fontSize: 12)),
                              onPressed: () {
                                setState(() {
                                  _captionColorIndex =
                                      (_captionColorIndex + 1) % _captionColors.length;
                                });
                              },
                            ),
                            const SizedBox(width: 6),
                            ActionChip(
                              avatar: const Icon(Icons.crop_16_9, size: 16),
                              label: const Text('Box Style', style: TextStyle(fontSize: 12)),
                              onPressed: () {
                                setState(() {
                                  _pillColorIndex = (_pillColorIndex + 1) % _pillColors.length;
                                });
                              },
                            ),
                            const SizedBox(width: 6),
                            GestureDetector(
                              onLongPress: () async {
                                double tempSize = _overlayFontSize;
                                await showModalBottomSheet<void>(
                                  context: context,
                                  builder: (sheetCtx) {
                                    return StatefulBuilder(
                                      builder: (ctx, setModalState) {
                                        return Padding(
                                          padding: const EdgeInsets.all(16),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                'Lyric Text Size: px',
                                                style: const TextStyle(fontWeight: FontWeight.bold),
                                              ),
                                              Slider(
                                                min: 14,
                                                max: 30,
                                                divisions: 16,
                                                value: tempSize,
                                                onChanged: (val) {
                                                  setModalState(() => tempSize = val);
                                                  setState(() => _overlayFontSize = val);
                                                },
                                              ),
                                            ],
                                          ),
                                        );
                                      },
                                    );
                                  },
                                );
                              },
                              child: ActionChip(
                                avatar: const Icon(Icons.format_size, size: 16),
                                label: Text(
                                  'Size ',
                                  style: const TextStyle(fontSize: 12),
                                ),
                                onPressed: () {
                                  setState(() {
                                    final nextIdx = (_overlayFontPresets.indexOf(_overlayFontSize) + 1) %
                                        _overlayFontPresets.length;
                                    _overlayFontSize = _overlayFontPresets[nextIdx];
                                  });
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      OutlinedButton.icon(
                        onPressed: _isSyncingLyrics ? null : _syncLyricsWithVideo,
                        icon: const Icon(Icons.auto_fix_high, size: 18),
                        label: Text(
                          _isSyncingLyrics ? 'Syncing...' : 'Sync Lyrics with Video',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _formatClock(_currentTimeMs),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
              if (_hasActiveVideo && _videoController!.value.duration.inMilliseconds > 0) ...[
                Slider(
                  min: 0,
                  max: _videoController!.value.duration.inMilliseconds.toDouble(),
                  value: _currentTimeMs
                      .clamp(0, _videoController!.value.duration.inMilliseconds)
                      .toDouble(),
                  onChanged: (val) => _seekToMs(val.round()),
                ),
              ],
              const SizedBox(height: 4),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 4,
                children: [
                  ElevatedButton(
                    onPressed: _toggleStopwatch,
                    child: Text(
                      (_hasActiveVideo
                              ? _videoController!.value.isPlaying
                              : _stopwatch.isRunning)
                          ? 'Pause'
                          : 'Start',
                    ),
                  ),
                  OutlinedButton(
                    onPressed: _resetStopwatch,
                    child: const Text('Reset'),
                  ),
                  TextButton(
                    onPressed: _openSetClockDialog,
                    child: const Text('Set Time'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 10,
                runSpacing: 4,
                children: [
                  OutlinedButton(
                    onPressed: _lines.isEmpty
                        ? null
                        : () => _nudgeSelectedTimestamp(-100),
                    child: const Text('-100ms'),
                  ),
                  OutlinedButton(
                    onPressed: _lines.isEmpty
                        ? null
                        : () => _nudgeSelectedTimestamp(100),
                    child: const Text('+100ms'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              OutlinedButton.icon(
                onPressed: _openLyricsSheet,
                icon: const Icon(Icons.lyrics_outlined),
                label: Text('Open Lyrics & Timestamps ()'),
              ),
              const SizedBox(height: 6),
              if (selectedLine != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest
                        .withAlpha(120),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Selected []: ',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton.icon(
                        onPressed: _editSelectedLineText,
                        icon: const Icon(Icons.edit, size: 16),
                        label: const Text('Edit'),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _lines.isEmpty ? null : _stampCurrentTime,
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text('Stamp Timestamp on Selected Line'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ExportPreviewTab extends StatelessWidget {
  final String content;
  final String emptyMessage;
  final VoidCallback onCopy;

  const _ExportPreviewTab({
    required this.content,
    required this.emptyMessage,
    required this.onCopy,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                border: Border.all(color: Colors.grey.shade400),
                borderRadius: BorderRadius.circular(6),
              ),
              child: SingleChildScrollView(
                child: Text(
                  content.isEmpty ? emptyMessage : content,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          ElevatedButton.icon(
            onPressed: content.isEmpty ? null : onCopy,
            icon: const Icon(Icons.copy),
            label: const Text('Copy to Clipboard'),
          ),
        ],
      ),
    );
  }
}

