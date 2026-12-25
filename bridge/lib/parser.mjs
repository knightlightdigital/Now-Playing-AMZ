/**
 * Pure parsing and normalization helpers for Alexa devices and player info.
 */

const EXCLUDED_DEVICE_FAMILIES = new Set([
  'VOX', // Alexa mobile app
  'REAVER', // Alexa web/app
  'FIRE_TABLET',
]);

const SPEAKER_CAPABILITIES = new Set([
  'AUDIO_PLAYER',
  'VOLUME_SETTING',
  'MUSIC_SKILL',
]);

/**
 * Filter and normalize raw Alexa device objects into speaker entries.
 * Keeps Echo speakers, Echo Shows, Multi-Room Music groups (WHA), and audio-capable devices.
 */
export function normalizeDevices(rawDevices) {
  if (!Array.isArray(rawDevices)) return [];

  const devices = [];
  for (const d of rawDevices) {
    if (!d || !d.serialNumber || !d.accountName) continue;
    if (d.accountName === 'This Device') continue;
    if (EXCLUDED_DEVICE_FAMILIES.has(d.deviceFamily)) continue;

    const caps = Array.isArray(d.capabilities) ? d.capabilities : [];
    const isGroup = d.deviceFamily === 'WHA' || d.deviceType === 'A3C9PE6TNYLTCH';
    const hasAudioCap = caps.some((c) => SPEAKER_CAPABILITIES.has(c));

    if (!isGroup && !hasAudioCap) continue;

    const clusterMembers = Array.isArray(d.clusterMembers)
      ? d.clusterMembers.filter((m) => typeof m === 'string' && m.length > 0)
      : [];

    devices.push({
      serialNumber: d.serialNumber,
      name: d.accountName,
      deviceFamily: d.deviceFamily || 'ECHO',
      deviceType: d.deviceType || '',
      online: Boolean(d.online),
      isGroup,
      clusterMembers,
    });
  }

  // Sort: online first, then speaker groups after individual speakers, then alphabetical
  devices.sort((a, b) => {
    if (a.online !== b.online) return a.online ? -1 : 1;
    if (a.isGroup !== b.isGroup) return a.isGroup ? 1 : -1;
    return a.name.localeCompare(b.name);
  });

  return devices;
}

/**
 * Parse the JSON response from Alexa's `/api/np/player` (`getPlayerInfo`) endpoint.
 */
export function parsePlayerInfo(raw, device) {
  const deviceSerialNumber = device?.serialNumber || '';
  const deviceName = device?.name || 'Alexa';

  const baseIdle = {
    deviceSerialNumber,
    deviceName,
    state: 'IDLE',
    title: null,
    artist: null,
    album: null,
    provider: null,
    artUrl: null,
    volume: null,
    muted: false,
    progressSeconds: 0,
    durationSeconds: 0,
    canPlayPause: false,
    canNext: false,
    canPrevious: false,
    updatedAt: new Date().toISOString(),
  };

  const info = raw?.playerInfo || raw;
  if (!info || typeof info !== 'object') {
    return baseIdle;
  }

  const rawState = String(info.state || 'IDLE').toUpperCase();
  const state =
    rawState === 'PLAYING'
      ? 'PLAYING'
      : rawState === 'PAUSED'
        ? 'PAUSED'
        : 'IDLE';

  const infoText = info.infoText || {};
  const title = cleanString(infoText.title);
  const artist = cleanString(infoText.subText1);
  const album = cleanString(infoText.subText2);
  const provider =
    cleanString(info.provider?.providerDisplayName) ||
    cleanString(info.provider?.providerName) ||
    null;

  const artUrl =
    cleanUrl(info.mainArt?.url) ||
    cleanUrl(info.miniArt?.url) ||
    null;

  // Alexa's /api/np/player endpoint reports a dummy midpoint volume (50) for WHA
  // stereo pairs and multi-room groups. Ignore it so real volumes from
  // /api/devices/.../allDeviceVolumes and ws-volume-change are used instead.
  const trustPlayerVolume = !device?.isGroup;
  const volumeVal =
    trustPlayerVolume && typeof info.volume?.volume === 'number'
      ? Math.max(0, Math.min(100, Math.round(info.volume.volume)))
      : null;
  const muted = trustPlayerVolume ? Boolean(info.volume?.muted) : false;

  const progressSeconds =
    typeof info.progress?.mediaProgress === 'number' && info.progress.mediaProgress >= 0
      ? Math.round(info.progress.mediaProgress)
      : 0;
  const durationSeconds =
    typeof info.progress?.mediaLength === 'number' && info.progress.mediaLength >= 0
      ? Math.round(info.progress.mediaLength)
      : 0;

  const transport = info.transport || {};
  const canPlayPause =
    transport.playPause === 'ENABLED' || state === 'PLAYING' || state === 'PAUSED';
  const canNext = transport.next === 'ENABLED';
  const canPrevious = transport.previous === 'ENABLED';

  // If Alexa reports IDLE and no title, return clean idle state (preserving volume)
  if (state === 'IDLE' && !title) {
    return {
      ...baseIdle,
      volume: volumeVal,
      muted,
    };
  }

  return {
    deviceSerialNumber,
    deviceName,
    state,
    title,
    artist,
    album,
    provider,
    artUrl,
    volume: volumeVal,
    muted,
    progressSeconds,
    durationSeconds,
    canPlayPause,
    canNext,
    canPrevious,
    updatedAt: new Date().toISOString(),
  };
}

