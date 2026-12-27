import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../device_transport.dart';
import 'download_stream.dart';

class DeviceDownloadProgress {
  const DeviceDownloadProgress(this.received, this.total);

  final int received;
  final int total;
}

class DeviceDownloadedFile {
  const DeviceDownloadedFile({
    required this.file,
    required this.name,
    required this.mime,
  });

  final File file;
  final String name;
  final String mime;
}

class DeviceDownloadCancellation {
  HttpClient? _client;
  bool _cancelled = false;

  bool get cancelled => _cancelled;

  void attach(HttpClient client) {
    _client = client;
    if (_cancelled) client.close(force: true);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _client?.close(force: true);
  }
}

typedef DeviceDownloader = Future<DeviceDownloadedFile?> Function(
  Uri uri,
  ValueChanged<DeviceDownloadProgress> onProgress,
  DeviceDownloadCancellation cancellation,
);

typedef DeviceFileAction = Future<bool> Function(DeviceDownloadedFile file);

enum DeviceLinkAction { cancel, open, save }

enum DeviceDownloadStatus { downloading, complete, failed, cancelled }

class _DownloadState {
  const _DownloadState(
    this.status,
    this.name, {
    this.progress = const DeviceDownloadProgress(0, -1),
    this.message = '',
  });

  final DeviceDownloadStatus status;
  final String name;
  final DeviceDownloadProgress progress;
  final String message;
}

const _deviceFileChannel = MethodChannel('cn.wenxiang.wenxiang/save_file');
const _downloadFolder = 'device-downloads';

/// Downloads a companion file through the pinned transport into app cache.
Future<DeviceDownloadedFile?> downloadDeviceFile(
  Uri uri,
  ValueChanged<DeviceDownloadProgress> onProgress,
  DeviceDownloadCancellation cancellation, {
  Directory? cacheDirectory,
}) async {
  final client = HttpClient();
  cancellation.attach(client);
  Directory? directory;
  var completed = false;
  try {
    final cache = cacheDirectory ?? await getTemporaryDirectory();
    await _removeOldDownloads(cache);
    final root = Directory('${cache.path}/$_downloadFolder');
    await root.create(recursive: true);
    directory = await root.createTemp('download-');
    final name =
        uri.pathSegments.last.replaceAll(RegExp(r'[/\\\x00-\x1f]'), '_');
    // Android FileProvider infers MIME from the actual file extension.
    final suffix =
        RegExp(r'\.[a-zA-Z0-9]{1,16}$').firstMatch(name)?.group(0) ?? '';
    final file = File('${directory.path}/data${suffix.toLowerCase()}');
    final mime = await writeDownload(
        client,
        uri,
        file,
        () => cancellation.cancelled,
        (received, total) =>
            onProgress(DeviceDownloadProgress(received, total)));
    if (cancellation.cancelled) return null;
    completed = true;
    return DeviceDownloadedFile(
      file: file,
      name: name,
      mime: mime,
    );
  } catch (_) {
    if (cancellation.cancelled) return null;
    rethrow;
  } finally {
    client.close(force: true);
    if (!completed && directory != null) {
      await _deleteDirectory(directory);
    }
  }
}

Future<void> _removeOldDownloads(Directory cache) async {
  final root = Directory('${cache.path}/$_downloadFolder');
  if (!await root.exists()) return;
  final cutoff = DateTime.now().subtract(const Duration(days: 1));
  await for (final entity in root.list()) {
    if (entity is! Directory) continue;
    final modified = await entity.stat().then((stat) => stat.modified);
    if (modified.isBefore(cutoff)) {
      await _deleteDirectory(entity);
    }
  }
}

Future<bool> saveDeviceFile(DeviceDownloadedFile downloaded) async {
  return await _deviceFileChannel.invokeMethod<bool>('save', {
        'name': downloaded.name,
        'mime': downloaded.mime,
        'file': downloaded.file.path,
      }) ??
      false;
}

Future<bool> openDeviceFile(DeviceDownloadedFile downloaded) async {
  return await _deviceFileChannel.invokeMethod<bool>('open', {
        'name': downloaded.name,
        'mime': downloaded.mime,
        'file': downloaded.file.path,
      }) ??
      false;
}

Future<void> _deleteDirectory(Directory directory) async {
  try {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  } catch (_) {}
}

