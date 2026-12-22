// The WUI version of the model serving demo (README part 23): the same model of Hugging Face, served from the same
// three sources, by clicks in the dashboard of OpenShift AI only. A headless Chromium driven by Playwright does what a
// person would do, and records each step as a WebM video (same conventions as demos/openshift-ai/record.js).
//
// Usage: node record-wui.js <step>
//   login        once: the session of kubeadmin, kept in STATE (not in Git, not recorded)
//   runtime      admin: Settings > Serving runtime templates > Add serving runtime (wui-runtime-template.yaml)
//   deploy-hf    Deploy model, location URI hf://<model>:<revision>, saved as the connection huggingface-smollm2
//   deploy-s3    Deploy model, location Existing connection s3-model-serving + the path of the copy in the bucket
//   deploy-oci   Deploy model, location URI oci://<internal registry>/model-serving/modelcar:<name>-<revision>
//   playground   Gen AI studio: the deployments as AI asset endpoints, a question in the Playground
//   registry     AI hub > Models > Registry: the version the pipeline registered, Deploy (needs Step 76)
//   chat-app     the chat app of Step 77 on the hub (CHAT_URL), one deployment then the three
//   login-hub    once: the session of the console of the hub (HUB_PASSWORD_FILE, HUB_STATE, not in Git)
//   acm-move     Step 78: ACM moves the chat app (move.sh MOVE_TO, default spoke03), topology in the console of the hub
//   pipeline     Develop & train > Pipelines > Runs: the graph of the last run of serve-any-model, its reports
// Needs the project model-serving (run.sh step 1) and, for s3 and oci, the copy and the image made by the pipeline
// (run.sh step 2: models/smollm2-360m-instruct/<revision> in the bucket, modelcar:<name>-<revision> in the registry).
// Environment: PLAYWRIGHT_CORE, CHROME, PASSWORD_FILE, DASHBOARD (default https://rh-ai.apps.spoke03.lab.test),
// OUT (videos, default ./videos), STATE (session, default ./.session.json), REVISION (commit of the model).
const { chromium } = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const fs = require('fs');
const path = require('path');

const DASHBOARD = process.env.DASHBOARD || 'https://rh-ai.apps.spoke03.lab.test';
const OUT = process.env.OUT || path.join(__dirname, 'videos');
const STATE = process.env.STATE || path.join(__dirname, '.session.json');
const HUB_CONSOLE = process.env.HUB_CONSOLE || 'https://console-openshift-console.apps.hub-cluster.lab.test';
const HUB_STATE = process.env.HUB_STATE || path.join(__dirname, '.session-hub.json');
const SIZE = { width: 1440, height: 900 };
const PROJECT = 'model-serving';
const MODEL = 'HuggingFaceTB/SmolLM2-360M-Instruct';
const REVISION = process.env.REVISION || 'a10cc1512eabd3dde888204e902eca88bddb4951';
const SHORT = `smollm2-360m-instruct-${REVISION.slice(0, 12)}`;
const RUNTIME = 'vLLM CPU (x86) with /dev/shm';
const QUESTION = 'In two sentences, what is Kubernetes?';
// The three sources: where the wizard takes the model from, and the OpenMP cores of each deployment
const SOURCES = {
  hf: { location: 'URI', uri: `hf://${MODEL}:${REVISION}`, connection: 'huggingface-smollm2', cores: '16-19',
        description: `${MODEL} straight from Hugging Face, revision ${REVISION.slice(0, 12)}` },
  s3: { location: 'Existing connection', connection: 's3-model-serving',
        path: `models/smollm2-360m-instruct/${REVISION.slice(0, 12)}`, cores: '20-23',
        description: 'The copy of the model in the bucket of the project (checksums in manifest.json)' },
  oci: { location: 'URI', cores: '24-27',
         uri: `oci://image-registry.openshift-image-registry.svc:5000/${PROJECT}/modelcar:${SHORT}`,
         description: 'The model as an OCI image (modelcar) of the internal registry' },
};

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

