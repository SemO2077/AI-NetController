/// Zero-Trust Host File Transfer Receiver (Opcode 0x0C - `OP_FILE_TRANSFER`).
///
/// Mirrors `agent/host_file_writer.py`:
///  - Chroot containment inside `Downloads` (or configured directory)
///  - Filename sanitization + dangerous executable blocklist
///  - Sparse-jump defense + 500 MiB size limit + 8 max concurrent transfers
///  - Rolling interval tracking + SHA-256 verification on `CMD_FINISH`
///  - Atomic rename with collision deduplication + Windows MOTW ADS (`ZoneId=3`)
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ainet_core/protocol.dart';
import 'package:ainet_core/updater.dart' show verifyFileSha256;
import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;

import '../native/native_api.dart';

class _DigestAccumulator implements Sink<crypto_pkg.Digest> {
  crypto_pkg.Digest? value;

  @override
  void add(crypto_pkg.Digest data) => value = data;

  @override
  void close() {}
}

abstract final class FileTransferCmd {
  static const int init = 0x01;
  static const int chunk = 0x02;
  static const int finish = 0x03;
  static const int abort = 0x04;
}

abstract final class FileTransferStatus {
  static const int ok = 0x00;
  static const int progress = 0x01;
  static const int completed = 0x02;
  static const int errTraversal = 0x10;
  static const int errSizeLimit = 0x11;
  static const int errChecksum = 0x12;
  static const int errIo = 0x13;
}

class _ActiveTransfer {
  _ActiveTransfer({
    required this.transferId,
    required this.filename,
    required this.totalSize,
    required this.expectedSha256,
    required this.targetPath,
    required this.tempPath,
  }) : lastActivityMs = DateTime.now().millisecondsSinceEpoch;

  final int transferId;
  final String filename;
  final int totalSize;
  final String expectedSha256;
  String targetPath;
  final String tempPath;

  RandomAccessFile? raf;
  int bytesWritten = 0;
  int maxOffsetWritten = 0;
  int lastActivityMs;
  bool aborted = false;
  String lastError = '';
  final List<(int, int)> _intervals = <(int, int)>[];

  // ignore: close_sinks
  final _DigestAccumulator _digestOut = _DigestAccumulator();
  // ignore: close_sinks
  ByteConversionSink? _shaSink;
  int _shaNextOffset = 0;
  bool _shaSequential = true;

  void open({bool truncate = false}) {
    final File f = File(tempPath);
    if (!f.parent.existsSync()) {
      f.parent.createSync(recursive: true);
    }
    // Use FileMode.write (never O_APPEND) so random-offset setPositionSync works on POSIX & Windows.
    raf = f.openSync(mode: FileMode.write);
    if (truncate) {
      _closeShaSink();
      // ignore: close_sinks
      _shaSink = crypto_pkg.sha256.startChunkedConversion(_digestOut);
      _shaNextOffset = 0;
      _shaSequential = true;
    }
  }

  void _recordRange(int start, int end) {
    if (end <= start) return;
    if (_intervals.isEmpty) {
      _intervals.add((start, end));
      bytesWritten = end - start;
      return;
    }
    final (int lastS, int lastE) = _intervals.last;
    if (start >= lastS) {
      if (start <= lastE) {
        if (end > lastE) {
          _intervals[_intervals.length - 1] = (lastS, end);
          bytesWritten += end - lastE;
        }
        return;
      }
      if (_intervals.length >= 8192) {
        throw StateError('Excessive fragmented chunk ranges in file transfer');
      }
      _intervals.add((start, end));
      bytesWritten += end - start;
      return;
    }
    if (_intervals.length >= 8192) {
      throw StateError('Excessive fragmented chunk ranges in file transfer');
    }
    _intervals.add((start, end));
    _intervals.sort(((int, int) a, (int, int) b) => a.$1.compareTo(b.$1));
    final List<(int, int)> merged = <(int, int)>[_intervals.first];
    for (int i = 1; i < _intervals.length; i++) {
      final (int ps, int pe) = merged.last;
      final (int cs, int ce) = _intervals[i];
      if (cs <= pe) {
        merged[merged.length - 1] = (ps, ce > pe ? ce : pe);
      } else {
        merged.add((cs, ce));
      }
    }
    _intervals
      ..clear()
      ..addAll(merged);
    int total = 0;
    for (final (int s, int e) in merged) {
      total += e - s;
    }
    bytesWritten = total;
  }

