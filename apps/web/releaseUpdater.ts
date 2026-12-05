import crypto from 'crypto';
import fs from 'fs';
import path from 'path';
import { compareSemver, isPrereleaseSemver } from './src/utils/semver.ts';
import * as versionConstants from './src/constants/version.ts';

export interface ReleaseArtifactEntry {
  filename: string;
  kind: string;
  platform: string;
  sizeBytes: number;
  sizeFormatted?: string;
  sha256: string;
  abi?: string;
  downloadUrl: string;
  mirrors?: {
    local?: string;
    github?: string;
    gitlab?: string;
  };
}

export interface ReleaseManifestData {
  schemaVersion?: number;
  version: string;
  tag: string;
  channel?: string;
  releaseName?: string;
  publishedAt?: string;
  protocolVersion?: number;
  minCompatibleClient?: string;
  minCompatibleAgent?: string;
  androidVersionCode?: number;
  androidCertSha256?: string;
  mirrors?: {
    github?: string;
    gitlab?: string;
    local?: string;
  };
  artifacts: ReleaseArtifactEntry[];
}

export interface ManifestVerificationResult {
  ed25519Status: 'verified' | 'unverified_no_key' | 'unverified_no_sig' | 'invalid';
  ed25519Reason?: string;
  sha256ValidCount: number;
  sha256TotalCount: number;
  sigPresent: boolean;
}

export interface RemoteReleaseSummary {
  source: 'github' | 'gitlab';
  tag: string;
  prerelease: boolean;
  htmlUrl: string;
  body: string;
  publishedAt?: string;
  fetchedAt: number;
  manifest: ReleaseManifestData | null;
  manifestRawText?: string;
  signatureRawText?: string;
  verification: ManifestVerificationResult;
}

export interface VersionMetadata {
  semver: string;
  label: string;
  channel: string;
  protocolVersion: number;
  minCompatibleClient: string;
  minCompatibleAgent: string;
  ed25519PubkeyB64: string;
}

const GITHUB_RELEASES_API = 'https://api.github.com/repos/SemO2077/AI-NetController/releases?per_page=20';
const GITLAB_RELEASES_API =
  'https://gitlab.com/api/v4/projects/ryu-group7483245%2Fai-netcontroller/releases?per_page=20';
const GITHUB_RELEASE_TAG_BASE = 'https://github.com/SemO2077/AI-NetController/releases/tag';
const GITHUB_RELEASE_DL_BASE = 'https://github.com/SemO2077/AI-NetController/releases/download';
const GITLAB_GENERIC_PKG_BASE =
  'https://gitlab.com/api/v4/projects/ryu-group7483245%2Fai-netcontroller/packages/generic/ainetcontroller';
const GITLAB_RELEASE_TAG_BASE = 'https://gitlab.com/ryu-group7483245/ai-netcontroller/-/releases';

// SPKI DER prefix for 32-byte raw Ed25519 public key (RFC 8410)
const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');

const DEFAULT_ED25519_PUBKEY_B64 = '4syU9xnzPSZecr7xEWZ1/xIGZWCa71S5PQKzRH8XtpI=';

