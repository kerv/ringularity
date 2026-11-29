// Minimal Ogg Opus writer/reader for ring recordings.
//
// The ring records 16 kHz mono Opus, one 40-byte packet per 20 ms. Keeping
// those packets in a standard .ogg file is ~16x smaller than WAV (about
// 7 MB per hour), plays in Android's media player and is accepted as-is by
// ffmpeg/Whisper on a server. Files can be appended to, so a long session
// grows in place.
import 'dart:io';
import 'dart:typed_data';

const int _serial = 0x52494e47; // "RING"
const int _packetsPerPage = 50; // 1 s per page
const int _samplesPerPacket = 960; // 20 ms at Ogg Opus's 48 kHz clock

final Uint32List _crcTable = () {
  final t = Uint32List(256);
  for (var i = 0; i < 256; i++) {
    var r = i << 24;
    for (var j = 0; j < 8; j++) {
      r = (r & 0x80000000) != 0 ? ((r << 1) ^ 0x04c11db7) : (r << 1);
      r &= 0xffffffff;
    }
    t[i] = r;
  }
  return t;
}();

Uint8List _page(List<Uint8List> packets, int granule, int seq, int flags) {
  final lacing = <int>[];
  var size = 0;
  for (final p in packets) {
    var n = p.length;
    size += n;
    while (n >= 255) {
      lacing.add(255);
      n -= 255;
    }
    lacing.add(n);
  }
  assert(lacing.length <= 255);
  final out = Uint8List(27 + lacing.length + size);
  final bd = out.buffer.asByteData();
  out.setRange(0, 4, 'OggS'.codeUnits);
  out[5] = flags;
  bd.setUint32(6, granule & 0xffffffff, Endian.little);
  bd.setUint32(10, granule >> 32, Endian.little);
  bd.setUint32(14, _serial, Endian.little);
  bd.setUint32(18, seq, Endian.little);
  out[26] = lacing.length;
  out.setRange(27, 27 + lacing.length, lacing);
  var o = 27 + lacing.length;
  for (final p in packets) {
    out.setRange(o, o + p.length, p);
    o += p.length;
  }
  var crc = 0;
  for (final b in out) {
    crc = ((crc << 8) & 0xffffffff) ^ _crcTable[((crc >> 24) & 0xff) ^ b];
  }
  bd.setUint32(22, crc, Endian.little);
  return out;
}

Uint8List _audioPages(List<Uint8List> frames, int seq, int granule) {
  final out = BytesBuilder(copy: false);
  for (var i = 0; i < frames.length; i += _packetsPerPage) {
    final end =
        i + _packetsPerPage < frames.length ? i + _packetsPerPage : frames.length;
    granule += (end - i) * _samplesPerPacket;
    out.add(_page(frames.sublist(i, end), granule, seq++, 0));
  }
  return out.takeBytes();
}

/// Write a new Ogg Opus file holding [frames].
Future<void> oggOpusWrite(String path, List<Uint8List> frames) async {
  final head = Uint8List(19);
  head.setRange(0, 8, 'OpusHead'.codeUnits);
  head[8] = 1; // version
  head[9] = 1; // channels
  // pre-skip 0: play exactly the samples our own decoder produces
  head.buffer.asByteData().setUint32(12, 16000, Endian.little); // input rate
  const vendor = 'ringularity';
  final tags = Uint8List(8 + 4 + vendor.length + 4);
  tags.setRange(0, 8, 'OpusTags'.codeUnits);
  tags.buffer.asByteData().setUint32(8, vendor.length, Endian.little);
  tags.setRange(12, 12 + vendor.length, vendor.codeUnits);
  final out = BytesBuilder(copy: false)
    ..add(_page([head], 0, 0, 0x02))
    ..add(_page([tags], 0, 1, 0))
    ..add(_audioPages(frames, 2, 0));
  await File(path).writeAsBytes(out.takeBytes());
}

/// Append [frames] to a file written by [oggOpusWrite].
Future<void> oggOpusAppend(String path, List<Uint8List> frames) async {
  final f = File(path);
  final len = await f.length();
  final raf = await f.open();
  final tailLen = len < 70000 ? len : 70000;
  await raf.setPosition(len - tailLen);
  final tail = await raf.read(tailLen);
  await raf.close();
  var at = -1;
  for (var i = tail.length - 27; i >= 0; i--) {
    if (tail[i] == 0x4f &&
        tail[i + 1] == 0x67 &&
        tail[i + 2] == 0x67 &&
        tail[i + 3] == 0x53 &&
        tail[i + 4] == 0) {
      final bd = ByteData.sublistView(tail, i);
      if (bd.getUint32(14, Endian.little) == _serial) {
        at = i;
        break;
      }
    }
  }
  if (at < 0) throw const FormatException('no Ogg page found');
  final bd = ByteData.sublistView(tail, at);
  final granule =
      bd.getUint32(6, Endian.little) | (bd.getUint32(10, Endian.little) << 32);
  final seq = bd.getUint32(18, Endian.little);
  await f.writeAsBytes(_audioPages(frames, seq + 1, granule),
      mode: FileMode.append, flush: true);
}

/// The Opus packets of an Ogg Opus file (headers skipped).
Future<List<Uint8List>> oggOpusRead(String path) async {
  final b = await File(path).readAsBytes();
  final packets = <Uint8List>[];
  final cur = BytesBuilder();
  var o = 0;
  while (o + 27 <= b.length) {
    if (b[o] != 0x4f || b[o + 1] != 0x67 || b[o + 2] != 0x67 || b[o + 3] != 0x53) {
      break;
    }
    final nseg = b[o + 26];
    var d = o + 27 + nseg;
    for (var i = 0; i < nseg; i++) {
      final n = b[o + 27 + i];
      if (d + n > b.length) return packets.length > 2 ? packets.sublist(2) : [];
      cur.add(Uint8List.sublistView(b, d, d + n));
      d += n;
      if (n < 255) packets.add(cur.takeBytes());
    }
    o = d;
  }
  return packets.length > 2 ? packets.sublist(2) : [];
}
