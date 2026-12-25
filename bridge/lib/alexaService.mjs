import { EventEmitter } from 'node:events';
import AlexaRemote from 'alexa-remote2';
import { clearAuthData, loadAuthData, saveAuthData } from './authStore.mjs';
import {
  normalizeDevices,
  parseAllDeviceVolumes,
  parsePlayerInfo,
  selectActiveNowPlaying,
} from './parser.mjs';

const SUPPORTED_AMAZON_PAGES = new Set([
  'amazon.com',
  'amazon.co.uk',
  'amazon.de',
  'amazon.ca',
  'amazon.com.au',
  'amazon.co.jp',
  'amazon.fr',
  'amazon.it',
  'amazon.es',
  'amazon.in',
]);

const AMAZON_PAGE_TO_LANGUAGE = {
  'amazon.com': 'en-US',
  'amazon.co.uk': 'en-GB',
  'amazon.de': 'de-DE',
  'amazon.ca': 'en-CA',
  'amazon.com.au': 'en-AU',
  'amazon.co.jp': 'ja-JP',
  'amazon.fr': 'fr-FR',
  'amazon.it': 'it-IT',
  'amazon.es': 'es-ES',
  'amazon.in': 'en-IN',
};

export function resolveLoginLanguage(requestedLocale, amazonPage) {
  const fallbackTag = AMAZON_PAGE_TO_LANGUAGE[amazonPage] || 'en-US';
  const systemTag = (() => {
    try {
      return Intl.DateTimeFormat().resolvedOptions().locale;
    } catch {
      return null;
    }
  })();

  const candidates = [requestedLocale, systemTag, fallbackTag];

  for (const raw of candidates) {
    if (typeof raw !== 'string' || !raw.trim()) continue;
    // Strip POSIX modifiers (@...) and encodings (.UTF-8), convert underscores to hyphens
    const cleaned = raw.trim().split(/[@.]/)[0].replace(/_/g, '-');
    if (!cleaned || cleaned.toUpperCase() === 'C' || cleaned.toUpperCase() === 'POSIX') {
      continue;
    }

    try {
      const parsed = new Intl.Locale(cleaned);
      const language = parsed.language?.toLowerCase();
      if (!language || language === 'und') continue;

      let region = parsed.region?.toUpperCase();
      const script = parsed.script;

      if (language === 'zh') {
        if (script === 'Hans' && region !== 'CN' && region !== 'SG') {
          region = 'CN';
        } else if (script === 'Hant' && region !== 'TW' && region !== 'HK') {
          region = 'TW';
        }
      }

      if (!region || !/^[A-Z]{2}$/.test(region)) {
        if (language === 'es' && region === '419') {
          region = 'US';
        } else {
          region = new Intl.Locale(language).maximize().region?.toUpperCase() || 'US';
        }
      }

      return {
        acceptLanguage: `${language}-${region}`,
        amazonPageProxyLanguage: `${language}_${region}`,
      };
    } catch {
      continue;
    }
  }

  return {
    acceptLanguage: 'en-US',
    amazonPageProxyLanguage: 'en_US',
  };
}

export class AlexaService extends EventEmitter {
  constructor(options = {}) {
    super();
    this.proxyPort = options.proxyPort || Number(process.env.ALEXA_PROXY_PORT || 48732);
    this.status = 'unauthenticated'; // unauthenticated | authenticating | connecting | connected | error
    this.error = null;
    this.proxyUrl = null;
    this.amazonPage = 'amazon.com';
    this.wsConnected = false;

    this.devices = [];
    this.playerBySerial = new Map();
    this.volumeBySerial = new Map();
    this.volumeCommandHoldUntil = new Map();
    this.selectedSerial = 'auto';
    this.lastActiveSerial = null;

    this.alexa = null;
    this.pollTimer = null;
    this.volumeRefreshTimer = null;
    this.refreshDebounceTimers = new Map();
    this.isPolling = false;
  }

