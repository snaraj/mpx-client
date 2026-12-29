// README.md → docs/local-player.png. See browser/README.md for the steps.
'use strict';
const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {pathToFileURL} = require('node:url');

function silence() {
  // Six seconds of mono PCM, signed 16-bit at 44.1 kHz.
  const bytes = 6 * 44100 * 2;
  const wav = Buffer.alloc(44 + bytes);
  wav.write('RIFF');
  wav.writeUInt32LE(36 + bytes, 4);
  wav.write('WAVEfmt ', 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(44100, 24);
  wav.writeUInt32LE(88200, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write('data', 36);
  wav.writeUInt32LE(bytes, 40);
  return wav;
}

async function capture() {
  assert(process.argv.length === 2 || (process.argv.length === 3 && process.argv[2] === '--check'));
  const target = path.join(__dirname, 'local-player.png');
  assert(fs.readFileSync(path.join(__dirname, '../README.md'), 'utf8').includes('](docs/local-player.png)'));
  const names = ['Alder Field - Crossing - Folded Map', 'Lumen Reed - Amber - Cut Glass',
    'Woven Isle - Inlet - Ebb Tide', 'Cora Mill - Dusk - Lanterns',
    'Cobalt Strand - Drift - Small Hours', 'Paper Lantern - January - Lookout'];
  const browser = await chromium.launch({chromiumSandbox:true, args:['--mute-audio','--disable-background-networking']});
  try {
    const page = await browser.newPage({viewport:{width:1120,height:691}, serviceWorkers:'block'});
    page.setDefaultTimeout(10000);
    const problems = [];
    page.on('pageerror', error => problems.push(error.name));
    await page.route('**/*', route => {
      if (route.request().url().startsWith('file:')) return route.continue();
      problems.push('Unexpected network request');
      return route.abort();
    });
    await page.goto(pathToFileURL(path.join(__dirname, '../browser/index.html')).href);
    const [chooser] = await Promise.all([page.waitForEvent('filechooser'),
      page.getByRole('button', {name:'Choose WAV files'}).click()]);
    await chooser.setFiles(names.map(name =>
      ({name:name + '.wav', mimeType:'audio/wav', buffer:silence()})));
    for (const name of [/^Play Folded Map/, /^Queue Cut Glass/, /^Queue Ebb Tide/])
      await page.getByRole('button', {name}).first().click();
    await page.waitForFunction(() => Number(document.querySelector('#seek').value) > 0.5);
    await page.getByRole('button', {name:'Pause', exact:true}).click();
    const seek = page.getByRole('slider', {name:'Playback position'});
    await seek.press('Home');
    for (let step = 0; step < 10; step++) await seek.press('ArrowRight');
    await seek.press('Tab');
    await page.evaluate(() => window.scrollTo(0, 0));
    await page.mouse.move(0, 0);
    assert(await page.getByRole('button', {name:'Open WAV'}).isVisible());
    assert.equal(await page.evaluate(() => window.scrollY), 0);
    assert.equal(await page.locator('#state').innerText(), 'Paused · 1 of 3');
    assert.equal(await page.locator('#elapsed').innerText(), '0:01');
    assert.equal(await page.locator('#title').innerText(), 'Folded Map');
    const png = await page.screenshot({animations:'disabled'});
    await page.getByRole('button', {name: /^Queue Folded Map/}).click();
    await page.locator('#queueTab').click();
    const rows = page.locator('#entries li');
    const untouched = await rows.last().elementHandle();
    for (const [from, to, direction] of [[0, 1, 'down'], [1, 2, 'down'], [2, 1, 'up']]) {
      await rows.nth(from).locator('.' + direction).click();
      assert(await untouched.evaluate(node => node === document.querySelector('#entries').lastElementChild),
        'Moving one entry rebuilt an unrelated row');
      const current = rows.nth(to);
      assert.equal(await current.getAttribute('aria-current'), 'true');
      assert(await current.locator('.remove').isDisabled());
      assert(await current.locator('.' + direction).evaluate(node => node === document.activeElement));
      assert.equal(await current.locator('.description').getAttribute('aria-label'),
        'Play entry ' + (to + 1) + ', Folded Map from the beginning');
      assert.equal(await page.locator('#state').innerText(), 'Paused · ' + (to + 1) + ' of 4');
      assert.equal(await page.locator('#elapsed').innerText(), '0:01');
    }
    await rows.last().locator('.remove').click();
    assert.equal(await page.locator('#state').innerText(), 'Paused · 2 of 3');
    assert(await rows.last().locator('.down').isDisabled());
    await page.reload();
    assert.equal(await page.locator('#count').innerText(), '0');
    assert.deepEqual(problems, []);
    if (process.argv[2] === '--check')
      assert(png.equals(fs.readFileSync(target)), 'Review README.md and docs/local-player.png');
    else fs.writeFileSync(target, png);
  } finally {
    await browser.close();
  }
}
capture().catch(error => { console.error(error.message); process.exitCode = 1; });
