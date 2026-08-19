import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:qr/qr.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Precomputed Binary QR frame containing raw byte packet and compiled QrCode
class BinaryQrFrame {
  final String title;
  final Uint8List rawPacket;
  final int index;
  final int totalFrames;
  final bool isHeader;
  final QrCode qrCode;

  BinaryQrFrame({
    required this.title,
    required this.rawPacket,
    required this.index,
    required this.totalFrames,
    required this.qrCode,
    this.isHeader = false,
  });
}

class BinaryQrShareScreen extends StatefulWidget {
  final bool isActive;

  const BinaryQrShareScreen({
    super.key,
    this.isActive = true,
  });

  @override
  State<BinaryQrShareScreen> createState() => _BinaryQrShareScreenState();
}

class _BinaryQrShareScreenState extends State<BinaryQrShareScreen> {
  final ImagePicker _picker = ImagePicker();

  // Selected image state
  XFile? _selectedImage;
  Uint8List? _imageBytes;
  String? _checksumSha256;
  Uint8List? _sha256DigestBytes;
  int _fileSizeBytes = 0;
  String _fileName = '';

  // Chunking and transmission state (Direct Binary, NO Base64)
  int _chunkSize = 250; // Raw image bytes per chunk (0% Base64 overhead!)
  int _frameIntervalMs = 250; // Frame interval in milliseconds
  List<BinaryQrFrame> _frames = [];
  final ValueNotifier<int> _currentFrameNotifier = ValueNotifier<int>(0);
  bool _isSharing = false;
  Timer? _transmissionTimer;

