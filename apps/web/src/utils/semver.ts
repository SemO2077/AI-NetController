export interface ParsedSemver {
  raw: string;
  major: number;
  minor: number;
  patch: number;
  prerelease: string[];
  build: string;
  valid: boolean;
}

const SEMVER_RE =
  /^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?$/;

export function parseSemver(raw?: string | null): ParsedSemver {
  const input = String(raw || '').trim();
  const m = input.match(SEMVER_RE);
  if (!m) {
    return {
      raw: input,
      major: 0,
      minor: 0,
      patch: 0,
      prerelease: [],
      build: '',
      valid: false,
    };
  }
  return {
    raw: input,
    major: Number(m[1] || 0),
    minor: Number(m[2] || 0),
    patch: Number(m[3] || 0),
    prerelease: m[4] ? m[4].split('.').filter(Boolean) : [],
    build: m[5] || '',
    valid: true,
  };
}

export function isPrereleaseSemver(raw?: string | null): boolean {
  return parseSemver(raw).prerelease.length > 0;
}

/**
 * Full SemVer 2.0.0 comparison (including prerelease precedence:
 * `0.130.0-alpha.1 < 0.130.0-beta.2 < 0.130.0-beta.10 < 0.130.0`).
 * Returns 1 if a > b, -1 if a < b, 0 if equal.
 */
export function compareSemver(aRaw?: string | null, bRaw?: string | null): number {
  const a = parseSemver(aRaw);
  const b = parseSemver(bRaw);

  if (a.major !== b.major) return a.major > b.major ? 1 : -1;
  if (a.minor !== b.minor) return a.minor > b.minor ? 1 : -1;
  if (a.patch !== b.patch) return a.patch > b.patch ? 1 : -1;

  const aPre = a.prerelease;
  const bPre = b.prerelease;
  if (aPre.length === 0 && bPre.length === 0) return 0;
  // Normal version has higher precedence than a pre-release version
  if (aPre.length === 0) return 1;
  if (bPre.length === 0) return -1;

  const len = Math.max(aPre.length, bPre.length);
  for (let i = 0; i < len; i++) {
    const ai = aPre[i];
    const bi = bPre[i];
    if (ai === undefined) return -1;
    if (bi === undefined) return 1;
    if (ai === bi) continue;

    const aNum = /^\d+$/.test(ai);
    const bNum = /^\d+$/.test(bi);
    if (aNum && bNum) {
      const an = Number(ai);
      const bn = Number(bi);
      if (an !== bn) return an > bn ? 1 : -1;
    } else if (aNum !== bNum) {
      // Numeric identifiers always have lower precedence than non-numeric identifiers
      return aNum ? -1 : 1;
    } else {
      return ai > bi ? 1 : -1;
    }
  }
  return 0;
}
