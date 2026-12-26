import 'dart:convert';
import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

/// The build's own update channel: GitHub Pages serves a small JSON
/// (`/update/latest.json`) naming the newest APK under `/apk/`; the app
/// fetches it, downloads the package over IPv6 and hands it to the
/// native installer (`langshenagent/update` channel).
class AppUpdate {
  const AppUpdate({
    required this.version,
    required this.build,
    required this.url,
    this.notes = '',
    this.size = 0,
  });

  factory AppUpdate.fromJson(Map<String, Object?> json) {
    final path = json['apk'] as String? ?? '';
    return AppUpdate(
      version: json['version'] as String? ?? '',
      build: (json['build'] as num?)?.toInt() ?? 0,
      url: path.startsWith('http') ? path : '${Updates.base}$path',
      notes: json['notes'] as String? ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
    );
  }

  /// Its name and versionCode, as `latest.json` writes them.
  final String version;
  final int build;

  /// The APK's address (absolute).
  final String url;

  /// What it brings, shown in the dialog.
  final String notes;

  /// The APK's byte size, as `latest.json` writes it: progress when the
  /// service doesn't report a length, and the download's completeness
  /// check (a whole file is re-used rather than fetched again).
  final int size;
}

abstract final class Updates {
  /// The release's assets, for a relative `apk` in the manifest
  /// (`mobile-v<x.y.z>/<file>`).
  static const base =
      'https://github.com/DuZunTianXia/langshenagent/releases/download';

  /// GitHub Releases API used to locate the newest `mobile-v*` release
  /// directly (without relying on GitHub Pages).
  static const releasesApi =
      'https://api.github.com/repos/DuZunTianXia/langshenagent/releases?per_page=20';

  /// Whether GitHub Releases has a `mobile-v*` build newer than this one;
  /// null when the service can't be asked (offline, rate-limited, down).
  static Future<AppUpdate?> check() async {
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client.getUrl(Uri.parse(releasesApi));
        req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
        req.headers.set(HttpHeaders.userAgentHeader, 'LangshenAgent-Mobile');
        final response = await req.close();
        if (response.statusCode != 200) return null;
        final decoded = jsonDecode(
          await response.transform(utf8.decoder).join(),
        );
        if (decoded is! List) return null;
        Map<String, Object?>? newest;
        for (final entry in decoded) {
          if (entry is! Map) continue;
          if (entry['draft'] == true) continue;
          final tag = entry['tag_name'] as String? ?? '';
          if (!tag.startsWith('mobile-v')) continue;
          newest = entry.cast<String, Object?>();
          break;
        }
        if (newest == null) return null;

        final assets = newest['assets'];
        String? manifestUrl;
        String? apkUrl;
        var apkSize = 0;
        if (assets is List) {
          for (final a in assets) {
            if (a is! Map) continue;
            final name = a['name'] as String? ?? '';
            final dl = a['browser_download_url'] as String? ?? '';
            if (name == 'latest.json' && dl.isNotEmpty) {
              manifestUrl = dl;
            } else if (name.endsWith('.apk') && dl.isNotEmpty) {
              apkUrl = dl;
              apkSize = (a['size'] as num?)?.toInt() ?? 0;
            }
          }
        }

        AppUpdate? update;
        if (manifestUrl != null) {
          final mReq = await client.getUrl(Uri.parse(manifestUrl));
          mReq.headers.set(HttpHeaders.userAgentHeader, 'LangshenAgent-Mobile');
          final mRes = await mReq.close();
          if (mRes.statusCode == 200) {
            final json = jsonDecode(await mRes.transform(utf8.decoder).join());
            if (json is Map) {
              update = AppUpdate.fromJson(json.cast<String, Object?>());
            }
          } else {
            await mRes.drain<void>();
          }
        }
        if (update == null && apkUrl != null) {
          final tag = newest['tag_name'] as String? ?? '';
          final ver = tag.replaceFirst(RegExp(r'^mobile-v'), '');
          update = AppUpdate(
            version: ver,
            build: 0,
            url: apkUrl,
            notes: newest['body'] as String? ?? '',
            size: apkSize,
          );
        }
        if (update == null || update.url.isEmpty) return null;
        final info = await PackageInfo.fromPlatform();
        if (update.build > 0) {
          final mine = int.tryParse(info.buildNumber) ?? 0;
          return update.build > mine ? update : null;
        }
        return update.version.isNotEmpty && update.version != info.version
            ? update
            : null;
      } finally {
        client.close();
      }
    } on Object {
      return null;
    }
  }

  /// [update]'s APK, downloaded to a cache file; [onProgress] gets
  /// `(received, total)` bytes as they come — `total` is the manifest's
  /// `size`, or the body's length when the manifest doesn't say. A file
  /// already there at the right size is used as is (checking for updates
  /// again doesn't download again); a short one is resumed where it
  /// stopped, so a dropped connection (a phone on a weak network) costs
  /// only a retry, not the whole download.
  static Future<File> download(
    AppUpdate update, {
    void Function(int received, int total)? onProgress,
  }) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/update/langshenagent-${update.version}.apk');
    await file.parent.create(recursive: true);
    final size = update.size;
    var have = await file.exists() ? await file.length() : 0;
    if (size > 0 && have == size) {
      onProgress?.call(size, size);
      return file;
    }
    if (size > 0 && have > size) {
      // Not this build's bytes (an interrupted earlier attempt, a stale
      // file): start over.
      await file.delete();
      have = 0;
    }
    onProgress?.call(have, size);
    const attempts = 5;
    Object failure = HttpException('下载失败', uri: Uri.parse(update.url));
    for (var attempt = 0; attempt < attempts; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
      try {
        have = await _fetch(update, file, have, onProgress);
        if (size <= 0 || have == size) return file;
        failure = HttpException(
          '下载不完整（$have / $size 字节）',
          uri: Uri.parse(update.url),
        );
      } on Object catch (error) {
        failure = error;
        // Keep whatever reached the disk; the next attempt appends to it.
        have = await file.exists() ? await file.length() : 0;
      }
    }
    throw failure;
  }

  /// One request for [update]'s APK, appended to [file] from [have]
  /// bytes in; returns how many bytes the file holds afterwards. A `Range`
  /// header asks the server for only the missing tail, and the bytes are
  /// taken as sent (`accept-encoding: identity`) so the count stays exact.
  static Future<int> _fetch(
    AppUpdate update,
    File file,
    int have,
    void Function(int received, int total)? onProgress,
  ) async {
    final uri = Uri.parse(update.url);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (have > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
      }
      final response = await request.close();
      final status = response.statusCode;
      if (status == 200) {
        // The range was ignored: the body is the whole file.
        have = 0;
      } else if (status == 416) {
        // Already as long as the resource — nothing left to fetch.
        return have;
      } else if (status != 206) {
        throw HttpException('下载失败（$status）', uri: uri);
      }
      final total = update.size > 0
          ? update.size
          : have + (response.contentLength > 0 ? response.contentLength : 0);
      final sink = file.openWrite(
        mode: have > 0 ? FileMode.append : FileMode.write,
      );
      try {
        await for (final chunk in response) {
          sink.add(chunk);
          have += chunk.length;
          onProgress?.call(have, total);
        }
      } finally {
        await sink.close();
      }
      return have;
    } finally {
      client.close();
    }
  }
}