  /**
   * Initialize from saved credentials if present.
   */
  async boot() {
    const saved = loadAuthData();
    if (saved && saved.cookieData) {
      this.amazonPage = saved.amazonPage || 'amazon.com';
      await this._connectWithSavedCookie(saved.cookieData, this.amazonPage);
    } else {
      this.status = 'unauthenticated';
      this._emitState();
    }
  }

  getSnapshot() {
    const rawNowPlaying = selectActiveNowPlaying(
      this.playerBySerial,
      this.devices,
      this.selectedSerial,
      this.lastActiveSerial
    );

    let nowPlaying = rawNowPlaying;
    if (rawNowPlaying) {
      const npDevice = this.devices.find((d) => d.serialNumber === rawNowPlaying.deviceSerialNumber);
      if (npDevice) {
        const resolvedVol = this._resolveDeviceVolume(npDevice, rawNowPlaying);
        if (resolvedVol.volume !== rawNowPlaying.volume || resolvedVol.muted !== rawNowPlaying.muted) {
          nowPlaying = {
            ...rawNowPlaying,
            volume: resolvedVol.volume,
            muted: resolvedVol.muted,
          };
        }
      }
    }

    const devicesWithState = this.devices.map((d) => {
      const p = this.playerBySerial.get(d.serialNumber);
      const resolvedVol = this._resolveDeviceVolume(d, p);
      return {
        ...d,
        playbackState: p?.state || 'IDLE',
        currentTitle: p?.title || null,
        volume: resolvedVol.volume,
      };
    });

    return {
      status: this.status,
      error: this.error,
      proxyUrl: this.proxyUrl,
      amazonPage: this.amazonPage,
      wsConnected: this.wsConnected,
      selectedSerial: this.selectedSerial,
      devices: devicesWithState,
      nowPlaying,
      updatedAt: new Date().toISOString(),
    };
  }

  /**
   * Begin interactive browser proxy login for Amazon Alexa.
   */
  async startAuth(requestedAmazonPage, options = {}) {
    const amazonPage = SUPPORTED_AMAZON_PAGES.has(requestedAmazonPage)
      ? requestedAmazonPage
      : this.amazonPage || 'amazon.com';
    const { acceptLanguage, amazonPageProxyLanguage } = resolveLoginLanguage(
      options.locale,
      amazonPage
    );

    this.amazonPage = amazonPage;
    this._teardownAlexa();

    const expectedProxyUrl = `http://127.0.0.1:${this.proxyPort}`;
    this.status = 'authenticating';
    this.error = null;
    this.proxyUrl = expectedProxyUrl;
    this._emitState();

    const alexa = new AlexaRemote();
    this.alexa = alexa;
    this._attachAlexaListeners(alexa);

    return new Promise((resolve) => {
      let resolved = false;
      const safeResolve = (result) => {
        if (!resolved) {
          resolved = true;
          resolve(result);
        }
      };

      const initOptions = {
        proxyOnly: true,
        proxyOwnIp: '127.0.0.1',
        proxyListenBind: '127.0.0.1',
        proxyPort: this.proxyPort,
        amazonPage,
        baseAmazonPage: amazonPage === 'amazon.co.jp' ? 'amazon.co.jp' : 'amazon.com',
        acceptLanguage,
        amazonPageProxyLanguage,
        useWsMqtt: true,
        cookieRefreshInterval: 4 * 24 * 60 * 60 * 1000,
        bluetooth: false,
        notifications: false,
        logger: (msg) => {
          if (process.env.DEBUG_ALEXA) {
            console.error('[alexa-remote]', msg);
          }
        },
      };

      alexa.init(initOptions, (err) => {
        // Guard against stale callbacks if instance was replaced
        if (this.alexa !== alexa) return;

        if (err) {
          const msg = err.message || String(err);
          const urlMatch = msg.match(/https?:\/\/[^\s]+/i);
          if (/please open/i.test(msg) || urlMatch) {
            this.proxyUrl = urlMatch ? urlMatch[0].replace(/\/+$/, '') : expectedProxyUrl;
            this.status = 'authenticating';
            this.error = null;
            this._emitState();
            safeResolve({ ok: true, proxyUrl: this.proxyUrl });
            return;
          }

          this.status = 'error';
          this.error = msg;
          this.proxyUrl = null;
          this._emitState();
          safeResolve({ ok: false, error: msg });
          return;
        }

        // Login succeeded!
        this._persistCurrentCookie(alexa);
        this.status = 'connected';
        this.error = null;
        this.proxyUrl = null;
        this._emitState();
        safeResolve({ ok: true, connected: true });
        this._onConnected();
      });

      // Fallback resolve so HTTP caller isn't left hanging if proxy starts silently
      setTimeout(() => {
        safeResolve({ ok: true, proxyUrl: this.proxyUrl || expectedProxyUrl });
      }, 1500);
    });
  }

