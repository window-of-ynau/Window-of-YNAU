// Pure-Dart zero-dependency Markdown and Office Open XML (.docx) exporter.
// Includes a self-contained PKZIP 2.0 writer (IEEE 802.3 CRC-32 + raw DEFLATE)
// and a lightweight reader for verification and testing.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../l10n/paper_strings.dart';
import 'citation_engine.dart';
import 'paper_models.dart';

const int _zipLocalHeaderSig = 0x04034b50;
const int _zipCentralHeaderSig = 0x02014b50;
const int _zipEocdSig = 0x06054b50;
const int _zipMethodStore = 0;
const int _zipMethodDeflate = 8;
const int _zipUtf8Flag = 0x0800;
const int _zipVersion20 = 20;
// Deterministic DOS date/time: 2025-01-01 00:00:00.
const int _zipDosTime = 0x0000;
const int _zipDosDate = 0x5A21;

final RegExp _invalidXmlControlChars = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]');
final RegExp _inlineFormatPattern = RegExp(r'\*\*([^*]+)\*\*|\*([^*]+)\*');

/// Pure-Dart PKZIP 2.0 archive builder with IEEE 802.3 CRC-32 and raw DEFLATE compression.
class ZipArchiveBuilder {
  final List<_ZipEntryInput> _entries = <_ZipEntryInput>[];

  static final List<int> _crc32Table = _buildCrc32Table();

