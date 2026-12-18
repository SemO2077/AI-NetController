package com.cst.autonomouslan

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream

class VideoCryptoBridgeTest {
    private fun appendNal(out: ByteArrayOutputStream, nal: ByteArray, startCodeLen: Int = 4) {
        if (startCodeLen == 4) {
            out.write(byteArrayOf(0, 0, 0, 1))
        } else {
            out.write(byteArrayOf(0, 0, 1))
        }
        out.write(nal)
    }

    @Test
    fun `NAL scanner grows dynamically beyond 128 NALs and respects 2048 cap`() {
        val stream = ByteArrayOutputStream()
        // H.264 SPS (7) + PPS (8) + 250 non-IDR slices (1)
        appendNal(stream, byteArrayOf(0x67, 0x42, 0x00, 0x1F))
        appendNal(stream, byteArrayOf(0x68, 0xCE.toByte(), 0x3C, 0x80.toByte()))
        for (i in 0 until 250) {
            appendNal(stream, byteArrayOf(0x41, (i and 0xFF).toByte(), 0x01), startCodeLen = if (i % 2 == 0) 4 else 3)
        }
        val bytes = stream.toByteArray()
        val buf = VideoCryptoHelpers.NalScanBuffer()
        val summary = VideoCryptoHelpers.scanAnnexBNals(buf, bytes, 0, bytes.size, isHevc = false)

        assertEquals(252, summary.nalCount)
        assertEquals(252, buf.count)
        assertTrue(summary.hasSps)
        assertTrue(summary.hasPps)
        assertTrue(summary.hasCompleteCsd(isHevc = false))
        assertTrue(summary.hasSlice)
        assertFalse(summary.hasIdr)
        assertTrue(buf.isCsd[0])
        assertTrue(buf.isCsd[1])
        assertFalse(buf.isCsd[2])

        // Cap at 2048 NALs
        val huge = ByteArrayOutputStream()
        for (i in 0 until 2100) {
            appendNal(huge, byteArrayOf(0x41, (i and 0xFF).toByte()), startCodeLen = 3)
        }
        val hugeBytes = huge.toByteArray()
        val hugeSummary = VideoCryptoHelpers.scanAnnexBNals(buf, hugeBytes, 0, hugeBytes.size, isHevc = false)
        assertEquals(VideoCryptoHelpers.MAX_SCANNED_NALS, hugeSummary.nalCount)
    }

    @Test
    fun `H264 CSD extraction and strict keyframe gate reject P-frames until SPS PPS and IDR`() {
        val buf = VideoCryptoHelpers.NalScanBuffer()
        val gate = VideoCryptoHelpers.KeyframeCsdGate()

        // 1. P-frame before any CSD/IDR -> must drop and request keyframe
        val pFrame = byteArrayOf(0, 0, 0, 1, 0x41, 0x9A.toByte(), 0x22)
        val pSummary = VideoCryptoHelpers.scanAnnexBNals(buf, pFrame, 0, pFrame.size, isHevc = false)
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.DROP_NEED_KEYFRAME,
            gate.evaluate(pSummary, envelopeIsKeyframe = false, isHevc = false),
        )

