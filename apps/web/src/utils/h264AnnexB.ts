/**
 * H.264 Annex-B Utilities (Browser Worker & Verification Safe)
 */

function toHex2(byte: number): string {
  return (byte & 0xff).toString(16).padStart(2, '0').toUpperCase();
}

/**
 * Scans an H.264 Annex-B bitstream (3-byte `00 00 01` or 4-byte `00 00 00 01` start codes)
 * for the first SPS NALU (nal_type === 7) and extracts its RFC 6381 codec string
 * `avc1.PPCCLL` (profile_idc, constraint_set flags, level_idc).
 */
export function extractAvcCodecFromAnnexB(data: Uint8Array): string | null {
  if (!data || data.byteLength < 7) {
    return null;
  }
  const n = data.byteLength;
  let i = 0;
  while (i < n - 3) {
    if (data[i] === 0 && data[i + 1] === 0) {
      let scLen = 0;
      if (i + 3 < n && data[i + 2] === 0 && data[i + 3] === 1) {
        scLen = 4;
      } else if (data[i + 2] === 1) {
        scLen = 3;
      }
      if (scLen > 0) {
        const nalStart = i + scLen;
        if (nalStart + 3 < n && (data[nalStart] & 0x1f) === 7) {
          const p = data[nalStart + 1];
          const c = data[nalStart + 2];
          const l = data[nalStart + 3];
          return `avc1.${toHex2(p)}${toHex2(c)}${toHex2(l)}`;
        }
        i = nalStart;
        continue;
      }
    }
    i++;
  }
  return null;
}