// Open a menu toggle and pick the option whose text contains `text`
async function choose(p, toggle, text) {
  await toggle.click(); await pause(p, 800);
  await p.locator('[role=option], [role=menuitem]').filter({ hasText: text }).first().click();
  await pause(p, 1000);
}

// Admin, once: the vLLM CPU runtime of OpenShift AI 3.6 with a /dev/shm, uploaded as a serving runtime template
async function runtime(b) {
  const r = await recorded(b, '23-wui-1-runtime');
  const p = r.page;
  await p.goto(`${DASHBOARD}/settings/model-resources-operations/model-deployment-settings/serving-runtime-templates`,
               { waitUntil: 'load' }); await pause(p, 5000);
  if (await p.getByText(RUNTIME, { exact: false }).count()) {
    console.log(`${RUNTIME} already there`); await pause(p, 3000); await r.done(); return;
  }
  await p.click('text=Add serving runtime'); await pause(p, 3000);
  await choose(p, p.locator('[data-testid=custom-serving-api-protocol-selection]'), 'REST');
  await choose(p, p.locator('.pf-v6-c-menu-toggle:has-text("Select model types")'), 'Generative');
  await p.keyboard.press('Escape'); await pause(p, 500);
  const [chooser] = await Promise.all([p.waitForEvent('filechooser'), p.click('button:has-text("Upload files")')]);
  await chooser.setFiles(path.join(__dirname, 'wui-runtime-template.yaml')); await pause(p, 4000);
  await p.mouse.wheel(0, 600); await pause(p, 2000);
  await p.click('button:has-text("Create")'); await pause(p, 5000);
  await p.getByText(RUNTIME, { exact: false }).first().scrollIntoViewIfNeeded().catch(() => {}); await pause(p, 3000);
  await r.done();
}

