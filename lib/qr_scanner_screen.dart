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

/// Result object returned from the background isolate after assembling and verifying
class AssemblyResult {
  final bool checksumMatched;
  final String expectedChecksum;
  final String actualChecksum;
  final String fileName;
  final Uint8List bytes;

  AssemblyResult({
    required this.checksumMatched,
    required this.expectedChecksum,
    required this.actualChecksum,
    required this.fileName,
    required this.bytes,
  });
}

/// Pure computation function that runs in a background isolate
AssemblyResult _decodeAssembleAndVerify(
  String metaString,
  Map<int, String> rawChunksMap,
  int totalChunks,
) {
  // Parse meta: QB:META|checksum|totalChunks|totalBytes|fileName
  final metaParts = metaString.split('|');
  final expectedChecksum = metaParts.length > 1 ? metaParts[1] : '';
  final fileName = metaParts.length >= 5
      ? metaParts.sublist(4).join('|')
      : 'received_photo.jpg';

  // Decode all base64 chunks and assemble sequentially
  final builder = BytesBuilder(copy: false);
  for (int i = 0; i < totalChunks; i++) {
    final b64 = rawChunksMap[i];
    if (b64 == null) {
      throw Exception('Missing chunk $i during assembly');
    }
    final chunkBytes = base64Decode(b64);
    builder.add(chunkBytes);
  }

  final completeBytes = builder.toBytes();
  final actualChecksum = sha256.convert(completeBytes).toString();
  final matched = expectedChecksum.isNotEmpty &&
      actualChecksum.toLowerCase() == expectedChecksum.toLowerCase();

  return AssemblyResult(
    checksumMatched: matched,
    expectedChecksum: expectedChecksum,
    actualChecksum: actualChecksum,
    fileName: fileName,
    bytes: completeBytes,
  );
}

/// Model to represent a generic scanned QR code entry
class ScannedCode {
  final String code;
  final BarcodeFormat format;
  final DateTime timestamp;

  ScannedCode({
    required this.code,
    required this.format,
    required this.timestamp,
  });
}

class QrScannerScreen extends StatefulWidget {
  final bool isActive;

  const QrScannerScreen({
    super.key,
    this.isActive = true,
  });

  @override
  State<QrScannerScreen> createState() => _QrScannerScreenState();
}

