import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';

/// Helper to safely extract raw binary bytes from a barcode across platforms
Uint8List? extractBarcodeBytes(Barcode barcode) {
  // 1. Direct rawDecodedBytes from mobile_scanner
  final decoded = barcode.rawDecodedBytes;
  if (decoded is DecodedBarcodeBytes) {
    return decoded.bytes;
  } else if (decoded is DecodedVisionBarcodeBytes) {
    return decoded.bytes ?? decoded.rawBytes;
  }

  // 2. Deprecated rawBytes fallback
  // ignore: deprecated_member_use
  if (barcode.rawBytes != null && barcode.rawBytes!.isNotEmpty) {
    // ignore: deprecated_member_use
    return barcode.rawBytes;
  }

  // 3. Fallback: 8-bit Latin-1 encoding of raw string
  if (barcode.rawValue != null) {
    return Uint8List.fromList(latin1.encode(barcode.rawValue!));
  }

  return null;
}

/// Result object returned from the background isolate
class BinaryAssemblyResult {
  final bool checksumMatched;
  final String expectedChecksumHex;
  final String actualChecksumHex;
  final String fileName;
  final Uint8List bytes;

  BinaryAssemblyResult({
    required this.checksumMatched,
    required this.expectedChecksumHex,
    required this.actualChecksumHex,
    required this.fileName,
    required this.bytes,
  });
}

/// Pure computation function running in background isolate
BinaryAssemblyResult _assembleAndVerifyBinary(
  Uint8List rawHeaderPacket,
  Map<int, Uint8List> rawChunksMap,
  int totalChunks,
) {
  // Extract metadata from header packet
  // [0..2]   Magic: [0x51, 0x42, 0x01]
  // [3..34]  SHA-256 Digest (32 bytes)
  // [35..36] Total Chunks (uint16)
  // [37..40] Total File Size (uint32)
  // [41]     FileName Length L (uint8)
  // [42..]   FileName UTF-8 bytes
  final expectedDigest = rawHeaderPacket.sublist(3, 35);
  final expectedChecksumHex =
      expectedDigest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  String fileName = 'received_photo.jpg';
  if (rawHeaderPacket.length > 41) {
    final nameLen = rawHeaderPacket[41];
    if (rawHeaderPacket.length >= 42 + nameLen) {
      fileName = utf8.decode(rawHeaderPacket.sublist(42, 42 + nameLen));
    }
  }

  // Sequentially assemble direct binary slices
  final builder = BytesBuilder(copy: false);
  for (int i = 0; i < totalChunks; i++) {
    final chunk = rawChunksMap[i];
    if (chunk == null) {
      throw Exception('Missing binary chunk $i during assembly');
    }
    builder.add(chunk);
  }

  final completeBytes = builder.toBytes();
  final actualDigest = sha256.convert(completeBytes).bytes;
  final actualChecksumHex =
      actualDigest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  // Compare 32-byte digests
  bool matched = true;
  if (expectedDigest.length != actualDigest.length) {
    matched = false;
  } else {
    for (int i = 0; i < 32; i++) {
      if (expectedDigest[i] != actualDigest[i]) {
        matched = false;
        break;
      }
    }
  }

  return BinaryAssemblyResult(
    checksumMatched: matched,
    expectedChecksumHex: expectedChecksumHex,
    actualChecksumHex: actualChecksumHex,
    fileName: fileName,
    bytes: completeBytes,
  );
}

class BinaryQrScannerScreen extends StatefulWidget {
  final bool isActive;

  const BinaryQrScannerScreen({
    super.key,
    this.isActive = true,
  });

  @override
  State<BinaryQrScannerScreen> createState() => _BinaryQrScannerScreenState();
}