  void writeChunk(int offset, Uint8List data, int maxFileSize, int maxSparseJump) {
    if (offset < 0 ||
        offset + data.length > totalSize ||
        offset + data.length > maxFileSize) {
      throw RangeError(
        'Chunk offset $offset + len ${data.length} exceeds bounds ($totalSize / $maxFileSize)',
      );
    }
    if (offset > maxOffsetWritten + maxSparseJump) {
      throw RangeError(
        'Chunk offset $offset jumps too far ahead of received stream ($maxOffsetWritten)',
      );
    }
    final RandomAccessFile? handle = raf;
    if (handle == null) {
      throw StateError('Transfer file handle is closed');
    }
    handle.setPositionSync(offset);
    handle.writeFromSync(data);
    lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    _recordRange(offset, offset + data.length);
    if (_shaSequential && _shaSink != null) {
      if (offset == _shaNextOffset) {
        _shaSink!.add(data);
        _shaNextOffset += data.length;
      } else {
        _shaSequential = false;
        _closeShaSink();
      }
    }
    if (offset + data.length > maxOffsetWritten) {
      maxOffsetWritten = offset + data.length;
    }
  }

  void _closeShaSink() {
    final ByteConversionSink? sink = _shaSink;
    _shaSink = null;
    if (sink != null) {
      try {
        sink.close();
      } catch (_) {}
    }
    _digestOut.close();
  }

  Future<bool> verifyIntegrity(File tempFile) async {
    if (_shaSequential && _shaNextOffset == totalSize) {
      _closeShaSink();
      final String? actualHex = _digestOut.value?.toString().toLowerCase();
      if (actualHex != null) {
        return actualHex == expectedSha256;
      }
    }
    _closeShaSink();
    return verifyFileSha256(tempFile, expectedSha256);
  }

  void closeFile() {
    final RandomAccessFile? handle = raf;
    raf = null;
    if (handle != null) {
      try {
        handle.flushSync();
      } catch (_) {}
      try {
        handle.closeSync();
      } catch (_) {}
    }
  }

  void close() {
    _closeShaSink();
    closeFile();
  }

  void unlinkTemp() {
    try {
      final File f = File(tempPath);
      if (f.existsSync() && FileSystemEntity.typeSync(tempPath, followLinks: false) != FileSystemEntityType.link) {
        f.deleteSync();
      }
    } catch (_) {}
  }

  void abort() {
    aborted = true;
    close();
    unlinkTemp();
  }
}

class HostFileWriter {
  HostFileWriter({
    Directory? downloadDir,
    this.allowExecutables = false,
    this.nativeApi,
  }) : downloadDir = Directory(
          p.canonicalize((downloadDir ?? _defaultDownloadsDir()).path),
        ) {
    if (!this.downloadDir.existsSync()) {
      this.downloadDir.createSync(recursive: true);
    }
  }

  static const int kMaxFileSize = 500 * 1024 * 1024;
  static const int kMaxConcurrentTransfers = 8;
  static const int kMaxSparseJumpBytes = 4 * 1024 * 1024;

  static final RegExp _sha256Re = RegExp(r'^[0-9a-fA-F]{64}$');
  static final RegExp _ctrlCharsRe = RegExp(r'[\x00-\x1f\x7f]');
  static final RegExp _unsafeNameRe = RegExp(r'[<>:"/\\|?*]');
  static final RegExp _trimEdgeSpaceDotRe = RegExp(r'^[ .]+|[ .]+$');
  static final RegExp _trimTrailSpaceDotRe = RegExp(r'[ .]+$');

  static const Set<String> _dangerousExtensions = <String>{
    '.exe', '.bat', '.cmd', '.ps1', '.psm1', '.psd1', '.vbs', '.vbe',
    '.js', '.jse', '.wsf', '.wsh', '.ws', '.msi', '.msp', '.scr', '.pif',
    '.com', '.hta', '.cpl', '.dll', '.sys', '.lnk', '.scf', '.url', '.reg',
    '.py', '.pyw', '.sh', '.chm', '.iso', '.img', '.vhd', '.vhdx', '.inf',
    '.appx', '.msix', '.jar', '.jnlp', '.msc', '.sct', '.wsc',
    '.application', '.gadget', '.settingcontent-ms', '.library-ms',
    '.searchconnector-ms',
  };

  static const Set<String> _winReservedNames = <String>{
    'CON', 'CONIN\$', 'CONOUT\$', 'PRN', 'AUX', 'NUL',
    'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
    'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
  };

