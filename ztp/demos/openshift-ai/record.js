// Records the OpenShift AI demo of README part 21 as WebM videos: a headless Chromium driven by Playwright creates the
// workbenches in the dashboard and types the code of the scenarios in JupyterLab and code-server, as a person would.
//
// Usage: node record.js <step>      steps: login, create-<scenario>, code-<scenario>, runs-pipelines,
//                                   journey-<user> (README part 22, USERS_FILE)
//        scenarios: penguins (project data-exploration), llm (llm-coding), pipeline (pipelines-demo)
// Environment: PLAYWRIGHT_CORE (path of the playwright-core module), CHROME (a Chromium or chrome-headless-shell
// binary), DASHBOARD (default https://rh-ai.apps.spoke03.lab.test), PASSWORD_FILE (kubeadmin password of the spoke),
// OUT (where the videos go, default ./videos), STATE (browser session file, default ./.session.json, not in Git).
const { chromium } = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const fs = require('fs');
const path = require('path');

const DASHBOARD = process.env.DASHBOARD || 'https://rh-ai.apps.spoke03.lab.test';
const OUT = process.env.OUT || path.join(__dirname, 'videos');
const STATE = process.env.STATE || path.join(__dirname, '.session.json');
const SIZE = { width: 1440, height: 900 };
const HERE = __dirname;

// The three workbenches of the demo: project, name, image, connection, code
const SCENARIOS = {
  penguins: { project: 'data-exploration', name: 'penguins', image: 'Jupyter | Data Science | CPU',
              connection: 's3-data-exploration', code: '01-data-exploration.py',
              description: 'Explore a dataset with pandas, save the result to S3' },
  llm: { project: 'llm-coding', name: 'llm-dev', image: 'Code Server | Data Science | CPU',
         connection: 'Remote LLM', code: '02-llm-chat.py',     // the display name of the connection remote-llm
         description: 'Call the LLM of the lab from Python' },
  pipeline: { project: 'pipelines-demo', name: 'pipeline-lab', image: 'Jupyter | Data Science | CPU',
              connection: null, code: '03-pipeline.py',
              description: 'Write a Kubeflow pipeline and run it on the pipeline server' },
};

const pause = (page, ms) => page.waitForTimeout(ms);
// JupyterLab of the 3.6 images may open an error dialog of its Kale extension ("more information under kale.log")
async function closeDialogs(page) {
  const close = page.locator('.jp-Dialog button:has-text("Close"), .jp-Dialog button:has-text("Dismiss")');
  if (await close.count()) { await close.first().click().catch(() => {}); await pause(page, 800); }
}

async function browser() {
  return chromium.launch({ executablePath: process.env.CHROME, args: ['--ignore-certificate-errors'] });
}

// A browser context that records a video; the file is renamed after the step when the context closes
async function recorded(b, name) {
  const dir = fs.mkdtempSync(path.join(OUT, '.rec-'));
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE, storageState: STATE,
                                   recordVideo: { dir, size: SIZE } });
  const page = await ctx.newPage();
  return { ctx, page, async done() {
    const video = page.video();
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

// README part 22, Workbenches as a Service: the journey of a user whose workspace the platform provisioned. Recorded
// from the login page (identity provider lab-users; the password field shows only dots) to the running workbench,
// in a fresh session. Passwords: USERS_FILE (credentials/users-<spoke>, "user password" per line).
async function journey(b, user) {
  const pass = fs.readFileSync(process.env.USERS_FILE, 'utf8').split('\n')
    .map(l => l.split(' ')).find(f => f[0] === user)[1];
  const dir = fs.mkdtempSync(path.join(OUT, '.rec-'));
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE, recordVideo: { dir, size: SIZE } });
  const p = await ctx.newPage();
  await p.goto(DASHBOARD, { waitUntil: 'load' }); await pause(p, 3000);
  if (await p.locator('text=Log in with OpenShift').count()) { await p.click('text=Log in with OpenShift'); await pause(p, 2500); }
  await p.locator('a:has-text("lab-users")').click(); await p.waitForSelector('#inputUsername'); await pause(p, 1200);
  await p.click('#inputUsername'); await p.keyboard.type(user, { delay: 110 });
  await p.click('#inputPassword'); await p.keyboard.type(pass, { delay: 60 }); await pause(p, 800);
  await Promise.all([p.waitForNavigation().catch(() => {}), p.click('button[type=submit]')]); await pause(p, 3000);
  const allow = p.locator('input[value="Allow selected permissions"]');
  if (await allow.count()) { await pause(p, 1500); await allow.click(); }
  await pause(p, 8000);                                     // the home page: only the project of the user
  await p.goto(`${DASHBOARD}/projects`, { waitUntil: 'load' }); await pause(p, 6000);
  await p.goto(`${DASHBOARD}/projects/ws-${user}?section=workbenches`, { waitUntil: 'load' }); await pause(p, 8000);
  if (user === 'bob') {
    await p.goto(`${DASHBOARD}/notebook/ws-${user}/workbench/`, { waitUntil: 'load' });
    await p.waitForSelector('.monaco-workbench', { timeout: 180000 }); await pause(p, 8000);
    await p.keyboard.press('F1'); await pause(p, 800);
    await p.keyboard.type('Terminal: Create New Terminal', { delay: 25 }); await pause(p, 600);
    await p.keyboard.press('Enter'); await pause(p, 4000);
    await p.keyboard.type('echo "user: $(oc whoami 2>/dev/null || echo $USER)  bucket: $BUCKET_NAME"; df -h /opt/app-root/src | tail -1', { delay: 25 });
    await p.keyboard.press('Enter'); await pause(p, 6000);
  } else {
    await p.goto(`${DASHBOARD}/notebook/ws-${user}/workbench/lab?reset`, { waitUntil: 'load' });
    await p.waitForSelector('.jp-Launcher', { state: 'attached', timeout: 300000 }); await pause(p, 4000);
    await closeDialogs(p);
    await p.locator('.jp-LauncherCard[data-category="Notebook"]').first().click();
    await p.waitForSelector('.jp-Notebook .jp-Cell', { timeout: 60000 }); await pause(p, 4000);
    await closeDialogs(p);
    await p.keyboard.press('Escape'); await p.keyboard.press('Enter'); await pause(p, 400);
    for (const line of ['import os', 'print("bucket of my workspace:", os.environ["BUCKET_NAME"], "on", os.environ["BUCKET_HOST"])',
                        '!df -h /opt/app-root/src | tail -1']) {
      await p.keyboard.type(line, { delay: 22 }); await p.keyboard.press('Enter');
    }
    await p.keyboard.press('Backspace'); await p.keyboard.press('Shift+Enter'); await pause(p, 7000);
  }
  const video = p.video(); await ctx.close();
  fs.renameSync(await video.path(), path.join(OUT, `22-${user}-journey.webm`));
  fs.rmSync(dir, { recursive: true, force: true });
  console.log(`video 22-${user}-journey.webm`);
}

