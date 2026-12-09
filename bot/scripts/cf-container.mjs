#!/usr/bin/env node
// Cloudflare Containers and Workers deployment inspection helpers.
//
// Cloudflare's GET /containers/applications list is an eventually-consistent replica that can
// retain stale image digests and instance counts for hours after a rollout. We use the list only
// to find the application's ID, then always read GET /containers/applications/<id> and
// GET /containers/applications/<id>/rollouts directly.
//
// Usage (requires CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID):
//   node bot/scripts/cf-container.mjs active <container-app>
//   node bot/scripts/cf-container.mjs settle <container-app> [--tries N] [--gap-ms MS]
//   node bot/scripts/cf-container.mjs rolled <container-app> <since-iso> [want-digest]
//   node bot/scripts/cf-container.mjs identify <worker> <container-app>
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

export const DEFAULT_TRIES = 6;
export const DEFAULT_GAP_MS = 10_000;
export const ROLLOUT_LAG_MS = 15 * 60 * 1000;
export const BUSY_EXIT = 75;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export const digestOf = (image) => (String(image ?? "").match(/@(sha256:[0-9a-f]{64})$/) ?? [])[1] ?? "";

const newestFirst = (rollouts) =>
	[...(rollouts ?? [])].sort((a, b) => Date.parse(b.created_at ?? "") - Date.parse(a.created_at ?? ""));

export function tiedRollout(tag, rolloutAt, deployedAt) {
	const rolled = typeof rolloutAt === "number" ? rolloutAt : Date.parse(rolloutAt ?? "");
	return tag && Number.isFinite(rolled) && deployedAt > 0 && rolled >= deployedAt && rolled - deployedAt <= ROLLOUT_LAG_MS
		? tag
		: "";
}

export function createCloudflareClient({
	accountId = process.env.CLOUDFLARE_ACCOUNT_ID || "",
	token = process.env.CLOUDFLARE_API_TOKEN || "",
	fetchImpl = fetch,
} = {}) {
	if (!accountId || !token) {
		throw new Error("CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN are required");
	}
	async function get(path) {
		const res = await fetchImpl(`https://api.cloudflare.com/client/v4/accounts/${accountId}${path}`, {
			headers: { Authorization: `Bearer ${token}` },
			signal: AbortSignal.timeout(60_000),
		});
		const body = await res.json().catch(() => null);
		if (!res.ok || !body?.success) {
			throw new Error(`Cloudflare ${path}: HTTP ${res.status} ${JSON.stringify(body?.errors ?? []).slice(0, 200)}`);
		}
		return body.result;
	}
	return {
		list: () => get("/containers/applications"),
		app: (id) => get(`/containers/applications/${id}`),
		rollouts: (id) => get(`/containers/applications/${id}/rollouts`),
		deployments: (worker) => get(`/workers/scripts/${worker}/deployments`),
		version: (worker, id) => get(`/workers/scripts/${worker}/versions/${id}`),
	};
}

export async function readAppRecord(name, read) {
	const stub = (await read.list()).find((a) => a.name === name);
	if (!stub) return { stub: null, app: null, why: `no container app ${name}` };
	const app = await read.app(stub.id);
	return { stub, app, why: "" };
}

export async function activeInstances(name, read) {
	const { app, why } = await readAppRecord(name, read);
	if (!app) throw new Error(why);
	const count = app?.health?.instances?.active;
	if (typeof count !== "number" || !Number.isFinite(count)) {
		throw new Error(`could not read active instance count for ${name}`);
	}
	return count;
}

export async function lookOnce(name, read) {
	const stub = (await read.list()).find((a) => a.name === name);
	if (!stub) return { digest: "", app: null, rollout: null, why: `no container app ${name}`, final: true };
	const app = (await read.app(stub.id).catch(() => null)) ?? stub;
	const digest = digestOf(app.configuration?.image);
	const [rollout = { status: "completed", target_configuration: app.configuration, created_at: app.created_at }] =
		newestFirst(await read.rollouts(stub.id));
	const rolled = rollout.target_configuration?.image ?? rollout.current_configuration?.image ?? "";
	if (!digest || !rolled.endsWith(digest) || rollout.status !== "completed") {
		return {
			digest: "",
			app,
			rollout,
			why: `rollout ${rollout.status} to ${rolled.slice(-12)}, app record ${digest.slice(-12) || "none"}`,
			final: rollout.status === "failed",
		};
	}
	return { digest, app, rollout, why: "", final: true };
}

export async function settledContainer(name, read, { tries = DEFAULT_TRIES, gapMs = DEFAULT_GAP_MS, wait = sleep } = {}) {
	let seen = { digest: "", app: null, rollout: null, why: "no attempts", final: true };
	for (let i = 1; i <= tries; i += 1) {
		seen = await lookOnce(name, read);
		if (seen.digest || seen.final) return { ...seen, tries: i };
		if (i < tries) await wait(gapMs);
	}
	return { ...seen, tries };
}

