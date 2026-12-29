// Offline qualification only. Nothing here is loaded by the player.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {pathToFileURL} = require('node:url');

// Low-level alternating calibration signals. A changes at 2 s for the seek check.
function fixture(level) {
  const rate = 48000;
  const data = Buffer.alloc(44 + rate * 6 * 2);
  data.write('RIFF');
  data.write('WAVEfmt ', 8);
  data.write('data', 36);
  for (const [at, value] of [[4, data.length - 8], [16, 16], [24, rate],
      [28, rate * 2], [40, data.length - 44]]) data.writeUInt32LE(value, at);
  for (const [at, value] of [[20, 1], [22, 1], [32, 2], [34, 16]]) data.writeUInt16LE(value, at);
  for (let i = 0; i < rate * 6; i++) {
    const sample = level === 128 && i >= rate * 2 ? 384 : level;
    data.writeInt16LE(i % 32 < 16 ? sample : -sample, 44 + 2 * i);
  }
  return data;
}

const files = [128, 256].map((level, index) => ({
  name: index ? 'B.wav' : 'A.wav', mimeType: 'audio/wav', buffer: fixture(level)
}));

async function trial(delayedFirst) {
  const ctx = new AudioContext({sampleRate: 48000});
  const rows = [];
  let action, source, current, failure;
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
  const elapsed = () => performance.now() - action.input;
  // One clock and one mixed tap for the whole trial. Never send the input to speakers.
  const tap = ctx.createScriptProcessor(1024, 1, 1);
  tap.onaudioprocess = event => {
    event.outputBuffer.getChannelData(0).fill(0);
    if (!action || failure) return;
    const block = event.inputBuffer.getChannelData(0);
    const time = elapsed();
    let correct = 0;
    for (const value of block) {
      // Mixer arithmetic can move a sample by a fraction of one PCM16 unit.
      const level = Math.round(Math.abs(value) * 32768);
      if (level === action.expected) {
        correct++;
        if (action.firstMatchFrame === undefined) {
          action.firstMatchFrame = action.frames;
          action.leadingSilenceFrames = action.frames - (action.lastOldFrame ?? -1) - 1;
        }
      }
      else if (level !== 0 && (level !== action.previous || action.first !== undefined || action.firstMatchFrame !== undefined)) {
        failure = 'unexpected PCM';
      } else if (level) action.lastOldFrame = action.frames;
      action.frames++;
    }
    if (correct >= 128 && (action.expected || correct === block.length)) {
      action.first ??= time;
      action.blocks++;
    } else if (action.first !== undefined) {
      failure = 'interrupted PCM';
    }
  };
  tap.connect(ctx.destination);
  const open = deck.open;
  deck.open = file => {
    const medium = open(file);
    action.selected = elapsed();
    source = ctx.createMediaElementSource(medium.audio);
    source.connect(tap);
    const release = medium.release;
    const node = source;
    medium.release = () => { node.disconnect(); release(); };
    return medium;
  };

  async function run(name, index, expected, delay = 0) {
    const previous = action?.expected ?? 0;
    action = {name, index, expected, previous, delay, blocks: 0, frames: 0, input: performance.now()};
    rows.push(action);
    if (name === 'interrupt') {
      // An out-of-band pause must reach the player via the browser's own event.
      current.audio.pause();
    } else if (name === 'seek') {
      const slider = document.getElementById('seek');
      slider.value = '3';
      slider.dispatchEvent(new Event('change'));
    } else {
      document.getElementById(name === 'next' ? 'skip' : 'toggle').click();
    }
    action.handler = elapsed();
    if (deck.current !== deck.entries[index] || !deck.media) throw Error('wrong occurrence');
    if (name === 'next' && deck.media === current) throw Error('old media retained');
    current = deck.media;
    while (!failure && action.blocks < 2) {
      if (elapsed() > 2500) throw Error('PCM deadline');
      await wait(2);
    }
    if (failure) throw Error(failure);
    if (deck.media !== current || deck.current !== deck.entries[index] ||
        deck.phase !== (expected ? 'playing' : 'paused')) throw Error('wrong end state');
    action.confirmed = elapsed();
    if (action.confirmed > 2500) throw Error('PCM deadline');
  }

  try {
    await ctx.resume();
    if (ctx.sampleRate !== 48000 || tracks.length !== 2) throw Error('fixture unavailable');
    for (const name of ['A.wav', 'B.wav', 'A.wav']) {
      deck.append(tracks.find(track => track.file.name === name));
    }
    document.getElementById('queueTab').click();
    // Delay admission to playback without changing the measured input timestamp.
    const play = HTMLMediaElement.prototype.play;
    HTMLMediaElement.prototype.play = async function() {
      if (action.delay) await wait(action.delay);
      action.playCall = elapsed();
      return play.call(this);
    };
    await run('play', 0, 128);
    await run('pause', 0, 0);
    await run('resume', 0, 128);
    await run('seek', 0, 384);
    await run('next', 1, 256, delayedFirst ? 100 : 0);
    await run('next', 2, 128, delayedFirst ? 0 : 100);
    await run('interrupt', 2, 0);
    await run('recover', 2, 128);
    return {rows};
  } catch (error) {
    return {rows, failure: error.message};
  } finally {
    deck.stop();
    tap.disconnect();
    await ctx.close();
  }
}

async function main() {
  if (process.argv.length === 4 && process.argv[2] === '--fixtures') {
    const dir = process.argv[3];
    fs.mkdirSync(dir, {mode: 0o700});
    for (const f of files) fs.writeFileSync(path.join(dir, f.name), f.buffer, {flag: 'wx'});
    return;
  }
  assert.equal(process.argv.length, 2, 'usage: node docs/playback-trial.cjs [--fixtures NEW_DIRECTORY]');
  const {createHash} = require('node:crypto');
  const trialSHA256 = createHash('sha256').update(fs.readFileSync(__filename)).digest('hex');
  const {chromium} = require('playwright');
  const browser = await chromium.launch({chromiumSandbox: true,
    args: ['--mute-audio', '--disable-background-networking', '--autoplay-policy=no-user-gesture-required']});
  const control = [];
  try {
    for (let i = 0; i < 12; i++) {
      const page = await browser.newPage({offline: true, serviceWorkers: 'block'});
      let unexpected = false;
      page.on('pageerror', () => { unexpected = true; });
      await page.route('**/*', route => {
        if (route.request().url().startsWith('file:')) return route.continue();
        unexpected = true;
        return route.abort();
      });
      await page.goto(pathToFileURL(path.join(__dirname, '../browser/index.html')).href);
      const [chooser] = await Promise.all([page.waitForEvent('filechooser'),
        page.getByRole('button', {name: 'Choose WAV files'}).click()]);
      await chooser.setFiles(files);
      await page.waitForFunction(() => tracks.length === 2, null, {timeout: 5000});
      const result = await page.evaluate(trial, i % 2 === 0);
      console.log(JSON.stringify({trial: i, trialSHA256, browser: browser.version(), unexpected, ...result}));
      await page.close();
      assert(!unexpected && !result.failure, result.failure || 'page error or external request');
      const next = result.rows.filter(row => row.name === 'next');
      control.push(next.find(row => row.delay).first - next.find(row => !row.delay).first);
    }
    control.sort((a, b) => a - b);
    const recovered = (control[5] + control[6]) / 2;
    assert(recovered >= 70 && recovered <= 130, 'failed to recover the 100 ms control');
  } finally {
    await browser.close();
  }
}

main().catch(error => { console.error(error); process.exitCode = 1; });
