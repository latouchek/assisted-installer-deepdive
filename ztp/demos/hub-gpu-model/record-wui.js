// README part 24 in the dashboard of the spoke: the model of the hub as an AI asset endpoint of Gen AI studio, then a
// question in the Playground. Each step is recorded as a WebM video (Playwright) with its last image as a PNG.
//
//   node record-wui.js login        once: the session of kubeadmin, kept in STATE (not in Git, not recorded)
//   node record-wui.js endpoint     Gen AI studio > AI asset endpoints > Create endpoint: the relay of the project,
//                                   model qwen3-4b, the token of the hub (read from the connection hub-qwen3-4b of
//                                   the spoke with oc, typed in a password field: never printed), Verify, Create
//   node record-wui.js playground   Add to playground, Create, wait for its server, then questions
//   node record-wui.js hub          the deployment on the dashboard of the hub (DASHBOARD, STATE, PASSWORD_FILE of the hub)
//
// Environment: PLAYWRIGHT_CORE, CHROME, PASSWORD_FILE (credentials/pwd-<spoke>), KUBECONFIG (the spoke), DASHBOARD
// (default https://rh-ai.apps.spoke03.lab.test), OUT (videos, default ./videos), STATE (default ./.session.json).
const { chromium } = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const { execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const DASHBOARD = process.env.DASHBOARD || 'https://rh-ai.apps.spoke03.lab.test';
const OUT = process.env.OUT || path.join(__dirname, 'videos');
const STATE = process.env.STATE || path.join(__dirname, '.session.json');
const SIZE = { width: 1440, height: 900 };
const PROJECT = 'hub-gpu-model';
const MODEL = 'qwen3-4b';
const DISPLAY = 'Qwen3 4B on the GPU of the hub';
const URL = `http://hub-qwen3-4b.${PROJECT}.svc.cluster.local:8080/v1`;
const QUESTIONS = [
  'In two sentences: what is a hub cluster in GitOps ZTP?',
  'Write a short haiku about a GPU serving models to edge clusters.',
];

const pause = (page, ms) => page.waitForTimeout(ms);
async function browser() {
  return chromium.launch({ executablePath: process.env.CHROME, args: ['--ignore-certificate-errors'] });
}

// A browser context that records a video; the file is renamed after the step when the context closes
async function recorded(b, name) {
  fs.mkdirSync(OUT, { recursive: true });
  const dir = fs.mkdtempSync(path.join(OUT, '.rec-'));
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE, storageState: STATE,
                                   recordVideo: { dir, size: SIZE } });
  const page = await ctx.newPage();
  return { ctx, page, async done() {
    const video = page.video();
    await page.screenshot({ path: path.join(OUT, `${name}.png`) });   // the poster of the video: its last image
    await ctx.close();
    fs.renameSync(await video.path(), path.join(OUT, `${name}.webm`));
    fs.rmSync(dir, { recursive: true, force: true });
    console.log(`video ${name}.webm`);
  } };
}

// Log in once (not recorded): OpenShift OAuth of the spoke, then keep the session cookies for the next steps
async function login(b) {
  const pw = fs.readFileSync(process.env.PASSWORD_FILE, 'utf8').trim();
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE });
  const p = await ctx.newPage();
  await p.goto(DASHBOARD, { waitUntil: 'load' }); await pause(p, 3000);
  if (await p.locator('text=Log in with OpenShift').count()) await p.click('text=Log in with OpenShift');
  await pause(p, 2000);
  if (await p.locator('a:has-text("kube:admin")').count()) await p.click('a:has-text("kube:admin")');
  await p.waitForSelector('#inputUsername');
  await p.fill('#inputUsername', 'kubeadmin'); await p.fill('#inputPassword', pw);
  await Promise.all([p.waitForNavigation().catch(() => {}), p.click('button[type=submit]')]);
  await pause(p, 3000);
  const allow = p.locator('input[value="Allow selected permissions"]');
  if (await allow.count()) await allow.click();
  await pause(p, 5000);
  await ctx.storageState({ path: STATE });
  fs.chmodSync(STATE, 0o600);
  await ctx.close();
  console.log('session saved');
}

// The token of the hub, from the connection of the project on the spoke: in memory only
function hubToken() {
  const b64 = execFileSync('oc', ['-n', PROJECT, 'get', 'secret', 'hub-qwen3-4b', '-o', 'jsonpath={.data.OPENAI_API_KEY}'],
                           { encoding: 'utf8' });
  return Buffer.from(b64, 'base64').toString('utf8').trim();
}

