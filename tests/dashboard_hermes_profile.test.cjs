"use strict";

const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const test = require("node:test");
const vm = require("node:vm");

const source = readFileSync(join(__dirname, "../dashboard/static/app.js"), "utf8")
  .split("// Initial Load")[0];

function loadApp(fetch) {
  const nodes = new Map();
  const node = () => ({
    checked: false, classList: { add() {}, remove() {} }, style: {},
    append() {}, replaceChildren() {}, querySelectorAll: () => []
  });
  const context = vm.createContext({
    URLSearchParams, fetch,
    document: {
      querySelector: () => null, querySelectorAll: () => [], addEventListener() {},
      createElement: node,
      getElementById(id) {
        if (!nodes.has(id)) nodes.set(id, node());
        return nodes.get(id);
      }
    }
  });
  vm.runInContext(source, context, { filename: "dashboard/static/app.js" });
  const run = code => vm.runInContext(code, context);
  run("renderHeaderAndKpis = renderAttention = renderSyncSection = () => {}");
  return { run, get: id => context.document.getElementById(id) };
}

function deferredApp() {
  const requests = [];
  const app = loadApp(url => new Promise((resolve, reject) => {
    requests.push({ url, reject, reply: payload => resolve({ ok: true, json: async () => payload }) });
  }));
  return { ...app, requests };
}

test("sync status ignores a late success for the previous Hermes selection", async () => {
  const { run, requests } = deferredApp();
  const previous = run('state.hermesProfile = "default"; refreshSyncStatus(true, false)');
  const latest = run('state.hermesProfile = "work"; refreshSyncStatus(true, false)');
  assert.deepEqual(requests.map(r => r.url), [
    "/api/sync-status?refresh=1&hermes_profile=default",
    "/api/sync-status?refresh=1&hermes_profile=work"
  ]);
  requests[1].reply({ summary_zh: "work current" });
  await latest;
  requests[0].reply({ summary_zh: "default stale" });
  await previous;
  assert.equal(run("state.syncStatus.summary_zh"), "work current");
});

test("sync status ignores an older error even for the same Hermes selection", async () => {
  const { run, requests } = deferredApp();
  const previous = run('state.hermesProfile = "work"; refreshSyncStatus(true, false)');
  const latest = run("refreshSyncStatus(true, false)");
  requests[1].reply({ summary_zh: "work current" });
  await latest;
  requests[0].reject(new Error("old request"));
  await previous;
  assert.equal(run("state.syncStatus.summary_zh"), "work current");
});

test("preview for a different Hermes selection is view-only", async () => {
  const posts = [];
  const { run, get } = loadApp(async (url, options) => {
    posts.push([url, JSON.parse(options.body)]);
    return { ok: true, json: async () => ({}) };
  });
  run('state.hermesProfile = "default"');
  for (const target of ["hermes-config", "hermes-skills", "mcp"]) {
    run(`openPreviewModal({ preview: {
      target: ${JSON.stringify(target)}, hermes_profile: "", can_apply: true, preview_id: "old"
    } })`);
    assert.equal(get("previewConfirmCheckbox").disabled, true, target);
    get("previewConfirmCheckbox").checked = true;
    run("syncApplyButtonState()");
    assert.equal(get("applyPreviewBtn").disabled, true, target);
    await run("triggerApply()");
  }
  assert.deepEqual(posts, []);
});

test("preview with a matching selection or a non-Hermes target can still be confirmed", async () => {
  const posts = [];
  const { run, get } = loadApp(async (url, options) => {
    posts.push([url, JSON.parse(options.body)]);
    return { ok: true, json: async () => ({}) };
  });
  for (const [target, selected, recorded] of [
    ["hermes-config", "", ""], ["hermes-skills", "work", "work"],
    ["mcp", "default", "default"], ["codex-skills", "work", ""]
  ]) {
    run(`state.hermesProfile = ${JSON.stringify(selected)};
      openPreviewModal({ preview: ${JSON.stringify({
        target, hermes_profile: recorded, can_apply: true, preview_id: "match"
      })} });`);
    assert.equal(get("previewConfirmCheckbox").disabled, false, target);
    get("previewConfirmCheckbox").checked = true;
    run("syncApplyButtonState()");
    assert.equal(get("applyPreviewBtn").disabled, false, target);
    await run("triggerApply()");
  }
  assert.equal(posts.length, 4);
  for (const post of posts) assert.deepEqual(post, ["/api/sync/apply", { preview_id: "match", confirm: true }]);
});
