import type { StreamQualityPreset } from '../../../types';
import type { ScreenAspectPreset } from '../../../utils/viewportScale';

export type ExtendedQualityPreset = StreamQualityPreset | 'native';
export type ScalingMode = 'fit' | 'fill' | 'native';

export interface StreamPresetConfig {
  label: string;
  maxW: number;
  maxH: number;
  q: number;
  isNative?: boolean;
}

export const STREAM_QUALITY_PRESETS: Record<ExtendedQualityPreset, StreamPresetConfig> = {
  native: { label: 'Native', maxW: 3840, maxH: 2160, q: 92, isNative: true },
  '4k': { label: '4K', maxW: 3840, maxH: 2160, q: 90 },
  '1440p': { label: '1440p', maxW: 2560, maxH: 1440, q: 88 },
  '1080p': { label: '1080p', maxW: 1920, maxH: 1080, q: 85 },
  '720p': { label: '720p', maxW: 1280, maxH: 720, q: 72 },
  '480p': { label: '480p', maxW: 854, maxH: 480, q: 52 },
};

export interface DisplayOption {
  id?: number;
  index?: number;
  label?: string;
  name?: string;
  width: number;
  height: number;
  primary?: boolean;
}

export interface ClickRipple {
  id: number;
  xPct: number;
  yPct: number;
  button: 'left' | 'right' | 'double';
  label: string;
}

export interface ContextMenuState {
  xPct: number;
  yPct: number;
  nx: number;
  ny: number;
  pxX: number;
  pxY: number;
}

export interface AspectChoice {
  preset: ScreenAspectPreset;
  scalingMode: ScalingMode;
}
