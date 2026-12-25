import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { EventEmitter } from 'node:events';
import {
  normalizeDevices,
  parseAllDeviceVolumes,
  parsePlayerInfo,
  selectActiveNowPlaying,
} from '../lib/parser.mjs';
import {
  clearAuthData,
  getAuthFilePath,
  loadAuthData,
  saveAuthData,
} from '../lib/authStore.mjs';
import { AlexaService, resolveLoginLanguage } from '../lib/alexaService.mjs';

test('normalizeDevices filters out app/non-audio devices and sorts online speakers first', () => {
  const raw = [
    {
      serialNumber: 'APP1',
      accountName: 'This Device',
      deviceFamily: 'VOX',
      capabilities: ['AUDIO_PLAYER'],
      online: true,
    },
    {
      serialNumber: 'GRP1',
      accountName: 'Everywhere',
      deviceFamily: 'WHA',
      deviceType: 'A3C9PE6TNYLTCH',
      capabilities: [],
      online: true,
    },
    {
      serialNumber: 'ECHO2',
      accountName: 'Kitchen Echo',
      deviceFamily: 'ECHO',
      capabilities: ['AUDIO_PLAYER', 'VOLUME_SETTING'],
      online: false,
    },
    {
      serialNumber: 'ECHO1',
      accountName: 'Living Room',
      deviceFamily: 'ECHO',
      capabilities: ['AUDIO_PLAYER', 'VOLUME_SETTING'],
      online: true,
    },
    {
      serialNumber: 'PLUG1',
      accountName: 'Smart Plug',
      deviceFamily: 'SMART_PLUG',
      capabilities: ['POWER_CONTROLLER'],
      online: true,
    },
  ];

  const result = normalizeDevices(raw);
  assert.equal(result.length, 3);
  assert.deepEqual(
    result.map((d) => d.serialNumber),
    ['ECHO1', 'GRP1', 'ECHO2']
  );
  assert.equal(result[1].isGroup, true);
  assert.equal(result[0].isGroup, false);
});

test('parsePlayerInfo extracts playing track metadata, art, progress, volume, and transport', () => {
  const device = { serialNumber: 'ECHO1', name: 'Living Room' };
  const raw = {
    playerInfo: {
      state: 'PLAYING',
      infoText: {
        title: 'Midnight City',
        subText1: 'M83',
        subText2: "Hurry Up, We're Dreaming",
      },
      provider: {
        providerDisplayName: 'Amazon Music',
      },
      mainArt: {
        url: 'https://example.com/art-large.jpg',
      },
      volume: {
        volume: 42,
        muted: false,
      },
      progress: {
        mediaProgress: 65,
        mediaLength: 243,
      },
      transport: {
        playPause: 'ENABLED',
        next: 'ENABLED',
        previous: 'DISABLED',
      },
    },
  };

  const parsed = parsePlayerInfo(raw, device);
  assert.equal(parsed.deviceSerialNumber, 'ECHO1');
  assert.equal(parsed.deviceName, 'Living Room');
  assert.equal(parsed.state, 'PLAYING');
  assert.equal(parsed.title, 'Midnight City');
  assert.equal(parsed.artist, 'M83');
  assert.equal(parsed.album, "Hurry Up, We're Dreaming");
  assert.equal(parsed.provider, 'Amazon Music');
  assert.equal(parsed.artUrl, 'https://example.com/art-large.jpg');
  assert.equal(parsed.volume, 42);
  assert.equal(parsed.muted, false);
  assert.equal(parsed.progressSeconds, 65);
  assert.equal(parsed.durationSeconds, 243);
  assert.equal(parsed.canPlayPause, true);
  assert.equal(parsed.canNext, true);
  assert.equal(parsed.canPrevious, false);
});

test('selectActiveNowPlaying prioritizes PLAYING speaker in auto mode and respects manual selection', () => {
  const devices = [
    { serialNumber: 'ECHO1', name: 'Office', online: true },
    { serialNumber: 'ECHO2', name: 'Kitchen', online: true },
  ];
  const map = new Map([
    [
      'ECHO1',
      {
        deviceSerialNumber: 'ECHO1',
        deviceName: 'Office',
        state: 'PAUSED',
        title: 'Paused Track',
      },
    ],
    [
      'ECHO2',
      {
        deviceSerialNumber: 'ECHO2',
        deviceName: 'Kitchen',
        state: 'PLAYING',
        title: 'Playing Track',
      },
    ],
  ]);

  const autoPick = selectActiveNowPlaying(map, devices, 'auto', 'ECHO1');
  assert.equal(autoPick.deviceSerialNumber, 'ECHO2');

  const manualPick = selectActiveNowPlaying(map, devices, 'ECHO1', 'ECHO2');
  assert.equal(manualPick.deviceSerialNumber, 'ECHO1');
});

