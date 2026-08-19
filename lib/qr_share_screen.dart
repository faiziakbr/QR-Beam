import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:qr/qr.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Precomputed QR frame containing both payload and pre-compiled QrCode
class QrFrame {
  final String title;
  final String payload;
  final int index;
  final int totalFrames;
  final bool isHeader;
  final QrCode qrCode;

  QrFrame({
    required this.title,
    required this.payload,
    required this.index,
    required this.totalFrames,
    required this.qrCode,
    this.isHeader = false,
  });
}

class QrShareScreen extends StatefulWidget {
  final bool isActive;

  const QrShareScreen({
    super.key,
    this.isActive = true,
  });

  @override
  State<QrShareScreen> createState() => _QrShareScreenState();
}

class _QrShareScreenState extends State<QrShareScreen> {
  final ImagePicker _picker = ImagePicker();

  // Selected image state
  XFile? _selectedImage;
  Uint8List? _imageBytes;
  String? _checksumSha256;
  String? _checksumShort;
  int _fileSizeBytes = 0;
  String _fileName = '';

  // Chunking and transmission state
  int _chunkSize = 200; // Raw bytes per chunk to keep QR code uncluttered and clean
  int _frameIntervalMs = 350; // Frame interval in milliseconds
  List<QrFrame> _frames = [];
  final ValueNotifier<int> _currentFrameNotifier = ValueNotifier<int>(0);
  bool _isSharing = false;
  Timer? _transmissionTimer;