// Pages 2 to 4 of the wizard "Deploy model", then the list of the deployments until the new one is started: the same
// for every source (and for a version of the model registry)
async function finishWizard(p, name, description, cores, source) {
  // 2. Model deployment: name, KServe inference service, a small CPU profile, the runtime of the admin
  await p.fill('#model-deployment-name', name);
  await p.fill('#model-deployment-description', description);
  await p.click('#deployment-method-legacy'); await pause(p, 800);
  await choose(p, p.locator('[data-testid=hardware-profile-selection-toggle]'), 'CPU - small model');
  // The profile sets the limits equal to the requests (half a CPU): raise the limits to 4 CPU and 6 GiB, as in the
  // pipeline and Git versions. Fields in order: CPU requests, CPU limits, memory requests, memory limits.
  await p.click('button:has-text("Customize resource requests and limits")'); await pause(p, 1000);
  const amounts = p.locator('input[aria-label=Input]'), units = p.locator('[data-testid=value-unit-select]');
  await choose(p, units.nth(1), 'Cores'); await amounts.nth(1).fill('4');      // the unit first: no 4 millicores
  await amounts.nth(3).fill('6'); await pause(p, 1000);
  await p.click('#horizontal-inline-radio-02'); await pause(p, 800);         // manual selection of the runtime
  await choose(p, p.locator('[data-testid=serving-runtime-template-selection-toggle]'), RUNTIME);
  await pause(p, 1500);
  await p.click('button:has-text("Next")'); await pause(p, 3000);

  // 3. Advanced settings: Playground, external route without token (lab), the arguments of vLLM, its cores
  await p.check('#save-as-ai-asset-checkbox'); await pause(p, 600);
  await p.fill('#use-case-input', `chat - ${MODEL} from ${source}`).catch(() => {});
  await p.check('#alt-form-checkbox-route'); await pause(p, 600);
  if (await p.isChecked('#alt-form-checkbox-auth')) await p.uncheck('#alt-form-checkbox-auth');
  await p.fill('#runtime-args-textarea', '--max-model-len=4096\n--dtype=bfloat16\n--gpu-memory-utilization=0.5');
  await p.check('#env-vars-checkbox'); await pause(p, 800);
  await p.click('button:has-text("Add variable")'); await pause(p, 1000);
  if (process.env.DEBUG) console.log('ENV INPUTS', await p.locator('input').evaluateAll(es => es.map(e => `id=${e.id} aria=${e.getAttribute('aria-label')} ph=${e.placeholder}`)));
  const envName = p.locator('input[aria-label*="name" i], input[placeholder*="name" i], input[id*="env" i][id*="name" i]').last();
  const envValue = p.locator('input[aria-label*="value" i], input[placeholder*="value" i], input[id*="env" i][id*="value" i]').last();
  await envName.fill('VLLM_CPU_OMP_THREADS_BIND'); await envValue.fill(cores); await pause(p, 800);
  await p.check('#deployment-strategy-recreate'); await pause(p, 1500);
  if (process.env.DEBUG) await p.screenshot({ path: path.join(OUT, `debug-advanced-${source}.png`), fullPage: true });
  await p.click('button:has-text("Next")'); await pause(p, 4000);

  // 4. Review, deploy, then wait on the list of the deployments until it is started
  if (process.env.DEBUG) await p.screenshot({ path: path.join(OUT, `debug-review-${source}.png`), fullPage: true });
  await p.mouse.wheel(0, 800); await pause(p, 2000);
  if (process.env.DEBUG) console.log('REVIEW BUTTONS', await p.locator('button:visible').evaluateAll(es => es.map(e => `${e.innerText.trim()}|${e.dataset.testid}|disabled=${e.disabled}`).filter(t => !t.startsWith('|'))));
  if (process.env.STOP_BEFORE_DEPLOY) return;
  await p.click('[data-testid=wizard-submit-button]');                // "Deploy model"; the list page has another one
  await pause(p, 8000);
  await p.goto(`${DASHBOARD}/projects/${PROJECT}?section=model-server`, { waitUntil: 'load' });
  const row = p.locator('tr', { hasText: name });
  for (let i = 0; ; i++) {                                             // up to 15 minutes (hf downloads 5 GB)
    await pause(p, 10000);
    if (i === 3 && !(await row.count())) throw new Error(`${name} is not in the list of the deployments`);
    const text = (await row.first().innerText().catch(() => '')).replace(/\s+/g, ' ');
    if (process.env.DEBUG && i % 6 === 0) console.log(`${name}: ${text.slice(0, 160)}`);
    if (/Started|Running|Ready/.test(text) && !/Starting/.test(text)) break;
    if (/Failed/.test(text) || i >= 90) throw new Error(`${name}: ${text.slice(0, 300)}`);
    if (i % 6 === 5) await p.reload({ waitUntil: 'load' });
  }
  await pause(p, 3000);
  const endpoint = row.first().locator('button:has-text("Internal and external endpoint"), button:has-text("endpoint")');
  if (await endpoint.count()) { await endpoint.first().click(); await pause(p, 5000); }
}

// One deployment through the wizard "Deploy model", from one source
async function deploy(b, source) {
  const s = SOURCES[source];
  const name = `smollm2-ui-${source}`;
  const r = await recorded(b, `23-wui-2-deploy-${source}`);
  const p = r.page;
  await p.goto(`${DASHBOARD}/projects/${PROJECT}?section=model-server`, { waitUntil: 'load' }); await pause(p, 6000);
  await p.locator('button:has-text("Deploy model")').first().click(); await pause(p, 4000);

  // 1. Model details: where the model is, which kind of model
  await choose(p, p.locator('.pf-v6-c-menu-toggle:has-text("Select model location")'), s.location);
  if (s.location === 'URI') {
    await p.fill('#field-URI', s.uri); await pause(p, 1000);
    if (s.connection) await p.fill('#save-connection-name-desc-name', s.connection);
    else await p.click('#save-connection-checkbox');                    // no connection to keep for this one
  } else {
    // a typeahead of the connections of the project (the S3 one, and the URI one that deploy-hf saved)
    await p.locator('[data-testid=typeahead-menu-toggle] input').click(); await pause(p, 1200);
    await p.locator('[role=option]').filter({ hasText: s.connection }).first().click(); await pause(p, 1000);
    await p.fill('#folder-path', s.path);
  }
  await pause(p, 1000);
  await choose(p, p.locator('.pf-v6-c-menu-toggle:has-text("Select model type")'), 'Generative');
  await pause(p, 1500);
  await p.click('button:has-text("Next")'); await pause(p, 3000);

  await finishWizard(p, name, s.description, s.cores, source);
  await r.done();
}