test('authStore saves with 0600 permissions, loads, and clears data', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'now-playing-amz-test-'));
  process.env.NOW_PLAYING_AMZ_DATA_DIR = tmpDir;
  try {
    assert.equal(loadAuthData(), null);
    saveAuthData({ amazonPage: 'amazon.com', cookieData: { localCookie: 'abc' } });

    const stat = fs.statSync(getAuthFilePath());
    assert.equal(stat.mode & 0o777, 0o600);

    const loaded = loadAuthData();
    assert.equal(loaded.amazonPage, 'amazon.com');
    assert.equal(loaded.cookieData.localCookie, 'abc');

    clearAuthData();
    assert.equal(loadAuthData(), null);
  } finally {
    delete process.env.NOW_PLAYING_AMZ_DATA_DIR;
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('resolveLoginLanguage normalizes user locales into Accept-Language and Amazon proxy language', () => {
  assert.deepEqual(resolveLoginLanguage('en-US', 'amazon.com'), {
    acceptLanguage: 'en-US',
    amazonPageProxyLanguage: 'en_US',
  });

  assert.deepEqual(resolveLoginLanguage('fr_CA.UTF-8', 'amazon.ca'), {
    acceptLanguage: 'fr-CA',
    amazonPageProxyLanguage: 'fr_CA',
  });

  assert.deepEqual(resolveLoginLanguage('en_GB@rg=gbzzzz', 'amazon.co.uk'), {
    acceptLanguage: 'en-GB',
    amazonPageProxyLanguage: 'en_GB',
  });

  assert.deepEqual(resolveLoginLanguage('es-419', 'amazon.com'), {
    acceptLanguage: 'es-US',
    amazonPageProxyLanguage: 'es_US',
  });

  assert.deepEqual(resolveLoginLanguage('zh-Hans-US', 'amazon.com'), {
    acceptLanguage: 'zh-CN',
    amazonPageProxyLanguage: 'zh_CN',
  });

  assert.deepEqual(resolveLoginLanguage('ja', 'amazon.co.jp'), {
    acceptLanguage: 'ja-JP',
    amazonPageProxyLanguage: 'ja_JP',
  });
});

test('parsePlayerInfo ignores dummy volume (50) for WHA groups and parseAllDeviceVolumes parses real volumes', () => {
  const groupDevice = {
    serialNumber: 'WHA1',
    name: 'Office Speaker',
    isGroup: true,
    clusterMembers: ['M1', 'M2'],
  };
  const rawPlayer = {
    playerInfo: {
      state: 'PLAYING',
      infoText: { title: 'Track', subText1: 'Artist' },
      volume: { volume: 50, muted: false },
    },
  };

  const parsedGroup = parsePlayerInfo(rawPlayer, groupDevice);
  assert.equal(parsedGroup.volume, null);
  assert.equal(parsedGroup.muted, false);

  const parsedVolumes = parseAllDeviceVolumes({
    volumes: [
      { dsn: 'WHA1', speakerVolume: 13, speakerMuted: false, error: null },
      { dsn: 'M1', speakerVolume: 13, speakerMuted: true, error: null },
      { dsn: 'BAD', speakerVolume: 40, speakerMuted: false, error: 'TIMEOUT' },
      { dsn: 'CLAMP', speakerVolume: 120, speakerMuted: false, error: null },
    ],
  });
  assert.deepEqual(parsedVolumes.get('WHA1'), { volume: 13, muted: false });
  assert.deepEqual(parsedVolumes.get('M1'), { volume: 13, muted: true });
  assert.equal(parsedVolumes.has('BAD'), false);
  assert.deepEqual(parsedVolumes.get('CLAMP'), { volume: 100, muted: false });
});

test('AlexaService uses real allDeviceVolumes, sendSequenceCommand for volume, and propagates member ws-volume-change to WHA groups', async () => {
  const service = new AlexaService();
  const fakeAlexa = new EventEmitter();
  const calls = [];

  fakeAlexa.getAllDeviceVolumes = (cb) => {
    cb(null, {
      volumes: [
        { dsn: 'WHA1', speakerVolume: 13, speakerMuted: false, error: null },
        { dsn: 'M1', speakerVolume: 13, speakerMuted: false, error: null },
        { dsn: 'M2', speakerVolume: 13, speakerMuted: false, error: null },
      ],
    });
  };
  fakeAlexa.getPlayerInfo = (serial, cb) => {
    cb(null, {
      playerInfo: {
        state: 'PLAYING',
        infoText: { title: 'Song', subText1: 'Artist' },
        volume: { volume: 50, muted: false },
      },
    });
  };
  fakeAlexa.sendSequenceCommand = (serial, cmd, val, cb) => {
    calls.push({ method: 'sendSequenceCommand', serial, cmd, val });
    cb(null, { success: true });
  };
  fakeAlexa.sendCommand = (serial, cmd, val, cb) => {
    calls.push({ method: 'sendCommand', serial, cmd, val });
    cb(null);
  };

  service.alexa = fakeAlexa;
  service.status = 'connected';
  service.devices = normalizeDevices([
    {
      serialNumber: 'WHA1',
      accountName: 'Office Speaker',
      deviceFamily: 'WHA',
      deviceType: 'AP1F6KUH00XPV',
      capabilities: ['AUDIO_PLAYER', 'VOLUME_SETTING'],
      clusterMembers: ['M1', 'M2'],
      online: true,
    },
    {
      serialNumber: 'M1',
      accountName: 'Office Left',
      deviceFamily: 'ECHO',
      deviceType: 'A4ZXE0RM7LQ7A',
      capabilities: ['AUDIO_PLAYER', 'VOLUME_SETTING'],
      online: true,
    },
  ]);
  service.selectedSerial = 'WHA1';
  service._attachAlexaListeners(fakeAlexa);

  await service._pollPlayers();
  let snap = service.getSnapshot();
  assert.equal(snap.nowPlaying.volume, 13);

  // Subsequent getPlayerInfo returning dummy 50 must not overwrite real volume
  await service._refreshSingleDevice('WHA1', false);
  snap = service.getSnapshot();
  assert.equal(snap.nowPlaying.volume, 13);

  // ws-volume-change on a cluster member updates the parent WHA group
  fakeAlexa.emit('ws-volume-change', {
    deviceSerialNumber: 'M1',
    volume: 22,
    isMuted: false,
  });
  snap = service.getSnapshot();
  assert.equal(snap.nowPlaying.volume, 22);

  // Setting volume uses sendSequenceCommand (absolute volume), not sendCommand
  snap = await service.sendPlaybackCommand({ command: 'volume', value: 18, serialNumber: 'WHA1' });
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0], {
    method: 'sendSequenceCommand',
    serial: 'WHA1',
    cmd: 'volume',
    val: 18,
  });
  assert.equal(snap.nowPlaying.volume, 18);

  service.stop();
});

