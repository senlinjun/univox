import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../services/foreground_service.dart';
import '../services/ft_service.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';
import '../widgets/transfer_bar.dart';

/// Browse / upload / download a channel's TeamSpeak file storage.
class FileManagerScreen extends StatefulWidget {
  final int channelId;
  final String channelName;
  final String channelPassword;

  /// Whether the connection is alive right now (refreshes are no-ops when
  /// disconnected and a hint is shown instead of the list).
  final bool connected;

  const FileManagerScreen({
    super.key,
    required this.channelId,
    required this.channelName,
    this.channelPassword = '',
    required this.connected,
  });

  @override
  State<FileManagerScreen> createState() => _FileManagerScreenState();
}

class _FileManagerScreenState extends State<FileManagerScreen> {
  String _currentPath = '/';
  List<FtEntry> _entries = [];
  bool _loading = true;

  // Search mode state.
  bool _searchMode = false;
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;
  List<_SearchHit> _searchHits = [];
  bool _searching = false;

  /// Set while any one-shot operation (delete/mkdir/single transfers) is
  /// running so toolbar buttons cannot be double-triggered.
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  // ─── Path helpers ─────────────────────────────────────────────────

  List<String> get _pathSegments =>
      _currentPath.split('/').where((s) => s.isNotEmpty).toList();

  String _join(String base, String name) {
    // A bare root joins without doubling the slash ("//name" never reaches
    // the server — some file-area commands reject it as an unknown path).
    return base == '/' || base.isEmpty ? '/$name' : '$base/$name';
  }

  String _parentOf(String p) {
    final segs = p.split('/').where((s) => s.isNotEmpty).toList()..removeLast();
    return segs.isEmpty ? '/' : '/${segs.join('/')}';
  }

  // ─── Data loading ─────────────────────────────────────────────────

