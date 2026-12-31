const { test } = require("node:test");
const assert = require("node:assert/strict");
const { releaseNotes, shouldPublish, readGitHub } = require("./verify_source_release");

const tag = "v1.2.3";
const project = "MARKETING_VERSION = 1.2.3;\n";
const changelog = "## 1.2.3\n\nNew\n\n### Details\nText\n\n## 1.2.2\nOld";
const sha = "a".repeat(40);
const green = {
  head_sha: sha, head_branch: "main", event: "push", html_url: "test",
  status: "completed", conclusion: "success"
};

test("extract only the requested notes and check every Xcode configuration", () => {
  assert.equal(releaseNotes(tag, "1.2.3", project.repeat(2), changelog.replaceAll("\n", "\r\n")),
    "New\n\n### Details\nText");
  assert.throws(() => releaseNotes("v1.2.4", "1.2.3", project, changelog), /VERSION/);
  for (const invalid of ["", project + "MARKETING_VERSION = 1.2.2;"]) {
    assert.throws(() => releaseNotes(tag, "1.2.3", invalid, changelog), /MARKETING_VERSION/);
  }
  for (const invalid of ["## 1.2.30\nOther", "## 1.2.3\n\n## 1.2.2\nOld", changelog + "\n" + changelog]) {
    assert.throws(() => releaseNotes(tag, "1.2.3", project, invalid), /release notes/);
  }
});

function check(...runs) {
  return shouldPublish(tag, sha, path => {
    if (path === "releases/tags/" + tag) return null;
    assert.equal(path, "actions/workflows/ci.yml/runs?branch=main&event=push&head_sha=" + sha + "&per_page=1");
    assert.ok(runs.length, "unexpected CI poll");
    const run = runs.shift();
    return { workflow_runs: run ? [run] : [] };
  }, async () => {});
}

test("accept an existing green main build or wait for one pushed alongside the tag", async () => {
  assert.equal(await check(green), true);
  assert.equal(await check(null, { ...green, status: "queued" }, { ...green, status: "in_progress" }, green), true);
});

test("do not accept another commit, a PR, a manual run or another branch", async () => {
  for (const change of [{ head_sha: "other" }, { event: "pull_request" }, { event: "workflow_dispatch" }, { head_branch: "other" }]) {
    await assert.rejects(check({ ...green, ...change }), /does not match/);
  }
});

test("missing and unsuccessful CI fail closed without falling back to older successes", async () => {
  await assert.rejects(check(null, null, null, null, null), /No main push CI/);
  for (const conclusion of ["failure", "cancelled", "timed_out", "skipped", null]) {
    await assert.rejects(check({ ...green, conclusion }, green), /CI /);
  }
});

test("an existing release is left alone", async () => {
  assert.equal(await shouldPublish(tag, sha, path => {
    assert.equal(path, "releases/tags/" + tag);
    return { tag_name: tag };
  }), false);
});

test("only 404 on a release permits creation, never missing CI or forbidden access", async () => {
  const noRetry = () => assert.fail("unexpected retry");
  const missing = () => ({ status: 404 });
  assert.equal(await readGitHub("releases/tags/" + tag, missing, noRetry), null);
  await assert.rejects(readGitHub("actions/workflows/ci.yml/runs", missing, noRetry), /HTTP 404/);
  await assert.rejects(readGitHub("releases/tags/" + tag, () => ({ status: 403 }), noRetry), /HTTP 403/);
});

test("retry transient reads twice, never turn a persistent outage into success", async () => {
  const delays = [];
  let calls = 0;
  const request = () => {
    calls++;
    if (calls === 1) throw new Error("timeout");
    if (calls === 2) return { status: 503 };
    return { ok: true, json: () => green };
  };
  assert.equal(await readGitHub("runs", request, ms => delays.push(ms)), green);
  assert.deepEqual(delays, [2000, 4000]);
  await assert.rejects(readGitHub("runs", () => ({ status: 502 }), () => {}), /HTTP 502/);
});