export function readVersionMetadata(rootDir: string): VersionMetadata {
  const dynVersionConstants = versionConstants as Record<string, unknown>;
  const fallbackPubkey =
    typeof dynVersionConstants.RELEASE_MANIFEST_ED25519_PUBKEY_B64 === 'string' &&
    dynVersionConstants.RELEASE_MANIFEST_ED25519_PUBKEY_B64.trim()
      ? dynVersionConstants.RELEASE_MANIFEST_ED25519_PUBKEY_B64.trim()
      : DEFAULT_ED25519_PUBKEY_B64;

  const fallback: VersionMetadata = {
    semver: versionConstants.APP_VERSION,
    label: versionConstants.APP_VERSION_BETA_SHORT || versionConstants.APP_VERSION_LABEL,
    channel: isPrereleaseSemver(versionConstants.APP_VERSION_BETA_SHORT) ? 'beta' : 'stable',
    protocolVersion: 3,
    minCompatibleClient: '0.120.0',
    minCompatibleAgent: '0.120.0',
    ed25519PubkeyB64: process.env.AI_MANIFEST_ED25519_PUBKEY_B64 || fallbackPubkey,
  };

  try {
    const versionJsonPath = path.join(rootDir, 'VERSION.json');
    if (fs.existsSync(versionJsonPath)) {
      const parsed = JSON.parse(fs.readFileSync(versionJsonPath, 'utf-8'));
      if (parsed && typeof parsed === 'object') {
        return {
          semver: typeof parsed.semver === 'string' && parsed.semver.trim() ? parsed.semver.trim() : fallback.semver,
          label: typeof parsed.label === 'string' && parsed.label.trim() ? parsed.label.trim() : fallback.label,
          channel: typeof parsed.channel === 'string' && parsed.channel.trim() ? parsed.channel.trim() : fallback.channel,
          protocolVersion: Number(parsed.protocolVersion || fallback.protocolVersion),
          minCompatibleClient: String(parsed.minCompatibleClient || fallback.minCompatibleClient),
          minCompatibleAgent: String(parsed.minCompatibleAgent || fallback.minCompatibleAgent),
          ed25519PubkeyB64:
            process.env.AI_MANIFEST_ED25519_PUBKEY_B64 ||
            (typeof parsed.manifestEd25519PubkeyB64 === 'string' ? parsed.manifestEd25519PubkeyB64 : '') ||
            (typeof parsed.ed25519PublicKeyB64 === 'string' ? parsed.ed25519PublicKeyB64 : '') ||
            fallback.ed25519PubkeyB64,
        };
      }
    }
  } catch {
    // Fall back to generated version constants
  }
  return fallback;
}

export function sortJsonKeysDeep(value: unknown): unknown {
  if (Array.isArray(value)) {
    return value.map(sortJsonKeysDeep);
  }
  if (value && typeof value === 'object') {
    const sorted: Record<string, unknown> = {};
    for (const key of Object.keys(value as Record<string, unknown>).sort()) {
      sorted[key] = sortJsonKeysDeep((value as Record<string, unknown>)[key]);
    }
    return sorted;
  }
  return value;
}

export function canonicalizeManifestJson(manifestObj: unknown): string {
  // Match Python json.dumps(..., sort_keys=True, separators=(",", ":"), ensure_ascii=True)
  return JSON.stringify(sortJsonKeysDeep(manifestObj)).replace(
    /[\u007f-\uffff]/g,
    (ch) => `\\u${ch.charCodeAt(0).toString(16).padStart(4, '0')}`
  );
}

function parseEd25519PublicKey(keyInput: string): crypto.KeyObject | null {
  const trimmed = keyInput.trim();
  if (!trimmed) return null;
  if (trimmed.includes('BEGIN PUBLIC KEY')) {
    return crypto.createPublicKey(trimmed);
  }
  let buf: Buffer;
  if (/^[0-9a-fA-F]{64}$/.test(trimmed)) {
    buf = Buffer.from(trimmed, 'hex');
  } else {
    buf = Buffer.from(trimmed, 'base64');
  }
  if (buf.length === 32) {
    return crypto.createPublicKey({
      key: Buffer.concat([ED25519_SPKI_PREFIX, buf]),
      format: 'der',
      type: 'spki',
    });
  }
  if (buf.length === 44) {
    return crypto.createPublicKey({
      key: buf,
      format: 'der',
      type: 'spki',
    });
  }
  return null;
}

function decodeSignatureBytes(sigRawText: string): Buffer | null {
  const trimmed = sigRawText.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith('{')) {
    try {
      const parsed = JSON.parse(trimmed) as Record<string, unknown>;
      const candidate = String(parsed.signature || parsed.sig || parsed.ed25519 || '').trim();
      if (!candidate) return null;
      return decodeSignatureBytes(candidate);
    } catch {
      return null;
    }
  }
  if (/^[0-9a-fA-F]{128}$/.test(trimmed)) {
    return Buffer.from(trimmed, 'hex');
  }
  const b64 = Buffer.from(trimmed, 'base64');
  return b64.length === 64 ? b64 : null;
}