// The model registry (README part 23, Step 76): the model the pipeline registered, its version (revision, manifest,
// image, Hugging Face URI), Deploy: the dashboard matches the artifact with the S3 connection of the project
async function registry(b) {
  const name = 'smollm2-ui-registry';
  const r = await recorded(b, '23-wui-4-registry');
  const p = r.page;
  await p.goto(`${DASHBOARD}/ai-hub/models/registry/model-registry`, { waitUntil: 'load' }); await pause(p, 6000);
  await p.getByText('smollm2-360m-instruct', { exact: true }).first().click(); await pause(p, 4000);
  await p.getByText(REVISION.slice(0, 12), { exact: true }).first().click(); await pause(p, 4000);
  await p.mouse.move(900, 600); await p.mouse.wheel(0, 500); await pause(p, 4000);   // properties, model location
  await p.mouse.wheel(0, -500); await pause(p, 1500);
  await p.locator('main button').filter({ hasText: /^Deploy$/ }).first().click(); await pause(p, 3000);
  const dlg = p.locator('[role=dialog]');
  await choose(p, dlg.locator('.pf-v6-c-menu-toggle:has-text("Select target project")'), PROJECT);
  await pause(p, 3000);                                                      // the connection is matched by itself
  await dlg.locator('button').filter({ hasText: /^Deploy$/ }).click(); await pause(p, 5000);
  // The wizard opens on the model details: the connection and the path of the registered artifact are filled in
  await choose(p, p.locator('.pf-v6-c-menu-toggle:has-text("Select model type")'), 'Generative'); await pause(p, 1500);
  await p.click('button:has-text("Next")'); await pause(p, 3000);
  await finishWizard(p, name, `${MODEL} version ${REVISION.slice(0, 12)} of the model registry`, '28-31', 'registry');
  // Back to the version: its Deployments tab lists the new one
  await p.goto(`${DASHBOARD}/ai-hub/models/registry/model-registry`, { waitUntil: 'load' }); await pause(p, 5000);
  await p.getByText('smollm2-360m-instruct', { exact: true }).first().click(); await pause(p, 3000);
  await p.getByText(REVISION.slice(0, 12), { exact: true }).first().click(); await pause(p, 3000);
  await p.locator('[role=tab]').filter({ hasText: /^Deployments$/ }).last().click(); await pause(p, 6000);
  await r.done();
}

