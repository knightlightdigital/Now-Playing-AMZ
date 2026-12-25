import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export function getDataDir() {
  if (process.env.NOW_PLAYING_AMZ_DATA_DIR) {
    return process.env.NOW_PLAYING_AMZ_DATA_DIR;
  }
  return path.join(os.homedir(), 'Library', 'Application Support', 'NowPlayingAMZ');
}

export function getAuthFilePath() {
  return path.join(getDataDir(), 'auth.json');
}

export function loadAuthData() {
  const filePath = getAuthFilePath();
  try {
    if (!fs.existsSync(filePath)) return null;
    const raw = fs.readFileSync(filePath, 'utf8');
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object') return null;
    return parsed;
  } catch {
    return null;
  }
}

export function saveAuthData(data) {
  const dir = getDataDir();
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const filePath = getAuthFilePath();
  const payload = JSON.stringify(data, null, 2);
  fs.writeFileSync(filePath, payload, { encoding: 'utf8', mode: 0o600 });
  try {
    fs.chmodSync(filePath, 0o600);
  } catch {
    // Best-effort permission tightening
  }
}

export function clearAuthData() {
  const filePath = getAuthFilePath();
  try {
    if (fs.existsSync(filePath)) {
      fs.unlinkSync(filePath);
    }
  } catch {
    // Ignore if already deleted
  }
}