export function verifyManifestEd25519(
  manifestRawText: string,
  manifestParsed: ReleaseManifestData | null,
  signatureRawText: string | null | undefined,
  pubkeyB64?: string
): ManifestVerificationResult {
  const artifacts = Array.isArray(manifestParsed?.artifacts) ? manifestParsed.artifacts : [];
  const sha256ValidCount = artifacts.filter((a) => /^[0-9a-f]{64}$/i.test(String(a?.sha256 || ''))).length;
  const sigTrimmed = String(signatureRawText || '').trim();

  if (!sigTrimmed) {
    return {
      ed25519Status: 'unverified_no_sig',
      ed25519Reason: 'RELEASE_MANIFEST.json.sig not present for this release.',
      sha256ValidCount,
      sha256TotalCount: artifacts.length,
      sigPresent: false,
    };
  }

  if (!pubkeyB64 || !pubkeyB64.trim()) {
    return {
      ed25519Status: 'unverified_no_key',
      ed25519Reason: 'Manifest signature present, but embedded Ed25519 public key is not configured.',
      sha256ValidCount,
      sha256TotalCount: artifacts.length,
      sigPresent: true,
    };
  }

  try {
    const keyObj = parseEd25519PublicKey(pubkeyB64);
    if (!keyObj) {
      return {
        ed25519Status: 'invalid',
        ed25519Reason: 'Malformed Ed25519 public key.',
        sha256ValidCount,
        sha256TotalCount: artifacts.length,
        sigPresent: true,
      };
    }
    const sigBytes = decodeSignatureBytes(sigTrimmed);
    if (!sigBytes) {
      return {
        ed25519Status: 'invalid',
        ed25519Reason: 'Malformed Ed25519 signature encoding.',
        sha256ValidCount,
        sha256TotalCount: artifacts.length,
        sigPresent: true,
      };
    }

    const candidates: Buffer[] = [Buffer.from(manifestRawText, 'utf-8')];
    if (manifestParsed) {
      candidates.push(Buffer.from(canonicalizeManifestJson(manifestParsed), 'utf-8'));
      candidates.push(Buffer.from(JSON.stringify(sortJsonKeysDeep(manifestParsed), null, 2) + '\n', 'utf-8'));
    }

    const ok = candidates.some((msg) => crypto.verify(null, msg, keyObj, sigBytes));
    return {
      ed25519Status: ok ? 'verified' : 'invalid',
      ed25519Reason: ok ? undefined : 'Ed25519 signature verification failed against release manifest.',
      sha256ValidCount,
      sha256TotalCount: artifacts.length,
      sigPresent: true,
    };
  } catch (err: unknown) {
    return {
      ed25519Status: 'invalid',
      ed25519Reason: err instanceof Error ? err.message : 'Ed25519 verification error',
      sha256ValidCount,
      sha256TotalCount: artifacts.length,
      sigPresent: true,
    };
  }
}

export function buildReleaseMirrors(tag: string) {
  const encTag = encodeURIComponent(tag);
  return {
    github: `${GITHUB_RELEASE_TAG_BASE}/${encTag}`,
    gitlab: `${GITLAB_RELEASE_TAG_BASE}/${encTag}`,
    local: `/releases/${tag}/RELEASE_MANIFEST.json`,
  };
}