// Create a workbench in the dashboard: project page, Create workbench, name, image, connection, Create
async function createWorkbench(b, key) {
  const s = SCENARIOS[key];
  const r = await recorded(b, `21-${key}-1-create-workbench`);
  const p = r.page;
  await p.goto(`${DASHBOARD}/projects/${s.project}`, { waitUntil: 'load' }); await pause(p, 5000);
  await p.goto(`${DASHBOARD}/projects/${s.project}/spawner`, { waitUntil: 'load' }); await pause(p, 4000);
  await p.click('[data-testid=workbench-name]');
  await p.keyboard.type(s.name, { delay: 90 }); await pause(p, 500);
  await p.click('[data-testid=workbench-description]');
  await p.keyboard.type(s.description, { delay: 35 }); await pause(p, 800);
  await p.click('[data-testid=workbench-image-stream-selection]'); await pause(p, 1500);
  await p.locator('[role=menuitem], [role=option], li button').filter({ hasText: s.image }).first().click();
  await pause(p, 1500);
  if (s.connection) {
    const attach = p.locator('[data-testid=attach-existing-connection-button]');
    await attach.scrollIntoViewIfNeeded(); await pause(p, 1000);
    await attach.click(); await pause(p, 1500);
    const dialog = p.locator('[role=dialog]');
    // the modal preselects connections: keep only the one of the scenario
    for (const other of await dialog.locator('button[aria-label^="Remove "]').evaluateAll(es => es.map(e => e.getAttribute('aria-label')))) {
      if (other !== `Remove ${s.connection}`) await dialog.locator(`button[aria-label="${other}"]`).click();
    }
    if (!(await dialog.locator(`button[aria-label="Remove ${s.connection}"]`).count())) {
      await dialog.locator('button[aria-label="Menu toggle"]').click(); await pause(p, 1500);
      await p.locator('[role=option], [role=menuitem]').filter({ hasText: s.connection }).first().click();
      await pause(p, 800); await dialog.locator('h1, h2').first().click().catch(() => {});   // close the list
    }
    await pause(p, 1200);
    await dialog.locator('[data-testid=attach-button]').click(); await pause(p, 1500);
  }
  const submit = p.locator('[data-testid=submit-button]');
  await submit.scrollIntoViewIfNeeded(); await pause(p, 1500);
  await submit.click();
  await pause(p, 12000);              // the list of workbenches, the new one Starting
  await r.done();
}