test('AlexaService._pollPlayers polls all online devices beyond 8 so speaker groups are auto-selected', async () => {
  const service = new AlexaService();
  const fakeAlexa = new EventEmitter();
  const polledSerials = [];

  fakeAlexa.getAllDeviceVolumes = (cb) => cb(null, { volumes: [] });
  fakeAlexa.getPlayerInfo = (serial, cb) => {
    polledSerials.push(serial);
    if (serial === 'WHA_OFFICE') {
      cb(null, {
        playerInfo: {
          state: 'PLAYING',
          infoText: { title: 'Clouds', subText1: 'Artist' },
        },
      });
    } else {
      cb(null, { playerInfo: { state: 'IDLE' } });
    }
  };

  const rawDevices = [];
  for (let i = 1; i <= 12; i++) {
    rawDevices.push({
      serialNumber: `ECHO_${String(i).padStart(2, '0')}`,
      accountName: `Speaker ${String(i).padStart(2, '0')}`,
      deviceFamily: 'ECHO',
      capabilities: ['AUDIO_PLAYER', 'VOLUME_SETTING'],
      online: true,
    });
  }
  rawDevices.push({
    serialNumber: 'WHA_OFFICE',
    accountName: 'Office Speaker',
    deviceFamily: 'WHA',
    deviceType: 'A3C9PE6TNYLTCH',
    capabilities: [],
    clusterMembers: ['ECHO_01', 'ECHO_02'],
    online: true,
  });

  service.alexa = fakeAlexa;
  service.status = 'connected';
  service.devices = normalizeDevices(rawDevices);
  service.selectedSerial = 'auto';

  await service._pollPlayers();

  assert.equal(polledSerials.length, 13);
  assert.ok(polledSerials.includes('WHA_OFFICE'));

  const snap = service.getSnapshot();
  assert.equal(snap.selectedSerial, 'auto');
  assert.equal(snap.nowPlaying?.deviceSerialNumber, 'WHA_OFFICE');
  assert.equal(snap.nowPlaying?.deviceName, 'Office Speaker');
  assert.equal(snap.nowPlaying?.state, 'PLAYING');
  assert.equal(snap.nowPlaying?.title, 'Clouds');

  service.stop();
});

test('AlexaService schedules parent WHA group refresh when a cluster member emits ws-media-change', () => {
  const service = new AlexaService();
  const fakeAlexa = new EventEmitter();
  const scheduled = [];

  service.alexa = fakeAlexa;
  service.status = 'connected';
  service.devices = normalizeDevices([
    {
      serialNumber: 'M1',
      accountName: 'Office Left',
      deviceFamily: 'ECHO',
      capabilities: ['AUDIO_PLAYER'],
      online: true,
    },
    {
      serialNumber: 'WHA1',
      accountName: 'Office Speaker',
      deviceFamily: 'WHA',
      deviceType: 'A3C9PE6TNYLTCH',
      clusterMembers: ['M1'],
      online: true,
    },
  ]);
  service._scheduleDeviceRefresh = (serial, delayMs) => {
    scheduled.push({ serial, delayMs });
  };
  service._attachAlexaListeners(fakeAlexa);

  fakeAlexa.emit('ws-media-change', { deviceSerialNumber: 'M1' });

  assert.deepEqual(
    scheduled.map((s) => s.serial),
    ['M1', 'WHA1']
  );

  service.stop();
});