export function enrichManifestWithMirrors(manifest: ReleaseManifestData): ReleaseManifestData {
  const tag = manifest.tag || (manifest.version?.startsWith('v') ? manifest.version : `v${manifest.version}`);
  const encTag = encodeURIComponent(tag);
  const mirrors = manifest.mirrors || buildReleaseMirrors(tag);
  const artifacts = (Array.isArray(manifest.artifacts) ? manifest.artifacts : []).map((a) => ({
    ...a,
    mirrors: a.mirrors || {
      local: a.downloadUrl || `/releases/${tag}/${a.filename}`,
      github: `${GITHUB_RELEASE_DL_BASE}/${encTag}/${encodeURIComponent(a.filename)}`,
      gitlab: `${GITLAB_GENERIC_PKG_BASE}/${encTag}/${encodeURIComponent(a.filename)}`,
    },
  }));
  return {
    ...manifest,
    tag,
    mirrors,
    artifacts,
  };
}

export interface EtagRemoteCache {
  githubEtag?: string;
  githubRawReleases?: any[];
  gitlabEtag?: string;
  gitlabRawReleases?: any[];
  latestSummary?: RemoteReleaseSummary | null;
  checkedAt: number;
}

const REMOTE_CACHE_TTL_MS = 180_000;

function selectLatestReleaseRecord(
  releases: any[],
  includePrereleases: boolean
): any | null {
  if (!Array.isArray(releases)) return null;
  const filtered = releases.filter((r) => {
    if (!r || typeof r !== 'object' || !r.tag_name) return false;
    if (r.draft === true) return false;
    const tag = String(r.tag_name);
    const isPre = Boolean(r.prerelease) || isPrereleaseSemver(tag);
    if (!includePrereleases && isPre) return false;
    return true;
  });
  if (filtered.length === 0) return null;
  filtered.sort((a, b) => compareSemver(String(b.tag_name), String(a.tag_name)));
  return filtered[0];
}

function isTrustedReleaseAssetUrl(rawUrl: string): boolean {
  try {
    const u = new URL(rawUrl);
    if (u.protocol !== 'https:') return false;
    const h = u.hostname.toLowerCase();
    return (
      h === 'github.com' ||
      h.endsWith('.github.com') ||
      h === 'objects.githubusercontent.com' ||
      h === 'release-assets.githubusercontent.com' ||
      h === 'gitlab.com' ||
      h.endsWith('.gitlab.com')
    );
  } catch {
    return false;
  }
}

async function fetchReleaseTextAsset(url: string, userAgent: string): Promise<string | null> {
  if (!isTrustedReleaseAssetUrl(url)) return null;
  try {
    const resp = await fetch(url, {
      headers: { Accept: 'application/json, text/plain, */*', 'User-Agent': userAgent },
      signal: AbortSignal.timeout(5000),
    });
    if (!resp.ok) return null;
    const text = await resp.text();
    if (text.length > 512 * 1024) return null;
    return text;
  } catch {
    return null;
  }
}

export class ReleaseManager {
  private rootDir: string;
  private releasesDir: string;
  private cache: EtagRemoteCache = { checkedAt: 0 };

  constructor(rootDir: string, releasesDir: string) {
    this.rootDir = rootDir;
    this.releasesDir = releasesDir;
  }

  getVersionMetadata(): VersionMetadata {
    return readVersionMetadata(this.rootDir);
  }

  getSortedLocalReleaseTags(): string[] {
    if (!fs.existsSync(this.releasesDir)) return [];
    return fs
      .readdirSync(this.releasesDir, { withFileTypes: true })
      .filter((d) => d.isDirectory() && /^v\d+/.test(d.name))
      .map((d) => d.name)
      .sort((a, b) => compareSemver(b, a));
  }

