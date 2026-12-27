import 'dart:async';
import 'dart:io';

const _timeout = Duration(seconds: 45);

/// Resume interrupted responses only when the server confirms the exact
/// remaining byte range. Signed file URLs already bind the file revision.
Future<String> writeDownload(
  HttpClient client,
  Uri uri,
  File file,
  bool Function() cancelled,
  void Function(int received, int total) progress,
) async {
  final output = await file.open(mode: FileMode.write);
  var received = 0;
  var total = -1;
  var mime = 'application/octet-stream';
  try {
    for (var attempt = 0;; attempt++) {
      if (cancelled()) throw const HttpException('已取消');
      try {
        final request = await client.getUrl(uri).timeout(_timeout);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (received > 0) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$received-');
        }
        final response = await request.close().timeout(_timeout);
        if (response.statusCode == 200 && received == 0) {
          total = response.contentLength;
          mime = response.headers.contentType?.mimeType ?? mime;
          progress(0, total);
        } else if (response.statusCode == 206 && received > 0) {
          final range = response.headers.value(HttpHeaders.contentRangeHeader);
          if (range != 'bytes $received-${total - 1}/$total' ||
              (response.contentLength >= 0 &&
                  response.contentLength != total - received)) {
            throw const FormatException('续传范围不匹配');
          }
        } else {
          throw HttpException('服务器返回 ${response.statusCode}');
        }
        await for (final chunk in response.timeout(_timeout)) {
          if (cancelled()) throw const HttpException('已取消');
          if (total >= 0 && received + chunk.length > total) {
            throw const FormatException('下载大小异常');
          }
          await output.writeFrom(chunk);
          received += chunk.length;
          progress(received, total);
        }
        if (total >= 0 && received != total) {
          throw const HttpException('文件下载不完整');
        }
        await output.flush();
        if (await output.length() != received) {
          throw const FileSystemException('文件写入不完整');
        }
        return mime;
      } catch (error) {
        final interrupted = error is SocketException ||
            error is TimeoutException ||
            (error is HttpException && !error.message.startsWith('服务器返回'));
        if (!interrupted ||
            cancelled() ||
            attempt >= 3 ||
            received == 0 ||
            received >= total) {
          rethrow;
        }
      }
    }
  } finally {
    await output.close();
  }
}
