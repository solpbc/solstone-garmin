// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Toybox.Lang;

// Who takes what the splitter makes. The ring is the recorder's; glow has a store of its own.
typedef OggSink as interface {
    function emitHeaderBytes(ring as VoiceStorageRing, hdr as ByteArray, now as Number) as Boolean;
    function emitAudioBytes(ring as VoiceStorageRing, bytes as ByteArray, now as Number) as Boolean;
    function emitFinalSegmentChunk(ring as VoiceStorageRing, bytes as ByteArray, now as Number) as Boolean;
    function onOggSegmentRotated(now as Number) as Void;
};

// Streaming RFC 3533 / RFC 7845 Ogg Opus page-boundary splitter with O(log L) GF(2) CRC-32
// header rebasing. Keeps Audio.Capture running continuously across 5-minute segment boundaries
// while emitting standalone, zero-based, EOS-terminated Ogg Opus files for every segment.
// Pure Foreground (never compiled into the 64 KB Background VM).
class VoiceOggSplitter {
    public enum OggState {
        OGG_HDR,
        OGG_LACE,
        OGG_BODY,
        OGG_PASSTHROUGH
    }

    // Standard Ogg CRC-32 polynomial (x^32 + 0x04C11DB7, non-reflected, init 0, no final XOR)
    private const CRC_POLY as Number = 0x04C11DB7;
    private const MAX_HEADER_BYTES as Number = 1024;

    // Precomputed SHIFT[k] = x^(8 * 2^k) mod (x^32 + CRC_POLY) as signed 32-bit Numbers (k = 0..15).
    // Covers every RFC 3533 Ogg page size (max 65,307 B -> max tail 65,285 B < 2^16).
    private var _shift as Array<Number>;

    private var _state as OggState = OGG_HDR;
    private var _hdrBuf as ByteArray;
    private var _hdrPos as Number = 0;
    private var _laceBuf as ByteArray? = null;
    private var _nseg as Number = 0;
    private var _lacePos as Number = 0;
    private var _payloadRem as Number = 0;

    private var _hdrPagesDone as Number = 0;
    private var _oggHeader as ByteArray? = null;
    private var _headerReady as Boolean = false;
    private var _needEmitHeader as Boolean = false;

    private var _rebasing as Boolean = false;
    private var _baseGran as Long = 0l;
    private var _nextBaseGran as Long = 0l;
    private var _lastGoodGran as Long = 0l;
    private var _pageGran as Long = -1l;
    private var _segAudioGran as Long = -1l;
    private var _outPageSeq as Number = 2;
    private var _rotateAfterPage as Boolean = false;
    private var _dropUntilNextPage as Boolean = false;
    private var _rewritten as Number = 0;

    public function initialize() {
        _hdrBuf = new [27]b;
        _shift = [
            256,          // 0x00000100
            65536,        // 0x00010000
            79764919,     // 0x04C11DB7
            1225615245,   // 0x490D678D
            -391883259,   // 0xE8A45605
            1975404215,   // 0x75BE46B7
            -433943791,   // 0xE6228B11
            1451220459,   // 0x567FDDEB
            -1996611017,  // 0x88FE2237
            243629681,    // 0x0E857E71
            1879172134,   // 0x7001E426
            123593394,    // 0x075DE2B2
            -248873072,   // 0xF12A7F90
            -256597567,   // 0xF0B4A1C1
            1492413452,   // 0x58F46C0C
            -1019651362   // 0xC3395ADE
        ] as Array<Number>;
    }

    public function reset() as Void {
        _state = OGG_HDR;
        _hdrPos = 0;
        _laceBuf = null;
        _nseg = 0;
        _lacePos = 0;
        _payloadRem = 0;
        _hdrPagesDone = 0;
        _oggHeader = null;
        _headerReady = false;
        _needEmitHeader = false;
        _rebasing = false;
        _baseGran = 0l;
        _nextBaseGran = 0l;
        _lastGoodGran = 0l;
        _pageGran = -1l;
        _segAudioGran = -1l;
        _outPageSeq = 2;
        _rotateAfterPage = false;
        _dropUntilNextPage = false;
    }

