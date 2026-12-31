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

    // Precomputed base-16 GF(2) shifts: SHIFT16[15*g + (d - 1)] = x^(8 * d * 16^g) mod (x^32 + CRC_POLY)
    // for g = 0..3, d = 1..15. Covers every RFC 3533 Ogg page size (< 65,536 B) in at most 4 GF(2) multiplies.
    private var _shift16 as Array<Number>;
    // 4-bit nibble CRC-32 table for CRC_POLY: T16[nib] = (nib * x^32) mod (x^32 + CRC_POLY).
    private var _t16 as Array<Number>;
    private var _mulBuf as Array<Number>;

    private var _state as OggState = OGG_HDR;
    private var _hdrBuf as ByteArray;
    private var _hdrPos as Number = 0;
    private var _laceBuf as ByteArray;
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
        _laceBuf = new [255]b;
        _mulBuf = new Array<Number>[16];
        _mulBuf[0] = 0;
        _t16 = [
            0,
            79764919,
            159529838,
            222504665,
            319059676,
            398814059,
            445009330,
            507990021,
            638119352,
            583659535,
            797628118,
            726387553,
            890018660,
            835552979,
            1015980042,
            944750013
        ] as Array<Number>;
        _shift16 = [
            256, 65536, 16777216, 79764919, -770063908, 30977159,
            -596796745, 1225615245, 455609720, 1331128337, 1537334474, -234837402,
            -2138005401, -106133522, 133620486, -391883259, 1975404215, -1942476632,
            -433943791, -115702558, 491367847, 973513926, 1451220459, 847325915,
            1156019568, 1783935518, -766284474, 1176860820, -892028714, 1018383345,
            -1996611017, 243629681, 1094092448, 1879172134, 1191321466, 2129692925,
            1898049928, 123593394, 557568533, -25847600, 1033399029, -1121590586,
            -741377893, 1118841800, 1314600666, -248873072, -256597567, -1503482585,
            1492413452, -2019393178, -1255248305, -761294051, -1019651362, 1294132833,
            -1656460909, 705730549, 1463471671, -2031380489, 1073805808, 2014062607
        ] as Array<Number>;
    }

    public function reset() as Void {
        _state = OGG_HDR;
        _hdrPos = 0;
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
        var spanStart = -1;
        var hasSpanGran = false;
        var spanGran = 0l;

        while (pos < len) {
            if (_state == OGG_HDR) {
                // Fast-path unmodified audio pages whose complete header and lacing table lie inside chunk.
                // Never emit uncommitted partial header or lacing bytes across chunk boundaries.
                if (_hdrPos == 0 && _hdrPagesDone >= 2 && !_rebasing && !rotateReq &&
                    !_dropUntilNextPage && !_needEmitHeader && !_rotateAfterPage &&
                    pos + 27 <= len &&
                    (chunk[pos] & 0xFF) == 0x4F && (chunk[pos + 1] & 0xFF) == 0x67 &&
                    (chunk[pos + 2] & 0xFF) == 0x67 && (chunk[pos + 3] & 0xFF) == 0x53 &&
                    (chunk[pos + 4] & 0xFF) == 0x00) {
                    var nsegFast = chunk[pos + 26] & 0xFF;
                    if (pos + 27 + nsegFast <= len) {
                        var granFast = readI64Le(chunk, pos + 6);
                        _pageGran = granFast;
                        var pRem = 0;
                        var lOff = pos + 27;
                        for (var j = 0; j < nsegFast; j++) {
                            pRem += chunk[lOff + j] & 0xFF;
                        }
                        if (spanStart < 0) {
                            spanStart = pos;
                        }
                        pos = lOff + nsegFast;
                        if (pRem == 0) {
                            if (granFast >= 0l) {
                                spanGran = granFast;
                                hasSpanGran = true;
                            }
                            continue;
                        }
                        var availFast = len - pos;
                        var takeFast = (availFast < pRem) ? availFast : pRem;
                        pos += takeFast;
                        _payloadRem = pRem - takeFast;
                        if (_payloadRem == 0) {
                            if (granFast >= 0l) {
                                spanGran = granFast;
                                hasSpanGran = true;
                            }
                        } else {
                            _state = OGG_BODY;
                        }
                        continue;
                    }
                }
                if (spanStart >= 0 && pos > spanStart) {
                    var flushSlice = (spanStart == 0 && pos == len) ? chunk : chunk.slice(spanStart, pos);
                    if (!engine.emitAudioBytes(ring, flushSlice, now)) {
                        return false;
                    }
                    if (hasSpanGran) {
                        _lastGoodGran = spanGran;
                        _segAudioGran = (spanGran >= _baseGran) ? (spanGran - _baseGran) : 0l;
                        hasSpanGran = false;
                    }
                    spanStart = -1;
                }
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
                var lace = _laceBuf;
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
                if (_hdrPagesDone >= 2 && (!_rotateAfterPage || take < _payloadRem)) {
                    if (spanStart < 0) {
                        spanStart = pos;
                    }
                    pos += take;
                    _payloadRem -= take;
                    if (_payloadRem == 0) {
                        if (_pageGran >= 0l) {
                            spanGran = _pageGran;
                            hasSpanGran = true;
                        }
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
                } else {
                    _segAudioGran = (_nextBaseGran >= _baseGran) ? (_nextBaseGran - _baseGran) : 0l;
                    if (!engine.emitFinalSegmentChunk(ring, slice, now)) {
                        return false;
                    }
                    completeRotation(engine, now);
                    rotateReq = false;
                    _state = OGG_HDR;
                    _hdrPos = 0;
                }
            } else {
                var rem = (pos == 0) ? chunk : chunk.slice(pos, len);
                return engine.emitAudioBytes(ring, rem, now);
            }
        }
        if (spanStart >= 0 && pos > spanStart) {
            var tailSlice = (spanStart == 0 && pos == len) ? chunk : chunk.slice(spanStart, pos);
            if (!engine.emitAudioBytes(ring, tailSlice, now)) {
                return false;
            }
            if (hasSpanGran) {
                _lastGoodGran = spanGran;
                _segAudioGran = (spanGran >= _baseGran) ? (spanGran - _baseGran) : 0l;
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
            var lastLace = (_laceBuf[_nseg - 1]) & 0xFF;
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
        if (_nseg > 0) {
            out.addAll(_laceBuf.slice(0, _nseg));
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
        var origCrc = readU32Le(hdr, 22);
        var t16 = _t16;

        // Byte 5: header_type
        var nb = newHtype & 0xFF;
        var xb = (hdr[5] ^ nb) & 0xFF;
        hdr[5] = nb;
        var dCrc = t16[(xb >> 4) & 0x0F];
        dCrc = (dCrc << 4) ^ t16[((dCrc >> 28) ^ xb) & 0x0F];

        // Bytes 6..13: granule_position (int64 LE)
        for (var i = 0; i < 8; i++) {
            nb = ((newGran >> (i * 8)) & 0xFFl).toNumber();
            xb = (hdr[6 + i] ^ nb) & 0xFF;
            hdr[6 + i] = nb;
            dCrc = (dCrc << 4) ^ t16[((dCrc >> 28) ^ (xb >> 4)) & 0x0F];
            dCrc = (dCrc << 4) ^ t16[((dCrc >> 28) ^ xb) & 0x0F];
        }

        // Bytes 14..17: bitstream_serial_number (never changes -> 4 zero delta bytes = 8 zero nibbles)
        for (var z = 0; z < 8; z++) {
            dCrc = (dCrc << 4) ^ t16[(dCrc >> 28) & 0x0F];
        }

        // Bytes 18..21: page_sequence_number (uint32 LE)
        for (var j = 0; j < 4; j++) {
            nb = (newSeq >> (j * 8)) & 0xFF;
            xb = (hdr[18 + j] ^ nb) & 0xFF;
            hdr[18 + j] = nb;
            dCrc = (dCrc << 4) ^ t16[((dCrc >> 28) ^ (xb >> 4)) & 0x0F];
            dCrc = (dCrc << 4) ^ t16[((dCrc >> 28) ^ xb) & 0x0F];
        }

        dCrc = crcAdvanceZeros(dCrc, totalPageLen - 22);
        writeU32Le(hdr, 22, origCrc ^ dCrc);
    }

    private function crcAdvanceZeros(crc as Number, nbytes as Number) as Number {
        var res = crc;
        var n = nbytes;
        var off = 0;
        var s16 = _shift16;
        while (n > 0 && off < 60) {
            var d = n & 0x0F;
            if (d != 0) {
                res = gf2MulMod(res, s16[off + d - 1]);
            }
            n = n >> 4;
            off += 15;
        }
        return res;
    }

    private function gf2MulMod(a as Number, b as Number) as Number {
        var a2 = (a << 1) ^ ((a < 0) ? CRC_POLY : 0);
        var a4 = (a2 << 1) ^ ((a2 < 0) ? CRC_POLY : 0);
        var a8 = (a4 << 1) ^ ((a4 < 0) ? CRC_POLY : 0);
        var a3 = a2 ^ a;
        var a5 = a4 ^ a;
        var a6 = a4 ^ a2;
        var a7 = a6 ^ a;
        var m = _mulBuf;
        m[1] = a;
        m[2] = a2;
        m[3] = a3;
        m[4] = a4;
        m[5] = a5;
        m[6] = a6;
        m[7] = a7;
        m[8] = a8;
        m[9] = a8 ^ a;
        m[10] = a8 ^ a2;
        m[11] = a8 ^ a3;
        m[12] = a8 ^ a4;
        m[13] = a8 ^ a5;
        m[14] = a8 ^ a6;
        m[15] = a8 ^ a7;

        var t16 = _t16;
        var res = m[(b >> 28) & 0x0F];
        for (var s = 24; s >= 0; s -= 4) {
            res = (res << 4) ^ t16[(res >> 28) & 0x0F] ^ m[(b >> s) & 0x0F];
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
}