  /// Computes standard IEEE 802.3 CRC-32 checksum.
  static int crc32(Uint8List data) {
    int crc = 0xFFFFFFFF;
    for (int i = 0; i < data.length; i++) {
      final int tableIndex = (crc ^ data[i]) & 0xFF;
      crc = ((crc >>> 8) ^ _crc32Table[tableIndex]) & 0xFFFFFFFF;
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  static List<int> _buildCrc32Table() {
    final List<int> table = List<int>.filled(256, 0);
    for (int i = 0; i < 256; i++) {
      int c = i;
      for (int k = 0; k < 8; k++) {
        if ((c & 1) != 0) {
          c = 0xEDB88320 ^ (c >>> 1);
        } else {
          c = c >>> 1;
        }
      }
      table[i] = c & 0xFFFFFFFF;
    }
    return table;
  }

  /// Adds a UTF-8 text file entry to the archive.
  void addText(String path, String content) {
    addBytes(path, Uint8List.fromList(utf8.encode(content)));
  }

  /// Adds raw bytes to the archive under [path] (using `/` separators).
  void addBytes(String path, Uint8List data) {
    final String normalizedPath = path.replaceAll('\\', '/');
    if (normalizedPath.isEmpty) {
      throw ArgumentError.value(path, 'path', 'ZIP entry path must not be empty');
    }
    _entries.add(_ZipEntryInput(name: normalizedPath, data: data));
  }

  /// Encodes all added entries into a valid PKZIP 2.0 byte buffer.
  Uint8List build() {
    final BytesBuilder archive = BytesBuilder(copy: false);
    final List<_CentralDirRecord> centralRecords = <_CentralDirRecord>[];
    final ZLibEncoder rawDeflater = ZLibEncoder(raw: true);

    for (final _ZipEntryInput entry in _entries) {
      final Uint8List nameBytes = Uint8List.fromList(utf8.encode(entry.name));
      final int uncompressedSize = entry.data.length;
      final int checksum = crc32(entry.data);

      int method = _zipMethodStore;
      Uint8List payload = entry.data;
      if (entry.data.isNotEmpty) {
        final Uint8List deflated =
            Uint8List.fromList(rawDeflater.convert(entry.data));
        if (deflated.length < entry.data.length) {
          method = _zipMethodDeflate;
          payload = deflated;
        }
      }
      final int compressedSize = payload.length;
      final int localOffset = archive.length;

      // Local File Header (30 bytes + filename).
      final ByteData localHeader = ByteData(30);
      localHeader.setUint32(0, _zipLocalHeaderSig, Endian.little);
      localHeader.setUint16(4, _zipVersion20, Endian.little);
      localHeader.setUint16(6, _zipUtf8Flag, Endian.little);
      localHeader.setUint16(8, method, Endian.little);
      localHeader.setUint16(10, _zipDosTime, Endian.little);
      localHeader.setUint16(12, _zipDosDate, Endian.little);
      localHeader.setUint32(14, checksum, Endian.little);
      localHeader.setUint32(18, compressedSize, Endian.little);
      localHeader.setUint32(22, uncompressedSize, Endian.little);
      localHeader.setUint16(26, nameBytes.length, Endian.little);
      localHeader.setUint16(28, 0, Endian.little); // extra length

      archive.add(localHeader.buffer.asUint8List());
      archive.add(nameBytes);
      archive.add(payload);

      centralRecords.add(
        _CentralDirRecord(
          nameBytes: nameBytes,
          method: method,
          crc32: checksum,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          localHeaderOffset: localOffset,
        ),
      );
    }

    final int centralDirOffset = archive.length;

    for (final _CentralDirRecord rec in centralRecords) {
      // Central Directory Header (46 bytes + filename).
      final ByteData centralHeader = ByteData(46);
      centralHeader.setUint32(0, _zipCentralHeaderSig, Endian.little);
      centralHeader.setUint16(4, _zipVersion20, Endian.little); // made by
      centralHeader.setUint16(6, _zipVersion20, Endian.little); // needed
      centralHeader.setUint16(8, _zipUtf8Flag, Endian.little);
      centralHeader.setUint16(10, rec.method, Endian.little);
      centralHeader.setUint16(12, _zipDosTime, Endian.little);
      centralHeader.setUint16(14, _zipDosDate, Endian.little);
      centralHeader.setUint32(16, rec.crc32, Endian.little);
      centralHeader.setUint32(20, rec.compressedSize, Endian.little);
      centralHeader.setUint32(24, rec.uncompressedSize, Endian.little);
      centralHeader.setUint16(28, rec.nameBytes.length, Endian.little);
      centralHeader.setUint16(30, 0, Endian.little); // extra length
      centralHeader.setUint16(32, 0, Endian.little); // comment length
      centralHeader.setUint16(34, 0, Endian.little); // disk number start
      centralHeader.setUint16(36, 0, Endian.little); // internal file attrs
      centralHeader.setUint32(38, 0, Endian.little); // external file attrs
      centralHeader.setUint32(42, rec.localHeaderOffset, Endian.little);

      archive.add(centralHeader.buffer.asUint8List());
      archive.add(rec.nameBytes);
    }

    final int centralDirSize = archive.length - centralDirOffset;

    // End of Central Directory Record (22 bytes).
    final ByteData eocd = ByteData(22);
    eocd.setUint32(0, _zipEocdSig, Endian.little);
    eocd.setUint16(4, 0, Endian.little); // disk number
    eocd.setUint16(6, 0, Endian.little); // start disk
    eocd.setUint16(8, centralRecords.length, Endian.little);
    eocd.setUint16(10, centralRecords.length, Endian.little);
    eocd.setUint32(12, centralDirSize, Endian.little);
    eocd.setUint32(16, centralDirOffset, Endian.little);
    eocd.setUint16(20, 0, Endian.little); // comment length
    archive.add(eocd.buffer.asUint8List());

    return archive.takeBytes();
  }
}

/// Lightweight PKZIP 2.0 verifier & extractor supporting STORE (0) and DEFLATE (8).
class ZipArchiveReader {
  const ZipArchiveReader._();

  /// Parses [zipBytes], verifies Central Directory, Local Headers, and CRC-32 checksums,
  /// and returns a map of `entryPath -> uncompressed bytes`.
  static Map<String, Uint8List> extractAll(Uint8List zipBytes) {
    if (zipBytes.length < 22) {
      throw const FormatException('ZIP buffer too small');
    }
    final ByteData view = ByteData.sublistView(zipBytes);

    // Locate End of Central Directory signature scanning backwards.
    int eocdOffset = -1;
    final int minOffset =
        zipBytes.length - 22 - 65535 < 0 ? 0 : zipBytes.length - 22 - 65535;
    for (int i = zipBytes.length - 22; i >= minOffset; i--) {
      if (view.getUint32(i, Endian.little) == _zipEocdSig) {
        eocdOffset = i;
        break;
      }
    }
    if (eocdOffset < 0) {
      throw const FormatException('Missing ZIP End of Central Directory record');
    }

    final int totalEntries = view.getUint16(eocdOffset + 10, Endian.little);
    final int centralDirSize = view.getUint32(eocdOffset + 12, Endian.little);
    final int centralDirOffset = view.getUint32(eocdOffset + 16, Endian.little);
    if (centralDirOffset + centralDirSize > eocdOffset) {
      throw const FormatException('Invalid ZIP Central Directory bounds');
    }

    final ZLibDecoder rawInflater = ZLibDecoder(raw: true);
    final Map<String, Uint8List> files = <String, Uint8List>{};
    int cursor = centralDirOffset;

    for (int i = 0; i < totalEntries; i++) {
      if (cursor + 46 > centralDirOffset + centralDirSize) {
        throw const FormatException('Truncated ZIP Central Directory entry');
      }
      final int sig = view.getUint32(cursor, Endian.little);
      if (sig != _zipCentralHeaderSig) {
        throw const FormatException('Invalid Central Directory signature');
      }
      final int method = view.getUint16(cursor + 10, Endian.little);
      final int expectedCrc = view.getUint32(cursor + 16, Endian.little);
      final int compressedSize = view.getUint32(cursor + 20, Endian.little);
      final int uncompressedSize = view.getUint32(cursor + 24, Endian.little);
      final int nameLen = view.getUint16(cursor + 28, Endian.little);
      final int extraLen = view.getUint16(cursor + 30, Endian.little);
      final int commentLen = view.getUint16(cursor + 32, Endian.little);
      final int localOffset = view.getUint32(cursor + 42, Endian.little);

      final String name = utf8.decode(
        zipBytes.sublist(cursor + 46, cursor + 46 + nameLen),
      );
      cursor += 46 + nameLen + extraLen + commentLen;

      if (localOffset + 30 > zipBytes.length ||
          view.getUint32(localOffset, Endian.little) != _zipLocalHeaderSig) {
        throw FormatException('Invalid Local File Header for "$name"');
      }
      final int localNameLen = view.getUint16(localOffset + 26, Endian.little);
      final int localExtraLen = view.getUint16(localOffset + 28, Endian.little);
      final int dataStart = localOffset + 30 + localNameLen + localExtraLen;
      final int dataEnd = dataStart + compressedSize;
      if (dataEnd > zipBytes.length) {
        throw FormatException('Truncated payload for "$name"');
      }

      final Uint8List rawPayload = zipBytes.sublist(dataStart, dataEnd);
      Uint8List decoded;
      if (method == _zipMethodStore) {
        decoded = rawPayload;
      } else if (method == _zipMethodDeflate) {
        decoded = Uint8List.fromList(rawInflater.convert(rawPayload));
      } else {
        throw FormatException('Unsupported ZIP compression method $method');
      }

      if (decoded.length != uncompressedSize) {
        throw FormatException('Size mismatch for "$name"');
      }
      final int actualCrc = ZipArchiveBuilder.crc32(decoded);
      if (actualCrc != expectedCrc) {
        throw FormatException('CRC-32 mismatch for "$name"');
      }
      files[name] = decoded;
    }

    return files;
  }
}

class _ZipEntryInput {
  const _ZipEntryInput({required this.name, required this.data});

  final String name;
  final Uint8List data;
}

class _CentralDirRecord {
  const _CentralDirRecord({
    required this.nameBytes,
    required this.method,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
  });

  final Uint8List nameBytes;
  final int method;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;
}

/// Pure-Dart academic Markdown and Office Open XML (`.docx`) exporter.
class DocxExporter {
  const DocxExporter._();

  /// Renders verified Markdown with inline citations resolved and bibliography appended.
  static String exportMarkdown({
    required WritingProjectRecord project,
    required Map<String, PaperRecord> papersById,
    required List<WritingCitationRecord> citations,
    bool strictCitations = true,
  }) {
    return CitationValidator.renderVerifiedMarkdown(
      project,
      papersById,
      citations,
      strict: strictCitations,
      includeTitle: true,
    );
  }

  /// Writes verified Markdown to [target] (creating parent directories if needed).
  static Future<File> exportMarkdownFile(
    File target, {
    required WritingProjectRecord project,
    required Map<String, PaperRecord> papersById,
    required List<WritingCitationRecord> citations,
    bool strictCitations = true,
  }) async {
    final String markdown = exportMarkdown(
      project: project,
      papersById: papersById,
      citations: citations,
      strictCitations: strictCitations,
    );
    await target.parent.create(recursive: true);
    await target.writeAsString(markdown, flush: true);
    return target;
  }

  /// Builds valid Office Open XML `.docx` bytes from a writing project and verified citations.
  static Uint8List exportDocxBytes({
    required WritingProjectRecord project,
    required Map<String, PaperRecord> papersById,
    required List<WritingCitationRecord> citations,
    bool strictCitations = true,
  }) {
    final String verifiedMd = CitationValidator.renderVerifiedMarkdown(
      project,
      papersById,
      citations,
      strict: strictCitations,
      includeTitle: false,
    );

    final String documentXml = _buildDocumentXml(
      title: project.title.trim(),
      verifiedMarkdown: verifiedMd,
    );

    final ZipArchiveBuilder zip = ZipArchiveBuilder();
    zip.addText('[Content_Types].xml', _contentTypesXml);
    zip.addText('_rels/.rels', _rootRelsXml);
    zip.addText('word/_rels/document.xml.rels', _documentRelsXml);
    zip.addText('word/styles.xml', _stylesXml);
    zip.addText('word/document.xml', documentXml);
    return zip.build();
  }

  /// Writes valid Office Open XML `.docx` bytes to [target] (creating parent directories if needed).
  static Future<File> exportDocxFile(
    File target, {
    required WritingProjectRecord project,
    required Map<String, PaperRecord> papersById,
    required List<WritingCitationRecord> citations,
    bool strictCitations = true,
  }) async {
    final Uint8List bytes = exportDocxBytes(
      project: project,
      papersById: papersById,
      citations: citations,
      strictCitations: strictCitations,
    );
    await target.parent.create(recursive: true);
    await target.writeAsBytes(bytes, flush: true);
    return target;
  }

  /// Escapes XML special characters and strips invalid XML 1.0 control characters.
  static String escapeXml(String input) {
    final String sanitized = input.replaceAll(_invalidXmlControlChars, '');
    return sanitized
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  static String _buildDocumentXml({
    required String title,
    required String verifiedMarkdown,
  }) {
    final StringBuffer body = StringBuffer();

    if (title.isNotEmpty) {
      body.writeln(_paragraphXml(title, styleId: 'Title'));
    }

    final List<String> lines = verifiedMarkdown.replaceAll('\r\n', '\n').split('\n');
    bool inReferencesSection = false;
    final List<String> paragraphBuffer = <String>[];

    void flushParagraph() {
      if (paragraphBuffer.isEmpty) {
        return;
      }
      final String joined = paragraphBuffer.join(' ').trim();
      paragraphBuffer.clear();
      if (joined.isNotEmpty) {
        body.writeln(
          _paragraphXml(
            joined,
            styleId: inReferencesSection ? 'ReferenceEntry' : 'Normal',
          ),
        );
      }
    }

    for (final String rawLine in lines) {
      final String trimmed = rawLine.trim();
      if (trimmed.isEmpty) {
        flushParagraph();
        continue;
      }

      if (trimmed.startsWith('### ')) {
        flushParagraph();
        inReferencesSection = false;
        body.writeln(
          _paragraphXml(trimmed.substring(4).trim(), styleId: 'Heading3'),
        );
        continue;
      }
      if (trimmed.startsWith('## ')) {
        flushParagraph();
        final String headingText = trimmed.substring(3).trim();
        inReferencesSection = headingText == PaperS.referencesHeadingZh ||
            headingText.toLowerCase() == PaperS.referencesHeadingEn.toLowerCase();
        body.writeln(_paragraphXml(headingText, styleId: 'Heading2'));
        continue;
      }
      if (trimmed.startsWith('# ')) {
        flushParagraph();
        inReferencesSection = false;
        body.writeln(
          _paragraphXml(trimmed.substring(2).trim(), styleId: 'Heading1'),
        );
        continue;
      }
      if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
        flushParagraph();
        final String bulletText = trimmed.substring(2).trim();
        body.writeln(_bulletParagraphXml(bulletText));
        continue;
      }

      if (inReferencesSection) {
        flushParagraph();
        body.writeln(_paragraphXml(trimmed, styleId: 'ReferenceEntry'));
      } else {
        paragraphBuffer.add(trimmed);
      }
    }
    flushParagraph();

    return '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:body>
$body    <w:sectPr>
      <w:pgSz w:w="11906" w:h="16838"/>
      <w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" w:header="720" w:footer="720" w:gutter="0"/>
    </w:sectPr>
  </w:body>
</w:document>''';
  }

  static String _paragraphXml(String text, {required String styleId}) {
    final String runs = _buildInlineRunsXml(text);
    return '    <w:p><w:pPr><w:pStyle w:val="$styleId"/></w:pPr>$runs</w:p>';
  }

  static String _bulletParagraphXml(String text) {
    final String bulletRun = _textRunXml('\u2022 ', bold: false, italic: false);
    final String runs = _buildInlineRunsXml(text);
    return '    <w:p><w:pPr><w:pStyle w:val="ListBullet"/><w:ind w:left="420" w:hanging="210"/></w:pPr>$bulletRun$runs</w:p>';
  }

  static String _buildInlineRunsXml(String text) {
    final StringBuffer out = StringBuffer();
    int cursor = 0;

    for (final RegExpMatch match in _inlineFormatPattern.allMatches(text)) {
      if (match.start > cursor) {
        out.write(
          _textRunXml(text.substring(cursor, match.start), bold: false, italic: false),
        );
      }
      final String? boldText = match.group(1);
      final String? italicText = match.group(2);
      if (boldText != null) {
        out.write(_textRunXml(boldText, bold: true, italic: false));
      } else if (italicText != null) {
        out.write(_textRunXml(italicText, bold: false, italic: true));
      }
      cursor = match.end;
    }

    if (cursor < text.length) {
      out.write(_textRunXml(text.substring(cursor), bold: false, italic: false));
    }

    if (out.isEmpty) {
      out.write(_textRunXml('', bold: false, italic: false));
    }
    return out.toString();
  }

  static String _textRunXml(
    String text, {
    required bool bold,
    required bool italic,
  }) {
    final String escaped = escapeXml(text);
    final StringBuffer rPr = StringBuffer();
    if (bold || italic) {
      rPr.write('<w:rPr>');
      if (bold) {
        rPr.write('<w:b/>');
      }
      if (italic) {
        rPr.write('<w:i/>');
      }
      rPr.write('</w:rPr>');
    }
    return '<w:r>$rPr<w:t xml:space="preserve">$escaped</w:t></w:r>';
  }

  static const String _contentTypesXml = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
  <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
</Types>''';

  static const String _rootRelsXml = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
</Relationships>''';

  static const String _documentRelsXml = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>''';

  static const String _stylesXml = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:docDefaults>
    <w:rPrDefault>
      <w:rPr>
        <w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="SimSun" w:cs="Calibri"/>
        <w:sz w:val="21"/>
        <w:szCs w:val="21"/>
      </w:rPr>
    </w:rPrDefault>
  </w:docDefaults>
  <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
    <w:name w:val="Normal"/>
    <w:pPr>
      <w:spacing w:after="120" w:line="320" w:lineRule="auto"/>
    </w:pPr>
    <w:rPr>
      <w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="SimSun" w:cs="Calibri"/>
      <w:sz w:val="21"/>
    </w:rPr>
  </w:style>
  <w:style w:type="paragraph" w:styleId="Title">
    <w:name w:val="Title"/>
    <w:basedOn w:val="Normal"/>
    <w:pPr>
      <w:jc w:val="center"/>
      <w:spacing w:before="120" w:after="240"/>
    </w:pPr>
    <w:rPr>
      <w:b/>
      <w:sz w:val="36"/>
    </w:rPr>
  </w:style>
  <w:style w:type="paragraph" w:styleId="Heading1">
    <w:name w:val="heading 1"/>
    <w:basedOn w:val="Normal"/>
    <w:pPr>
      <w:spacing w:before="240" w:after="120"/>
    </w:pPr>
    <w:rPr>
      <w:b/>
      <w:sz w:val="32"/>
    </w:rPr>
  </w:style>
  <w:style w:type="paragraph" w:styleId="Heading2">
    <w:name w:val="heading 2"/>
    <w:basedOn w:val="Normal"/>
    <w:pPr>
      <w:spacing w:before="200" w:after="100"/>
    </w:pPr>
    <w:rPr>
      <w:b/>
      <w:sz w:val="26"/>
    </w:rPr>
  </w:style>
  <w:style w:type="paragraph" w:styleId="Heading3">
    <w:name w:val="heading 3"/>
    <w:basedOn w:val="Normal"/>
    <w:pPr>
      <w:spacing w:before="160" w:after="80"/>
    </w:pPr>
    <w:rPr>
      <w:b/>
      <w:sz w:val="24"/>
    </w:rPr>
  </w:style>
  <w:style w:type="paragraph" w:styleId="ListBullet">
    <w:name w:val="List Bullet"/>
    <w:basedOn w:val="Normal"/>
    <w:pPr>
      <w:spacing w:after="80" w:line="300" w:lineRule="auto"/>
      <w:ind w:left="420" w:hanging="210"/>
    </w:pPr>
  </w:style>
  <w:style w:type="paragraph" w:styleId="ReferenceEntry">
    <w:name w:val="Reference Entry"/>
    <w:basedOn w:val="Normal"/>
    <w:pPr>
      <w:spacing w:after="80" w:line="300" w:lineRule="auto"/>
      <w:ind w:left="420" w:hanging="420"/>
    </w:pPr>
  </w:style>
</w:styles>''';
}