export async function waitUntilSettled(name, read, { tries = 40, gapMs = 15_000, wait = sleep } = {}) {
	for (let i = 1; i <= tries; i += 1) {
		const { app, why } = await readAppRecord(name, read);
		if (!app) throw new Error(why);
		const rollouts = newestFirst(await read.rollouts(app.id));
		const latest = rollouts[0] ?? { status: "none", target_configuration: app.configuration };
		const rec = digestOf(app.configuration?.image);
		const target = digestOf(latest.target_configuration?.image ?? latest.current_configuration?.image);
		if (latest.status === "failed" || (latest.status !== "progressing" && rec && rec === target)) {
			return { settled: true, status: latest.status, digest: rec, tries: i };
		}
		if (i < tries) await wait(gapMs);
	}
	return { settled: false, tries };
}

export async function waitForRollout(name, sinceIso, read, { wantDigest = "", tries = 8, gapMs = 15_000, wait = sleep } = {}) {
	const sinceMs = sinceIso ? Date.parse(sinceIso) : 0;
	let last = null;
	for (let i = 1; i <= tries; i += 1) {
		const { app, why } = await readAppRecord(name, read);
		if (!app) throw new Error(why);
		const rollouts = newestFirst(await read.rollouts(app.id));
		const latest = rollouts[0] ?? null;
		const target = digestOf(latest?.target_configuration?.image ?? latest?.current_configuration?.image);
		const startedMs = Date.parse(latest?.created_at ?? "");
		last = { status: latest?.status ?? "none", target, startedAt: latest?.created_at ?? "" };
		if (wantDigest) {
			if (target === wantDigest) return { ok: true, ...last, tries: i };
		} else if (Number.isFinite(startedMs) && startedMs >= sinceMs) {
			return { ok: true, ...last, tries: i };
		}
		if (i < tries) await wait(gapMs);
	}
	return { ok: false, ...(last ?? {}), tries };
}

export async function runningVersion(worker, read) {
	const { deployments = [] } = await read.deployments(worker);
	deployments.sort((a, b) => Date.parse(b.created_on) - Date.parse(a.created_on));
	const deployedAt = deployments[0] ? Date.parse(deployments[0].created_on) : 0;
	const versions = deployments[0]?.versions ?? [];
	if (versions.length !== 1 || versions[0].percentage !== 100) return { tag: "", deployedAt, versionId: "" };
	const version = await read.version(worker, versions[0].version_id);
	const tag = version?.annotations?.["workers/tag"] ?? "";
	return {
		tag: /^[0-9a-f]{40}(-dirty)?$/.test(tag) ? tag : "",
		deployedAt,
		versionId: versions[0].version_id,
	};
}

export async function identifyContainer(worker, containerApp, read, opts = {}) {
	const settled = await settledContainer(containerApp, read, opts);
	if (!settled.digest) return { commit: "", build: "", why: settled.why };
	let commit = "";
	const v = await runningVersion(worker, read).catch(() => null);
	if (v?.tag && /^[0-9a-f]{40}$/.test(v.tag)) {
		commit = tiedRollout(v.tag, settled.rollout?.created_at, v.deployedAt);
	}
	return { commit, build: settled.digest, why: "" };
}

function parseFlag(argv, name, fallback) {
	const idx = argv.indexOf(name);
	if (idx >= 0 && argv[idx + 1]) return Number(argv[idx + 1]);
	return fallback;
}

async function main() {
	const [cmd, ...rest] = process.argv.slice(2);
	const client = createCloudflareClient();
	if (cmd === "active") {
		const [appName] = rest;
		if (!appName) throw new Error("usage: cf-container.mjs active <container-app>");
		const count = await activeInstances(appName, client);
		console.log(`active=${count}`);
		process.exit(count > 0 ? BUSY_EXIT : 0);
	}
	if (cmd === "settle") {
		const [appName] = rest;
		if (!appName) throw new Error("usage: cf-container.mjs settle <container-app>");
		const tries = parseFlag(rest, "--tries", 40);
		const gapMs = parseFlag(rest, "--gap-ms", 15_000);
		const result = await waitUntilSettled(appName, client, { tries, gapMs });
		if (result.settled) console.log(`settled ${appName} (${result.status}, ${result.digest.slice(0, 19)})`);
		else console.log(`warning: ${appName} did not settle after ${result.tries} checks; proceeding`);
		process.exit(0);
	}
	if (cmd === "rolled") {
		const [appName, sinceIso, wantDigest = ""] = rest;
		if (!appName || !sinceIso) throw new Error("usage: cf-container.mjs rolled <container-app> <since-iso> [want-digest]");
		const result = await waitForRollout(appName, sinceIso, client, { wantDigest });
		if (!result.ok) {
			console.error(`no rollout started for ${appName} since ${sinceIso} (last: ${result.status} ${result.target} at ${result.startedAt})`);
			process.exit(1);
		}
		console.log(`rollout confirmed for ${appName}: ${result.status} ${result.target.slice(0, 19)} at ${result.startedAt}`);
		process.exit(0);
	}
	if (cmd === "identify") {
		const [worker, appName] = rest;
		if (!worker || !appName) throw new Error("usage: cf-container.mjs identify <worker> <container-app>");
		const result = await identifyContainer(worker, appName, client);
		if (result.commit) console.log(`commit=${result.commit}`);
		console.log(`build=${result.build}`);
		process.exit(result.build ? 0 : 1);
	}
	throw new Error("usage: cf-container.mjs active|settle|rolled|identify ...");
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
	main().catch((err) => {
		console.error(`cf-container: ${err.message}`);
		process.exit(1);
	});
}