        // 2. SPS only (missing PPS) + IDR -> must still drop until complete CSD
        val spsIdr = ByteArrayOutputStream()
        appendNal(spsIdr, byteArrayOf(0x67, 0x64, 0x00, 0x28))
        appendNal(spsIdr, byteArrayOf(0x65, 0x88.toByte(), 0x84.toByte()))
        val spsIdrBytes = spsIdr.toByteArray()
        val spsIdrSummary = VideoCryptoHelpers.scanAnnexBNals(buf, spsIdrBytes, 0, spsIdrBytes.size, isHevc = false)
        assertFalse(spsIdrSummary.hasCompleteCsd(isHevc = false))
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.DROP_NEED_KEYFRAME,
            gate.evaluate(spsIdrSummary, envelopeIsKeyframe = true, isHevc = false),
        )

        // 3. Full SPS + PPS + IDR -> allowed with CSD
        val keyStream = ByteArrayOutputStream()
        appendNal(keyStream, byteArrayOf(0x67, 0x64, 0x00, 0x28))
        appendNal(keyStream, byteArrayOf(0x68, 0xEE.toByte(), 0x3C, 0xB0.toByte()))
        appendNal(keyStream, byteArrayOf(0x65, 0x88.toByte(), 0x84.toByte(), 0x00))
        val keyBytes = keyStream.toByteArray()
        val keySummary = VideoCryptoHelpers.scanAnnexBNals(buf, keyBytes, 0, keyBytes.size, isHevc = false)
        val csd = gate.updateCsdFromScan(keyBytes, buf, keySummary, isHevc = false)
        assertNotNull(csd)
        assertArrayEquals(
            byteArrayOf(0, 0, 0, 1, 0x67, 0x64, 0x00, 0x28, 0, 0, 0, 1, 0x68, 0xEE.toByte(), 0x3C, 0xB0.toByte()),
            csd,
        )
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.ALLOW_WITH_CSD,
            gate.evaluate(keySummary, envelopeIsKeyframe = true, isHevc = false),
        )
        gate.markCsdQueued()
        gate.markIdrQueued()
        assertTrue(gate.isReady)

        // 4. Subsequent P-frame now allowed without CSD
        val pSummary2 = VideoCryptoHelpers.scanAnnexBNals(buf, pFrame, 0, pFrame.size, isHevc = false)
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.ALLOW_SLICE_ONLY,
            gate.evaluate(pSummary2, envelopeIsKeyframe = false, isHevc = false),
        )

        // 5. After reset (e.g. surface cleanup/resize), P-frame is rejected again
        gate.reset()
        assertFalse(gate.isReady)
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.DROP_NEED_KEYFRAME,
            gate.evaluate(pSummary2, envelopeIsKeyframe = false, isHevc = false),
        )
    }

    @Test
    fun `HEVC CSD requires VPS SPS and PPS plus IRAP IDR`() {
        val buf = VideoCryptoHelpers.NalScanBuffer()
        val gate = VideoCryptoHelpers.KeyframeCsdGate()

        // HEVC NAL header first byte: (type << 1)
        val vps = byteArrayOf(((32 shl 1) and 0xFF).toByte(), 0x01, 0x0C)
        val sps = byteArrayOf(((33 shl 1) and 0xFF).toByte(), 0x01, 0x01)
        val pps = byteArrayOf(((34 shl 1) and 0xFF).toByte(), 0x01, 0xC1.toByte())
        val idr = byteArrayOf(((19 shl 1) and 0xFF).toByte(), 0x01, 0xAF.toByte())
        val trail = byteArrayOf(((1 shl 1) and 0xFF).toByte(), 0x01, 0x10)

        // Missing VPS -> rejected
        val missingVps = ByteArrayOutputStream()
        appendNal(missingVps, sps)
        appendNal(missingVps, pps)
        appendNal(missingVps, idr)
        val missingVpsBytes = missingVps.toByteArray()
        val mvSummary = VideoCryptoHelpers.scanAnnexBNals(buf, missingVpsBytes, 0, missingVpsBytes.size, isHevc = true)
        assertFalse(mvSummary.hasCompleteCsd(isHevc = true))
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.DROP_NEED_KEYFRAME,
            gate.evaluate(mvSummary, envelopeIsKeyframe = true, isHevc = true),
        )

        // Complete VPS + SPS + PPS + IDR -> allowed
        val full = ByteArrayOutputStream()
        appendNal(full, vps)
        appendNal(full, sps)
        appendNal(full, pps)
        appendNal(full, idr)
        val fullBytes = full.toByteArray()
        val fullSummary = VideoCryptoHelpers.scanAnnexBNals(buf, fullBytes, 0, fullBytes.size, isHevc = true)
        assertTrue(fullSummary.hasVps)
        assertTrue(fullSummary.hasSps)
        assertTrue(fullSummary.hasPps)
        assertTrue(fullSummary.hasIdr)
        assertTrue(fullSummary.hasCompleteCsd(isHevc = true))
        assertNotNull(gate.updateCsdFromScan(fullBytes, buf, fullSummary, isHevc = true))
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.ALLOW_WITH_CSD,
            gate.evaluate(fullSummary, envelopeIsKeyframe = true, isHevc = true),
        )
        gate.markCsdQueued()
        gate.markIdrQueued()

        // Trail_R P-frame now allowed
        val pBytes = ByteArrayOutputStream().also { appendNal(it, trail) }.toByteArray()
        val pSummary = VideoCryptoHelpers.scanAnnexBNals(buf, pBytes, 0, pBytes.size, isHevc = true)
        assertEquals(
            VideoCryptoHelpers.KeyframeCsdGate.GateDecision.ALLOW_SLICE_ONLY,
            gate.evaluate(pSummary, envelopeIsKeyframe = false, isHevc = true),
        )
    }

    @Test
    fun `fused header encodes rendered needKeyframe and uint32 media byte count`() {
        val hdr = VideoCryptoHelpers.encodeFusedHeader(
            status = VideoCryptoHelpers.FUSED_STATUS_NEED_INPUT,
            codecId = 3,
            frameFlags = 0x01,
            rendered = true,
            needKeyframe = true,
            outerFlags = 0x12,
            width = 1920,
            height = 1080,
            textureId = 42,
            elapsedUs = 512,
            mediaBytes = 0x00123456,
            includeMediaBytes = true,
        )

        assertEquals(VideoCryptoHelpers.FUSED_VIDEO_META_BYTES, hdr.size)
        assertEquals(VideoCryptoHelpers.FUSED_STATUS_NEED_INPUT, hdr[0].toInt() and 0xFF)
        assertEquals(3, hdr[1].toInt() and 0xFF)
        val packed = hdr[2].toInt() and 0xFF
        assertEquals(0x01, packed and 0x3F)
        assertTrue((packed and VideoCryptoHelpers.FUSED_PACKED_FLAG_NEED_KEYFRAME) != 0)
        assertTrue((packed and VideoCryptoHelpers.FUSED_PACKED_FLAG_RENDERED) != 0)
        assertEquals(0x12, hdr[3].toInt() and 0xFF)
        assertEquals(1920, ((hdr[4].toInt() and 0xFF) shl 8) or (hdr[5].toInt() and 0xFF))
        assertEquals(1080, ((hdr[6].toInt() and 0xFF) shl 8) or (hdr[7].toInt() and 0xFF))
        assertEquals(42, hdr[11].toInt() and 0xFF)
        assertEquals(512, ((hdr[14].toInt() and 0xFF) shl 8) or (hdr[15].toInt() and 0xFF))
        val decodedMediaBytes =
            ((hdr[16].toInt() and 0xFF) shl 24) or
                ((hdr[17].toInt() and 0xFF) shl 16) or
                ((hdr[18].toInt() and 0xFF) shl 8) or
                (hdr[19].toInt() and 0xFF)
        assertEquals(0x00123456, decodedMediaBytes)
    }

    @Test
    fun `hasZeroEpoch rejects non-zero epoch prefixes`() {
        val valid = byteArrayOf(0, 0, 0, 0, 0, 0, 0, 1)
        assertTrue(VideoCryptoHelpers.hasZeroEpoch(valid, 0))
        val invalid = byteArrayOf(0, 0, 0, 1, 0, 0, 0, 1)
        assertFalse(VideoCryptoHelpers.hasZeroEpoch(invalid, 0))
        assertFalse(VideoCryptoHelpers.hasZeroEpoch(byteArrayOf(0, 0), 0))
    }
}