  readLocalManifestForTag(tag: string): {
    manifest: ReleaseManifestData | null;
    rawText: string | null;
    sigText: string | null;
    verification: ManifestVerificationResult;
  } {
    const meta = this.getVersionMetadata();
    const dir = path.join(this.releasesDir, tag);
    const manifestPath = path.join(dir, 'RELEASE_MANIFEST.json');
    const sigPath = path.join(dir, 'RELEASE_MANIFEST.json.sig');
    if (!fs.existsSync(manifestPath)) {
      return {
        manifest: null,
        rawText: null,
        sigText: null,
        verification: {
          ed25519Status: 'unverified_no_sig',
          sha256ValidCount: 0,
          sha256TotalCount: 0,
          sigPresent: false,
        },
      };
    }
    try {
      const rawText = fs.readFileSync(manifestPath, 'utf-8');
      const rawParsed = JSON.parse(rawText) as ReleaseManifestData;
      const sigText = fs.existsSync(sigPath) ? fs.readFileSync(sigPath, 'utf-8') : null;
      const verification = verifyManifestEd25519(rawText, rawParsed, sigText, meta.ed25519PubkeyB64);
      const parsed = enrichManifestWithMirrors(rawParsed);
      return { manifest: parsed, rawText, sigText, verification };
    } catch {
      return {
        manifest: null,
        rawText: null,
        sigText: null,
        verification: {
          ed25519Status: 'invalid',
          ed25519Reason: 'Failed to parse local RELEASE_MANIFEST.json',
          sha256ValidCount: 0,
          sha256TotalCount: 0,
          sigPresent: false,
        },
      };
    }
  }

  readLatestLocalRelease(): {
    manifest: ReleaseManifestData | null;
    rawText: string | null;
    sigText: string | null;
    verification: ManifestVerificationResult;
    availableVersions: string[];
  } {
    const meta = this.getVersionMetadata();
    const dirs = this.getSortedLocalReleaseTags();
    const candidates = Array.from(new Set([...dirs, `v${meta.semver}`]));
    for (const tag of candidates) {
      const res = this.readLocalManifestForTag(tag);
      if (res.manifest) {
        return {
          ...res,
          availableVersions: dirs.length > 0 ? dirs : [`v${meta.semver}`],
        };
      }
    }
    return {
      manifest: null,
      rawText: null,
      sigText: null,
      verification: {
        ed25519Status: 'unverified_no_sig',
        sha256ValidCount: 0,
        sha256TotalCount: 0,
        sigPresent: false,
      },
      availableVersions: dirs.length > 0 ? dirs : [`v${meta.semver}`],
    };
  }