// Gen AI studio: the three deployments are AI asset endpoints of the project; the Playground (an OGX server the
// dashboard creates in the project) gets the three, then the same question to two of them, from two sources
async function playground(b) {
  const r = await recorded(b, '23-wui-3-playground');
  const p = r.page;
  await p.goto(`${DASHBOARD}/gen-ai-studio/assets/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 8000);
  await p.goto(`${DASHBOARD}/gen-ai-studio/playground/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 6000);
  if (await p.locator('main button:has-text("Create playground")').count()) {
    await p.goto(`${DASHBOARD}/gen-ai-studio/assets/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 6000);
    await p.locator('tr', { hasText: 'smollm2-ui-hf' }).locator('button:has-text("Add to playground")').first().click();
    await pause(p, 4000);                                                   // "Configure playground": the three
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
  if (process.env.DEBUG) {
    await p.screenshot({ path: path.join(OUT, 'debug-playground.png') });
    console.log('PG TOGGLES', await p.locator('.pf-v6-c-menu-toggle').evaluateAll(es => es.map(e => `${e.dataset.testid}|${e.innerText.trim().slice(0, 60)}`)));
  }
  const ask = async () => {
    await box.first().click(); await p.keyboard.type(QUESTION, { delay: 35 }); await pause(p, 500);
    await p.keyboard.press('Enter'); await pause(p, 20000);
  };
  await ask();
  // The same question to the deployment of another source
  const model = p.locator('.pf-v6-c-menu-toggle').filter({ hasText: /smollm2-ui-/ }).first();
  if (await model.count()) {
    await model.click(); await pause(p, 1000);
    await p.locator('[role=option], [role=menuitem]').filter({ hasText: 'smollm2-ui-oci' }).first().click();
    await pause(p, 2000);
    await ask();
  }
  await pause(p, 3000);
  await r.done();
}

// The chat app of Step 77, on the hub: a question to one deployment, then the same to the three sources side by side
async function chatApp(b) {
  const url = process.env.CHAT_URL || 'https://model-chat-model-chat.apps.hub-cluster.lab.test';
  const r = await recorded(b, '23-chat-app');
  const p = r.page;
  await p.goto(url, { waitUntil: 'load' }); await pause(p, 4000);           // the three deployments, green
  const ask = async (q) => {
    await p.click('#q'); await p.keyboard.type(q, { delay: 35 }); await p.keyboard.press('Enter');
    await p.waitForFunction(() => !document.querySelector('#send').disabled, null, { timeout: 120000 });
    await pause(p, 3000);
  };
  await ask('In two sentences, what is OpenShift AI?');
  await p.check('#all'); await pause(p, 1000);
  await ask('Name three places a model can be served from.');
  await pause(p, 3000);
  await r.done();
}

// README Step 78: the chat app moved by ACM, seen in the console of the hub (Fleet management > Applications >
// model-chat, Topology: Placement, decision, cluster, resources). Starts chat-app/move.sh to the target (MOVE_TO, default
// spoke03) and refreshes the topology until the app runs there. Session of the hub: node record-wui.js login-hub
async function acmMove(b) {
  const target = process.env.MOVE_TO || 'spoke03';
  const page = `${HUB_CONSOLE}/multicloud/applications/details/openshift-gitops/model-chat/topology?apiVersion=applicationset.argoproj.io`;
  fs.mkdirSync(OUT, { recursive: true });
  const dir = fs.mkdtempSync(path.join(OUT, '.rec-'));
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE, storageState: HUB_STATE, recordVideo: { dir, size: SIZE } });
  const p = await ctx.newPage();
  await p.goto(page, { waitUntil: 'load' }); await pause(p, 12000);                 // the app on its cluster
  const move = require('child_process').spawn(path.join(__dirname, 'chat-app', 'move.sh'), [target], { stdio: ['ignore', 'pipe', 'inherit'] });
  move.stdout.on('data', d => process.stdout.write(d));
  let done = false; move.on('exit', () => { done = true; });
  for (let i = 0; i < 40 && !done; i++) { await pause(p, 8000); await p.reload({ waitUntil: 'load' }); await pause(p, 4000); }
  await p.reload({ waitUntil: 'load' }); await pause(p, 12000);                        // the app on the new cluster
  const video = p.video(); await p.screenshot({ path: path.join(OUT, '23-acm-move.png') }); await ctx.close();
  fs.renameSync(await video.path(), path.join(OUT, '23-acm-move.webm')); fs.rmSync(dir, { recursive: true, force: true });
  console.log('video 23-acm-move.webm');
}

// Log in to the console of the hub once (not recorded), for acm-move
async function loginHub(b) {
  const pw = fs.readFileSync(process.env.HUB_PASSWORD_FILE, 'utf8').trim();
  const ctx = await b.newContext({ ignoreHTTPSErrors: true, viewport: SIZE });
  const p = await ctx.newPage();
  await p.goto(HUB_CONSOLE, { waitUntil: 'load' }); await pause(p, 3000);
  if (await p.locator('a:has-text("kube:admin")').count()) await p.click('a:has-text("kube:admin")');
  await p.waitForSelector('#inputUsername');
  await p.fill('#inputUsername', 'kubeadmin'); await p.fill('#inputPassword', pw);
  await Promise.all([p.waitForNavigation().catch(() => {}), p.click('button[type=submit]')]); await pause(p, 8000);
  await ctx.storageState({ path: HUB_STATE }); fs.chmodSync(HUB_STATE, 0o600); await ctx.close();
  console.log('hub session saved');
}

// The pipeline version, seen from the dashboard: the graph of the last run and the reports of its steps (Markdown
// artifacts: the model card of inspect-model, the copy, the image, the comparison of the three sources)
async function pipeline(b) {
  const r = await recorded(b, '23-pipeline-run');
  const p = r.page;
  await p.goto(`${DASHBOARD}/develop-train/pipelines/runs/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 7000);
  await p.locator('table a').first().click(); await pause(p, 10000);
  const drawer = p.locator('.pf-v6-c-drawer__panel:visible');
  for (const report of ['inspect-model.card', 'copy-to-s3.report', 'package-oci.report', 'compare.report']) {
    // the graph is an SVG: a click event on the node does not select it, a click of the mouse at its place does
    const box = await p.locator(`[data-kind=node][data-id="GROUP.root.ARTIFACT.${report}"]`).boundingBox();
    if (!box) continue;
    for (let i = 0; i < 2 && !(await drawer.count()); i++) {          // the first click after loading can be lost
      await p.mouse.click(box.x + box.width / 2, box.y + box.height / 2); await pause(p, 3000);
    }
    if (!(await drawer.count())) { console.log(`${report}: no panel`); continue; }
    await drawer.locator('[role=tab]:has-text("Visualization"), button:has-text("Visualization")').first().click();
    await pause(p, 3000);
    // the report full width: the expanded view of the visualization (a dialog), scrolled, then closed
    const expand = drawer.locator('button[aria-label*="xpand" i], button[aria-label*="full" i]');
    if (await expand.count()) {
      await expand.first().click(); await pause(p, 5000);
      const dialog = p.locator('[role=dialog]').last();
      if (process.env.DEBUG) await p.screenshot({ path: path.join(OUT, `debug-${report}.png`) });
      const db = await dialog.boundingBox();
      if (db) { await p.mouse.move(db.x + db.width / 2, db.y + db.height / 2); }
      for (let i = 0; i < 3; i++) { await p.mouse.wheel(0, 350); await pause(p, 2500); }
      if (report === 'compare.report') { await pause(p, 4000); break; }    // the video ends on the comparison
      await dialog.locator('button[aria-label*="Close" i]').first().click(); await pause(p, 1500);
    }
    await drawer.locator('button[aria-label*="Close" i]').first().click(); await pause(p, 2000);
  }
  await pause(p, 4000);
  await r.done();
}

(async () => {
  const step = process.argv[2];
  const b = await browser();
  try {
    if (step === 'login') await login(b);
    else if (step === 'runtime') await runtime(b);
    else if (step.startsWith('deploy-') && SOURCES[step.slice(7)]) await deploy(b, step.slice(7));
    else if (step === 'playground') await playground(b);
    else if (step === 'registry') await registry(b);
    else if (step === 'chat-app') await chatApp(b);
    else if (step === 'login-hub') await loginHub(b);
    else if (step === 'acm-move') await acmMove(b);
    else if (step === 'pipeline') await pipeline(b);
    else throw new Error(`unknown step ${step}`);
  } finally { await b.close(); }
})().catch(e => { console.error('ERROR', String(e).slice(0, 400)); process.exit(1); });