  async logout() {
    this._teardownAlexa();
    clearAuthData();
    this.devices = [];
    this.playerBySerial.clear();
    this.volumeBySerial.clear();
    this.volumeCommandHoldUntil.clear();
    this.selectedSerial = 'auto';
    this.lastActiveSerial = null;
    this.wsConnected = false;
    this.proxyUrl = null;
    this.error = null;
    this.status = 'unauthenticated';
    this._emitState();
  }

  selectDevice(serialNumber) {
    if (!serialNumber || serialNumber === 'auto') {
      this.selectedSerial = 'auto';
      if (this.status === 'connected') {
        this._pollPlayers();
      }
    } else {
      this.selectedSerial = String(serialNumber);
      this._refreshSingleDevice(this.selectedSerial);
    }
    this._emitState();
    return this.getSnapshot();
  }

  async sendPlaybackCommand({ command, value, serialNumber }) {
    if (!this.alexa || this.status !== 'connected') {
      throw new Error('Not connected to Alexa');
    }

    const active = selectActiveNowPlaying(
      this.playerBySerial,
      this.devices,
      serialNumber || this.selectedSerial,
      this.lastActiveSerial
    );
    const targetSerial = serialNumber || active?.deviceSerialNumber;
    if (!targetSerial) {
      throw new Error('No Alexa speaker available');
    }

    const allowed = new Set(['play', 'pause', 'next', 'previous', 'volume']);
    if (!allowed.has(command)) {
      throw new Error(`Unsupported command: ${command}`);
    }

    const cmdValue = command === 'volume' ? Math.max(0, Math.min(100, Math.round(Number(value)))) : undefined;
    const targetDevice = this.devices.find((d) => d.serialNumber === targetSerial) || null;

    if (command === 'volume') {
      const holdUntil = Date.now() + 2500;
      this.volumeCommandHoldUntil.set(targetSerial, holdUntil);
      if (targetDevice?.isGroup && Array.isArray(targetDevice.clusterMembers)) {
        for (const memberSerial of targetDevice.clusterMembers) {
          this.volumeCommandHoldUntil.set(memberSerial, holdUntil);
        }
      }

      // Use Alexa.DeviceControls.Volume sequence command so WHA stereo pairs and
      // multi-room groups receive an exact absolute volume (0..100). /api/np/command's
      // VolumeLevelCommand treats 50 as a relative midpoint on WHA devices.
      await this._sendAbsoluteVolume(targetSerial, cmdValue, Boolean(targetDevice?.isGroup));

      const now = Date.now();
      const volEntry = { volume: cmdValue, muted: cmdValue === 0, updatedAt: now };
      this.volumeBySerial.set(targetSerial, volEntry);
      if (targetDevice?.isGroup && Array.isArray(targetDevice.clusterMembers)) {
        for (const memberSerial of targetDevice.clusterMembers) {
          this.volumeBySerial.set(memberSerial, volEntry);
          const memberPlayer = this.playerBySerial.get(memberSerial);
          if (memberPlayer) {
            memberPlayer.volume = cmdValue;
            memberPlayer.muted = cmdValue === 0;
            memberPlayer.updatedAt = new Date(now).toISOString();
          }
        }
      }

      const current = this.playerBySerial.get(targetSerial);
      if (current) {
        current.volume = cmdValue;
        current.muted = cmdValue === 0;
        current.updatedAt = new Date(now).toISOString();
      }
      this._emitState();

      // Reconcile with Alexa's real device volumes once propagation settles
      this._scheduleVolumeRefresh(2600);
      return this.getSnapshot();
    }

    await new Promise((resolve, reject) => {
      this.alexa.sendCommand(targetSerial, command, cmdValue, (err) => {
        if (err) return reject(err);
        resolve();
      });
    });

    // Optimistic local state update for snappy UI
    const current = this.playerBySerial.get(targetSerial);
    if (current) {
      if (command === 'play') current.state = 'PLAYING';
      if (command === 'pause') current.state = 'PAUSED';
      current.updatedAt = new Date().toISOString();
      this._emitState();
    }

    // Confirm real state shortly after
    this._scheduleDeviceRefresh(targetSerial, 600);
    if (command === 'next' || command === 'previous') {
      this._scheduleDeviceRefresh(targetSerial, 1800);
    }

    return this.getSnapshot();
  }