// Gen AI studio: the model of the hub becomes an AI asset endpoint of the project
async function endpoint(b) {
  const r = await recorded(b, '24-genai-endpoint');
  const p = r.page;
  await p.goto(`${DASHBOARD}/gen-ai-studio/assets/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 6000);
  if (await p.locator('main', { hasText: DISPLAY }).count()) {
    console.log('endpoint already there');
  } else {
    await p.locator('button:has-text("Create endpoint")').first().click(); await pause(p, 2500);
    const d = p.locator('[role=dialog]');
    await d.locator('[data-testid=create-external-model-id-input]').pressSequentially(MODEL, { delay: 40 });
    await d.locator('[data-testid=create-external-model-display-name-input]').pressSequentially(DISPLAY, { delay: 25 });
    await d.locator('[data-testid=create-external-model-url-input]').pressSequentially(URL, { delay: 15 });
    await d.locator('[data-testid=create-external-model-token-input]').fill(hubToken());
    await d.locator('[data-testid=create-external-model-use-cases-input]').pressSequentially('General chat, tool calling', { delay: 25 });
    await pause(p, 1000);
    await d.locator('[data-testid=create-external-model-verify-button]').click(); await pause(p, 8000);
    console.log('verify:', (await d.innerText()).split('\n').filter(l => /verif|success|fail|error|connect/i.test(l)).slice(0, 3).join(' | '));
    await d.locator('[data-testid=create-external-model-submit-button]').click(); await pause(p, 6000);
  }
  await p.goto(`${DASHBOARD}/gen-ai-studio/assets/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 6000);
  console.log('assets:', (await p.locator('main').innerText()).replace(/\n+/g, ' | ').slice(0, 300));
  await r.done();
}

// The other side, on the dashboard of the hub (DASHBOARD=https://rh-ai.apps.hub-cluster.lab.test, its own STATE and
// PASSWORD_FILE, "login" first): the deployment qwen3-4b of the project gpu-models, on the GPU
async function hub(b) {
  const r = await recorded(b, '24-hub-deployment');
  const p = r.page;
  await p.goto(`${DASHBOARD}/projects/gpu-models?section=model-server`, { waitUntil: 'load' }); await pause(p, 9000);
  // First visit of a dashboard of OpenShift AI 3.6: a "Welcome" dialog offers a guided tour
  const welcome = p.locator('[role=dialog]', { hasText: 'Welcome to OpenShift AI' });
  if (await welcome.count()) { await welcome.locator('button:has-text("Close")').first().click(); await pause(p, 2000); }
  console.log('hub:', (await p.locator('main').innerText()).replace(/\n+/g, ' | ').slice(0, 400));
  const row = p.locator('tr', { hasText: 'Qwen3 4B' }).first();
  const expand = row.locator('button[aria-label*="Details" i], button[id*="expand" i]').first();
  if (await expand.count()) { await expand.click({ force: true, timeout: 5000 }).catch(() => {}); await pause(p, 3000); }
  await pause(p, 3000);
  await r.done();
}

// The Playground of the project with the model of the hub: the dashboard creates an OGX server in the project
async function playground(b) {
  const r = await recorded(b, '24-genai-playground');
  const p = r.page;
  await p.goto(`${DASHBOARD}/gen-ai-studio/playground/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 6000);
  if (await p.locator('main button:has-text("Create playground")').count()) {
    await p.goto(`${DASHBOARD}/gen-ai-studio/assets/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 6000);
    await p.locator('tr', { hasText: DISPLAY }).locator('button:has-text("Add to playground")').first().click();
    await pause(p, 4000);
    await p.locator('[role=dialog] button:has-text("Create")').click(); await pause(p, 5000);
  }
  // The playground starts its server: wait for the box of the chat (up to 6 minutes)
  const box = p.locator('textarea:visible');
  for (let i = 0; i < 36 && !(await box.count()); i++) {
    await pause(p, 10000);
    if (process.env.DEBUG && i % 3 === 0) console.log('waiting for the playground:', (await p.locator('main').innerText()).replace(/\n+/g, ' | ').slice(0, 200));
    if (!p.url().includes('/playground')) await p.goto(`${DASHBOARD}/gen-ai-studio/playground/${PROJECT}`, { waitUntil: 'load' });
    else if (i % 6 === 5) await p.reload({ waitUntil: 'load' });
  }
  for (const q of QUESTIONS) {
    await box.first().click(); await p.keyboard.type(q, { delay: 30 }); await pause(p, 500);
    await p.keyboard.press('Enter'); await pause(p, 15000);
  }
  if (process.env.DEBUG) console.log('playground:', (await p.locator('main').innerText()).replace(/\n+/g, ' | ').slice(-600));
  await pause(p, 2000);
  await r.done();
}

(async () => {
  const step = process.argv[2];
  const b = await browser();
  try {
    if (step === 'login') await login(b);
    else if (step === 'endpoint') await endpoint(b);
    else if (step === 'playground') await playground(b);
    else if (step === 'hub') await hub(b);
    else throw new Error(`unknown step ${step}`);
  } finally { await b.close(); }
})().catch(e => { console.error('ERROR', String(e).slice(0, 400)); process.exit(1); });
