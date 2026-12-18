package com.cst.autonomouslan

/**
 * Pure JVM-testable helpers for Annex-B NAL scanning, H.264/HEVC CSD extraction,
 * keyframe + CSD startup gating, and fused reply header encoding.
 *
 * Kept free of `android.*` imports so unit tests execute directly under JUnit 4.
 */
internal object VideoCryptoHelpers {
    const val FUSED_META_BYTES = 16
    const val FUSED_VIDEO_META_BYTES = 20

    const val FUSED_STATUS_DECODED_OK = 0
    const val FUSED_STATUS_AEAD_FAIL = 1
    const val FUSED_STATUS_FALLBACK = 2
    const val FUSED_STATUS_FRAGMENTED_PLAINTEXT = 3
    const val FUSED_STATUS_PLAINTEXT_FRAME = 4
    const val FUSED_STATUS_HEADER_ERR = 5
    const val FUSED_STATUS_CODEC_ERR = 6
    const val FUSED_STATUS_NEED_INPUT = 7

    const val FUSED_PACKED_FLAG_NEED_KEYFRAME = 0x40
    const val FUSED_PACKED_FLAG_RENDERED = 0x80

    const val MAX_SCANNED_NALS = 2048
    const val INITIAL_NAL_CAPACITY = 128

    /** Reusable dynamically-growing NAL scan buffer (capped at [MAX_SCANNED_NALS]). */
    class NalScanBuffer(initialCapacity: Int = INITIAL_NAL_CAPACITY) {
        private var cap = initialCapacity.coerceIn(16, MAX_SCANNED_NALS)
        var offsets = IntArray(cap)
            private set
        var lengths = IntArray(cap)
            private set
        var isCsd = BooleanArray(cap)
            private set
        var isIdr = BooleanArray(cap)
            private set
        var nalTypes = IntArray(cap)
            private set
        var count: Int = 0
            private set

        fun reset() {
            count = 0
        }

        fun add(offset: Int, length: Int, csd: Boolean, idr: Boolean, nalType: Int): Boolean {
            if (count >= MAX_SCANNED_NALS) return false
            if (count >= cap) {
                val nextCap = (cap * 2).coerceAtMost(MAX_SCANNED_NALS)
                if (nextCap <= cap) return false
                offsets = offsets.copyOf(nextCap)
                lengths = lengths.copyOf(nextCap)
                isCsd = isCsd.copyOf(nextCap)
                isIdr = isIdr.copyOf(nextCap)
                nalTypes = nalTypes.copyOf(nextCap)
                cap = nextCap
            }
            val i = count
            offsets[i] = offset
            lengths[i] = length
            isCsd[i] = csd
            isIdr[i] = idr
            nalTypes[i] = nalType
            count = i + 1
            return true
        }
    }

    data class AnnexBSummary(
        val nalCount: Int,
        val hasVps: Boolean,
        val hasSps: Boolean,
        val hasPps: Boolean,
        val hasIdr: Boolean,
        val hasAnyCsd: Boolean,
        val hasSlice: Boolean,
    ) {
        fun hasCompleteCsd(isHevc: Boolean): Boolean =
            if (isHevc) (hasVps && hasSps && hasPps) else (hasSps && hasPps)
    }

    fun extractNalType(firstByte: Byte, isHevc: Boolean): Int {
        val b = firstByte.toInt() and 0xFF
        return if (isHevc) (b ushr 1) and 0x3F else b and 0x1F
    }

    fun isCsdNal(firstByte: Byte, isHevc: Boolean): Boolean {
        val nalType = extractNalType(firstByte, isHevc)
        return if (isHevc) {
            nalType == 32 || nalType == 33 || nalType == 34
        } else {
            nalType == 7 || nalType == 8
        }
    }

    fun isIdrNal(firstByte: Byte, isHevc: Boolean): Boolean {
        val nalType = extractNalType(firstByte, isHevc)
        return if (isHevc) {
            // IRAP pictures in HEVC: BLA (16..18), IDR (19..20), CRA (21)
            nalType in 16..21
        } else {
            // H.264 IDR slice
            nalType == 5
        }
    }

    fun isSliceNal(firstByte: Byte, isHevc: Boolean): Boolean {
        val nalType = extractNalType(firstByte, isHevc)
        return if (isHevc) {
            // VCL NAL units in HEVC are 0..31
            nalType in 0..31
        } else {
            // H.264 coded slices: non-IDR (1..4) and IDR (5)
            nalType in 1..5
        }
    }