  async refreshAll() {
    if (!this.alexa || this.status !== 'connected') {
      return this.getSnapshot();
    }
    await this._fetchDevices();
    await this._pollPlayers();
    return this.getSnapshot();
  }

  stop() {
    this._teardownAlexa();
  }

  // --- Internal helpers ---

  async _connectWithSavedCookie(cookieData, amazonPage) {
    this._teardownAlexa();
    this.status = 'connecting';
    this.error = null;
    this.proxyUrl = null;
    this._emitState();

    const alexa = new AlexaRemote();
    this.alexa = alexa;
    this._attachAlexaListeners(alexa);

    const { acceptLanguage, amazonPageProxyLanguage } = resolveLoginLanguage(null, amazonPage);

    const initOptions = {
      cookie: cookieData,
      amazonPage,
      baseAmazonPage: amazonPage === 'amazon.co.jp' ? 'amazon.co.jp' : 'amazon.com',
      acceptLanguage,
      amazonPageProxyLanguage,
      useWsMqtt: true,
      cookieRefreshInterval: 4 * 24 * 60 * 60 * 1000,
      bluetooth: false,
      notifications: false,
      proxyOnly: false,
      logger: (msg) => {
        if (process.env.DEBUG_ALEXA) {
          console.error('[alexa-remote]', msg);
        }
      },
    };

    return new Promise((resolve) => {
      alexa.init(initOptions, (err) => {
        if (this.alexa !== alexa) return resolve();

        if (err) {
          // Saved cookie expired or cannot auto-refresh; require user sign-in
          this.status = 'unauthenticated';
          this.error = 'Amazon session expired. Please sign in again.';
          this.proxyUrl = null;
          this._emitState();
          return resolve();
        }

        this._persistCurrentCookie(alexa);
        this.status = 'connected';
        this.error = null;
        this._emitState();
        this._onConnected();
        resolve();
      });
    });
  }

