export const APP_VERSION = '0.110.0';
export const APP_VERSION_TAG = `v${APP_VERSION}`;
export const APP_VERSION_LABEL = 'Beta 0.110.00';
export const APP_VERSION_BETA_SHORT = '0.110.00-beta';

export const RELEASE_BASE_URL = `/releases/${APP_VERSION_TAG}`;
export const WIN_EXE_FILENAME = `AI_NetController_HostAgent_${APP_VERSION_TAG}_win64.exe`;
export const WIN_ZIP_FILENAME = `AI_NetController_HostAgent_${APP_VERSION_TAG}_win64_portable.zip`;
export const APK_ARM64_FILENAME = `AI_NetController_${APP_VERSION_TAG}_arm64-v8a.apk`;
export const APK_UNIV_FILENAME = `AI_NetController_${APP_VERSION_TAG}.apk`;

export const WIN_EXE_URL = `${RELEASE_BASE_URL}/${WIN_EXE_FILENAME}`;
export const WIN_ZIP_URL = `${RELEASE_BASE_URL}/${WIN_ZIP_FILENAME}`;
export const APK_ARM64_URL = `${RELEASE_BASE_URL}/${APK_ARM64_FILENAME}`;
export const APK_UNIV_URL = `${RELEASE_BASE_URL}/${APK_UNIV_FILENAME}`;
export const RELEASE_MANIFEST_URL = `${RELEASE_BASE_URL}/RELEASE_MANIFEST.json`;
export const GITHUB_RELEASES_TAG_URL = `https://github.com/SemO2077/AI-NetController/releases/tag/${APP_VERSION_TAG}`;