  Future<void> _refresh() async {
    if (!widget.connected) return;
    setState(() {
      _loading = true;
    });
    try {
      final entries = await FtTransferService.instance
          .listDirectory(
            widget.channelId,
            _currentPath,
            password: widget.channelPassword,
          )
          .timeout(const Duration(seconds: 15));
      if (!mounted) return;
      setState(() {
        _entries = entries.where((e) => !e.isParent && e.name != '.').toList()
          ..sort(_entryCompare);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _fail(e);
    }
  }

  static int _entryCompare(FtEntry a, FtEntry b) {
    // Directories first, then case-insensitive by name.
    if (a.isFile != b.isFile) return a.isFile ? 1 : -1;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  void _navigate(String path) {
    setState(() {
      _currentPath = path;
      if (_searchMode) _exitSearch();
    });
    _refresh();
  }

  // ─── Toolbar actions ──────────────────────────────────────────────

  Future<void> _uploadOneFile() async {
    if (_busy) return;
    final al = AppLocalizations.of(context);
    try {
      final picked = await FilePicker.pickFile();
      if (!mounted || picked == null) return;
      final srcPath = picked.path;
      if (srcPath == null || !File(srcPath).existsSync()) return;
      setState(() => _busy = true);
      await FtTransferService.instance.uploadFile(
        widget.channelId,
        _join(_currentPath, picked.name),
        srcPath,
        password: widget.channelPassword,
      );
      if (!mounted) return;
      _toast(al.fmUploadDone);
    } catch (e) {
      if (!mounted) return;
      _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  Future<void> _uploadFolderRecursive() async {
    if (_busy) return;
    final al = AppLocalizations.of(context);
    try {
      final dirPath = await FilePicker.getDirectoryPath();
      if (!mounted || dirPath == null || dirPath.isEmpty) return;
      final dirName = dirPath.split('/').where((s) => s.isNotEmpty).lastOrNull;
      if (dirName == null || dirName.isEmpty) return;
      setState(() => _busy = true);
      await FtTransferService.instance.uploadFolder(
        widget.channelId,
        dirPath,
        _join(_currentPath, dirName),
        password: widget.channelPassword,
      );
      if (!mounted) return;
      _toast(al.fmUploadDone);
    } catch (e) {
      // Surface the server's real reason (permissions, invalid path, …).
      if (mounted) _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  Future<void> _createFolder() async {
    final al = AppLocalizations.of(context);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => const _NewFolderDialog(),
    );
    if (!mounted || name == null || name.isEmpty) return;
    if (name.contains('/') ||
        name.contains('\\') ||
        name == '.' ||
        name == '..') {
      _toast(al.fmInvalidName);
      return;
    }
    setState(() => _busy = true);
    try {
      await FtTransferService.instance.mkDir(
        widget.channelId,
        _join(_currentPath, name),
        password: widget.channelPassword,
      );
      if (!mounted) return;
      _toast(al.fmFolderCreated);
    } catch (e) {
      if (!mounted) return;
      _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  // ─── Transfers & deletion ─────────────────────────────────────────

  Future<void> _downloadEntry(FtEntry entry) async {
    if (_busy) return;
    final al = AppLocalizations.of(context);
    setState(() => _busy = true);
    var ok = false;
    var message = '';
    try {
      final tmpDir = (await getTemporaryDirectory()).path;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      if (entry.isFile) {
        final remote = _join(_currentPath, entry.name);
        final target = '$tmpDir/univox_$stamp/${entry.name}';
        await FtTransferService.instance.downloadFile(
          widget.channelId,
          remote,
          target,
          password: widget.channelPassword,
        );
        final dest = await ForegroundService.saveToDownloads(
          srcPath: target,
          displayName: entry.name,
          relativeDir: 'Univox',
        );
        ok = dest != null && dest.isNotEmpty;
        message = ok ? dest : '';
      } else {
        final stageDir = '$tmpDir/univox_$stamp';
        final count = await FtTransferService.instance.downloadFolder(
          widget.channelId,
          _join(_currentPath, entry.name),
          stageDir,
          password: widget.channelPassword,
        );
        // Hand each downloaded file to the shared Downloads collection;
        // only a successful export counts as overall success.
        var exported = 0;
        if (count > 0) {
          exported = await _exportStageToDownloads(stageDir, entry.name);
        }
        ok = exported > 0;
        message = ok ? '$exported' : '';
      }
      if (!mounted) return;
      if (ok) {
        _toast(
          message.isEmpty
              ? al.fmSavedToDownloads
              : '${al.fmSavedToDownloads}: $message',
        );
      } else {
        _toast(al.fmOperationFailed);
      }
    } catch (e) {
      // Surface the server's real reason instead of a generic failure.
      if (mounted) _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Copies everything staged under [stageDir] into the system Downloads
  /// collection under "Download/Univox/<folder>/...". Returns the number of
  /// successfully exported files.
  Future<int> _exportStageToDownloads(
    String stageDir,
    String folderName,
  ) async {
    var count = 0;
    final root = Directory(stageDir);
    if (!await root.exists()) return 0;
    final files = <File>[];
    final dirs = <Directory>[root];
    while (dirs.isNotEmpty) {
      final d = dirs.removeAt(0);
      await for (final entity in d.list(followLinks: false)) {
        if (entity is File) {
          files.add(entity);
        } else if (entity is Directory) {
          dirs.add(entity);
        }
      }
    }
    for (final f in files) {
      final rel = f.path.startsWith('$stageDir/')
          ? f.path.substring(stageDir.length + 1)
          : f.uri.pathSegments.last;
      final segments = rel.split('/');
      segments.removeLast();
      final relDir = segments.isEmpty
          ? 'Univox/$folderName'
          : 'Univox/$folderName/${segments.join('/')}';
      final dest = await ForegroundService.saveToDownloads(
        srcPath: f.path,
        displayName: f.uri.pathSegments.last,
        relativeDir: relDir,
      );
      if (dest != null && dest.isNotEmpty) count += 1;
    }
    return count;
  }

  Future<void> _deleteEntry(FtEntry entry) async {
    final al = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(al.fmDelete),
        buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
        actionsOverflowButtonSpacing: 10,
        content: Text(
          entry.isFile
              ? al.fmConfirmDeleteFile(entry.name)
              : al.fmConfirmDeleteFolder(entry.name),
          style: GraphiteType.body(color: GraphiteColors.secondary),
        ),
        actions: [
          GraphitePillButton.compact(
            label: al.cancel,
            variant: GraphitePillVariant.ghost,
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          GraphitePillButton.compact(
            label: al.delete,
            variant: GraphitePillVariant.primary,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _busy = true);
    try {
      final path = _join(_currentPath, entry.name);
      if (entry.isFile) {
        await FtTransferService.instance.deletePaths(widget.channelId, [
          path,
        ], password: widget.channelPassword);
      } else {
        // The confirm dialog promises the whole folder goes away; remove
        // the tree client-side so the outcome never depends on whether the
        // server deletes non-empty directories.
        await FtTransferService.instance.deleteTree(
          widget.channelId,
          path,
          password: widget.channelPassword,
        );
      }
      if (!mounted) return;
      _toast(al.fmDeleted);
    } catch (e) {
      // Surface the server's real reason (permissions, unknown path, …)
      // instead of swallowing it behind a generic failure message.
      if (!mounted) return;
      _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
      _refresh();
    }
  }

  void _showEntryActions(FtEntry entry) {
    final al = AppLocalizations.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GraphiteSheetHandle(),
            if (entry.isFile)
              ListTile(
                leading: const Icon(
                  Icons.download_rounded,
                  size: 20,
                  color: GraphiteColors.ink,
                ),
                title: Text(
                  al.fmDownload,
                  style: GraphiteType.rowLabel(color: GraphiteColors.ink),
                ),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _downloadEntry(entry);
                },
              ),
            ListTile(
              leading: const Icon(
                Icons.delete_forever_outlined,
                size: 20,
                color: GraphiteColors.secondary,
              ),
              title: Text(
                al.fmDelete,
                style: GraphiteType.rowLabel(color: GraphiteColors.ink),
              ),
              onTap: () {
                Navigator.of(ctx).pop();
                _deleteEntry(entry);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  // ─── Search ───────────────────────────────────────────────────────

  void _enterSearch() {
    setState(() {
      _searchMode = true;
      _searchHits = [];
    });
  }

  void _exitSearch() {
    _searchDebounce?.cancel();
    _searchController.clear();
    setState(() {
      _searchMode = false;
      _searchHits = [];
      _searching = false;
    });
  }

  void _onSearchChanged(String query) {
    _searchDebounce?.cancel();
    if (query.trim().isEmpty) {
      setState(() {
        _searchHits = [];
        _searching = false;
      });
      return;
    }
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      _runSearch(query.trim().toLowerCase());
    });
  }

  Future<void> _runSearch(String needle) async {
    setState(() => _searching = true);
    // Search the subtree below the CURRENT directory; relativePath values
    // are relative to it.
    final hits = <_SearchHit>[];
    final dirsToScan = <String>[''];
    var scanned = 0;
    try {
      while (dirsToScan.isNotEmpty &&
          scanned < 64 &&
          hits.length < 100 &&
          _searchMode) {
        final rel = dirsToScan.removeAt(0);
        scanned += 1;
        List<FtEntry> entries;
        try {
          entries = await FtTransferService.instance.listDirectory(
            widget.channelId,
            rel.isEmpty ? _currentPath : _join(_currentPath, rel),
            password: widget.channelPassword,
          );
        } catch (_) {
          continue;
        }
        for (final e in entries) {
          if (!_searchMode) break;
          if (e.isParent || e.name == '.') continue;
          final childRel = rel.isEmpty ? e.name : '$rel/${e.name}';
          if (e.name.toLowerCase().contains(needle)) {
            hits.add(_SearchHit(entry: e, relativePath: childRel));
          }
          if (!e.isFile) dirsToScan.add(childRel);
        }
      }
    } finally {}
    if (!mounted) return;
    setState(() {
      _searchHits = hits;
      _searching = false;
    });
  }

  // ─── Small UI pieces ──────────────────────────────────────────────

  void _toast(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  /// Single funnel for every operation failure so the server's raw reason
  /// reaches the user ("operation failed: <reason>"); known permission
  /// rejections get a friendly localized phrase, cancellations their own.
  void _fail(Object? error) {
    final al = AppLocalizations.of(context);
    if (error is TransferException && error.canceled) {
      _toast(al.fmCanceled);
      return;
    }
    final reason = error?.toString() ?? '';
    if (_permissionReasons.any(
      (needle) => reason.toLowerCase().contains(needle),
    )) {
      _toast(al.fmPermDenied);
      return;
    }
    _toast(al.fmReasonPrefix(reason.isEmpty ? '' : reason));
  }

  /// Fragments of TS3 permission-error identifiers (the Rust side formats
  /// them via the enum's Debug name plus a hex code).
  static const _permissionReasons = [
    'insufficientpermission',
    'permissioninvalid',
    'not enough permission',
    '0x0908',
  ];

  String _formatSize(int bytes) {
    if (bytes <= 0) return '—';
    const units = ['B', 'KB', 'MB', 'GB'];
    double v = bytes.toDouble();
    var u = 0;
    while (v >= 1024 && u < units.length - 1) {
      v /= 1024;
      u += 1;
    }
    return '${v.toStringAsFixed(v >= 10 || u == 0 ? 0 : 1)} ${units[u]}';
  }

  IconData _iconFor(FtEntry e) {
    if (!e.isFile) return Icons.folder_rounded;
    final n = e.name.toLowerCase();
    if (n.endsWith('.png') ||
        n.endsWith('.jpg') ||
        n.endsWith('.jpeg') ||
        n.endsWith('.gif') ||
        n.endsWith('.webp')) {
      return Icons.image_outlined;
    }
    if (n.endsWith('.mp3') ||
        n.endsWith('.wav') ||
        n.endsWith('.flac') ||
        n.endsWith('.ogg')) {
      return Icons.music_note_outlined;
    }
    if (n.endsWith('.mp4') || n.endsWith('.mkv') || n.endsWith('.avi')) {
      return Icons.movie_outlined;
    }
    if (n.endsWith('.zip') ||
        n.endsWith('.rar') ||
        n.endsWith('.7z') ||
        n.endsWith('.tar.gz')) {
      return Icons.folder_zip_outlined;
    }
    if (n.endsWith('.pdf')) return Icons.picture_as_pdf_outlined;
    if (n.endsWith('.txt') || n.endsWith('.md') || n.endsWith('.log')) {
      return Icons.description_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    final connected = widget.connected;

    return Scaffold(
      // bottom: false — TransferBar extends into the gesture-nav inset
      // itself and keeps the inset reserved even when hidden.
      body: Column(
        children: [
          GraphiteNavBar(title: widget.channelName),
          Expanded(
            child: SafeArea(
              top: false,
              bottom: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      GraphiteSpacing.margin,
                      14,
                      GraphiteSpacing.margin,
                      10,
                    ),
                    child: GraphiteAccentHeading(
                      leadingText: '${al.menuFileManager} ',
                      accentText: _searchMode
                          ? al.fmSearch
                          : '/${_pathSegments.join('/')}',
                      fontSize: 26,
                      accentSize: 28,
                    ),
                  ),
                  _buildToolbar(connected),
                  if (_searchMode) _buildSearchField(),
                  Expanded(child: _buildBody(al, connected)),
                  TransferBar(onClearFinished: () {}),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildToolbar(bool connected) {
    final al = AppLocalizations.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      decoration: const BoxDecoration(
        border: Border(
          top: BorderSide(color: GraphiteColors.hairline, width: 1),
          bottom: BorderSide(color: GraphiteColors.hairline, width: 1),
        ),
      ),
      height: 52,
      child: Row(
        children: [
          _ToolbarIconButton(
            icon: Icons.arrow_upward_rounded,
            tooltip: al.fmUp,
            onPressed: (_currentPath == '/' || _busy)
                ? null
                : () => _navigate(_parentOf(_currentPath)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                _crumb('/', al.fmRootShort),
                for (var i = 0; i < _pathSegments.length; i++) ...[
                  const SizedBox(width: 6),
                  _crumb(
                    '/${_pathSegments.take(i + 1).join('/')}',
                    _pathSegments[i],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          _ToolbarIconButton(
            icon: Icons.search_rounded,
            active: _searchMode,
            tooltip: al.fmSearch,
            onPressed: connected && !_busy
                ? (_searchMode ? _exitSearch : _enterSearch)
                : null,
          ),
          _ToolbarIconButton(
            icon: Icons.file_upload_outlined,
            tooltip: al.fmUploadFile,
            onPressed: connected && !_busy ? _uploadOneFile : null,
          ),
          _ToolbarIconButton(
            icon: Icons.drive_folder_upload_outlined,
            tooltip: al.fmUploadFolder,
            onPressed: connected && !_busy ? _uploadFolderRecursive : null,
          ),
          _ToolbarIconButton(
            icon: Icons.create_new_folder_outlined,
            tooltip: al.fmNewFolder,
            onPressed: connected && !_busy ? _createFolder : null,
          ),
          _loading
              ? const SizedBox(
                  width: 32,
                  height: 32,
                  child: Padding(
                    padding: EdgeInsets.all(8),
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: GraphiteColors.ink,
                    ),
                  ),
                )
              : _ToolbarIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: al.fmRefresh,
                  onPressed: connected && !_busy && !_loading ? _refresh : null,
                ),
        ],
      ),
    );
  }

  Widget _crumb(String path, String label) {
    final active = path == _currentPath;
    return Center(
      child: GraphiteChip(
        label: label,
        icon: label == '/' ? Icons.home_outlined : null,
        style: active ? GraphiteChipStyle.selected : GraphiteChipStyle.filled,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        onTap: active ? null : () => _navigate(path),
      ),
    );
  }

  Widget _buildBody(AppLocalizations al, bool connected) {
    if (!connected) {
      return GraphiteEmptyState(title: al.fmNotConnected);
    }
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: GraphiteColors.ink,
        ),
      );
    }
    if (_searchMode) {
      return _buildSearchResults(al);
    }
    if (_entries.isEmpty) {
      return RefreshIndicator(
        color: GraphiteColors.ink,
        backgroundColor: GraphiteColors.module,
        onRefresh: _refresh,
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: SizedBox(
              height: constraints.maxHeight,
              child: GraphiteEmptyState(title: al.fmEmpty),
            ),
          ),
        ),
      );
    }
    return RefreshIndicator(
      color: GraphiteColors.ink,
      backgroundColor: GraphiteColors.module,
      onRefresh: _refresh,
      child: ListView(
        padding: const EdgeInsets.symmetric(
          horizontal: GraphiteSpacing.margin,
          vertical: 14,
        ),
        children: [
          GraphiteModule(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (final (index, entry) in _entries.indexed) ...[
                  if (index > 0)
                    const GraphiteHairline(
                      margin: EdgeInsets.symmetric(horizontal: 16),
                    ),
                  GestureDetector(
                    onSecondaryTapUp: (_) => _showEntryActions(entry),
                    child: InkWell(
                      onTap: () {
                        if (entry.isFile) {
                          _showEntryActions(entry);
                        } else {
                          _navigate(_join(_currentPath, entry.name));
                        }
                      },
                      onLongPress: () => _showEntryActions(entry),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 24,
                              child: Text(
                                (index + 1).toString().padLeft(2, '0'),
                                style: GraphiteType.monoIndex(),
                              ),
                            ),
                            Icon(
                              _iconFor(entry),
                              size: 18,
                              color: GraphiteColors.secondary,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                entry.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GraphiteType.rowLabel(
                                  color: GraphiteColors.ink,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            if (entry.isFile)
                              Text(
                                _formatSize(entry.size),
                                style: GraphiteType.monoIndex(),
                              )
                            else
                              const Icon(
                                Icons.chevron_right_rounded,
                                color: GraphiteColors.tertiary,
                                size: 18,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchField() {
    final al = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        GraphiteSpacing.margin,
        12,
        GraphiteSpacing.margin,
        0,
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _searchController,
              autofocus: true,
              style: GraphiteType.body(color: GraphiteColors.ink),
              decoration: InputDecoration(
                hintText: al.fmSearchHint,
                prefixIcon: const Icon(
                  Icons.search_rounded,
                  color: GraphiteColors.secondary,
                  size: 18,
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 11,
                ),
              ),
              onChanged: _onSearchChanged,
            ),
          ),
          const SizedBox(width: 8),
          _ToolbarIconButton(
            icon: Icons.close_rounded,
            tooltip: al.cancel,
            onPressed: _exitSearch,
          ),
        ],
      ),
    );
  }

  Widget _buildSearchResults(AppLocalizations al) {
    if (_searching) {
      return const Center(
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: GraphiteColors.ink,
        ),
      );
    }
    if (_searchHits.isEmpty) {
      return GraphiteEmptyState(title: al.fmNoResults);
    }
    return ListView(
      padding: const EdgeInsets.symmetric(
        horizontal: GraphiteSpacing.margin,
        vertical: 14,
      ),
      children: [
        GraphiteModule(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              for (final (index, hit) in _searchHits.indexed) ...[
                if (index > 0)
                  const GraphiteHairline(
                    margin: EdgeInsets.symmetric(horizontal: 16),
                  ),
                InkWell(
                  onTap: () {
                    if (hit.entry.isFile) {
                      _downloadHit(hit);
                    } else {
                      _navigate(_join(_currentPath, hit.relativePath));
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 24,
                          child: Text(
                            (index + 1).toString().padLeft(2, '0'),
                            style: GraphiteType.monoIndex(),
                          ),
                        ),
                        Icon(
                          _iconFor(hit.entry),
                          size: 18,
                          color: GraphiteColors.secondary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                hit.entry.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GraphiteType.rowLabel(
                                  color: GraphiteColors.ink,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                hit.relativePath,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: GraphiteType.meta(fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _downloadHit(_SearchHit hit) async {
    if (_busy) return;
    final al = AppLocalizations.of(context);
    setState(() => _busy = true);
    try {
      final tmpDir = (await getTemporaryDirectory()).path;
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final target = '$tmpDir/univox_s$stamp/${hit.entry.name}';
      await FtTransferService.instance.downloadFile(
        widget.channelId,
        '/${hit.relativePath}',
        target,
        password: widget.channelPassword,
      );
      final dest = await ForegroundService.saveToDownloads(
        srcPath: target,
        displayName: hit.entry.name,
        relativeDir: 'Univox',
      );
      if (!mounted) return;
      _toast(
        dest != null && dest.isNotEmpty
            ? al.fmSavedToDownloads
            : al.fmOperationFailed,
      );
    } catch (e) {
      if (mounted) _fail(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}

class _SearchHit {
  final FtEntry entry;
  final String relativePath;
  const _SearchHit({required this.entry, required this.relativePath});
}

/// New-folder name prompt. Owns its [TextEditingController] so it outlives the
/// dialog's exit transition ([State.dispose] runs only after the route's widget
/// tree has stopped rebuilding), preventing "used after being disposed"
/// crashes during the animated close frames. Pops the trimmed folder name, or
/// null when dismissed.
class _NewFolderDialog extends StatefulWidget {
  const _NewFolderDialog();

  @override
  State<_NewFolderDialog> createState() => _NewFolderDialogState();
}

class _NewFolderDialogState extends State<_NewFolderDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final al = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(al.fmNewFolder),
      buttonPadding: const EdgeInsets.symmetric(horizontal: 12),
      actionsOverflowButtonSpacing: 10,
      content: TextField(
        controller: _controller,
        autofocus: true,
        style: GraphiteType.body(color: GraphiteColors.ink),
        decoration: InputDecoration(hintText: al.fmNewFolderName),
      ),
      actions: [
        GraphitePillButton.compact(
          label: al.cancel,
          variant: GraphitePillVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        GraphitePillButton.compact(
          label: al.send,
          variant: GraphitePillVariant.primary,
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
        ),
      ],
    );
  }
}

class _ToolbarIconButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool active;

  const _ToolbarIconButton({
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.active = false,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(GraphiteRadii.chip),
        child: Container(
          width: 32,
          height: 32,
          decoration: active
              ? BoxDecoration(
                  borderRadius: BorderRadius.circular(GraphiteRadii.chip),
                  border: Border.all(color: GraphiteColors.ink, width: 1),
                )
              : null,
          child: Icon(
            icon,
            size: 17,
            color: onPressed == null
                ? GraphiteColors.tertiary
                : GraphiteColors.ink,
          ),
        ),
      ),
    );
  }
}