  _attachAlexaListeners(alexa) {
    alexa.on('cookie', () => {
      if (this.alexa !== alexa) return;
      this._persistCurrentCookie(alexa);
    });

    alexa.on('ws-connect', () => {
      if (this.alexa !== alexa) return;
      this.wsConnected = true;
      this._emitState();
    });

    alexa.on('ws-disconnect', () => {
      if (this.alexa !== alexa) return;
      this.wsConnected = false;
      this._emitState();
    });

    alexa.on('ws-error', () => {
      if (this.alexa !== alexa) return;
      this.wsConnected = false;
    });

    alexa.on('ws-audio-player-state-change', (evt) => {
      if (this.alexa !== alexa || !evt?.deviceSerialNumber) return;
      const serial = evt.deviceSerialNumber;
      if (evt.audioPlayerState === 'PLAYING') {
        this.lastActiveSerial = serial;
      }
      const existing = this.playerBySerial.get(serial);
      if (existing) {
        if (evt.audioPlayerState === 'PLAYING') existing.state = 'PLAYING';
        else if (evt.audioPlayerState === 'INTERRUPTED') existing.state = 'PAUSED';
        else if (evt.audioPlayerState === 'FINISHED') existing.state = 'IDLE';
        existing.updatedAt = new Date().toISOString();
        this._emitState();
      }
      this._scheduleDeviceAndParentGroupRefresh(serial, 500);
    });

    alexa.on('ws-media-change', (evt) => {
      if (this.alexa !== alexa || !evt?.deviceSerialNumber) return;
      this.lastActiveSerial = evt.deviceSerialNumber;
      this._scheduleDeviceAndParentGroupRefresh(evt.deviceSerialNumber, 450);
    });

    alexa.on('ws-media-queue-change', (evt) => {
      if (this.alexa !== alexa || !evt?.deviceSerialNumber) return;
      this._scheduleDeviceAndParentGroupRefresh(evt.deviceSerialNumber, 600);
    });

    alexa.on('ws-media-progress-change', (evt) => {
      if (this.alexa !== alexa || !evt?.deviceSerialNumber) return;
      const existing = this.playerBySerial.get(evt.deviceSerialNumber);
      if (existing && typeof evt.mediaProgress === 'number') {
        existing.progressSeconds = Math.round(evt.mediaProgress / 1000);
        if (typeof evt.mediaLength === 'number' && evt.mediaLength > 0) {
          existing.durationSeconds = Math.round(evt.mediaLength / 1000);
        }
        existing.updatedAt = new Date().toISOString();
        this._emitState();
      }
    });

    alexa.on('ws-volume-change', (evt) => {
      if (this.alexa !== alexa || !evt?.deviceSerialNumber) return;
      if (typeof evt.volume !== 'number') return;

      const serial = evt.deviceSerialNumber;
      const vol = Math.max(0, Math.min(100, Math.round(evt.volume)));
      const muted = Boolean(evt.isMuted);
      const now = Date.now();
      const isoNow = new Date(now).toISOString();

      const applyIfAllowed = (targetSerial) => {
        const holdUntil = this.volumeCommandHoldUntil.get(targetSerial) || 0;
        const cached = this.volumeBySerial.get(targetSerial);
        if (now < holdUntil && cached && cached.volume !== vol) {
          return false;
        }
        this.volumeBySerial.set(targetSerial, { volume: vol, muted, updatedAt: now });
        const existing = this.playerBySerial.get(targetSerial);
        if (existing) {
          existing.volume = vol;
          existing.muted = muted;
          existing.updatedAt = isoNow;
        }
        return true;
      };

      let changed = applyIfAllowed(serial);

      // Volume changes on stereo pairs / multi-room groups often emit ws-volume-change
      // on individual cluster member serials rather than the virtual WHA group serial.
      for (const dev of this.devices) {
        if (dev.isGroup && Array.isArray(dev.clusterMembers) && dev.clusterMembers.includes(serial)) {
          if (applyIfAllowed(dev.serialNumber)) {
            changed = true;
          }
        }
      }

      if (changed) {
        this._emitState();
      }
    });
  }

  _persistCurrentCookie(alexa) {
    if (alexa.cookieData) {
      saveAuthData({
        amazonPage: this.amazonPage,
        cookieData: alexa.cookieData,
        savedAt: new Date().toISOString(),
      });
    } else if (alexa.cookie) {
      saveAuthData({
        amazonPage: this.amazonPage,
        cookieData: alexa.cookie,
        savedAt: new Date().toISOString(),
      });
    }
  }

  async _onConnected() {
    await this._fetchDevices();
    await this._pollPlayers();
    this._scheduleNextPoll();
  }

  async _fetchDevices() {
    if (!this.alexa) return;
    return new Promise((resolve) => {
      this.alexa.getDevices((err, res) => {
        if (!err && res && Array.isArray(res.devices)) {
          this.devices = normalizeDevices(res.devices);
          this._emitState();
        }
        resolve();
      });
    });
  }