  final Directory downloadDir;
  final bool allowExecutables;
  final NativeApi? nativeApi;

  final Map<int, _ActiveTransfer> _active = <int, _ActiveTransfer>{};
  final Set<_ActiveTransfer> _finalizing = <_ActiveTransfer>{};
  final Random _rng = Random.secure();

  static Directory _defaultDownloadsDir() {
    final String home = Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
    return Directory(p.join(home, 'Downloads'));
  }

  static bool _isSymlink(String path) {
    try {
      return FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.link;
    } catch (_) {
      return true;
    }
  }

  String _sanitizeFilename(String raw) {
    final String normalized = raw.replaceAll('\\', '/');
    String clean = p.basename(normalized);
    clean = clean.replaceAll(_ctrlCharsRe, '');
    clean = clean.replaceAll(_unsafeNameRe, '_').trim();
    clean = clean.replaceAll(_trimEdgeSpaceDotRe, '');

    final List<int> rawBytes = utf8.encode(clean);
    if (rawBytes.length > 255) {
      final String ext = p.extension(clean);
      final String stem = p.basenameWithoutExtension(clean);
      final List<int> extBytes = utf8.encode(ext);
      final int extLen = extBytes.length > 64 ? 64 : extBytes.length;
      final int budget = (255 - extLen).clamp(1, 255);
      final List<int> stemBytes = utf8.encode(stem);
      final String truncStem = utf8
          .decode(
            stemBytes.sublist(0, stemBytes.length > budget ? budget : stemBytes.length),
            allowMalformed: true,
          )
          .replaceAll(_trimTrailSpaceDotRe, '');
      clean = '$truncStem${utf8.decode(extBytes.sublist(0, extLen), allowMalformed: true)}';
    }

    final String stemUpper = clean.isNotEmpty ? clean.split('.').first.toUpperCase() : '';
    if (clean.isEmpty ||
        clean == '.' ||
        clean == '..' ||
        _winReservedNames.contains(stemUpper)) {
      clean = 'cst_received_${DateTime.now().microsecondsSinceEpoch}.bin';
    }
    return clean;
  }

  bool _isPathContained(String candidatePath) {
    try {
      if (_isSymlink(downloadDir.path) || _isSymlink(candidatePath)) return false;
      final String root = p.canonicalize(downloadDir.path);
      final String resolved = p.canonicalize(candidatePath);
      return p.isWithin(root, resolved) || resolved == root;
    } catch (_) {
      return false;
    }
  }

  /// Processes an `OP_FILE_TRANSFER` (`0x0C`) payload and returns the binary ACK payload
  /// `[4B transfer_id][1B status][8B bytes_written][utf8 message]`.
  Future<Uint8List> handlePayload(Uint8List payload) async {
    if (payload.length < 5) {
      return buildAckPayload(0, FileTransferStatus.errIo, 0, 'Packet truncated');
    }
    final ByteData bd = ByteData.sublistView(payload);
    final int subCmd = payload[0];
    final int transferId = bd.getUint32(1, Endian.big);

    switch (subCmd) {
      case FileTransferCmd.init:
        return _handleInit(transferId, payload);
      case FileTransferCmd.chunk:
        return _handleChunk(transferId, payload);
      case FileTransferCmd.finish:
        return _handleFinish(transferId);
      case FileTransferCmd.abort:
        return _handleAbort(transferId);
      default:
        return buildAckPayload(
          transferId,
          FileTransferStatus.errIo,
          0,
          'Unknown sub-command',
        );
    }
  }