/// Shows download progress, then lets the user open or save the file.
Future<bool> showDeviceFileDownload(
  BuildContext context,
  Uri uri, {
  DeviceDownloader downloader = downloadDeviceFile,
  DeviceFileAction openFile = openDeviceFile,
  DeviceFileAction saveFile = saveDeviceFile,
}) async {
  final fileName = uri.pathSegments.last;
  final state =
      ValueNotifier(_DownloadState(DeviceDownloadStatus.downloading, fileName));
  final cancellation = DeviceDownloadCancellation();

  final choice = showDialog<DeviceLinkAction>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => PopScope(
      canPop: false,
      child: ValueListenableBuilder<_DownloadState>(
        valueListenable: state,
        builder: (context, value, _) => _DeviceDownloadDialog(
          state: value,
          onAction: (action) {
            if (action == DeviceLinkAction.cancel) cancellation.cancel();
            Navigator.of(dialogContext).pop(action);
          },
        ),
      ),
    ),
  );

  final download = () async {
    try {
      final file = await downloader(
        uri,
        (progress) => state.value = _DownloadState(
            DeviceDownloadStatus.downloading, fileName,
            progress: progress),
        cancellation,
      );
      state.value = file == null
          ? _DownloadState(DeviceDownloadStatus.cancelled, fileName)
          : _DownloadState(DeviceDownloadStatus.complete, file.name);
      return file;
    } catch (error) {
      state.value = _DownloadState(DeviceDownloadStatus.failed, fileName,
          message: error is HttpException && error.message.startsWith('服务器返回')
              ? error.message
              : error is FileSystemException
                  ? '写入文件失败，请检查手机剩余空间。'
                  : '下载未完成，请检查网络后重试。');
      return null;
    }
  }();

  final action = await choice;
  final downloaded = await download;
  state.dispose();
  if (downloaded == null) return false;
  var keepForViewer = false;
  try {
    if (action == DeviceLinkAction.open) {
      keepForViewer = await openFile(downloaded);
      if (!keepForViewer && context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('无法打开文件，请检查是否已安装支持此格式的应用。')),
        );
      }
      return keepForViewer;
    }
    if (action == DeviceLinkAction.save) {
      final saved = await saveFile(downloaded);
      if (!saved && context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('无法保存文件')),
        );
      }
      return saved;
    }
    return false;
  } finally {
    if (!keepForViewer) await _deleteDirectory(downloaded.file.parent);
  }
}

/// Browsers cannot use the pinned transport. Protected companion files are
/// downloaded inside the app; other links still open in the system browser.
Future<bool> openDeviceLink(Uri uri, {required BuildContext context}) async {
  if (!DeviceTransport.protects(uri) ||
      !(uri.path.startsWith('/files/') ||
          uri.path.startsWith('/temporary-files/'))) {
    return launchUrl(uri, mode: LaunchMode.externalApplication);
  }
  if (!Platform.isAndroid) return false;
  await showDeviceFileDownload(context, uri);
  // The dialog handles cancellation and reports errors itself.
  return true;
}

class _DeviceDownloadDialog extends StatelessWidget {
  const _DeviceDownloadDialog({required this.state, required this.onAction});

  final _DownloadState state;
  final ValueChanged<DeviceLinkAction> onAction;

  @override
  Widget build(BuildContext context) {
    final downloading = state.status == DeviceDownloadStatus.downloading;
    final complete = state.status == DeviceDownloadStatus.complete;
    final failed = state.status == DeviceDownloadStatus.failed;
    final title = downloading
        ? '正在下载'
        : complete
            ? '下载完成'
            : failed
                ? '下载失败'
                : '已取消';
    return AlertDialog(
      key: const Key('device-download-dialog'),
      title: Text(title),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              state.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 16),
            if (downloading) ...[
              LinearProgressIndicator(
                key: const Key('device-download-progress'),
                value: state.progress.total > 0
                    ? (state.progress.received / state.progress.total)
                        .clamp(0, 1)
                    : null,
              ),
              const SizedBox(height: 10),
              Text(_progressText(state.progress)),
            ],
            if (complete) const Text('文件已下载，可以打开或另存到手机。'),
            if (failed) Text(state.message),
            if (state.status == DeviceDownloadStatus.cancelled)
              const Text('下载已取消。'),
          ],
        ),
      ),
      actions: [
        if (downloading)
          TextButton(
            key: const Key('device-download-cancel'),
            onPressed: () => onAction(DeviceLinkAction.cancel),
            child: const Text('取消'),
          ),
        if (complete) ...[
          TextButton(
            key: const Key('device-download-close'),
            onPressed: () => onAction(DeviceLinkAction.cancel),
            child: const Text('取消'),
          ),
          TextButton(
            key: const Key('device-download-save'),
            onPressed: () => onAction(DeviceLinkAction.save),
            child: const Text('另存'),
          ),
          FilledButton(
            key: const Key('device-download-open'),
            onPressed: () => onAction(DeviceLinkAction.open),
            child: const Text('打开'),
          ),
        ],
        if (failed || state.status == DeviceDownloadStatus.cancelled)
          TextButton(
            key: const Key('device-download-close'),
            onPressed: () => onAction(DeviceLinkAction.cancel),
            child: const Text('关闭'),
          ),
      ],
    );
  }

  String _progressText(DeviceDownloadProgress value) {
    final received = _formatBytes(value.received);
    if (value.total <= 0) return '已下载 $received';
    if (value.received == value.total) return '正在检查文件大小…';
    final percent = value.received * 100 ~/ value.total;
    return '已下载 $received / ${_formatBytes(value.total)}（$percent%）';
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
  }
}
