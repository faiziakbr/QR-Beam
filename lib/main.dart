import 'package:flutter/material.dart';
import 'package:qr_beam/binary_qr_scanner_screen.dart';
import 'package:qr_beam/binary_qr_share_screen.dart';
import 'package:qr_beam/qr_scanner_screen.dart';
import 'package:qr_beam/qr_share_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'QR Beam',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF121212),
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.greenAccent,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const MainNavigationScreen(),
    );
  }
}

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

class _MainNavigationScreenState extends State<MainNavigationScreen> {
  int _currentIndex = 1; // Default to Beam Photo

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _currentIndex,
        children: [
          QrScannerScreen(isActive: _currentIndex == 0),
          QrShareScreen(isActive: _currentIndex == 1),
          BinaryQrScannerScreen(isActive: _currentIndex == 2),
          BinaryQrShareScreen(isActive: _currentIndex == 3),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        backgroundColor: const Color(0xFF1A1A1A),
        indicatorColor: _currentIndex >= 2
            ? Colors.cyanAccent.withAlpha(50)
            : Colors.greenAccent.withAlpha(50),
        onDestinationSelected: (index) {
          setState(() {
            _currentIndex = index;
          });
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.qr_code_scanner),
            selectedIcon:
                Icon(Icons.qr_code_scanner, color: Colors.greenAccent),
            label: 'Scan (B64)',
          ),
          NavigationDestination(
            icon: Icon(Icons.send_rounded),
            selectedIcon: Icon(Icons.send_rounded, color: Colors.greenAccent),
            label: 'Beam (B64)',
          ),
          NavigationDestination(
            icon: Icon(Icons.document_scanner),
            selectedIcon:
                Icon(Icons.document_scanner, color: Colors.cyanAccent),
            label: 'Scan (Raw Bin)',
          ),
          NavigationDestination(
            icon: Icon(Icons.memory_rounded),
            selectedIcon:
                Icon(Icons.memory_rounded, color: Colors.cyanAccent),
            label: 'Beam (Raw Bin)',
          ),
        ],
      ),
    );
  }
}