  async queryLatestRemoteRelease(force = false): Promise<{
    release: RemoteReleaseSummary | null;
    error: string | null;
    fromCache: boolean;
  }> {
    const now = Date.now();
    if (!force && this.cache.latestSummary && now - this.cache.checkedAt < REMOTE_CACHE_TTL_MS) {
      return { release: this.cache.latestSummary, error: null, fromCache: true };
    }

    const meta = this.getVersionMetadata();
    const includePrereleases = meta.channel !== 'stable' || isPrereleaseSemver(meta.label);
    const userAgent = `AI-NetController/${meta.semver}`;
    let ghError = 'No releases found in GitHub response';

    // 1. GitHub Releases with ETag conditional caching + full semver sorting
    try {
      const headers: Record<string, string> = {
        Accept: 'application/vnd.github+json',
        'User-Agent': userAgent,
      };
      if (this.cache.githubEtag) {
        headers['If-None-Match'] = this.cache.githubEtag;
      }
      const resp = await fetch(GITHUB_RELEASES_API, {
        headers,
        signal: AbortSignal.timeout(4500),
      });
      if (resp.status === 304 && this.cache.githubRawReleases) {
        this.cache.checkedAt = now;
        if (this.cache.latestSummary?.source === 'github') {
          return { release: this.cache.latestSummary, error: null, fromCache: true };
        }
      } else if (!resp.ok) {
        ghError = `GitHub API returned HTTP ${resp.status}`;
      } else {
        const etag = resp.headers.get('etag');
        if (etag) this.cache.githubEtag = etag;
        const data = await resp.json();
        const list = Array.isArray(data) ? data : [];
        this.cache.githubRawReleases = list;
        const chosen = selectLatestReleaseRecord(list, includePrereleases);
        if (chosen?.tag_name) {
          const tag = String(chosen.tag_name);
          const assets = Array.isArray(chosen.assets) ? chosen.assets : [];
          const manifestAsset = assets.find((a: any) => a?.name === 'RELEASE_MANIFEST.json');
          const sigAsset = assets.find((a: any) => a?.name === 'RELEASE_MANIFEST.json.sig');
          const manifestUrl =
            manifestAsset?.browser_download_url ||
            `${GITHUB_RELEASE_DL_BASE}/${encodeURIComponent(tag)}/RELEASE_MANIFEST.json`;
          const sigUrl =
            sigAsset?.browser_download_url ||
            `${GITHUB_RELEASE_DL_BASE}/${encodeURIComponent(tag)}/RELEASE_MANIFEST.json.sig`;

          const [manifestRaw, sigRaw] = await Promise.all([
            fetchReleaseTextAsset(manifestUrl, userAgent),
            fetchReleaseTextAsset(sigUrl, userAgent),
          ]);
          let rawParsedManifest: ReleaseManifestData | null = null;
          let parsedManifest: ReleaseManifestData | null = null;
          if (manifestRaw) {
            try {
              rawParsedManifest = JSON.parse(manifestRaw) as ReleaseManifestData;
              parsedManifest = enrichManifestWithMirrors(rawParsedManifest);
            } catch {
              rawParsedManifest = null;
              parsedManifest = null;
            }
          }
          const verification = manifestRaw
            ? verifyManifestEd25519(manifestRaw, rawParsedManifest, sigRaw, meta.ed25519PubkeyB64)
            : {
                ed25519Status: 'unverified_no_sig' as const,
                sha256ValidCount: 0,
                sha256TotalCount: 0,
                sigPresent: false,
              };

          const summary: RemoteReleaseSummary = {
            source: 'github',
            tag,
            prerelease: Boolean(chosen.prerelease) || isPrereleaseSemver(tag),
            htmlUrl: String(chosen.html_url || `${GITHUB_RELEASE_TAG_BASE}/${encodeURIComponent(tag)}`),
            body: String(chosen.body || '').slice(0, 2000),
            publishedAt: chosen.published_at ? String(chosen.published_at) : undefined,
            fetchedAt: now,
            manifest: parsedManifest,
            manifestRawText: manifestRaw ?? undefined,
            signatureRawText: sigRaw ?? undefined,
            verification,
          };
          this.cache.latestSummary = summary;
          this.cache.checkedAt = now;
          return { release: summary, error: null, fromCache: false };
        }
      }
    } catch (err: unknown) {
      ghError = err instanceof Error ? err.message : 'GitHub unreachable';
    }

    // 2. GitLab Releases fallback with ETag caching + full semver sorting
    let glError = 'No releases found in GitLab response';
    try {
      const headers: Record<string, string> = {
        Accept: 'application/json',
        'User-Agent': userAgent,
      };
      if (this.cache.gitlabEtag) {
        headers['If-None-Match'] = this.cache.gitlabEtag;
      }
      const resp = await fetch(GITLAB_RELEASES_API, {
        headers,
        signal: AbortSignal.timeout(4500),
      });
      if (resp.status === 304 && this.cache.gitlabRawReleases && this.cache.latestSummary?.source === 'gitlab') {
        this.cache.checkedAt = now;
        return { release: this.cache.latestSummary, error: null, fromCache: true };
      }
      if (!resp.ok) {
        glError = `GitLab API returned HTTP ${resp.status}`;
      } else {
        const etag = resp.headers.get('etag');
        if (etag) this.cache.gitlabEtag = etag;
        const data = await resp.json();
        const list = Array.isArray(data) ? data : [];
        this.cache.gitlabRawReleases = list;
        const chosen = selectLatestReleaseRecord(list, includePrereleases);
        if (chosen?.tag_name) {
          const tag = String(chosen.tag_name);
          const encTag = encodeURIComponent(tag);
          const manifestUrl = `${GITLAB_GENERIC_PKG_BASE}/${encTag}/RELEASE_MANIFEST.json`;
          const sigUrl = `${GITLAB_GENERIC_PKG_BASE}/${encTag}/RELEASE_MANIFEST.json.sig`;
          const [manifestRaw, sigRaw] = await Promise.all([
            fetchReleaseTextAsset(manifestUrl, userAgent),
            fetchReleaseTextAsset(sigUrl, userAgent),
          ]);
          let rawParsedManifest: ReleaseManifestData | null = null;
          let parsedManifest: ReleaseManifestData | null = null;
          if (manifestRaw) {
            try {
              rawParsedManifest = JSON.parse(manifestRaw) as ReleaseManifestData;
              parsedManifest = enrichManifestWithMirrors(rawParsedManifest);
            } catch {
              rawParsedManifest = null;
              parsedManifest = null;
            }
          }
          const verification = manifestRaw
            ? verifyManifestEd25519(manifestRaw, rawParsedManifest, sigRaw, meta.ed25519PubkeyB64)
            : {
                ed25519Status: 'unverified_no_sig' as const,
                sha256ValidCount: 0,
                sha256TotalCount: 0,
                sigPresent: false,
              };

          const summary: RemoteReleaseSummary = {
            source: 'gitlab',
            tag,
            prerelease: isPrereleaseSemver(tag),
            htmlUrl: String(chosen._links?.self || `${GITLAB_RELEASE_TAG_BASE}/${encTag}`),
            body: String(chosen.description || '').slice(0, 2000),
            publishedAt: chosen.released_at ? String(chosen.released_at) : undefined,
            fetchedAt: now,
            manifest: parsedManifest,
            manifestRawText: manifestRaw ?? undefined,
            signatureRawText: sigRaw ?? undefined,
            verification,
          };
          this.cache.latestSummary = summary;
          this.cache.checkedAt = now;
          return { release: summary, error: null, fromCache: false };
        }
      }
    } catch (err: unknown) {
      glError = err instanceof Error ? err.message : 'GitLab unreachable';
    }

    return { release: null, error: `${ghError}; ${glError}`, fromCache: false };
  }

