export interface VideoFrameLike {
  close(): void;
}

/**
 * Resolves the EncodedVideoChunk microsecond timestamp from the Protocol v2
 * frame envelope's real `captureTsUs`, preserving strict monotonicity for
 * `pendingH264Meta` correlation if an encoder emits 0 or a non-increasing value.
 */
export function resolveH264ChunkTimestampUs(
  captureTsUs: number,
  lastTsUs: number
): number {
  const realUs =
    Number.isFinite(captureTsUs) && captureTsUs > 0
      ? Math.trunc(captureTsUs)
      : 0;
  if (realUs > lastTsUs) {
    return realUs;
  }
  return lastTsUs + 1;
}

/**
 * Awaits `createImageBitmap(frame)` before closing `frame` in `.finally()`,
 * preventing synchronous `VideoFrame.close()` from dropping main-thread fallback frames.
 */
export async function transferVideoFrameToBitmap<
  TFrame extends VideoFrameLike,
  TBitmap,
>(
  frame: TFrame,
  createBitmap: (f: TFrame) => Promise<TBitmap>,
  onBitmap: (bitmap: TBitmap) => void
): Promise<boolean> {
  try {
    const bitmap = await createBitmap(frame);
    onBitmap(bitmap);
    return true;
  } catch {
    return false;
  } finally {
    try {
      frame.close();
    } catch {
      // ignore close errors
    }
  }
}
