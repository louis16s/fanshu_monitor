const { execFileSync } = require("node:child_process");
const { appendFileSync, readFileSync } = require("node:fs");
const { setTimeout: sleep } = require("node:timers/promises");

function releaseNotes(tag, version, project, changelog) {
  if (!/^\d+\.\d+\.\d+$/.test(version) || tag !== "v" + version) {
    throw new Error("Tag must match v" + version + " from VERSION");
  }
  const versions = [...project.matchAll(/^\s*MARKETING_VERSION\s*=\s*([^;]+);/gm)];
  if (!versions.length || versions.some(match => match[1].trim() !== version)) {
    throw new Error("All Xcode MARKETING_VERSION settings must match " + version);
  }
  const sections = changelog.replaceAll("\r\n", "\n").split(/^## /m).slice(1)
    .filter(section => section.startsWith(version + "\n"));
  const notes = sections[0]?.slice(version.length).trim();
  if (sections.length !== 1 || !notes) throw new Error("Expected one non-empty release notes section for " + version);
  return notes;
}

async function shouldPublish(tag, commit, get, wait = sleep) {
  if (await get("releases/tags/" + tag)) {
    console.log(tag + " is already published. Leaving it unchanged.");
    return false;
  }

  const path = "actions/workflows/ci.yml/runs?branch=main&event=push&head_sha=" + commit + "&per_page=1";
  // Allow 2 minutes for a simultaneous push to register, then cover the 90-minute CI timeout.
  const interval = 30_000;
  for (let elapsed = 0; elapsed < 95 * 60_000; elapsed += interval) {
    const { workflow_runs: [run] } = await get(path);
    if (!run) {
      if (elapsed >= 120_000) throw new Error("No main push CI for " + commit + ". Push to main and rerun Source Release.");
    } else {
      if (run.head_sha !== commit || run.head_branch !== "main" || run.event !== "push") {
        throw new Error("CI does not match the tagged main commit");
      }
      if (run.status === "completed") {
        if (run.conclusion !== "success") throw new Error("CI " + run.conclusion + ": " + run.html_url);
        console.log("Verified CI: " + run.html_url);
        return true;
      }
    }
    if (elapsed % 300_000 === 0) console.log("Waiting for CI: " + (run?.html_url ?? commit));
    await wait(interval);
  }
  throw new Error("CI is still pending. Rerun Source Release after CI succeeds.");
}

async function readGitHub(path, request, wait = sleep) {
  for (let attempt = 1; attempt <= 3; attempt++) {
    let response;
    try {
      response = await request(path);
    } catch (error) {
      if (attempt === 3) throw error;
    }
    if (response?.ok) return response.json();
    if (response?.status === 404 && path.startsWith("releases/tags/")) return null;
    if (response && (response.status < 500 || attempt === 3)) {
      throw new Error("GitHub returned HTTP " + response.status + " for " + path);
    }
    console.warn("Temporary GitHub read failure. Retrying " + path);
    await wait(attempt * 2_000);
  }
}

async function verify() {
  const { GITHUB_API_URL, GITHUB_REPOSITORY, GITHUB_REF_NAME: tag, GH_TOKEN, GITHUB_OUTPUT } = process.env;
  const read = path => readFileSync(path, "utf8");
  const notes = releaseNotes(tag, read("VERSION").trim(), read("番薯monitor.xcodeproj/project.pbxproj"),
    read("docs/RELEASE_NOTES.md"));
  // Peel annotated tags: Actions indexes a workflow run by commit, not tag object.
  const commit = execFileSync("git", ["rev-parse", "HEAD^{commit}"], { encoding: "utf8" }).trim();
  const request = path => fetch(GITHUB_API_URL + "/repos/" + GITHUB_REPOSITORY + "/" + path, {
    headers: { Authorization: "Bearer " + GH_TOKEN },
    signal: AbortSignal.timeout(15_000)
  });

  if (!await shouldPublish(tag, commit, path => readGitHub(path, request))) return;
  // JSON keeps multiline Markdown in a single Actions output without interpreting it as commands.
  appendFileSync(GITHUB_OUTPUT, "commit=" + commit + "\nnotes=" + JSON.stringify(notes) + "\n");
}

if (require.main === module) {
  verify().catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}

module.exports = { releaseNotes, shouldPublish, readGitHub };