/**
 * Pick which device's playback state to surface in "auto" mode.
 * Priority:
 *  1. Currently PLAYING device (preferring individual speaker or last active if tied)
 *  2. Currently PAUSED device with a track title
 *  3. Last active device if still present
 *  4. First online device
 */
export function selectActiveNowPlaying(playerBySerial, devices, preferredSerial, lastActiveSerial) {
  if (preferredSerial && preferredSerial !== 'auto') {
    const selected = playerBySerial.get(preferredSerial);
    if (selected) return selected;
    const dev = devices.find((d) => d.serialNumber === preferredSerial);
    return dev ? parsePlayerInfo(null, dev) : null;
  }

  const allStates = Array.from(playerBySerial.values());

  // 1. Any actively PLAYING device with a title
  const playing = allStates.filter((s) => s.state === 'PLAYING');
  if (playing.length > 0) {
    // Prefer lastActiveSerial if it's among currently playing
    const matchLast = playing.find((s) => s.deviceSerialNumber === lastActiveSerial);
    if (matchLast) return matchLast;
    // Prefer one with a title
    const withTitle = playing.find((s) => Boolean(s.title));
    return withTitle || playing[0];
  }

  // 2. Any PAUSED device with a title
  const pausedWithTitle = allStates.filter((s) => s.state === 'PAUSED' && Boolean(s.title));
  if (pausedWithTitle.length > 0) {
    const matchLast = pausedWithTitle.find((s) => s.deviceSerialNumber === lastActiveSerial);
    return matchLast || pausedWithTitle[0];
  }

  // 3. Last active device
  if (lastActiveSerial && playerBySerial.has(lastActiveSerial)) {
    return playerBySerial.get(lastActiveSerial);
  }

  // 4. First online device
  const firstOnline = devices.find((d) => d.online);
  if (firstOnline) {
    return playerBySerial.get(firstOnline.serialNumber) || parsePlayerInfo(null, firstOnline);
  }

  return null;
}

/**
 * Parse the JSON response from Alexa's `/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes` endpoint.
 * Returns a Map keyed by device serial number (dsn).
 */
export function parseAllDeviceVolumes(raw) {
  const result = new Map();
  const list = Array.isArray(raw?.volumes) ? raw.volumes : [];
  for (const item of list) {
    if (!item || typeof item.dsn !== 'string' || !item.dsn) continue;
    if (item.error) continue;
    if (typeof item.speakerVolume !== 'number' || Number.isNaN(item.speakerVolume)) continue;
    result.set(item.dsn, {
      volume: Math.max(0, Math.min(100, Math.round(item.speakerVolume))),
      muted: Boolean(item.speakerMuted),
    });
  }
  return result;
}

function cleanString(value) {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function cleanUrl(value) {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  if (trimmed.startsWith('https://') || trimmed.startsWith('http://')) {
    return trimmed;
  }
  return null;
}