  async _pollPlayers() {
    if (!this.alexa || this.status !== 'connected' || this.isPolling) return;
    this.isPolling = true;
    try {
      const targetDevices =
        this.selectedSerial !== 'auto'
          ? this.devices.filter((d) => d.serialNumber === this.selectedSerial)
          : this.devices.filter((d) => d.online);

      // Query all online speakers (including speaker groups) in concurrent batches alongside real device volumes
      const batchSize = 8;
      const volumesPromise = this._fetchAllDeviceVolumes(false);
      for (let i = 0; i < targetDevices.length; i += batchSize) {
        const batch = targetDevices.slice(i, i + batchSize);
        await Promise.all(
          batch.map((dev) => this._refreshSingleDevice(dev.serialNumber, false))
        );
      }
      await volumesPromise;
      this._emitState();
    } finally {
      this.isPolling = false;
    }
  }

  async _refreshSingleDevice(serialNumber, emit = true) {
    if (!this.alexa || !serialNumber) return;
    const device = this.devices.find((d) => d.serialNumber === serialNumber);
    if (!device) return;

    return new Promise((resolve) => {
      this.alexa.getPlayerInfo(serialNumber, (err, res) => {
        if (!err && res) {
          const parsed = parsePlayerInfo(res, device);
          const now = Date.now();
          const holdUntil = this.volumeCommandHoldUntil.get(serialNumber) || 0;
          if (!device.isGroup && typeof parsed.volume === 'number' && now >= holdUntil && !this.volumeBySerial.has(serialNumber)) {
            this.volumeBySerial.set(serialNumber, {
              volume: parsed.volume,
              muted: Boolean(parsed.muted),
              updatedAt: now,
            });
          }
          const resolvedVol = this._resolveDeviceVolume(device, parsed);
          parsed.volume = resolvedVol.volume;
          parsed.muted = resolvedVol.muted;
          this.playerBySerial.set(serialNumber, parsed);
          if (parsed.state === 'PLAYING') {
            this.lastActiveSerial = serialNumber;
          }
          if (emit) {
            this._emitState();
          }
        }
        resolve();
      });
    });
  }

  async _sendAbsoluteVolume(targetSerial, volumeLevel, isGroup) {
    return new Promise((resolve, reject) => {
      const finishFallback = (seqErr) => {
        if (isGroup || typeof this.alexa?.sendCommand !== 'function') {
          return reject(seqErr);
        }
        this.alexa.sendCommand(targetSerial, 'volume', volumeLevel, (cmdErr) => {
          if (cmdErr) return reject(cmdErr);
          resolve();
        });
      };

      if (typeof this.alexa?.sendSequenceCommand !== 'function') {
        return finishFallback(new Error('sendSequenceCommand unavailable'));
      }

      this.alexa.sendSequenceCommand(targetSerial, 'volume', volumeLevel, (err) => {
        if (err) return finishFallback(err);
        resolve();
      });
    });
  }

  async _fetchAllDeviceVolumes(emit = false) {
    if (!this.alexa || typeof this.alexa.getAllDeviceVolumes !== 'function') return;
    return new Promise((resolve) => {
      this.alexa.getAllDeviceVolumes((err, res) => {
        if (!err && res) {
          const parsedVolumes = parseAllDeviceVolumes(res);
          const now = Date.now();
          const isoNow = new Date(now).toISOString();
          for (const [serial, entry] of parsedVolumes.entries()) {
            const holdUntil = this.volumeCommandHoldUntil.get(serial) || 0;
            if (now < holdUntil) continue;
            this.volumeBySerial.set(serial, { ...entry, updatedAt: now });
            const existing = this.playerBySerial.get(serial);
            if (existing) {
              existing.volume = entry.volume;
              existing.muted = entry.muted;
              existing.updatedAt = isoNow;
            }
          }
          if (emit) {
            this._emitState();
          }
        }
        resolve();
      });
    });
  }

