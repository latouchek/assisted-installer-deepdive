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
    await choose(p, p.locator('.pf-v6-c-menu-toggle').filter({ hasText: /Select a connection|connection/i }).last(),
                 s.connection);
    await p.getByLabel('Path').fill(s.path).catch(async () => p.locator('input[id*=path i]').fill(s.path));
  }
  await pause(p, 1000);
  await choose(p, p.locator('.pf-v6-c-menu-toggle:has-text("Select model type")'), 'Generative');
  await pause(p, 1500);
  await p.click('button:has-text("Next")'); await pause(p, 3000);

  // 2. Model deployment: name, KServe inference service, a small CPU profile, the runtime of the admin
  await p.fill('#model-deployment-name', name);
  await p.fill('#model-deployment-description', s.description);
  await p.click('#deployment-method-legacy'); await pause(p, 800);
  await choose(p, p.locator('[data-testid=hardware-profile-selection-toggle]'), 'CPU - small model');
  await p.click('#horizontal-inline-radio-02'); await pause(p, 800);         // manual selection of the runtime
  await choose(p, p.locator('[data-testid=serving-runtime-template-selection-toggle]'), RUNTIME);
  await pause(p, 1500);
  await p.click('button:has-text("Next")'); await pause(p, 3000);

  // 3. Advanced settings: Playground, external route without token (lab), the arguments of vLLM, its cores
  await p.check('#save-as-ai-asset-checkbox'); await pause(p, 600);
  await p.check('#alt-form-checkbox-route'); await pause(p, 600);
  if (await p.isChecked('#alt-form-checkbox-auth')) await p.uncheck('#alt-form-checkbox-auth');
  await p.fill('#runtime-args-textarea', '--max-model-len=4096\n--dtype=bfloat16\n--gpu-memory-utilization=0.5');
  await p.check('#env-vars-checkbox'); await pause(p, 800);
  const envName = p.locator('input[aria-label*="name" i], input[placeholder*="name" i], input[id*="name" i]')
    .filter({ hasNot: p.locator('#model-deployment-name') }).last();
  const envValue = p.locator('input[aria-label*="value" i], input[placeholder*="value" i], input[id*="value" i]').last();
  await envName.fill('VLLM_CPU_OMP_THREADS_BIND'); await envValue.fill(s.cores);
  await p.check('#deployment-strategy-recreate'); await pause(p, 1500);
  await p.click('button:has-text("Next")'); await pause(p, 4000);

  // 4. Review, deploy, then wait on the list of the deployments until it is started
  await p.mouse.wheel(0, 800); await pause(p, 2000);
  await p.click('button:has-text("Deploy model"), button:has-text("Deploy")'); await pause(p, 8000);
  await p.goto(`${DASHBOARD}/projects/${PROJECT}?section=model-server`, { waitUntil: 'load' });
  const row = p.locator('tr', { hasText: name });
  for (let i = 0; i < 90; i++) {                                       // up to 15 minutes (hf downloads 5 GB)
    await pause(p, 10000);
    const text = (await row.first().innerText().catch(() => '')).replace(/\s+/g, ' ');
    if (/Started|Running|Ready/.test(text) && !/Starting/.test(text)) break;
    if (i % 6 === 5) await p.reload({ waitUntil: 'load' });
  }
  await pause(p, 3000);
  const endpoint = row.first().locator('button:has-text("Internal and external endpoint"), button:has-text("endpoint")');
  if (await endpoint.count()) { await endpoint.first().click(); await pause(p, 5000); }
  await r.done();
}

// Gen AI studio: the deployments of the project are AI asset endpoints; one goes to the Playground, a question
async function playground(b) {
  const r = await recorded(b, '23-wui-3-playground');
  const p = r.page;
  await p.goto(`${DASHBOARD}/gen-ai-studio/assets/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 7000);
  const add = p.locator('tr', { hasText: 'smollm2-ui-hf' }).locator('button:has-text("Add to playground"), button:has-text("Try in playground")');
  if (await add.count()) { await add.first().click(); await pause(p, 4000); }
  const confirm = p.locator('[role=dialog] button:has-text("Create"), [role=dialog] button:has-text("Configure"), [role=dialog] button:has-text("Add")');
  if (await confirm.count()) { await confirm.first().click(); await pause(p, 30000); }
  await p.goto(`${DASHBOARD}/gen-ai-studio/playground/${PROJECT}`, { waitUntil: 'load' }); await pause(p, 8000);
  const box = p.locator('textarea').last();
  await box.click(); await p.keyboard.type(QUESTION, { delay: 40 }); await p.keyboard.press('Enter');
  await pause(p, 25000);
  await r.done();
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
    await p.mouse.click(box.x + box.width / 2, box.y + box.height / 2); await pause(p, 3000);
    if (!(await drawer.count())) { console.log(`${report}: no panel`); continue; }
    await drawer.locator('[role=tab]:has-text("Visualization"), button:has-text("Visualization")').first().click();
    await pause(p, 4000);
    if (process.env.DEBUG) await p.screenshot({ path: path.join(OUT, `debug-${report}.png`) });
    const db = await drawer.first().boundingBox();                       // scroll the report, not the graph
    await p.mouse.move(db.x + db.width / 2, db.y + db.height / 2); await p.mouse.wheel(0, 500); await pause(p, 4000);
    if (report !== 'compare.report') {
      await drawer.locator('button[aria-label*="Close" i]').first().click(); await pause(p, 2000);
    }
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
    else if (step === 'pipeline') await pipeline(b);
    else throw new Error(`unknown step ${step}`);
  } finally { await b.close(); }
})().catch(e => { console.error('ERROR', String(e).slice(0, 400)); process.exit(1); });