    public function isActive() as Boolean { return _state != OGG_PASSTHROUGH; }
    public function isHeaderReady() as Boolean { return _headerReady; }
    public function isPendingHeaderEmit() as Boolean { return _needEmitHeader; }
    public function isRebasing() as Boolean { return _rebasing; }
    // Pages given a new header and sum so far, which is most of what a page costs.
    public function pagesRewritten() as Number { return _rewritten; }

    // Exact RFC 7845 48 kHz Ogg Opus audio duration (ms) delivered in the current segment,
    // or -1 when not tracking an active Ogg stream past OpusHead/OpusTags.
    public function segAudioDurationMs() as Number {
        if (_state == OGG_PASSTHROUGH || !_headerReady) {
            return -1;
        }
        if (_segAudioGran < 0l) {
            return 0;
        }
        var ms = _segAudioGran / 48l;
        if (ms > 2147483647l) {
            return 2147483647;
        }
        return ms.toNumber();
    }

    // Fallback hook when a 5s safety deadline forces raw soft-rotation mid-page:
    // if mid-page, drop only the remaining tail bytes until the next clean OggS page boundary
    // so the new segment still starts cleanly with cached BOS OpusHead + OpusTags.
    public function forcePrepareNextSegment() as Void {
        if (_headerReady && _lastGoodGran > 0l) {
            _baseGran = _lastGoodGran;
            _outPageSeq = 2;
            _rebasing = true;
            _needEmitHeader = true;
            if (_state != OGG_HDR || _hdrPos > 0) {
                _dropUntilNextPage = true;
            }
        }
        _segAudioGran = -1l;
        _rotateAfterPage = false;
    }