    fun scanAnnexBNals(
        buffer: NalScanBuffer,
        bytes: ByteArray,
        offset: Int,
        length: Int,
        isHevc: Boolean,
    ): AnnexBSummary {
        buffer.reset()
        if (offset < 0 || length <= 0 || offset + length > bytes.size) {
            return AnnexBSummary(0, false, false, false, false, false, false)
        }
        val endLimit = offset + length
        var i = offset
        var prevStart = -1
        var prevScLen = 0

        var hasVps = false
        var hasSps = false
        var hasPps = false
        var hasIdr = false
        var hasAnyCsd = false
        var hasSlice = false

        fun recordNal(nalStart: Int, nalLen: Int) {
            if (nalLen <= 0) return
            val fb = bytes[nalStart]
            val nalType = extractNalType(fb, isHevc)
            val csd = isCsdNal(fb, isHevc)
            val idr = isIdrNal(fb, isHevc)
            val slice = isSliceNal(fb, isHevc)
            if (isHevc) {
                when (nalType) {
                    32 -> hasVps = true
                    33 -> hasSps = true
                    34 -> hasPps = true
                }
            } else {
                when (nalType) {
                    7 -> hasSps = true
                    8 -> hasPps = true
                }
            }
            if (csd) hasAnyCsd = true
            if (idr) hasIdr = true
            if (slice || !csd) {
                // Keep non-CSD NALs classified cleanly for queueing decisions.
                if (slice) hasSlice = true
            }
            buffer.add(nalStart, nalLen, csd, idr, nalType)
        }

        while (i < endLimit - 2) {
            if (bytes[i].toInt() == 0 && bytes[i + 1].toInt() == 0) {
                val scLen = if (i + 3 < endLimit &&
                    bytes[i + 2].toInt() == 0 &&
                    bytes[i + 3].toInt() == 1
                ) {
                    4
                } else if (bytes[i + 2].toInt() == 1) {
                    3
                } else {
                    0
                }
                if (scLen > 0) {
                    if (prevStart >= 0) {
                        val nalStart = prevStart + prevScLen
                        recordNal(nalStart, i - nalStart)
                    }
                    prevStart = i
                    prevScLen = scLen
                    i += scLen
                    continue
                }
            }
            i++
        }

        if (prevStart >= 0) {
            val nalStart = prevStart + prevScLen
            recordNal(nalStart, endLimit - nalStart)
        }

        return AnnexBSummary(
            nalCount = buffer.count,
            hasVps = hasVps,
            hasSps = hasSps,
            hasPps = hasPps,
            hasIdr = hasIdr,
            hasAnyCsd = hasAnyCsd,
            hasSlice = hasSlice,
        )
    }

    /**
     * Stateful strict CSD + IDR keyframe gate for a single decoder instance.
     * After init, resize, or surface cleanup, rejects all non-IDR P-frames until
     * valid SPS/PPS (H.264) or VPS/SPS/PPS (HEVC) AND an IDR slice are observed.
     */
    class KeyframeCsdGate {
        var hasCompleteCsd: Boolean = false
            private set
        var hasQueuedIdr: Boolean = false
            private set
        var cachedCsd: ByteArray? = null
            private set

        val isReady: Boolean
            get() = hasCompleteCsd && hasQueuedIdr

        fun reset() {
            hasCompleteCsd = false
            hasQueuedIdr = false
            cachedCsd = null
        }

        fun resetDecodedFrameStateKeepCsd() {
            hasQueuedIdr = false
        }

        fun updateCsdFromScan(
            bytes: ByteArray,
            scanBuffer: NalScanBuffer,
            summary: AnnexBSummary,
            isHevc: Boolean,
        ): ByteArray? {
            if (!summary.hasAnyCsd) return cachedCsd
            if (!summary.hasCompleteCsd(isHevc)) return cachedCsd
            var total = 0
            for (k in 0 until scanBuffer.count) {
                if (scanBuffer.isCsd[k]) {
                    total += 4 + scanBuffer.lengths[k]
                }
            }
            if (total <= 0) return cachedCsd
            val out = ByteArray(total)
            var pos = 0
            for (k in 0 until scanBuffer.count) {
                if (!scanBuffer.isCsd[k]) continue
                out[pos++] = 0
                out[pos++] = 0
                out[pos++] = 0
                out[pos++] = 1
                val nl = scanBuffer.lengths[k]
                System.arraycopy(bytes, scanBuffer.offsets[k], out, pos, nl)
                pos += nl
            }
            cachedCsd = out
            hasCompleteCsd = true
            return out
        }

        enum class GateDecision {
            ALLOW_WITH_CSD,
            ALLOW_SLICE_ONLY,
            CACHE_CSD_ONLY,
            DROP_NEED_KEYFRAME,
        }