// The cells of a code file (# %% separates them; the header comment stays out)
function cells(file) {
  const parts = fs.readFileSync(path.join(HERE, file), 'utf8').split(/^# %%.*$/m);
  return parts.slice(1).map(c => c.replace(/^\n+|\n+$/g, ''));
}

// Type the cells in a new notebook of JupyterLab and run them one by one
async function codeJupyter(b, key, waits) {
  const s = SCENARIOS[key];
  const r = await recorded(b, `21-${key}-2-code`);
  const p = r.page;
  await p.goto(`${DASHBOARD}/notebook/${s.project}/${s.name}/lab?reset`, { waitUntil: "load" });   // a blank workspace: no tab of a previous session
  await p.waitForSelector('.jp-Launcher', { state: 'attached', timeout: 300000 }); await pause(p, 4000);
  await p.locator('.jp-LauncherCard[data-category="Notebook"]').first().click();
  await p.waitForSelector('.jp-Notebook .jp-Cell', { timeout: 60000 }); await pause(p, 4000);
  const code = cells(s.code);
  for (let i = 0; i < code.length; i++) {
    await p.keyboard.press('Escape'); await p.keyboard.press('Enter');   // command mode, then edit mode of the cell
    await pause(p, 400);
    for (const line of code[i].split('\n')) {       // line by line: CodeMirror indents after a colon by itself
      await p.keyboard.type(line.trimStart(), { delay: 18 });
      await p.keyboard.press('Enter');
    }
    await p.keyboard.press('Backspace');
    await pause(p, 600);
    await p.keyboard.press('Shift+Enter');           // run the cell, a new one below
    await p.waitForFunction(i => {                   // the prompt of the cell shows its number once it ran
      const c = document.querySelectorAll('.jp-Notebook .jp-Cell')[i];
      return c && /\[\d+\]/.test(c.querySelector('.jp-InputPrompt')?.textContent || '');
    }, i, { timeout: (waits && waits[i]) || 120000 });
    await pause(p, 2500);
  }
  await pause(p, 4000);
  await r.done();
}

// code-server: a new file, the code, then python in a terminal
async function codeServer(b, key) {
  const s = SCENARIOS[key];
  const r = await recorded(b, `21-${key}-2-code`);
  const p = r.page;
  await p.goto(`${DASHBOARD}/notebook/${s.project}/${s.name}/`, { waitUntil: 'load' });
  await p.waitForSelector('.monaco-workbench', { timeout: 120000 }); await pause(p, 6000);
  await p.keyboard.press('F1'); await pause(p, 800);
  await p.keyboard.type('File: New File...', { delay: 25 }); await pause(p, 600);
  await p.keyboard.press('Enter'); await pause(p, 1200);
  await p.keyboard.type('chat.py', { delay: 60 }); await pause(p, 600);
  await p.keyboard.press('Enter'); await pause(p, 1500);
  await p.keyboard.press('Enter'); await pause(p, 2000);             // confirm the path
  await p.locator('.monaco-editor .view-lines').first().click(); await pause(p, 500);
  const text = fs.readFileSync(path.join(HERE, s.code), 'utf8');
  for (const line of text.split('\n')) {                              // autoIndent none in the settings of the demo
    await p.keyboard.type(line, { delay: 14 });
    await p.keyboard.press('Enter');
  }
  await p.keyboard.press('Control+Home'); await p.keyboard.press('Delete');   // the empty first line of the new file
  await p.keyboard.press('Control+S'); await pause(p, 1500);
  await p.keyboard.press('F1'); await pause(p, 800);
  await p.keyboard.type('Terminal: Create New Terminal', { delay: 25 }); await pause(p, 800);
  await p.keyboard.press('Enter'); await pause(p, 4000);
  await p.keyboard.type('python chat.py', { delay: 70 }); await pause(p, 500);
  await p.keyboard.press('Enter');
  await pause(p, 45000);                                              // the answer of the LLM
  await r.done();
}

// The run of the pipeline in the dashboard: list of runs, then its graph
async function runsPipelines(b) {
  const r = await recorded(b, '21-pipeline-3-run');
  const p = r.page;
  await p.goto(`${DASHBOARD}/develop-train/pipelines/runs/pipelines-demo`, { waitUntil: 'load' }); await pause(p, 8000);
  const run = p.locator('table a').first();
  if (await run.count()) { await run.click(); await pause(p, 10000); }
  const node = p.locator('[data-kind=node]').last();
  if (await node.count()) { await node.click(); await pause(p, 6000); }
  const logs = p.locator('button[role=tab]:has-text("Logs"), [role=tab]:has-text("Logs")').first();
  if (await logs.count()) { await logs.click(); await pause(p, 10000); }   // the logs of the component
  await r.done();
}

(async () => {
  fs.mkdirSync(OUT, { recursive: true });
  const step = process.argv[2];
  const b = await browser();
  try {
    if (step === 'login') await login(b);
    else if (step.startsWith('create-')) await createWorkbench(b, step.slice(7));
    else if (step === 'code-penguins') await codeJupyter(b, 'penguins');
    else if (step === 'code-pipeline') await codeJupyter(b, 'pipeline', [300000, 300000]);
    else if (step === 'code-llm') await codeServer(b, 'llm');
    else if (step === 'runs-pipelines') await runsPipelines(b);
    else if (step.startsWith('journey-')) await journey(b, step.slice(8));
    else throw new Error(`unknown step ${step}`);
  } finally { await b.close(); }
})().catch(e => { console.error('ERROR', String(e).slice(0, 400)); process.exit(1); });