  async getMergedLatestRelease(forceRemote = false) {
    const meta = this.getVersionMetadata();
    const local = this.readLatestLocalRelease();
    const remoteRes = await this.queryLatestRemoteRelease(forceRemote);

    const localTag = local.manifest?.tag || `v${meta.semver}`;
    const remoteTag = remoteRes.release?.tag || '';
    const useRemote =
      Boolean(remoteRes.release) &&
      (!local.manifest || compareSemver(remoteTag, localTag) >= 0);

    const chosenManifest = useRemote
      ? remoteRes.release?.manifest || local.manifest
      : local.manifest;
    const effectiveTag = useRemote && remoteTag ? remoteTag : localTag;
    const signatureRawText = useRemote && remoteRes.release?.manifest
      ? remoteRes.release.signatureRawText || null
      : local.sigText || null;
    const verification = useRemote && remoteRes.release?.manifest
      ? remoteRes.release.verification
      : local.verification;

    const patchNotesPath = path.join(this.rootDir, 'PATCH_NOTES.md');
    const localPatchNotes = fs.existsSync(patchNotesPath) ? fs.readFileSync(patchNotesPath, 'utf-8') : '';

    return {
      success: true,
      versionMeta: meta,
      latestTag: effectiveTag,
      source: useRemote ? remoteRes.release!.source : 'local',
      fromCache: remoteRes.fromCache,
      remoteCheckError: remoteRes.error,
      manifest: chosenManifest ? enrichManifestWithMirrors(chosenManifest) : null,
      signatureRawText,
      localManifest: local.manifest,
      remoteManifest: remoteRes.release?.manifest || null,
      mirrors: chosenManifest?.mirrors || buildReleaseMirrors(effectiveTag),
      verification,
      releaseNotes: remoteRes.release?.body || localPatchNotes,
      availableVersions: local.availableVersions,
    };
  }
}

export { selectLatestReleaseRecord };