  @override
  void didUpdateWidget(covariant BinaryQrShareScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isActive && oldWidget.isActive) {
      _stopSharing();
    }
  }

  @override
  void dispose() {
    _stopSharing();
    _currentFrameNotifier.dispose();
    super.dispose();
  }

  Future<void> _pickImage() async {
    try {
      final XFile? image = await _picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 85,
      );

      if (image == null) return;

      _stopSharing();

      final bytes = await image.readAsBytes();
      final digest = sha256.convert(bytes);
      final checksumHex = digest.toString();
      final digestBytes = Uint8List.fromList(digest.bytes);

      setState(() {
        _selectedImage = image;
        _imageBytes = bytes;
        _fileSizeBytes = bytes.length;
        _fileName = image.name;
        _checksumSha256 = checksumHex;
        _sha256DigestBytes = digestBytes;
        _currentFrameNotifier.value = 0;
      });

      _generateBinaryFrames();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error selecting image: $e'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    }
  }

  /// Builds binary packets without any Base64 encoding
  void _generateBinaryFrames() {
    if (_imageBytes == null || _sha256DigestBytes == null) return;

    final bytes = _imageBytes!;
    final totalBytes = bytes.length;
    final totalChunks = (totalBytes / _chunkSize).ceil();
    final List<BinaryQrFrame> frames = [];

    // ==========================================
    // Frame 0: Binary Metadata / Header Packet
    // ==========================================
    // Layout:
    // [0..2]   Magic: [0x51, 0x42, 0x01] ('QB\x01')
    // [3..34]  SHA-256 Digest (32 bytes)
    // [35..36] Total Chunks (uint16 big-endian)
    // [37..40] Total File Size (uint32 big-endian)
    // [41]     FileName Length L (uint8)
    // [42..]   FileName UTF-8 bytes (L bytes)
    final fileNameBytes = utf8.encode(_fileName);
    final headerBuilder = BytesBuilder();

    // Magic
    headerBuilder.add(const [0x51, 0x42, 0x01]);
    // 32-byte SHA-256 digest
    headerBuilder.add(_sha256DigestBytes!);
    // Total chunks (uint16)
    final chunkCountData = ByteData(2)..setUint16(0, totalChunks, Endian.big);
    headerBuilder.add(chunkCountData.buffer.asUint8List());
    // Total file size (uint32)
    final fileSizeData = ByteData(4)..setUint32(0, totalBytes, Endian.big);
    headerBuilder.add(fileSizeData.buffer.asUint8List());
    // Filename length + bytes
    headerBuilder.addByte(fileNameBytes.length.clamp(0, 255));
    headerBuilder.add(fileNameBytes.take(255).toList());

    final headerPacket = headerBuilder.toBytes();
    final headerQr = QrCode.fromUint8List(
      data: headerPacket,
      errorCorrectLevel: QrErrorCorrectLevel.L,
    );

    frames.add(
      BinaryQrFrame(
        title: 'Binary Header (SHA-256 & Meta)',
        rawPacket: headerPacket,
        index: 0,
        totalFrames: totalChunks + 1,
        qrCode: headerQr,
        isHeader: true,
      ),
    );

    // ==========================================
    // Frames 1..N: Raw Binary Chunk Packets
    // ==========================================
    // Layout:
    // [0..2]  Magic: [0x51, 0x42, 0x02] ('QB\x02')
    // [3..6]  Session ID (first 4 bytes of SHA-256)
    // [7..8]  Chunk Index (uint16 big-endian)
    // [9..10] Total Chunks (uint16 big-endian)
    // [11..]  RAW IMAGE BYTES (Direct binary slice!)
    final sessionIdBytes = _sha256DigestBytes!.sublist(0, 4);

    for (int i = 0; i < totalChunks; i++) {
      final start = i * _chunkSize;
      final end =
          (start + _chunkSize < totalBytes) ? start + _chunkSize : totalBytes;
      final chunkSlice = bytes.sublist(start, end);

      final chunkBuilder = BytesBuilder();
      // Magic
      chunkBuilder.add(const [0x51, 0x42, 0x02]);
      // Session ID
      chunkBuilder.add(sessionIdBytes);
      // Chunk index (uint16)
      final indexData = ByteData(2)..setUint16(0, i, Endian.big);
      chunkBuilder.add(indexData.buffer.asUint8List());
      // Total chunks (uint16)
      chunkBuilder.add(chunkCountData.buffer.asUint8List());
      // Direct raw binary slice (NO Base64!)
      chunkBuilder.add(chunkSlice);

      final chunkPacket = chunkBuilder.toBytes();
      final chunkQr = QrCode.fromUint8List(
        data: chunkPacket,
        errorCorrectLevel: QrErrorCorrectLevel.L,
      );

      frames.add(
        BinaryQrFrame(
          title: 'Binary Chunk ${i + 1} of $totalChunks (${chunkSlice.length} B)',
          rawPacket: chunkPacket,
          index: i + 1,
          totalFrames: totalChunks + 1,
          qrCode: chunkQr,
          isHeader: false,
        ),
      );
    }

    setState(() {
      _frames = frames;
      _currentFrameNotifier.value = 0;
    });
  }

  void _toggleSharing() {
    if (_isSharing) {
      _stopSharing();
    } else {
      _startSharing();
    }
  }

  void _startSharing() {
    if (_frames.isEmpty) return;

    _transmissionTimer?.cancel();

    if (_currentFrameNotifier.value >= _frames.length - 1) {
      _currentFrameNotifier.value = 0;
    }

    setState(() {
      _isSharing = true;
    });

    _transmissionTimer = Timer.periodic(
      Duration(milliseconds: _frameIntervalMs),
      (timer) {
        if (!mounted || !widget.isActive) {
          timer.cancel();
          return;
        }

        if (_currentFrameNotifier.value < _frames.length - 1) {
          _currentFrameNotifier.value++;
        } else {
          _stopSharing();
          HapticFeedback.mediumImpact();

          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Row(
                  children: [
                    Icon(Icons.check_circle, color: Colors.greenAccent),
                    SizedBox(width: 8),
                    Text('Binary Transfer Complete! 0% Base64 overhead.'),
                  ],
                ),
                backgroundColor: Color(0xFF1E1E1E),
                behavior: SnackBarBehavior.floating,
                duration: Duration(seconds: 3),
              ),
            );
          }
        }
      },
    );
  }

  void _stopSharing() {
    _transmissionTimer?.cancel();
    _transmissionTimer = null;
    if (mounted && _isSharing) {
      setState(() {
        _isSharing = false;
      });
    }
  }

  void _previousFrame() {
    if (_frames.isEmpty) return;
    _stopSharing();
    if (_currentFrameNotifier.value > 0) {
      _currentFrameNotifier.value--;
    }
  }

  void _nextFrame() {
    if (_frames.isEmpty) return;
    _stopSharing();
    if (_currentFrameNotifier.value < _frames.length - 1) {
      _currentFrameNotifier.value++;
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final screenSize = MediaQuery.of(context).size;
    final qrBoxSize = (screenSize.width * 0.76).clamp(240.0, 360.0);

    return Scaffold(
      backgroundColor: const Color(0xFF121212),
      appBar: AppBar(
        backgroundColor: const Color(0xFF1A1A1A),
        foregroundColor: Colors.white,
        elevation: 0,
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Binary QR Beam (No Base64)',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            Text(
              '8-Bit Byte Mode • Direct raw chunks',
              style: TextStyle(fontSize: 12, color: Colors.cyanAccent),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.photo_library_outlined),
            tooltip: 'Choose photo',
            onPressed: _pickImage,
          ),
        ],
      ),
      body: SafeArea(
        child: _selectedImage == null
            ? _buildNoImagePlaceholder()
            : SingleChildScrollView(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    _buildFileInfoCard(),
                    const SizedBox(height: 14),

                    ValueListenableBuilder<int>(
                      valueListenable: _currentFrameNotifier,
                      builder: (context, frameIdx, child) {
                        return _buildLargeQrCard(qrBoxSize, frameIdx);
                      },
                    ),
                    const SizedBox(height: 12),

                    ValueListenableBuilder<int>(
                      valueListenable: _currentFrameNotifier,
                      builder: (context, frameIdx, child) {
                        return _buildProgressSection(frameIdx);
                      },
                    ),
                    const SizedBox(height: 14),

                    _buildSettingsSection(),
                    const SizedBox(height: 80),
                  ],
                ),
              ),
      ),
      bottomNavigationBar:
          _selectedImage != null ? _buildBottomStickyBar() : null,
    );
  }

  Widget _buildNoImagePlaceholder() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(28),
              decoration: BoxDecoration(
                color: Colors.cyanAccent.withAlpha(25),
                shape: BoxShape.circle,
                border:
                    Border.all(color: Colors.cyanAccent.withAlpha(80), width: 2),
              ),
              child: const Icon(
                Icons.memory_rounded,
                size: 72,
                color: Colors.cyanAccent,
              ),
            ),
            const SizedBox(height: 24),
            const Text(
              'Direct Binary QR Streaming',
              style: TextStyle(
                color: Colors.white,
                fontSize: 22,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'Select a photo. Slices the image directly into raw 8-bit binary QR byte packets with 0% Base64 overhead for smaller, cleaner QR codes.',
              textAlign: TextAlign.center,
              style:
                  TextStyle(color: Colors.white70, fontSize: 14, height: 1.4),
            ),
            const SizedBox(height: 32),
            ElevatedButton.icon(
              onPressed: _pickImage,
              icon: const Icon(Icons.photo_library, color: Colors.black),
              label: const Text(
                'Choose from Gallery',
                style: TextStyle(
                  color: Colors.black,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.cyanAccent,
                padding:
                    const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                elevation: 4,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFileInfoCard() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: _imageBytes != null
                    ? Image.memory(
                        _imageBytes!,
                        width: 48,
                        height: 48,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                      )
                    : Container(
                        width: 48,
                        height: 48,
                        color: Colors.white10,
                        child: const Icon(Icons.image, color: Colors.white),
                      ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${_formatBytes(_fileSizeBytes)} • ${_frames.isNotEmpty ? _frames.length - 1 : 0} binary chunks',
                      style:
                          const TextStyle(color: Colors.white60, fontSize: 12),
                    ),
                  ],
                ),
              ),
              OutlinedButton.icon(
                onPressed: _pickImage,
                icon: const Icon(Icons.swap_horiz, size: 16),
                label: const Text('Change'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.cyanAccent,
                  side: const BorderSide(color: Colors.cyanAccent),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          const Divider(color: Colors.white12, height: 1),
          const SizedBox(height: 8),
          Row(
            children: [
              const Icon(Icons.fingerprint, size: 18, color: Colors.cyanAccent),
              const SizedBox(width: 6),
              const Text(
                'SHA-256: ',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Expanded(
                child: Text(
                  _checksumSha256 ?? '',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.cyanAccent,
                    fontSize: 11,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.copy, size: 16, color: Colors.white60),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                tooltip: 'Copy Checksum',
                onPressed: () {
                  if (_checksumSha256 != null) {
                    Clipboard.setData(ClipboardData(text: _checksumSha256!));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Checksum copied to clipboard!'),
                        duration: Duration(seconds: 1),
                      ),
                    );
                  }
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLargeQrCard(double qrBoxSize, int frameIndex) {
    if (_frames.isEmpty || frameIndex >= _frames.length) {
      return const SizedBox.shrink();
    }

    final currentFrame = _frames[frameIndex];
    final isFinished = !_isSharing && frameIndex == _frames.length - 1;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: isFinished
              ? Colors.cyanAccent
              : (_isSharing
                  ? Colors.cyanAccent.withAlpha(180)
                  : Colors.white12),
          width: (_isSharing || isFinished) ? 2 : 1,
        ),
        boxShadow: [
          if (_isSharing || isFinished)
            BoxShadow(
              color: Colors.cyanAccent.withAlpha(isFinished ? 70 : 50),
              blurRadius: 20,
              spreadRadius: 2,
            ),
        ],
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: isFinished
                      ? Colors.cyan.withAlpha(50)
                      : (currentFrame.isHeader
                          ? Colors.amber.withAlpha(40)
                          : Colors.cyanAccent.withAlpha(40)),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isFinished
                        ? Colors.cyanAccent
                        : (currentFrame.isHeader
                            ? Colors.amber
                            : Colors.cyanAccent),
                    width: 1,
                  ),
                ),
                child: Text(
                  isFinished
                      ? 'BINARY TRANSFER COMPLETE'
                      : (currentFrame.isHeader
                          ? 'BINARY HEADER'
                          : 'RAW CHUNK (NO BASE64)'),
                  style: TextStyle(
                    color: isFinished
                        ? Colors.cyanAccent
                        : (currentFrame.isHeader
                            ? Colors.amber
                            : Colors.cyanAccent),
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Text(
                'Frame ${frameIndex + 1} / ${_frames.length}',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          Container(
            width: qrBoxSize,
            height: qrBoxSize,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(18),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withAlpha(120),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Center(
              child: QrImageView.withQr(
                key: ValueKey(frameIndex),
                qr: currentFrame.qrCode,
                backgroundColor: Colors.white,
                padding: EdgeInsets.zero,
                eyeStyle: const QrEyeStyle(
                  eyeShape: QrEyeShape.square,
                  color: Colors.black,
                ),
                dataModuleStyle: const QrDataModuleStyle(
                  dataModuleShape: QrDataModuleShape.square,
                  color: Colors.black,
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),

          Text(
            currentFrame.title,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProgressSection(int frameIndex) {
    if (_frames.isEmpty) return const SizedBox.shrink();

    final progress = (frameIndex + 1) / _frames.length;
    final isDone = frameIndex == _frames.length - 1;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back_ios, size: 16),
                color: Colors.white70,
                tooltip: 'Previous Chunk',
                onPressed: frameIndex > 0 ? _previousFrame : null,
              ),
              Expanded(
                child: Column(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: LinearProgressIndicator(
                        value: progress,
                        minHeight: 8,
                        backgroundColor: Colors.white12,
                        valueColor: AlwaysStoppedAnimation<Color>(
                          isDone
                              ? Colors.cyanAccent
                              : (_isSharing
                                  ? Colors.cyanAccent
                                  : Colors.white60),
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      isDone
                          ? '100% Transmitted (${_frames.length}/${_frames.length})'
                          : '${(progress * 100).toInt()}% Transmitted (${frameIndex + 1}/${_frames.length})',
                      style: TextStyle(
                        color: isDone ? Colors.cyanAccent : Colors.white54,
                        fontSize: 11,
                        fontWeight:
                            isDone ? FontWeight.bold : FontWeight.normal,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.arrow_forward_ios, size: 16),
                color: Colors.white70,
                tooltip: 'Next Chunk',
                onPressed:
                    frameIndex < _frames.length - 1 ? _nextFrame : null,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSettingsSection() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.tune, size: 16, color: Colors.cyanAccent),
              SizedBox(width: 8),
              Text(
                'Direct Binary Settings',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Speed / Interval:',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
              DropdownButton<int>(
                value: _frameIntervalMs,
                dropdownColor: const Color(0xFF2A2A2A),
                style:
                    const TextStyle(color: Colors.cyanAccent, fontSize: 12),
                underline: const SizedBox(),
                items: const [
                  DropdownMenuItem(value: 150, child: Text('Blazing (150ms)')),
                  DropdownMenuItem(value: 250, child: Text('Fast (250ms)')),
                  DropdownMenuItem(value: 350, child: Text('Normal (350ms)')),
                  DropdownMenuItem(value: 500, child: Text('Steady (500ms)')),
                ],
                onChanged: (val) {
                  if (val != null) {
                    setState(() {
                      _frameIntervalMs = val;
                    });
                    if (_isSharing) {
                      _startSharing();
                    }
                  }
                },
              ),
            ],
          ),

          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Raw Chunk Size:',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
              DropdownButton<int>(
                value: _chunkSize,
                dropdownColor: const Color(0xFF2A2A2A),
                style:
                    const TextStyle(color: Colors.cyanAccent, fontSize: 12),
                underline: const SizedBox(),
                items: const [
                  DropdownMenuItem(
                      value: 180, child: Text('180 Raw Bytes (Smallest QR)')),
                  DropdownMenuItem(
                      value: 250, child: Text('250 Raw Bytes (Recommended)')),
                  DropdownMenuItem(
                      value: 400, child: Text('400 Raw Bytes (Fewer Chunks)')),
                ],
                onChanged: (val) {
                  if (val != null) {
                    _stopSharing();
                    setState(() {
                      _chunkSize = val;
                    });
                    _generateBinaryFrames();
                  }
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBottomStickyBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E1E),
        border: const Border(top: BorderSide(color: Colors.white12, width: 1)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withAlpha(150),
            blurRadius: 16,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: ValueListenableBuilder<int>(
          valueListenable: _currentFrameNotifier,
          builder: (context, frameIdx, child) {
            final isAtEnd =
                _frames.isNotEmpty && frameIdx >= _frames.length - 1;
            final isAtStart = frameIdx == 0;

            String buttonText;
            IconData buttonIcon;
            Color buttonColor;

            if (_isSharing) {
              buttonText = 'Pause Binary Sharing';
              buttonIcon = Icons.pause_circle_filled;
              buttonColor = Colors.amber;
            } else if (isAtEnd) {
              buttonText = 'Restart Binary Sharing';
              buttonIcon = Icons.replay_circle_filled;
              buttonColor = Colors.cyanAccent;
            } else if (!isAtStart) {
              buttonText = 'Resume Binary Sharing';
              buttonIcon = Icons.play_circle_fill;
              buttonColor = Colors.cyanAccent;
            } else {
              buttonText = 'Start Binary Sharing';
              buttonIcon = Icons.play_circle_fill;
              buttonColor = Colors.cyanAccent;
            }

            return Row(
              children: [
                IconButton.filledTonal(
                  onPressed: () {
                    _stopSharing();
                    _currentFrameNotifier.value = 0;
                  },
                  icon: const Icon(Icons.replay),
                  tooltip: 'Reset to Frame 1',
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.white12,
                    foregroundColor: Colors.white,
                  ),
                ),
                const SizedBox(width: 12),

                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: _toggleSharing,
                    icon: Icon(
                      buttonIcon,
                      color: Colors.black,
                      size: 24,
                    ),
                    label: Text(
                      buttonText,
                      style: const TextStyle(
                        color: Colors.black,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: buttonColor,
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      elevation: 6,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