  _resolveDeviceVolume(device, fallbackPlayer = null) {
    if (!device) {
      return {
        volume: typeof fallbackPlayer?.volume === 'number' ? fallbackPlayer.volume : null,
        muted: Boolean(fallbackPlayer?.muted),
      };
    }

    const cached = this.volumeBySerial.get(device.serialNumber);
    if (cached && typeof cached.volume === 'number') {
      return { volume: cached.volume, muted: Boolean(cached.muted) };
    }

    if (device.isGroup && Array.isArray(device.clusterMembers) && device.clusterMembers.length > 0) {
      const memberEntries = device.clusterMembers
        .map((s) => this.volumeBySerial.get(s))
        .filter((e) => e && typeof e.volume === 'number');
      if (memberEntries.length > 0) {
        const avg = Math.round(
          memberEntries.reduce((sum, e) => sum + e.volume, 0) / memberEntries.length
        );
        const allMuted = memberEntries.every((e) => e.muted);
        return { volume: avg, muted: allMuted };
      }
      return { volume: null, muted: false };
    }

    if (!device.isGroup && typeof fallbackPlayer?.volume === 'number') {
      return { volume: fallbackPlayer.volume, muted: Boolean(fallbackPlayer.muted) };
    }

    return { volume: null, muted: false };
  }

  _scheduleVolumeRefresh(delayMs = 2600) {
    if (this.volumeRefreshTimer) {
      clearTimeout(this.volumeRefreshTimer);
    }
    this.volumeRefreshTimer = setTimeout(() => {
      this.volumeRefreshTimer = null;
      this._fetchAllDeviceVolumes(true);
    }, delayMs);
  }

  _getParentGroupSerials(memberSerial) {
    const parents = [];
    for (const dev of this.devices) {
      if (dev.isGroup && Array.isArray(dev.clusterMembers) && dev.clusterMembers.includes(memberSerial)) {
        parents.push(dev.serialNumber);
      }
    }
    return parents;
  }

  _scheduleDeviceAndParentGroupRefresh(serialNumber, delayMs = 500) {
    this._scheduleDeviceRefresh(serialNumber, delayMs);
    for (const groupSerial of this._getParentGroupSerials(serialNumber)) {
      this._scheduleDeviceRefresh(groupSerial, delayMs);
    }
  }

  _scheduleDeviceRefresh(serialNumber, delayMs = 500) {
    const prev = this.refreshDebounceTimers.get(serialNumber);
    if (prev) clearTimeout(prev);
    const timer = setTimeout(() => {
      this.refreshDebounceTimers.delete(serialNumber);
      this._refreshSingleDevice(serialNumber, true);
    }, delayMs);
    this.refreshDebounceTimers.set(serialNumber, timer);
  }

  _scheduleNextPoll() {
    if (this.pollTimer) {
      clearTimeout(this.pollTimer);
      this.pollTimer = null;
    }
    if (this.status !== 'connected') return;

    const active = selectActiveNowPlaying(
      this.playerBySerial,
      this.devices,
      this.selectedSerial,
      this.lastActiveSerial
    );
    const isPlaying = active?.state === 'PLAYING';
    const intervalMs = isPlaying ? 8000 : 20000;

    this.pollTimer = setTimeout(async () => {
      await this._pollPlayers();
      this._scheduleNextPoll();
    }, intervalMs);
  }

  _teardownAlexa() {
    if (this.pollTimer) {
      clearTimeout(this.pollTimer);
      this.pollTimer = null;
    }
    if (this.volumeRefreshTimer) {
      clearTimeout(this.volumeRefreshTimer);
      this.volumeRefreshTimer = null;
    }
    for (const timer of this.refreshDebounceTimers.values()) {
      clearTimeout(timer);
    }
    this.refreshDebounceTimers.clear();
    this.volumeCommandHoldUntil.clear();

    if (this.alexa) {
      try {
        this.alexa.stopProxyServer?.();
      } catch {
        // Ignore
      }
      try {
        this.alexa.stop?.();
      } catch {
        // Ignore
      }
      this.alexa.removeAllListeners?.();
      this.alexa = null;
    }
  }

  _emitState() {
    this.emit('state', this.getSnapshot());
  }
}