    // Stream one Capture chunk through the Ogg page tracker into ring via engine callbacks.
    // Returns false only if Storage filled (storage-full stop).
    public function feed(
        chunk as ByteArray,
        wantRotate as Boolean,
        engine as OggSink,
        ring as VoiceStorageRing,
        now as Number
    ) as Boolean {
        if (_state == OGG_PASSTHROUGH) {
            return engine.emitAudioBytes(ring, chunk, now);
        }

        var pos = 0;
        var len = chunk.size();
        var rotateReq = wantRotate;

        while (pos < len) {
            if (_state == OGG_HDR) {
                while (pos < len && _hdrPos < 27) {
                    var b = chunk[pos] & 0xFF;
                    if ((_hdrPos == 0 && b != 0x4F) ||
                        (_hdrPos == 1 && b != 0x67) ||
                        (_hdrPos == 2 && b != 0x67) ||
                        (_hdrPos == 3 && b != 0x53) ||
                        (_hdrPos == 4 && b != 0x00)) {
                        return fallbackToPassthrough(chunk, pos, engine, ring, now);
                    }
                    _hdrBuf[_hdrPos] = b;
                    _hdrPos++;
                    pos++;
                }
                if (_hdrPos == 27) {
                    _nseg = _hdrBuf[26] & 0xFF;
                    _laceBuf = (_nseg > 0) ? (new [_nseg]b) : null;
                    _lacePos = 0;
                    _payloadRem = 0;
                    _state = OGG_LACE;
                    if (_nseg == 0) {
                        var ok0 = finishPageHeader(rotateReq, engine, ring, now);
                        if (!ok0) {
                            return false;
                        }
                        if (_needEmitHeader) {
                            rotateReq = false;
                        }
                        if (_state == OGG_PASSTHROUGH) {
                            return (pos < len) ? engine.emitAudioBytes(ring, chunk.slice(pos, len), now) : true;
                        }
                    }
                }
            } else if (_state == OGG_LACE) {
                var lace = _laceBuf as ByteArray;
                while (pos < len && _lacePos < _nseg) {
                    var lb = chunk[pos] & 0xFF;
                    lace[_lacePos] = lb;
                    _payloadRem += lb;
                    _lacePos++;
                    pos++;
                }
                if (_lacePos == _nseg) {
                    var okH = finishPageHeader(rotateReq, engine, ring, now);
                    if (!okH) {
                        return false;
                    }
                    if (_needEmitHeader) {
                        rotateReq = false;
                    }
                    if (_state == OGG_PASSTHROUGH) {
                        return (pos < len) ? engine.emitAudioBytes(ring, chunk.slice(pos, len), now) : true;
                    }
                }
            } else if (_state == OGG_BODY) {
                var avail = len - pos;
                var take = (avail < _payloadRem) ? avail : _payloadRem;
                if (_dropUntilNextPage) {
                    pos += take;
                    _payloadRem -= take;
                    if (_payloadRem == 0) {
                        if (_pageGran >= 0l) {
                            _lastGoodGran = _pageGran;
                            _baseGran = _pageGran;
                        }
                        _dropUntilNextPage = false;
                        _state = OGG_HDR;
                        _hdrPos = 0;
                    }
                    continue;
                }
                var slice = (pos == 0 && take == len) ? chunk : chunk.slice(pos, pos + take);
                pos += take;
                _payloadRem -= take;

                if (_hdrPagesDone < 2) {
                    var hdr = _oggHeader as ByteArray;
                    hdr.addAll(slice);
                    if (!engine.emitAudioBytes(ring, slice, now)) {
                        return false;
                    }
                    if (_payloadRem == 0) {
                        _hdrPagesDone++;
                        if (_hdrPagesDone == 2) {
                            _headerReady = true;
                        }
                        _state = OGG_HDR;
                        _hdrPos = 0;
                    }
                } else if (_rotateAfterPage && _payloadRem == 0) {
                    _segAudioGran = (_nextBaseGran >= _baseGran) ? (_nextBaseGran - _baseGran) : 0l;
                    if (!engine.emitFinalSegmentChunk(ring, slice, now)) {
                        return false;
                    }
                    completeRotation(engine, now);
                    rotateReq = false;
                    _state = OGG_HDR;
                    _hdrPos = 0;
                } else {
                    if (!engine.emitAudioBytes(ring, slice, now)) {
                        return false;
                    }
                    if (_payloadRem == 0) {
                        if (_pageGran >= 0l) {
                            _lastGoodGran = _pageGran;
                            _segAudioGran = (_pageGran >= _baseGran) ? (_pageGran - _baseGran) : 0l;
                        }
                        _state = OGG_HDR;
                        _hdrPos = 0;
                    }
                }
            } else {
                var rem = (pos == 0) ? chunk : chunk.slice(pos, len);
                return engine.emitAudioBytes(ring, rem, now);
            }
        }
        return true;
    }

    private function fallbackToPassthrough(
        chunk as ByteArray,
        pos as Number,
        engine as OggSink,
        ring as VoiceStorageRing,
        now as Number
    ) as Boolean {
        _state = OGG_PASSTHROUGH;
        _segAudioGran = -1l;
        _rotateAfterPage = false;
        if (_hdrPos > 0) {
            var prefix = _hdrBuf.slice(0, _hdrPos);
            _hdrPos = 0;
            if (!engine.emitAudioBytes(ring, prefix, now)) {
                return false;
            }
        }
        if (pos < chunk.size()) {
            var rem = (pos == 0) ? chunk : chunk.slice(pos, chunk.size());
            return engine.emitAudioBytes(ring, rem, now);
        }
        return true;
    }

