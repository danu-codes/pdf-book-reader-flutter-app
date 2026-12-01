import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pdfrx/pdfrx.dart';

import '../models/book_model.dart';
import 'storage_service.dart';

class PdfScannerService {
  final StorageService _storageService = StorageService();

  /// Opens Android's file picker and links directly to the original PDF file
  /// on device storage without creating duplicate copies in the File Manager.
  Future<List<BookModel>> pickPdfsFromFileManager() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
      allowMultiple: true,
    );

    if (result == null || result.files.isEmpty) return [];

    final savedMap = await _storageService.getLibraryMap();
    final newlyAdded = <BookModel>[];
    final returnedBooks = <BookModel>[];
    final supportDir = await getApplicationSupportDirectory();

    for (final picked in result.files) {
      final rawPath = picked.path;
      if (rawPath == null) continue;

      final sourceFile = File(rawPath);
      if (!await sourceFile.exists()) continue;

      final expectedSize = await sourceFile.length();
      final fileName = p.basename(rawPath);

      String? finalPath = await _resolveOriginalPhonePath(
        rawPath: rawPath,
        fileName: fileName,
        expectedSize: expectedSize,
      );

      if (finalPath != null) {
        // Delete Android's temporary cache copy so zero extra storage is used
        if (rawPath != finalPath && rawPath.contains('/cache/')) {
          try {
            await sourceFile.delete();
          } catch (_) {}
        }
      } else {
        // Only if the PDF came from a cloud provider with no local file on phone,
        // store it inside hidden internal app storage (never in File Manager).
        final cloudDir = Directory(p.join(supportDir.path, 'cloud_pdfs'));
        if (!await cloudDir.exists()) {
          await cloudDir.create(recursive: true);
        }
        final destPath = p.join(cloudDir.path, fileName);
        final destFile = File(destPath);
        if (!await destFile.exists()) {
          await sourceFile.copy(destPath);
        }
        if (rawPath.contains('/cache/')) {
          try {
            await sourceFile.delete();
          } catch (_) {}
        }
        finalPath = destPath;
      }

      if (!await File(finalPath).exists()) continue;

      // Already imported -> return existing book without duplicating
      if (savedMap.containsKey(finalPath)) {
        returnedBooks.add(savedMap[finalPath]!);
        continue;
      }

      final stat = await File(finalPath).stat();
      final book = BookModel(
        filePath: finalPath,
        title: p.basenameWithoutExtension(finalPath),
        fileSizeBytes: stat.size,
      );
      savedMap[finalPath] = book;
      newlyAdded.add(book);
      returnedBooks.add(book);
    }

    if (newlyAdded.isNotEmpty) {
      await _storageService.addBooksToLibrary(newlyAdded);
    }

    return returnedBooks;
  }

  /// Resolves the original file path on /storage/emulated/0 without copying.
  Future<String?> _resolveOriginalPhonePath({
    required String rawPath,
    required String fileName,
    required int expectedSize,
  }) async {
    if (!rawPath.contains('/cache/') && await File(rawPath).exists()) {
      return rawPath;
    }

    return findFileOnSharedStorage(
      fileName: fileName,
      expectedSize: expectedSize,
    );
  }

  /// Finds an existing PDF on /storage/emulated/0 by exact filename & byte size.
  static Future<String?> findFileOnSharedStorage({
    required String fileName,
    required int expectedSize,
  }) async {
    const rootPath = '/storage/emulated/0';
    final rootDir = Directory(rootPath);
    if (!await rootDir.exists()) return null;

    final prioritySubdirs = [
      '$rootPath/Download',
      '$rootPath/Documents',
      '$rootPath/Books',
      '$rootPath/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Documents',
      '$rootPath/WhatsApp/Media/WhatsApp Documents',
      '$rootPath/Telegram/Telegram Documents',
    ];

    for (final dirPath in prioritySubdirs) {
      final match = await _searchDirectoryForExactFile(
        Directory(dirPath),
        fileName: fileName,
        expectedSize: expectedSize,
      );
      if (match != null) return match;
    }

    try {
      await for (final entity in rootDir.list(followLinks: false)) {
        if (entity is Directory) {
          final name = p.basename(entity.path);
          if (name == 'Android' || name.startsWith('.')) continue;
          final match = await _searchDirectoryForExactFile(
            entity,
            fileName: fileName,
            expectedSize: expectedSize,
          );
          if (match != null) return match;
        }
      }
    } catch (_) {}

    return null;
  }

  static Future<String?> _searchDirectoryForExactFile(
    Directory dir, {
    required String fileName,
    required int expectedSize,
  }) async {
    try {
      if (!await dir.exists()) return null;
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File && p.basename(entity.path) == fileName) {
          if (entity.path.contains('LuminaReaderBackup')) continue;
          final stat = await entity.stat();
          if (stat.size == expectedSize) {
            return entity.path;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Safe 32-bit FNV-1a hash (avoids 64-bit signed literal overflow in Dart).
  String _stablePathHash(String input) {
    var hash = 0x811c9dc5;
    for (final codeUnit in input.codeUnits) {
      hash ^= codeUnit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  /// Renders Page 1 into persistent App Support storage with a solid white paper
  /// background so Clear Cache keeps covers intact and text is always crisp.
  Future<String?> generateCoverThumbnail(BookModel book) async {
    if (book.thumbnailPath != null &&
        await File(book.thumbnailPath!).exists()) {
      return book.thumbnailPath;
    }

    try {
      final supportDir = await getApplicationSupportDirectory();
      final coversDir = Directory(p.join(supportDir.path, 'book_covers'));
      if (!await coversDir.exists()) {
        await coversDir.create(recursive: true);
      }

      final safeName = '${_stablePathHash(book.filePath)}.png';
      final outPath = p.join(coversDir.path, safeName);
      final outFile = File(outPath);

      if (await outFile.exists() && await outFile.length() > 0) {
        book.thumbnailPath = outPath;
        await _storageService.saveBookProgress(book, immediate: true);
        return outPath;
      }

      final doc = await PdfDocument.openFile(book.filePath);
      try {
        if (doc.pages.isEmpty) return null;
        final page = doc.pages.first;
        const targetWidth = 220.0;
        final scale = targetWidth / page.width;
        final targetHeight = (page.height * scale).round();

        final pdfImage = await page.render(
          width: targetWidth.round(),
          height: targetHeight,
          backgroundColor: 0xFFFFFFFF,
        );
        if (pdfImage == null) return null;

        final uiImage = await pdfImage.createImage();
        pdfImage.dispose();

        final byteData = await uiImage.toByteData(
          format: ui.ImageByteFormat.png,
        );
        uiImage.dispose();

        if (byteData != null) {
          await outFile.writeAsBytes(
            byteData.buffer.asUint8List(),
            flush: true,
          );
          book.thumbnailPath = outPath;
          if (book.totalPages == 0) {
            book.totalPages = doc.pages.length;
          }
          await _storageService.saveBookProgress(book, immediate: true);
          return outPath;
        }
      } finally {
        await doc.dispose();
      }
    } catch (_) {}
    return null;
  }
}
