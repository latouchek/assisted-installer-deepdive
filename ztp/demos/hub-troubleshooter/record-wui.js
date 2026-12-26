// README part 24, Step 84: the troubleshooter of the hub, on the spoke, recorded as a WebM video (Playwright).
//
//   node record-wui.js login    once: the OpenShift login of the spoke through the oauth-proxy of the app (STATE, not in Git)
//   node record-wui.js chat     a health check, then follow-up questions on the fleet and the GPU, the GPU panel open
//
// Environment: PLAYWRIGHT_CORE, CHROME, PASSWORD_FILE (credentials/pwd-<spoke>), APP (default the Route on spoke03),
// OUT (videos, default ./videos), STATE (default ./.session.json), QUESTIONS (optional, separated by "|").
const { chromium } = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const fs = require('fs');
const path = require('path');

const APP = process.env.APP || 'https://hub-troubleshooter-hub-troubleshooter.apps.spoke03.lab.test';
const OUT = process.env.OUT || path.join(__dirname, 'videos');
const STATE = process.env.STATE || path.join(__dirname, '.session.json');
const SIZE = { width: 1440, height: 900 };
const QUESTIONS = (process.env.QUESTIONS || 'Which cluster of the fleet has a problem?|Diagnose spoke03: operators, nodes and pods|How busy is the GPU of the hub?').split('|');
const pause = (p, ms) => p.waitForTimeout(ms);

async function login(b) {
  const pw = fs.readFileSync(process.env.PASSWORD_FILE, 'utf8').trim();
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE });
  const p = await ctx.newPage();
  await p.goto(APP, { waitUntil: 'load' }); await pause(p, 2000);
  for (const t of ['button:has-text("Log in with OpenShift")', 'text=Log in with OpenShift']) {
    if (await p.locator(t).count()) { await p.locator(t).first().click(); break; }
  }
  await pause(p, 2000);
  if (await p.locator('a:has-text("kube:admin")').count()) await p.click('a:has-text("kube:admin")');
  await p.waitForSelector('#inputUsername');
  await p.fill('#inputUsername', 'kubeadmin'); await p.fill('#inputPassword', pw);
  await Promise.all([p.waitForNavigation().catch(() => {}), p.click('button[type=submit]')]);
  await pause(p, 3000);
  const allow = p.locator('input[value="Allow selected permissions"]');
  if (await allow.count()) await allow.click();
  await pause(p, 4000);
  console.log('after login:', p.url(), '|', (await p.title()));
  await ctx.storageState({ path: STATE }); fs.chmodSync(STATE, 0o600);
  await ctx.close();
}

async function idle(p) {   // the buttons come back when the answer is complete
  await p.waitForFunction(() => !document.querySelector('#send').disabled, null, { timeout: 240000 });
}

async function chat(b) {
  fs.mkdirSync(OUT, { recursive: true });
  const dir = fs.mkdtempSync(path.join(OUT, '.rec-'));
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE, storageState: STATE, recordVideo: { dir, size: SIZE } });
  const p = await ctx.newPage();
  await p.goto(APP, { waitUntil: 'load' }); await pause(p, 3000);
  console.log('pills:', await p.locator('.pill').allInnerTexts(), '| user:', await p.locator('#user').innerText());
  await p.click('#check'); await pause(p, 1000); await idle(p); await pause(p, 3000);
  for (const q of QUESTIONS) {
    await p.click('#q'); await p.keyboard.type(q, { delay: 30 }); await pause(p, 500);
    await p.keyboard.press('Enter');
    // Streaming through oauth-proxy and the router: the length of the answer, every 0.5 s
    const lens = [];
    for (let i = 0; i < 400; i++) {
      await pause(p, 500);
      lens.push(await p.locator('.answer').last().evaluate(e => e.textContent.length));
      if (!(await p.locator('#send').isDisabled())) break;
    }
    const grow = lens.filter((v, i) => i && v > lens[i - 1]).length;
    console.log(`"${q}": answer grew in ${grow} of ${lens.length} samples (streamed if > 1), final ${lens[lens.length - 1]} chars`);
    console.log('  answer:', (await p.locator('.answer').last().innerText()).replace(/\n+/g, ' | ').slice(0, 420));
    await pause(p, 3000);
  }
  await pause(p, 16000);                                  // a refresh of the GPU panel after the answers
  console.log('gpu panel:', await p.locator('#gname').innerText(), '|', (await p.locator('#tiles').innerText()).replace(/\n+/g, ' '));
  console.log('bubbles:', await p.locator('.bubble').count(), '| last stats:', await p.locator('.stats').last().innerText());
  const video = p.video();
  await p.screenshot({ path: path.join(OUT, '24-troubleshooter.png') });
  await ctx.close();
  fs.renameSync(await video.path(), path.join(OUT, '24-troubleshooter.webm'));
  fs.rmSync(dir, { recursive: true, force: true });
  console.log('video 24-troubleshooter.webm');
}

(async () => {
  const step = process.argv[2];
  const b = await chromium.launch({ executablePath: process.env.CHROME, args: ['--ignore-certificate-errors'] });
  try {
    if (step === 'login') await login(b);
    else if (step === 'chat') await chat(b);
    else throw new Error(`unknown step ${step}`);
  } finally { await b.close(); }
})().catch(e => { console.error('ERROR', String(e).slice(0, 400)); process.exit(1); });