    private function finishPageHeader(
        wantRotate as Boolean,
        engine as OggSink,
        ring as VoiceStorageRing,
        now as Number
    ) as Boolean {
        var htype = _hdrBuf[5] & 0xFF;
        var gran = readI64Le(_hdrBuf, 6);
        _pageGran = gran;
        var totalPageLen = 27 + _nseg + _payloadRem;

        if (_hdrPagesDone < 2) {
            var curHdrLen = (_oggHeader != null) ? (_oggHeader as ByteArray).size() : 0;
            var validHdrPage = false;
            if (_hdrPagesDone == 0) {
                validHdrPage = ((htype & 0x02) != 0) && (_nseg >= 1) && (_payloadRem >= 19);
            } else {
                validHdrPage = ((htype & 0x02) == 0) && ((htype & 0x04) == 0) && (_nseg >= 1) && (_payloadRem >= 8);
            }
            var hdrBytes = combineHeaderAndLace();
            if (!validHdrPage || (curHdrLen + totalPageLen) > MAX_HEADER_BYTES) {
                _state = OGG_PASSTHROUGH;
                _oggHeader = null;
                _headerReady = false;
                _segAudioGran = -1l;
                _hdrPos = 0;
                return engine.emitAudioBytes(ring, hdrBytes, now);
            }
            if (_oggHeader == null) {
                _oggHeader = new [0]b;
            }
            (_oggHeader as ByteArray).addAll(hdrBytes);
            if (!engine.emitAudioBytes(ring, hdrBytes, now)) {
                return false;
            }
            _state = OGG_BODY;
            return true;
        }

        // Audio page: if a forced mid-page rotation dropped an in-flight header/lacing table, drop its body too
        if (_dropUntilNextPage) {
            if (_payloadRem == 0) {
                if (gran >= 0l) {
                    _lastGoodGran = gran;
                    _baseGran = gran;
                }
                _dropUntilNextPage = false;
                _state = OGG_HDR;
                _hdrPos = 0;
            } else {
                _state = OGG_BODY;
            }
            return true;
        }

        // Audio page: lazily prepend cached BOS OpusHead + OpusTags when starting a rotated segment
        if (_needEmitHeader) {
            _needEmitHeader = false;
            var cachedHdr = _oggHeader;
            if (cachedHdr != null && !engine.emitHeaderBytes(ring, cachedHdr, now)) {
                return false;
            }
        }

        // Clean EOS split check: require complete packet boundary (last lacing byte < 255) and valid granule
        var markEos = false;
        if (wantRotate && !_rotateAfterPage && _headerReady && ((htype & 0x04) == 0) && gran >= 0l && _nseg > 0) {
            var lastLace = ((_laceBuf as ByteArray)[_nseg - 1]) & 0xFF;
            if (lastLace < 255) {
                markEos = true;
                _rotateAfterPage = true;
                _nextBaseGran = gran;
            }
        }

        if (_rebasing || markEos) {
            var newHtype = markEos ? (htype | 0x04) : htype;
            var newGran = gran;
            var newSeq = readU32Le(_hdrBuf, 18);
            if (_rebasing) {
                if (gran >= 0l) {
                    newGran = (gran >= _baseGran) ? (gran - _baseGran) : 0l;
                } else {
                    newGran = -1l;
                }
                newSeq = _outPageSeq;
                _outPageSeq++;
            }
            patchHeaderAndCrc(_hdrBuf, newHtype, newGran, newSeq, totalPageLen);
            _rewritten++;
        }

        var outHdr = combineHeaderAndLace();
        if (_payloadRem == 0) {
            if (_rotateAfterPage) {
                _segAudioGran = (_nextBaseGran >= _baseGran) ? (_nextBaseGran - _baseGran) : 0l;
                if (!engine.emitFinalSegmentChunk(ring, outHdr, now)) {
                    return false;
                }
                completeRotation(engine, now);
            } else {
                if (!engine.emitAudioBytes(ring, outHdr, now)) {
                    return false;
                }
                if (gran >= 0l) {
                    _lastGoodGran = gran;
                    _segAudioGran = (gran >= _baseGran) ? (gran - _baseGran) : 0l;
                }
            }
            _state = OGG_HDR;
            _hdrPos = 0;
            return true;
        }

        if (!engine.emitAudioBytes(ring, outHdr, now)) {
            return false;
        }
        _state = OGG_BODY;
        return true;
    }