class _QrScannerScreenState extends State<QrScannerScreen>
    with WidgetsBindingObserver {
  late final MobileScannerController _controller;
  final List<ScannedCode> _scannedCodes = [];
  bool _isPaused = false;

  // Ultra-simple raw string queue: onDetect ONLY pushes raw strings to this array!
  final List<String> _incomingRawQueue = [];
  Timer? _queueDrainTimer;

  // State populated asynchronously outside onDetect
  String? _currentSessionId;
  String? _rawMetaString;
  final Map<int, String> _rawChunkStrings = {};
  int _expectedTotalChunks = 0;
  bool _isProcessing = false;

  // Granular Notifiers for UI (rebuilds only HUD without triggering full screen setState)
  final ValueNotifier<int> _receivedCountNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _totalChunksNotifier = ValueNotifier<int>(0);
  final ValueNotifier<String> _fileNameNotifier =
      ValueNotifier<String>('Receiving File...');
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

    // Start background queue drain timer (processes raw strings every 120ms completely decoupled from camera)
    _startQueueTimer();
  }

  void _startQueueTimer() {
    _queueDrainTimer?.cancel();
    _queueDrainTimer =
        Timer.periodic(const Duration(milliseconds: 120), (timer) {
      _drainIncomingQueue();
    });
  }

  @override
  void didUpdateWidget(covariant QrScannerScreen oldWidget) {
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

  /// ZERO computation in onDetect: Only pushes raw string into array
  void _onDetect(BarcodeCapture capture) {
    if (_isPaused || !widget.isActive || _isProcessing) return;

    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw != null && raw.isNotEmpty) {
        _incomingRawQueue.add(raw);
      }
    }
  }

  /// Periodic worker: Drains the raw queue outside the camera callback
  void _drainIncomingQueue() {
    if (_incomingRawQueue.isEmpty || _isProcessing) return;

    final List<String> batch = List<String>.from(_incomingRawQueue);
    _incomingRawQueue.clear();

    bool chunkAdded = false;

    for (final raw in batch) {
      if (raw.startsWith('QB:CHUNK|')) {
        // QB:CHUNK|sessionId|chunkIndex|totalChunks|base64Payload
        final parts = raw.split('|');
        if (parts.length >= 5) {
          final sessionId = parts[1];
          final chunkIdx = int.tryParse(parts[2]);
          final totalChunks = int.tryParse(parts[3]);
          final base64Payload = parts[4];

          if (chunkIdx == null || totalChunks == null) continue;

          if (_currentSessionId != sessionId) {
            _currentSessionId = sessionId;
            _rawChunkStrings.clear();
            _expectedTotalChunks = totalChunks;
            _totalChunksNotifier.value = totalChunks;
            _receivedCountNotifier.value = 0;
            _isReceivingNotifier.value = true;
          }

          if (!_rawChunkStrings.containsKey(chunkIdx)) {
            _rawChunkStrings[chunkIdx] = base64Payload;
            chunkAdded = true;
          }
        }
      } else if (raw.startsWith('QB:META|')) {
        // QB:META|checksum|totalChunks|totalBytes|fileName
        if (_rawMetaString != raw) {
          _rawMetaString = raw;
          final parts = raw.split('|');
          if (parts.length >= 5) {
            final totalChunks = int.tryParse(parts[2]) ?? 0;
            final fileName = parts.sublist(4).join('|');

            _expectedTotalChunks = totalChunks;
            _totalChunksNotifier.value = totalChunks;
            _fileNameNotifier.value = fileName;
            _hasMetaNotifier.value = true;
            _isReceivingNotifier.value = true;
          }
        }
      } else {
        // Generic QR code
        _scannedCodes.insert(
          0,
          ScannedCode(
            code: raw,
            format: BarcodeFormat.qrCode,
            timestamp: DateTime.now(),
          ),
        );
      }
    }

    if (chunkAdded) {
      _receivedCountNotifier.value = _rawChunkStrings.length;
    }

    // Trigger computation only when all chunks and header are present
    if (_expectedTotalChunks > 0 &&
        _rawChunkStrings.length >= _expectedTotalChunks &&
        _rawMetaString != null &&
        !_isProcessing) {
      _isProcessing = true;
      _isProcessingNotifier.value = true;
      _processAndVerifyInIsolate();
    }
  }

  /// Offloads decoding, concatenation, and SHA-256 checksum to a background isolate
  Future<void> _processAndVerifyInIsolate() async {
    try {
      final metaString = _rawMetaString!;
      final chunksMap = Map<int, String>.from(_rawChunkStrings);
      final expectedTotal = _expectedTotalChunks;

      // Heavy operations in background isolate
      final result = await Isolate.run(() {
        return _decodeAssembleAndVerify(metaString, chunksMap, expectedTotal);
      });

      if (result.checksumMatched) {
        // Checksum matched! Save file to device storage
        final directory = await getApplicationDocumentsDirectory();
        final cleanFileName = result.fileName.isNotEmpty
            ? result.fileName
            : 'received_photo_${DateTime.now().millisecondsSinceEpoch}.jpg';
        final file = File('${directory.path}/$cleanFileName');
        await file.writeAsBytes(result.bytes);

        if (mounted) {
          HapticFeedback.heavyImpact();
          _showTransferSuccessDialog(
            fileName: cleanFileName,
            filePath: file.path,
            fileBytes: result.bytes,
            totalChunks: expectedTotal,
            checksum: result.expectedChecksum,
          );
        }
      } else {
        if (mounted) {
          _showVerificationErrorDialog(
            expectedChecksum: result.expectedChecksum,
            actualChecksum: result.actualChecksum,
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error assembling file: $e'),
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
    required String checksum,
  }) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: const BorderSide(color: Colors.greenAccent, width: 2),
          ),
          title: const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.greenAccent, size: 28),
              SizedBox(width: 10),
              Text(
                'Transfer Complete!',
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
                // Image preview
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

                // Checksum verified badge
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.greenAccent.withAlpha(35),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.greenAccent),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.verified, color: Colors.greenAccent, size: 16),
                      SizedBox(width: 6),
                      Text(
                        'SHA-256 Checksum Matched ✓',
                        style: TextStyle(
                          color: Colors.greenAccent,
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),

                // File metadata
                Text(
                  'File: $fileName',
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 13),
                ),
                const SizedBox(height: 4),
                Text(
                  'Size: ${_formatBytes(fileBytes.length)} ($totalChunks chunks)',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Saved to Device Storage:',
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
                backgroundColor: Colors.greenAccent,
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
              Text('Checksum Mismatch', style: TextStyle(color: Colors.white)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'The assembled file checksum does not match the sender checksum. File creation cancelled.',
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
              const SizedBox(height: 12),
              Text(
                'Expected:\n$expectedChecksum',
                style: const TextStyle(
                    color: Colors.greenAccent,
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
    _incomingRawQueue.clear();
    _currentSessionId = null;
    _rawMetaString = null;
    _rawChunkStrings.clear();
    _expectedTotalChunks = 0;
    _isProcessing = false;
    _receivedCountNotifier.value = 0;
    _totalChunksNotifier.value = 0;
    _hasMetaNotifier.value = false;
    _isReceivingNotifier.value = false;
    _isProcessingNotifier.value = false;
    _fileNameNotifier.value = 'Receiving File...';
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

  void _clearScans() {
    setState(() {
      _scannedCodes.clear();
    });
    _resetSession();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Scan history & sessions cleared'),
        duration: Duration(seconds: 1),
      ),
    );
  }

  void _copyToClipboard(String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Copied: $text'),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ),
    );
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
              'Continuous QR Scanner',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            Text(
              'Scanning live continuously',
              style: TextStyle(fontSize: 12, color: Colors.greenAccent),
            ),
          ],
        ),
        actions: [
          // Flash / Torch Toggle
          ValueListenableBuilder<MobileScannerState>(
            valueListenable: _controller,
            builder: (context, state, child) {
              final isTorchOn = state.torchState == TorchState.on;
              final isUnavailable = state.torchState == TorchState.unavailable;

              return IconButton(
                icon: Icon(
                  isTorchOn ? Icons.flash_on : Icons.flash_off,
                  color: isTorchOn
                      ? Colors.yellowAccent
                      : (isUnavailable ? Colors.white24 : Colors.white70),
                ),
                tooltip: 'Toggle Flash',
                onPressed:
                    isUnavailable ? null : () => _controller.toggleTorch(),
              );
            },
          ),
          // Front / Back Camera Switch
          ValueListenableBuilder<MobileScannerState>(
            valueListenable: _controller,
            builder: (context, state, child) {
              final isFront = state.cameraDirection == CameraFacing.front;
              return IconButton(
                icon: Icon(
                  isFront ? Icons.camera_front : Icons.camera_rear,
                  color: Colors.white,
                ),
                tooltip: 'Switch Camera',
                onPressed: () => _controller.switchCamera(),
              );
            },
          ),
          // Clear History
          IconButton(
            icon: const Icon(Icons.delete_outline, color: Colors.white70),
            tooltip: 'Clear',
            onPressed: _clearScans,
          ),
        ],
      ),
      body: Stack(
        children: [
          // Camera Preview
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
                        const Icon(
                          Icons.error_outline,
                          color: Colors.redAccent,
                          size: 48,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Camera error: ${error.errorCode.name}',
                          style: const TextStyle(color: Colors.white),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          error.errorDetails?.message ??
                              'Please grant camera permissions.',
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 12),
                          textAlign: TextAlign.center,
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
                child: Text(
                  'Camera in standby',
                  style: TextStyle(color: Colors.white38),
                ),
              ),
            ),

          // Static Scanner Target Corners
          _buildScannerOverlay(context),

          // Top Floating HUD for Beamed File Assembly (Listens to ValueNotifiers without rebuilding screen)
          ValueListenableBuilder<bool>(
            valueListenable: _isReceivingNotifier,
            builder: (context, isReceiving, child) {
              return isReceiving
                  ? _buildReceivingFileHud(context)
                  : const SizedBox.shrink();
            },
          ),

          // Bottom Sheet: Live Scans / Status
          _buildBottomStatusSheet(context),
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
              Border.all(color: Colors.greenAccent.withAlpha(120), width: 1.5),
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
                    const Icon(Icons.downloading,
                        color: Colors.greenAccent, size: 20),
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

            // Live progress bar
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
                            Colors.greenAccent),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'Chunks: $received / $total (${(progress * 100).toInt()}%)',
                          style: const TextStyle(
                              color: Colors.greenAccent,
                              fontSize: 12,
                              fontWeight: FontWeight.w600),
                        ),
                        ValueListenableBuilder<bool>(
                          valueListenable: _hasMetaNotifier,
                          builder: (context, hasMeta, child) {
                            return Text(
                              hasMeta
                                  ? 'Header Received ✓'
                                  : 'Awaiting Header...',
                              style: TextStyle(
                                color: hasMeta
                                    ? Colors.greenAccent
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
            // Static target corners
            CustomPaint(
              size: Size(scanAreaSize, scanAreaSize),
              painter: ScannerBorderPainter(),
            ),

            // Processing verification indicator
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
                              AlwaysStoppedAnimation<Color>(Colors.greenAccent),
                        ),
                        SizedBox(height: 12),
                        Text(
                          'Verifying & Assembling...',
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

            // Pause Indicator Overlay
            if (_isPaused || !widget.isActive)
              Container(
                decoration: BoxDecoration(
                  color: Colors.black.withAlpha(140),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _isPaused
                            ? Icons.pause_circle_filled
                            : Icons.videocam_off,
                        color: _isPaused ? Colors.amber : Colors.white54,
                        size: 48,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _isPaused ? 'Scanner Paused' : 'Camera Off',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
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

  Widget _buildBottomStatusSheet(BuildContext context) {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.35,
        ),
        decoration: BoxDecoration(
          color: const Color(0xFF1E1E1E).withAlpha(240),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withAlpha(100),
              blurRadius: 16,
              offset: const Offset(0, -4),
            ),
          ],
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding:
                const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Header with Count and Pause/Resume button
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: _isPaused ? Colors.amber : Colors.green,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _isPaused
                                    ? Icons.pause
                                    : Icons.radio_button_checked,
                                size: 12,
                                color: Colors.black,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                _isPaused ? 'PAUSED' : 'LIVE',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w900,
                                  color: Colors.black,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        AnimatedBuilder(
                          animation: Listenable.merge([
                            _isReceivingNotifier,
                            _receivedCountNotifier,
                            _totalChunksNotifier
                          ]),
                          builder: (context, child) {
                            if (_isReceivingNotifier.value) {
                              return Text(
                                'Receiving (${_receivedCountNotifier.value}/${_totalChunksNotifier.value})',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              );
                            }
                            return Text(
                              'Scans (${_scannedCodes.length})',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                    IconButton(
                      icon: Icon(
                        _isPaused ? Icons.play_arrow : Icons.pause,
                        color: Colors.white,
                      ),
                      tooltip: _isPaused ? 'Resume Scanning' : 'Pause Scanning',
                      onPressed: _togglePause,
                    ),
                  ],
                ),
                const SizedBox(height: 8),

                // Latest / List of scanned codes
                if (_scannedCodes.isEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    alignment: Alignment.center,
                    child: const Text(
                      'Point camera at a QR code to scan',
                      style: TextStyle(color: Colors.white54, fontSize: 14),
                    ),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: _scannedCodes.length,
                      separatorBuilder: (context, index) =>
                          const Divider(color: Colors.white12, height: 1),
                      itemBuilder: (context, index) {
                        final item = _scannedCodes[index];
                        final isLatest = index == 0;

                        return ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 2),
                          leading: CircleAvatar(
                            radius: 14,
                            backgroundColor:
                                isLatest ? Colors.greenAccent : Colors.white24,
                            child: Icon(
                              Icons.qr_code,
                              size: 16,
                              color: isLatest ? Colors.black : Colors.white,
                            ),
                          ),
                          title: Text(
                            item.code,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color:
                                  isLatest ? Colors.greenAccent : Colors.white,
                              fontWeight: isLatest
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                            ),
                          ),
                          subtitle: Text(
                            '${item.timestamp.hour.toString().padLeft(2, '0')}:${item.timestamp.minute.toString().padLeft(2, '0')}:${item.timestamp.second.toString().padLeft(2, '0')} • ${item.format.name}',
                            style: const TextStyle(
                              color: Colors.white38,
                              fontSize: 11,
                            ),
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.copy,
                                size: 18, color: Colors.white70),
                            onPressed: () => _copyToClipboard(item.code),
                            tooltip: 'Copy',
                          ),
                        );
                      },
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

/// Custom painter to draw corners for the scanner viewport
class ScannerBorderPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.greenAccent
      ..strokeWidth = 4
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    const cornerLength = 24.0;
    final w = size.width;
    final h = size.height;

    // Top-left
    canvas.drawLine(const Offset(0, 0), const Offset(cornerLength, 0), paint);
    canvas.drawLine(const Offset(0, 0), const Offset(0, cornerLength), paint);

    // Top-right
    canvas.drawLine(Offset(w, 0), Offset(w - cornerLength, 0), paint);
    canvas.drawLine(Offset(w, 0), Offset(w, cornerLength), paint);

    // Bottom-left
    canvas.drawLine(Offset(0, h), Offset(cornerLength, h), paint);
    canvas.drawLine(Offset(0, h), Offset(0, h - cornerLength), paint);

    // Bottom-right
    canvas.drawLine(Offset(w, h), Offset(w - cornerLength, h), paint);
    canvas.drawLine(Offset(w, h), Offset(w, h - cornerLength), paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