        fun evaluate(
            summary: AnnexBSummary,
            envelopeIsKeyframe: Boolean,
            isHevc: Boolean,
        ): GateDecision {
            val frameHasCompleteCsd = summary.hasCompleteCsd(isHevc)
            val csdAvailable = frameHasCompleteCsd || hasCompleteCsd
            val effectiveIdr = summary.hasIdr || (envelopeIsKeyframe && summary.hasSlice)

            if (!hasQueuedIdr) {
                if (frameHasCompleteCsd && !summary.hasSlice) {
                    return GateDecision.CACHE_CSD_ONLY
                }
                if (csdAvailable && effectiveIdr) {
                    return GateDecision.ALLOW_WITH_CSD
                }
                return GateDecision.DROP_NEED_KEYFRAME
            }

            if (summary.hasAnyCsd && frameHasCompleteCsd) {
                return if (summary.hasSlice) GateDecision.ALLOW_WITH_CSD else GateDecision.CACHE_CSD_ONLY
            }
            if (effectiveIdr && cachedCsd != null) {
                return GateDecision.ALLOW_WITH_CSD
            }
            return GateDecision.ALLOW_SLICE_ONLY
        }

        fun markCsdQueued() {
            if (cachedCsd != null) {
                hasCompleteCsd = true
            }
        }

        fun markIdrQueued() {
            if (hasCompleteCsd) {
                hasQueuedIdr = true
            }
        }
    }

    fun packFusedFlags(
        frameFlags: Int,
        rendered: Boolean,
        needKeyframe: Boolean,
    ): Int {
        var packed = frameFlags and 0x3F
        if (needKeyframe) packed = packed or FUSED_PACKED_FLAG_NEED_KEYFRAME
        if (rendered) packed = packed or FUSED_PACKED_FLAG_RENDERED
        return packed and 0xFF
    }

    /**
     * Encodes a fused reply header:
     * - bytes 0..15: standard 16-byte `FusedDecodeMetadata`
     * - bytes 16..19 (when [includeMediaBytes] is true, used for video-only statuses):
     *   actual decrypted `mediaBytes` length as uint32 BE.
     */
    fun encodeFusedHeader(
        status: Int,
        codecId: Int = 0,
        frameFlags: Int = 0,
        rendered: Boolean = false,
        needKeyframe: Boolean = false,
        outerFlags: Int = 0,
        width: Int = 0,
        height: Int = 0,
        textureId: Int = -1,
        elapsedUs: Int = 0,
        mediaBytes: Int = 0,
        includeMediaBytes: Boolean = false,
    ): ByteArray {
        val len = if (includeMediaBytes) FUSED_VIDEO_META_BYTES else FUSED_META_BYTES
        val out = ByteArray(len)
        val packed = packFusedFlags(frameFlags, rendered, needKeyframe)
        out[0] = (status and 0xFF).toByte()
        out[1] = (codecId and 0xFF).toByte()
        out[2] = (packed and 0xFF).toByte()
        out[3] = (outerFlags and 0xFF).toByte()
        out[4] = ((width ushr 8) and 0xFF).toByte()
        out[5] = (width and 0xFF).toByte()
        out[6] = ((height ushr 8) and 0xFF).toByte()
        out[7] = (height and 0xFF).toByte()
        out[8] = ((textureId ushr 24) and 0xFF).toByte()
        out[9] = ((textureId ushr 16) and 0xFF).toByte()
        out[10] = ((textureId ushr 8) and 0xFF).toByte()
        out[11] = (textureId and 0xFF).toByte()
        out[12] = ((elapsedUs ushr 24) and 0xFF).toByte()
        out[13] = ((elapsedUs ushr 16) and 0xFF).toByte()
        out[14] = ((elapsedUs ushr 8) and 0xFF).toByte()
        out[15] = (elapsedUs and 0xFF).toByte()
        if (includeMediaBytes) {
            val safeBytes = mediaBytes.coerceAtLeast(0)
            out[16] = ((safeBytes ushr 24) and 0xFF).toByte()
            out[17] = ((safeBytes ushr 16) and 0xFF).toByte()
            out[18] = ((safeBytes ushr 8) and 0xFF).toByte()
            out[19] = (safeBytes and 0xFF).toByte()
        }
        return out
    }

    /** Validates that the first 4 bytes of a 12-byte ChaCha20-Poly1305 nonce represent epoch == 0. */
    fun hasZeroEpoch(buf: ByteArray, nonceOffset: Int): Boolean {
        if (nonceOffset < 0 || nonceOffset + 4 > buf.size) return false
        return buf[nonceOffset].toInt() == 0 &&
            buf[nonceOffset + 1].toInt() == 0 &&
            buf[nonceOffset + 2].toInt() == 0 &&
            buf[nonceOffset + 3].toInt() == 0
    }
}