    private function completeRotation(engine as OggSink, now as Number) as Void {
        _baseGran = _nextBaseGran;
        _lastGoodGran = _nextBaseGran;
        _segAudioGran = -1l;
        _outPageSeq = 2;
        _rebasing = true;
        _rotateAfterPage = false;
        _needEmitHeader = true;
        engine.onOggSegmentRotated(now);
    }

    private function combineHeaderAndLace() as ByteArray {
        var out = _hdrBuf.slice(0, 27);
        var lace = _laceBuf;
        if (_nseg > 0 && lace != null) {
            out.addAll(lace);
        }
        return out;
    }

    // Update header bytes 5..21 in-place and recompute bit-exact Ogg CRC-32 in O(log L) time
    // using GF(2) linearity (C_new = C_orig ^ advanceZeros(crc(delta_5..21), totalPageLen - 22)).
    private function patchHeaderAndCrc(
        hdr as ByteArray,
        newHtype as Number,
        newGran as Long,
        newSeq as Number,
        totalPageLen as Number
    ) as Void {
        var orig = hdr.slice(5, 22);
        var origCrc = readU32Le(hdr, 22);

        hdr[5] = newHtype & 0xFF;
        writeI64Le(hdr, 6, newGran);
        writeU32Le(hdr, 18, newSeq);

        var dCrc = 0;
        for (var i = 0; i < 17; i++) {
            var xb = (orig[i] ^ hdr[5 + i]) & 0xFF;
            dCrc = dCrc ^ (xb << 24);
            for (var bit = 0; bit < 8; bit++) {
                var neg = (dCrc < 0);
                dCrc = dCrc << 1;
                if (neg) {
                    dCrc = dCrc ^ CRC_POLY;
                }
            }
        }
        dCrc = crcAdvanceZeros(dCrc, totalPageLen - 22);
        writeU32Le(hdr, 22, origCrc ^ dCrc);
    }

    private function crcAdvanceZeros(crc as Number, nbytes as Number) as Number {
        var res = crc;
        var n = nbytes;
        var k = 0;
        while (n > 0 && k < 16) {
            if ((n & 1) != 0) {
                res = gf2MulMod(res, _shift[k]);
            }
            n = n >> 1;
            k++;
        }
        return res;
    }

    private function gf2MulMod(a as Number, b as Number) as Number {
        var res = 0;
        var cur = a;
        for (var i = 0; i < 32; i++) {
            if (((b >> i) & 1) != 0) {
                res = res ^ cur;
            }
            var neg = (cur < 0);
            cur = cur << 1;
            if (neg) {
                cur = cur ^ CRC_POLY;
            }
        }
        return res;
    }

    private function readU32Le(buf as ByteArray, off as Number) as Number {
        return (buf[off] & 0xFF) |
               ((buf[off + 1] & 0xFF) << 8) |
               ((buf[off + 2] & 0xFF) << 16) |
               ((buf[off + 3] & 0xFF) << 24);
    }

    private function writeU32Le(buf as ByteArray, off as Number, val as Number) as Void {
        buf[off] = val & 0xFF;
        buf[off + 1] = (val >> 8) & 0xFF;
        buf[off + 2] = (val >> 16) & 0xFF;
        buf[off + 3] = (val >> 24) & 0xFF;
    }

    private function readI64Le(buf as ByteArray, off as Number) as Long {
        var v = 0l;
        for (var i = 7; i >= 0; i--) {
            v = (v << 8) | ((buf[off + i] & 0xFF).toLong());
        }
        return v;
    }

    private function writeI64Le(buf as ByteArray, off as Number, val as Long) as Void {
        for (var i = 0; i < 8; i++) {
            buf[off + i] = ((val >> (i * 8)) & 0xFFl).toNumber();
        }
    }
}