  @override
  void didUpdateWidget(covariant QrShareScreen oldWidget) {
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
      final checksum = digest.toString();
      final shortChecksum = checksum.substring(0, 8);

      setState(() {
        _selectedImage = image;
        _imageBytes = bytes;
        _fileSizeBytes = bytes.length;
        _fileName = image.name;
        _checksumSha256 = checksum;
        _checksumShort = shortChecksum;
        _currentFrameNotifier.value = 0;
      });

      _generateFrames();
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

  void _generateFrames() {
    if (_imageBytes == null || _checksumSha256 == null) return;

    final bytes = _imageBytes!;
    final totalBytes = bytes.length;
    final totalChunks = (totalBytes / _chunkSize).ceil();
    final List<QrFrame> frames = [];

    // Frame 0: Metadata / Header Frame
    final headerPayload =
        'QB:META|$_checksumSha256|$totalChunks|$totalBytes|$_fileName';
    final headerQr = QrCode.fromData(
      data: headerPayload,
      errorCorrectLevel: QrErrorCorrectLevel.L,
    );

    frames.add(
      QrFrame(
        title: 'Metadata Header (Checksum & Info)',
        payload: headerPayload,
        index: 0,
        totalFrames: totalChunks + 1,
        qrCode: headerQr,
        isHeader: true,
      ),
    );

    // Frames 1..N: Data chunk frames
    for (int i = 0; i < totalChunks; i++) {
      final start = i * _chunkSize;
      final end =
          (start + _chunkSize < totalBytes) ? start + _chunkSize : totalBytes;
      final chunkSlice = bytes.sublist(start, end);
      final base64Chunk = base64Encode(chunkSlice);

      final chunkPayload =
          'QB:CHUNK|$_checksumShort|$i|$totalChunks|$base64Chunk';
      final chunkQr = QrCode.fromData(
        data: chunkPayload,
        errorCorrectLevel: QrErrorCorrectLevel.L,
      );

      frames.add(
        QrFrame(
          title: 'Chunk ${i + 1} of $totalChunks',
          payload: chunkPayload,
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

    // If currently at the last frame, start over from the beginning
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

        // Advance to next frame if not at the end
        if (_currentFrameNotifier.value < _frames.length - 1) {
          _currentFrameNotifier.value++;
        } else {
          // Reached the end: Stop sharing completely
          _stopSharing();
          HapticFeedback.mediumImpact();

          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Row(
                  children: [
                    Icon(Icons.check_circle, color: Colors.greenAccent),
                    SizedBox(width: 8),
                    Text('Transfer complete! All chunks beamed.'),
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
              'Beam Photo via QR',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            Text(
              'Continuous QR chunk streaming',
              style: TextStyle(fontSize: 12, color: Colors.greenAccent),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.photo_library_outlined),
            tooltip: 'Choose another photo',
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
                    // File Info & Checksum Card (Static, doesn't rebuild on ticks)
                    _buildFileInfoCard(),
                    const SizedBox(height: 14),

                    // Large QR View Card (Lightweight listener rebuilds only this)
                    ValueListenableBuilder<int>(
                      valueListenable: _currentFrameNotifier,
                      builder: (context, frameIdx, child) {
                        return _buildLargeQrCard(qrBoxSize, frameIdx);
                      },
                    ),
                    const SizedBox(height: 12),

                    // Stream Progress Bar & Controls
                    ValueListenableBuilder<int>(
                      valueListenable: _currentFrameNotifier,
                      builder: (context, frameIdx, child) {
                        return _buildProgressSection(frameIdx);
                      },
                    ),
                    const SizedBox(height: 14),

                    // Transmission Speed & Chunk Size Settings
                    _buildSettingsSection(),
                    const SizedBox(height: 80), // Padding for bottom sticky bar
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
                color: Colors.greenAccent.withAlpha(25),
                shape: BoxShape.circle,
                border:
                    Border.all(color: Colors.greenAccent.withAlpha(80), width: 2),
              ),
              child: const Icon(
                Icons.add_photo_alternate_rounded,
                size: 72,
                color: Colors.greenAccent,
              ),
            ),
            const SizedBox(height: 24),
            const Text(
              'Select a Photo to Beam',
              style: TextStyle(
                color: Colors.white,
                fontSize: 22,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'Pick an image from your gallery. It will be checksummed and sliced into lightweight QR chunks that update continuously.',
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
                backgroundColor: Colors.greenAccent,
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
                      '${_formatBytes(_fileSizeBytes)} • ${_frames.isNotEmpty ? _frames.length - 1 : 0} chunks',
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
                  foregroundColor: Colors.greenAccent,
                  side: const BorderSide(color: Colors.greenAccent),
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
          // Checksum row
          Row(
            children: [
              const Icon(Icons.fingerprint,
                  size: 18, color: Colors.greenAccent),
              const SizedBox(width: 6),
              const Text(
                'SHA-256 Checksum: ',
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
                    color: Colors.greenAccent,
                    fontSize: 11,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.copy, size: 16, color: Colors.white60),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                tooltip: 'Copy Full Checksum',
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
              ? Colors.greenAccent
              : (_isSharing
                  ? Colors.greenAccent.withAlpha(180)
                  : Colors.white12),
          width: (_isSharing || isFinished) ? 2 : 1,
        ),
        boxShadow: [
          if (_isSharing || isFinished)
            BoxShadow(
              color: Colors.greenAccent.withAlpha(isFinished ? 70 : 50),
              blurRadius: 20,
              spreadRadius: 2,
            ),
        ],
      ),
      child: Column(
        children: [
          // Frame Title / Header Chip
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: isFinished
                      ? Colors.green.withAlpha(50)
                      : (currentFrame.isHeader
                          ? Colors.amber.withAlpha(40)
                          : Colors.greenAccent.withAlpha(40)),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isFinished
                        ? Colors.greenAccent
                        : (currentFrame.isHeader
                            ? Colors.amber
                            : Colors.greenAccent),
                    width: 1,
                  ),
                ),
                child: Text(
                  isFinished
                      ? 'TRANSFER COMPLETE'
                      : (currentFrame.isHeader
                          ? 'HEADER FRAME'
                          : 'DATA CHUNK'),
                  style: TextStyle(
                    color: isFinished
                        ? Colors.greenAccent
                        : (currentFrame.isHeader
                            ? Colors.amber
                            : Colors.greenAccent),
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

          // High Contrast White Card with Pre-compiled Instant Qr Code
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

          // Payload details line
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
                              ? Colors.greenAccent
                              : (_isSharing
                                  ? Colors.greenAccent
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
                        color: isDone ? Colors.greenAccent : Colors.white54,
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
              Icon(Icons.tune, size: 16, color: Colors.greenAccent),
              SizedBox(width: 8),
              Text(
                'Beam Parameters',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Speed selector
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
                    const TextStyle(color: Colors.greenAccent, fontSize: 12),
                underline: const SizedBox(),
                items: const [
                  DropdownMenuItem(value: 200, child: Text('Fast (200ms)')),
                  DropdownMenuItem(value: 350, child: Text('Normal (350ms)')),
                  DropdownMenuItem(value: 500, child: Text('Steady (500ms)')),
                  DropdownMenuItem(value: 800, child: Text('Slow (800ms)')),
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

          // Chunk Size selector (keeps QR clutter-free)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'Chunk Density:',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
              DropdownButton<int>(
                value: _chunkSize,
                dropdownColor: const Color(0xFF2A2A2A),
                style:
                    const TextStyle(color: Colors.greenAccent, fontSize: 12),
                underline: const SizedBox(),
                items: const [
                  DropdownMenuItem(
                      value: 128, child: Text('128 Bytes (Cleanest QR)')),
                  DropdownMenuItem(
                      value: 200, child: Text('200 Bytes (Optimal)')),
                  DropdownMenuItem(
                      value: 350, child: Text('350 Bytes (Fewer Chunks)')),
                ],
                onChanged: (val) {
                  if (val != null) {
                    _stopSharing();
                    setState(() {
                      _chunkSize = val;
                    });
                    _generateFrames();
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
              buttonText = 'Pause File Sharing';
              buttonIcon = Icons.pause_circle_filled;
              buttonColor = Colors.amber;
            } else if (isAtEnd) {
              buttonText = 'Restart File Sharing';
              buttonIcon = Icons.replay_circle_filled;
              buttonColor = Colors.greenAccent;
            } else if (!isAtStart) {
              buttonText = 'Resume File Sharing';
              buttonIcon = Icons.play_circle_fill;
              buttonColor = Colors.greenAccent;
            } else {
              buttonText = 'Start File Sharing';
              buttonIcon = Icons.play_circle_fill;
              buttonColor = Colors.greenAccent;
            }

            return Row(
              children: [
                // Frame reset / restart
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

                // Main Start / Pause / Resume / Restart button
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