class _BinaryQrScannerScreenState extends State<BinaryQrScannerScreen>
    with WidgetsBindingObserver {
  late final MobileScannerController _controller;
  bool _isPaused = false;

  // Ultra-simple raw binary queue: onDetect ONLY pushes Uint8List packets to this queue
  final List<Uint8List> _incomingBinaryQueue = [];
  Timer? _queueDrainTimer;

  // State populated asynchronously outside onDetect
  int? _currentSessionId;
  Uint8List? _rawHeaderPacket;
  final Map<int, Uint8List> _rawChunks = {};
  int _expectedTotalChunks = 0;
  bool _isProcessing = false;

  // Granular Notifiers for HUD
  final ValueNotifier<int> _receivedCountNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _totalChunksNotifier = ValueNotifier<int>(0);
  final ValueNotifier<String> _fileNameNotifier =
      ValueNotifier<String>('Receiving Binary Stream...');
  final ValueNotifier<bool> _hasMetaNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _isReceivingNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _isProcessingNotifier = ValueNotifier<bool>(false);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _controller = MobileScannerController(
      detectionSpeed: DetectionSpeed.noDuplicates,
      returnImage: false,
      autoStart: widget.isActive,
      formats: const [BarcodeFormat.qrCode],
    );

    _startQueueTimer();
  }

  void _startQueueTimer() {
    _queueDrainTimer?.cancel();
    _queueDrainTimer =
        Timer.periodic(const Duration(milliseconds: 100), (timer) {
      _drainIncomingBinaryQueue();
    });
  }

  @override
  void didUpdateWidget(covariant BinaryQrScannerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive != oldWidget.isActive) {
      if (widget.isActive && !_isPaused) {
        _controller.start();
        _startQueueTimer();
      } else {
        _controller.stop();
        _queueDrainTimer?.cancel();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!widget.isActive) return;

    if (state == AppLifecycleState.resumed && !_isPaused) {
      _controller.start();
      _startQueueTimer();
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _controller.stop();
      _queueDrainTimer?.cancel();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _queueDrainTimer?.cancel();
    _controller.dispose();
    _receivedCountNotifier.dispose();
    _totalChunksNotifier.dispose();
    _fileNameNotifier.dispose();
    _hasMetaNotifier.dispose();
    _isReceivingNotifier.dispose();
    _isProcessingNotifier.dispose();
    super.dispose();
  }

  /// ZERO computation in onDetect: Only pushes raw bytes into array
  void _onDetect(BarcodeCapture capture) {
    if (_isPaused || !widget.isActive || _isProcessing) return;

    for (final barcode in capture.barcodes) {
      final bytes = extractBarcodeBytes(barcode);
      if (bytes != null && bytes.length >= 3) {
        // Quick check for magic bytes [0x51, 0x42] ('QB')
        if (bytes[0] == 0x51 && bytes[1] == 0x42) {
          _incomingBinaryQueue.add(bytes);
        }
      }
    }
  }

  /// Periodic worker: Parses binary packets outside of the camera callback
  void _drainIncomingBinaryQueue() {
    if (_incomingBinaryQueue.isEmpty || _isProcessing) return;

    final List<Uint8List> batch = List<Uint8List>.from(_incomingBinaryQueue);
    _incomingBinaryQueue.clear();

    bool chunkAdded = false;

    for (final packet in batch) {
      if (packet.length < 3) continue;
      final type = packet[2];

      if (type == 0x01) {
        // Binary Header Packet (Type 0x01)
        if (packet.length >= 41) {
          _rawHeaderPacket = packet;
          final chunkCountData = ByteData.sublistView(packet, 35, 37);
          final totalChunks = chunkCountData.getUint16(0, Endian.big);

          String fileName = 'received_photo.jpg';
          final nameLen = packet[41];
          if (packet.length >= 42 + nameLen) {
            fileName = utf8.decode(packet.sublist(42, 42 + nameLen));
          }

          _expectedTotalChunks = totalChunks;
          _totalChunksNotifier.value = totalChunks;
          _fileNameNotifier.value = fileName;
          _hasMetaNotifier.value = true;
          _isReceivingNotifier.value = true;
        }
      } else if (type == 0x02) {
        // Binary Chunk Packet (Type 0x02)
        // [0..2]  Magic: 'QB\x02'
        // [3..6]  Session ID (4 bytes)
        // [7..8]  Chunk Index (uint16)
        // [9..10] Total Chunks (uint16)
        // [11..]  RAW IMAGE BYTES
        if (packet.length > 11) {
          final sessionIdData = ByteData.sublistView(packet, 3, 7);
          final sessionId = sessionIdData.getUint32(0, Endian.big);

          final indexData = ByteData.sublistView(packet, 7, 9);
          final chunkIdx = indexData.getUint16(0, Endian.big);

          final totalData = ByteData.sublistView(packet, 9, 11);
          final totalChunks = totalData.getUint16(0, Endian.big);

          final rawSlice = packet.sublist(11);

          if (_currentSessionId != sessionId) {
            _currentSessionId = sessionId;
            _rawChunks.clear();
            _expectedTotalChunks = totalChunks;
            _totalChunksNotifier.value = totalChunks;
            _receivedCountNotifier.value = 0;
            _isReceivingNotifier.value = true;
          }

          if (!_rawChunks.containsKey(chunkIdx)) {
            _rawChunks[chunkIdx] = rawSlice;
            chunkAdded = true;
          }
        }
      }
    }

    if (chunkAdded) {
      _receivedCountNotifier.value = _rawChunks.length;
    }

    // Trigger assembly when all raw binary chunks and header are present
    if (_expectedTotalChunks > 0 &&
        _rawChunks.length >= _expectedTotalChunks &&
        _rawHeaderPacket != null &&
        !_isProcessing) {
      _isProcessing = true;
      _isProcessingNotifier.value = true;
      _processAndVerifyInIsolate();
    }
  }

  /// Assembles binary slices and verifies SHA-256 in background isolate
  Future<void> _processAndVerifyInIsolate() async {
    try {
      final headerPacket = _rawHeaderPacket!;
      final chunksMap = Map<int, Uint8List>.from(_rawChunks);
      final expectedTotal = _expectedTotalChunks;

      final result = await Isolate.run(() {
        return _assembleAndVerifyBinary(headerPacket, chunksMap, expectedTotal);
      });

      if (result.checksumMatched) {
        final directory = await getApplicationDocumentsDirectory();
        final cleanFileName = result.fileName.isNotEmpty
            ? result.fileName
            : 'received_binary_${DateTime.now().millisecondsSinceEpoch}.jpg';
        final file = File('${directory.path}/$cleanFileName');
        await file.writeAsBytes(result.bytes);

        if (mounted) {
          HapticFeedback.heavyImpact();
          _showTransferSuccessDialog(
            fileName: cleanFileName,
            filePath: file.path,
            fileBytes: result.bytes,
            totalChunks: expectedTotal,
            checksumHex: result.expectedChecksumHex,
          );
        }
      } else {
        if (mounted) {
          _showVerificationErrorDialog(
            expectedChecksum: result.expectedChecksumHex,
            actualChecksum: result.actualChecksumHex,
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error assembling binary file: $e'),
            backgroundColor: Colors.redAccent,
          ),
        );
        _resetSession();
      }
    } finally {
      _isProcessing = false;
      _isProcessingNotifier.value = false;
    }
  }

  void _showTransferSuccessDialog({
    required String fileName,
    required String filePath,
    required Uint8List fileBytes,
    required int totalChunks,
    required String checksumHex,
  }) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: const BorderSide(color: Colors.cyanAccent, width: 2),
          ),
          title: const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.cyanAccent, size: 28),
              SizedBox(width: 10),
              Text(
                'Binary Transfer Complete!',
                style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 18),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 8),
                    constraints: const BoxConstraints(maxHeight: 180),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white24),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Image.memory(
                        fileBytes,
                        fit: BoxFit.contain,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),

                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.cyanAccent.withAlpha(35),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.cyanAccent),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.verified, color: Colors.cyanAccent, size: 16),
                      SizedBox(width: 6),
                      Text(
                        'SHA-256 Binary Checksum Matched ✓',
                        style: TextStyle(
                          color: Colors.cyanAccent,
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),

                Text(
                  'File: $fileName',
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 13),
                ),
                const SizedBox(height: 4),
                Text(
                  'Size: ${_formatBytes(fileBytes.length)} ($totalChunks binary chunks • 0% Base64 overhead)',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Saved Location:',
                  style: TextStyle(color: Colors.white60, fontSize: 11),
                ),
                Container(
                  padding: const EdgeInsets.all(8),
                  margin: const EdgeInsets.only(top: 4),
                  decoration: BoxDecoration(
                    color: Colors.black45,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SelectableText(
                    filePath,
                    style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                        fontFamily: 'monospace'),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            ElevatedButton(
              onPressed: () {
                Navigator.of(context).pop();
                _resetSession();
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.cyanAccent,
                foregroundColor: Colors.black,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              child: const Text('Done / Scan Another',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        );
      },
    );
  }

  void _showVerificationErrorDialog({
    required String expectedChecksum,
    required String actualChecksum,
  }) {
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: Colors.redAccent),
          ),
          title: const Row(
            children: [
              Icon(Icons.error_outline, color: Colors.redAccent, size: 28),
              SizedBox(width: 10),
              Text('Binary Checksum Mismatch',
                  style: TextStyle(color: Colors.white)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'The assembled binary file checksum does not match the sender checksum. File creation cancelled.',
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 12),
              Text(
                'Expected:\n$expectedChecksum',
                style: const TextStyle(
                    color: Colors.cyanAccent,
                    fontSize: 10,
                    fontFamily: 'monospace'),
              ),
              const SizedBox(height: 8),
              Text(
                'Computed:\n$actualChecksum',
                style: const TextStyle(
                    color: Colors.redAccent,
                    fontSize: 10,
                    fontFamily: 'monospace'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                _resetSession();
              },
              child: const Text('Dismiss & Retry',
                  style: TextStyle(color: Colors.white70)),
            ),
          ],
        );
      },
    );
  }

  void _resetSession() {
    _incomingBinaryQueue.clear();
    _currentSessionId = null;
    _rawHeaderPacket = null;
    _rawChunks.clear();
    _expectedTotalChunks = 0;
    _isProcessing = false;
    _receivedCountNotifier.value = 0;
    _totalChunksNotifier.value = 0;
    _hasMetaNotifier.value = false;
    _isReceivingNotifier.value = false;
    _isProcessingNotifier.value = false;
    _fileNameNotifier.value = 'Receiving Binary Stream...';
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  void _togglePause() {
    setState(() {
      _isPaused = !_isPaused;
      if (_isPaused) {
        _controller.stop();
        _queueDrainTimer?.cancel();
      } else {
        if (widget.isActive) {
          _controller.start();
          _startQueueTimer();
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        elevation: 0,
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Binary QR Scanner (No Base64)',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            Text(
              'Direct 8-bit byte reception',
              style: TextStyle(fontSize: 12, color: Colors.cyanAccent),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh, color: Colors.white70),
            tooltip: 'Reset Session',
            onPressed: _resetSession,
          ),
        ],
      ),
      body: Stack(
        children: [
          if (widget.isActive)
            MobileScanner(
              controller: _controller,
              onDetect: _onDetect,
              errorBuilder: (context, error) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24.0),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline,
                            color: Colors.redAccent, size: 48),
                        const SizedBox(height: 16),
                        Text(
                          'Camera error: ${error.errorCode.name}',
                          style: const TextStyle(color: Colors.white),
                        ),
                        const SizedBox(height: 16),
                        ElevatedButton.icon(
                          onPressed: () => _controller.start(),
                          icon: const Icon(Icons.refresh),
                          label: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                );
              },
            )
          else
            const ColoredBox(
              color: Colors.black,
              child: Center(
                child: Text('Camera in standby',
                    style: TextStyle(color: Colors.white38)),
              ),
            ),

          _buildScannerOverlay(context),

          ValueListenableBuilder<bool>(
            valueListenable: _isReceivingNotifier,
            builder: (context, isReceiving, child) {
              return isReceiving
                  ? _buildReceivingFileHud(context)
                  : const SizedBox.shrink();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildReceivingFileHud(BuildContext context) {
    return Positioned(
      top: 12,
      left: 16,
      right: 16,
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: const Color(0xFF1E1E1E).withAlpha(235),
          borderRadius: BorderRadius.circular(16),
          border:
              Border.all(color: Colors.cyanAccent.withAlpha(120), width: 1.5),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withAlpha(140),
              blurRadius: 12,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    const Icon(Icons.memory,
                        color: Colors.cyanAccent, size: 20),
                    const SizedBox(width: 8),
                    ValueListenableBuilder<String>(
                      valueListenable: _fileNameNotifier,
                      builder: (context, fileName, child) {
                        return Text(
                          fileName,
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                        );
                      },
                    ),
                  ],
                ),
                IconButton(
                  icon:
                      const Icon(Icons.close, size: 18, color: Colors.white54),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  tooltip: 'Cancel Reception',
                  onPressed: _resetSession,
                ),
              ],
            ),
            const SizedBox(height: 8),

            AnimatedBuilder(
              animation: Listenable.merge(
                  [_receivedCountNotifier, _totalChunksNotifier]),
              builder: (context, child) {
                final received = _receivedCountNotifier.value;
                final total = _totalChunksNotifier.value;
                final progress =
                    total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;

                return Column(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: LinearProgressIndicator(
                        value: progress,
                        minHeight: 8,
                        backgroundColor: Colors.white12,
                        valueColor: const AlwaysStoppedAnimation<Color>(
                            Colors.cyanAccent),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Binary Chunks: $received / $total (${(progress * 100).toInt()}%)',
                          style: const TextStyle(
                              color: Colors.cyanAccent,
                              fontSize: 12,
                              fontWeight: FontWeight.w600),
                        ),
                        ValueListenableBuilder<bool>(
                          valueListenable: _hasMetaNotifier,
                          builder: (context, hasMeta, child) {
                            return Text(
                              hasMeta
                                  ? 'Binary Header ✓'
                                  : 'Awaiting Header...',
                              style: TextStyle(
                                color: hasMeta
                                    ? Colors.cyanAccent
                                    : Colors.amber,
                                fontSize: 11,
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildScannerOverlay(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final scanAreaSize = size.width * 0.7;

    return Center(
      child: SizedBox(
        width: scanAreaSize,
        height: scanAreaSize,
        child: Stack(
          children: [
            CustomPaint(
              size: Size(scanAreaSize, scanAreaSize),
              painter: ScannerBorderPainter(),
            ),

            ValueListenableBuilder<bool>(
              valueListenable: _isProcessingNotifier,
              builder: (context, isProcessing, child) {
                if (!isProcessing) return const SizedBox.shrink();
                return Container(
                  decoration: BoxDecoration(
                    color: Colors.black.withAlpha(180),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: const Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(
                          valueColor:
                              AlwaysStoppedAnimation<Color>(Colors.cyanAccent),
                        ),
                        SizedBox(height: 12),
                        Text(
                          'Verifying & Assembling Binary File...',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),

            if (_isPaused || !widget.isActive)
              Container(
                decoration: BoxDecoration(
                  color: Colors.black.withAlpha(140),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: const Center(
                  child: Text(
                    'Scanner Paused',
                    style: TextStyle(
                        color: Colors.white, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class ScannerBorderPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.cyanAccent
      ..strokeWidth = 4
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    const cornerLength = 24.0;
    final w = size.width;
    final h = size.height;

    canvas.drawLine(const Offset(0, 0), const Offset(cornerLength, 0), paint);
    canvas.drawLine(const Offset(0, 0), const Offset(0, cornerLength), paint);

    canvas.drawLine(Offset(w, 0), Offset(w - cornerLength, 0), paint);
    canvas.drawLine(Offset(w, 0), Offset(w, cornerLength), paint);

    canvas.drawLine(Offset(0, h), Offset(cornerLength, h), paint);
    canvas.drawLine(Offset(0, h), Offset(0, h - cornerLength), paint);

    canvas.drawLine(Offset(w, h), Offset(w - cornerLength, h), paint);
    canvas.drawLine(Offset(w, h), Offset(w, h - cornerLength), paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