  Uint8List _handleInit(int transferId, Uint8List payload) {
    if (payload.length < 1 + 4 + 8 + 64) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errIo,
        0,
        'INIT payload too small',
      );
    }
    final ByteData bd = ByteData.sublistView(payload);
    final int totalSize = _readUint64Big(bd, 5);
    final String sha256Hex = ascii
        .decode(Uint8List.sublistView(payload, 13, 77), allowInvalid: true)
        .trim();
    final String rawFilename =
        utf8.decode(Uint8List.sublistView(payload, 77), allowMalformed: true);

    if (!_sha256Re.hasMatch(sha256Hex)) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errChecksum,
        0,
        'Invalid SHA-256 digest header',
      );
    }
    if (totalSize < 0 || totalSize > kMaxFileSize) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errSizeLimit,
        0,
        'Exceeds 500MB maximum file limit',
      );
    }

    final String cleanName = _sanitizeFilename(rawFilename);
    final String ext = p.extension(cleanName).toLowerCase();
    if (!allowExecutables && _dangerousExtensions.contains(ext)) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errTraversal,
        0,
        "Blocked executable extension '$ext' by security policy",
      );
    }

    final String targetPath = p.join(downloadDir.path, cleanName);
    if (!_isPathContained(targetPath)) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errTraversal,
        0,
        'Access denied: path traversal attempt',
      );
    }

    _active.remove(transferId)?.abort();
    pruneStaleTransfers(maxIdleSec: 300);
    if (_active.length >= kMaxConcurrentTransfers) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errSizeLimit,
        0,
        'Maximum concurrent transfers exceeded',
      );
    }

    final String uniqueSuffix =
        _rng.nextInt(0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
    final String tempPath = p.join(
      downloadDir.path,
      '.$cleanName.$transferId.$uniqueSuffix.cst_part',
    );
    if (!_isPathContained(tempPath)) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errTraversal,
        0,
        'Access denied: unsafe temp path',
      );
    }

    final _ActiveTransfer transfer = _ActiveTransfer(
      transferId: transferId,
      filename: cleanName,
      totalSize: totalSize,
      expectedSha256: sha256Hex.toLowerCase(),
      targetPath: targetPath,
      tempPath: tempPath,
    );

    try {
      transfer.open(truncate: true);
      _active[transferId] = transfer;
      return buildAckPayload(
        transferId,
        FileTransferStatus.ok,
        0,
        'Ready for chunks',
      );
    } catch (e) {
      transfer.abort();
      return buildAckPayload(transferId, FileTransferStatus.errIo, 0, '$e');
    }
  }

  Uint8List _handleChunk(int transferId, Uint8List payload) {
    final _ActiveTransfer? transfer = _active[transferId];
    if (transfer == null) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errIo,
        0,
        'Unknown transfer ID',
      );
    }
    if (payload.length < 13) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errIo,
        transfer.bytesWritten,
        'Chunk header truncated',
      );
    }
    final ByteData bd = ByteData.sublistView(payload);
    final int offset = _readUint64Big(bd, 5);
    final Uint8List chunk = Uint8List.sublistView(payload, 13);
    try {
      transfer.writeChunk(offset, chunk, kMaxFileSize, kMaxSparseJumpBytes);
      return buildAckPayload(
        transferId,
        FileTransferStatus.progress,
        transfer.bytesWritten,
        'Chunk accepted',
      );
    } catch (e) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errIo,
        transfer.bytesWritten,
        '$e',
      );
    }
  }

  Future<Uint8List> _handleFinish(int transferId) async {
    final _ActiveTransfer? transfer = _active.remove(transferId);
    if (transfer == null) {
      return buildAckPayload(
        transferId,
        FileTransferStatus.errIo,
        0,
        'Unknown transfer ID',
      );
    }
    _finalizing.add(transfer);
    try {
      if (transfer.aborted) {
        transfer.abort();
        return buildAckPayload(
          transferId,
          FileTransferStatus.errChecksum,
          transfer.bytesWritten,
          'Transfer aborted',
        );
      }
      transfer.closeFile();
      final bool shaOk = await transfer.verifyIntegrity(File(transfer.tempPath));
      if (_isSymlink(transfer.tempPath)) {
        return buildAckPayload(
          transferId,
          FileTransferStatus.errChecksum,
          transfer.bytesWritten,
          'Unsafe symlink or reparse point detected',
        );
      }
      final File tempFile = File(transfer.tempPath);
      final int actualSize = tempFile.existsSync() ? tempFile.lengthSync() : -1;
      if (actualSize != transfer.totalSize ||
          transfer.bytesWritten != transfer.totalSize) {
        transfer.unlinkTemp();
        return buildAckPayload(
          transferId,
          FileTransferStatus.errChecksum,
          transfer.bytesWritten,
          'Incomplete transfer: expected ${transfer.totalSize} bytes, got $actualSize on disk (${transfer.bytesWritten} received)',
        );
      }
      if (transfer.aborted) {
        transfer.unlinkTemp();
        return buildAckPayload(
          transferId,
          FileTransferStatus.errChecksum,
          transfer.bytesWritten,
          'Transfer aborted',
        );
      }
      if (!shaOk) {
        transfer.unlinkTemp();
        return buildAckPayload(
          transferId,
          FileTransferStatus.errChecksum,
          transfer.bytesWritten,
          'SHA-256 mismatch',
        );
      }

      // Deduplicate destination path on collision
      String finalPath = transfer.targetPath;
      if (File(finalPath).existsSync() || _isSymlink(finalPath)) {
        final String dir = p.dirname(finalPath);
        final String stem = p.basenameWithoutExtension(finalPath);
        final String ext = p.extension(finalPath);
        int counter = 1;
        while (File(finalPath).existsSync() || _isSymlink(finalPath)) {
          if (counter > 10000) {
            transfer.unlinkTemp();
            return buildAckPayload(
              transferId,
              FileTransferStatus.errIo,
              transfer.bytesWritten,
              'Exceeded maximum filename collision limit',
            );
          }
          finalPath = p.join(dir, '$stem ($counter)$ext');
          counter++;
        }
      }
      transfer.targetPath = finalPath;
      tempFile.renameSync(finalPath);

      // Apply Windows Mark-of-the-Web Zone.Identifier ADS (ZoneId=3)
      try {
        nativeApi?.writeMotwAds(finalPath, zoneId: 3);
      } catch (_) {}

      return buildAckPayload(
        transferId,
        FileTransferStatus.completed,
        transfer.bytesWritten,
        'File verified and saved',
      );
    } catch (e) {
      transfer.unlinkTemp();
      return buildAckPayload(
        transferId,
        FileTransferStatus.errChecksum,
        transfer.bytesWritten,
        'Finalize error: $e',
      );
    } finally {
      _finalizing.remove(transfer);
    }
  }

  Uint8List _handleAbort(int transferId) {
    final _ActiveTransfer? transfer = _active.remove(transferId);
    transfer?.abort();
    for (final _ActiveTransfer fin in _finalizing) {
      if (fin.transferId == transferId) fin.aborted = true;
    }
    return buildAckPayload(
      transferId,
      FileTransferStatus.ok,
      0,
      'Transfer aborted',
    );
  }

  int abortAll() {
    int count = 0;
    for (final _ActiveTransfer t in List<_ActiveTransfer>.from(_active.values)) {
      t.abort();
      count++;
    }
    _active.clear();
    for (final _ActiveTransfer fin in _finalizing) {
      fin.aborted = true;
      count++;
    }
    return count;
  }

  int pruneStaleTransfers({int maxIdleSec = 3600}) {
    final int cutoffMs =
        DateTime.now().millisecondsSinceEpoch - maxIdleSec * 1000;
    final List<int> staleIds = _active.entries
        .where((MapEntry<int, _ActiveTransfer> e) => e.value.lastActivityMs < cutoffMs)
        .map((MapEntry<int, _ActiveTransfer> e) => e.key)
        .toList();
    for (final int id in staleIds) {
      _active.remove(id)?.abort();
    }
    return staleIds.length;
  }

  Map<String, int> getActiveTransfersSummary() {
    int written = 0;
    int expected = 0;
    for (final _ActiveTransfer t in _active.values) {
      written += t.bytesWritten;
      expected += t.totalSize;
    }
    return <String, int>{
      'active_count': _active.length,
      'finalizing_count': _finalizing.length,
      'bytes_written': written,
      'bytes_expected': expected,
    };
  }

  static Uint8List buildAckPayload(
    int transferId,
    int status,
    int bytesWritten,
    String message,
  ) {
    final List<int> msgBytes = utf8.encode(message);
    final Uint8List out = Uint8List(13 + msgBytes.length);
    final ByteData bd = ByteData.sublistView(out);
    bd.setUint32(0, transferId, Endian.big);
    bd.setUint8(4, status & 0xFF);
    bd.setUint32(5, (bytesWritten >>> 32) & 0xFFFFFFFF, Endian.big);
    bd.setUint32(9, bytesWritten & 0xFFFFFFFF, Endian.big);
    out.setRange(13, out.length, msgBytes);
    return out;
  }

  static Uint8List buildFramedAckPacket(
    int transferId,
    int status,
    int bytesWritten,
    String message, {
    int seq = 0,
  }) {
    return packPacket(
      BinaryOpcode.fileTransfer,
      buildAckPayload(transferId, status, bytesWritten, message),
      seq: seq,
    );
  }

  static int _readUint64Big(ByteData bd, int offset) {
    final int hi = bd.getUint32(offset, Endian.big);
    final int lo = bd.getUint32(offset + 4, Endian.big);
    return (hi << 32) | lo;
  }
}
