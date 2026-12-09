import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { runSmokeOnce, runSmokeWithWait, TARGETS } from "../scripts/smoke-check.mjs";
import { parseJsonc, targetNames } from "../scripts/wrangler-names.mjs";

const SCRIPT = fileURLToPath(new URL("../scripts/wrangler-names.mjs", import.meta.url));

const IMG_OLD = "registry.cloudflare.com/acct/bot@sha256:" + "c".repeat(64);
const IMG_NEW = "registry.cloudflare.com/acct/bot@sha256:" + "d".repeat(64);

function makeCf(image, { failed = 0, appName = "hermes-meet-bot-meetbot" } = {}) {
	return {
		list: async () => [{ id: "a1", name: appName }],
		app: async () => ({ id: "a1", configuration: { image }, health: { instances: { failed, active: 0 } } }),
		rollouts: async () => [{ status: "completed", target_configuration: { image }, created_at: "2026-11-29T10:00:00Z" }],
	};
}

test("production smoke check verifies image, auth refusal, and bad-link refusal without starting a bot", async () => {
	const startedUrls = [];
	const fetchImpl = async (url, init) => {
		const auth = init.headers?.Authorization;
		if (!auth) return { status: 401, json: async () => ({}) };
		const body = JSON.parse(init.body || "{}");
		startedUrls.push(body.meeting_url);
		if (body.meeting_url === "https://example.com/not-a-call") return { status: 400, json: async () => ({}) };
		throw new Error(`unexpected call: ${url}`);
	};
	const res = await runSmokeOnce({
		envName: "production",
		url: "https://bot.example.test",
		apiToken: "tok",
		previousBuild: "sha256:" + "c".repeat(64),
		cfClient: makeCf(IMG_NEW),
		fetchImpl,
		log: () => {},
		settledOpts: { tries: 1, gapMs: 1, wait: async () => {} },
	});
	assert.equal(res.ok, true);
	assert.equal(res.build, "sha256:" + "d".repeat(64));
	assert.deepEqual(startedUrls, ["https://example.com/not-a-call"]);
});

test("test smoke check drives bad-link Zoom bot and cleans it up", async () => {
	let deleted = false;
	const fetchImpl = async (url, init) => {
		if (!init.headers?.Authorization) return { status: 401, json: async () => ({}) };
		if (url.endsWith("/bots") && init.method === "POST") {
			const body = JSON.parse(init.body || "{}");
			if (body.meeting_url === "https://example.com/not-a-call") return { status: 400, json: async () => ({}) };
			return { status: 201, json: async () => ({ id: "bot-42" }) };
		}
		if (url.endsWith("/bots/bot-42/status")) {
			return {
				ok: true,
				status: 200,
				json: async () => ({
					state: "failed",
					error: "bad_link",
					last_text: "Invalid meeting ID",
					changes: [{ state: "joining" }, { state: "failed" }],
				}),
			};
		}
		if (url.endsWith("/bots/bot-42") && init.method === "DELETE") {
			deleted = true;
			return { ok: true, status: 200, json: async () => ({}) };
		}
		throw new Error(`unexpected request: ${init.method} ${url}`);
	};
	const res = await runSmokeOnce({
		envName: "test",
		url: "https://bot-test.example.test",
		apiToken: "tok",
		cfClient: makeCf(IMG_NEW, { appName: "hermes-meet-bot-test-meetbot" }),
		fetchImpl,
		sleep: async () => {},
		log: () => {},
		botPollMs: 1,
		botTimeoutMs: 500,
		settledOpts: { tries: 1, gapMs: 1, wait: async () => {} },
	});
	assert.equal(res.ok, true);
	assert.equal(deleted, true);
});

test("runSmokeWithWait retries until old image is replaced", async () => {
	let calls = 0;
	let clock = 0;
	const cfClient = {
		list: async () => [{ id: "a1", name: "hermes-meet-bot-meetbot" }],
		app: async () => {
			calls += 1;
			const image = calls >= 2 ? IMG_NEW : IMG_OLD;
			return { id: "a1", configuration: { image }, health: { instances: { failed: 0, active: 0 } } };
		},
		rollouts: async () => {
			const image = calls >= 2 ? IMG_NEW : IMG_OLD;
			return [{ status: "completed", target_configuration: { image }, created_at: "2026-11-29T10:00:00Z" }];
		},
	};
	const fetchImpl = async (_url, init) => {
		if (!init.headers?.Authorization) return { status: 401, json: async () => ({}) };
		return { status: 400, json: async () => ({}) };
	};
	const res = await runSmokeWithWait({
		envName: "production",
		url: "https://bot.example.test",
		apiToken: "tok",
		previousBuild: "sha256:" + "c".repeat(64),
		waitSeconds: 60,
		retryGapMs: 5,
		cfClient,
		fetchImpl,
		now: () => clock,
		sleep: async (ms) => {
			clock += ms;
		},
		log: () => {},
		settledOpts: { tries: 1, gapMs: 1, wait: async () => {} },
	});
	assert.equal(res.ok, true);
	assert.equal(res.attempts, 2);
});

test("the Worker and container app names come from wrangler.jsonc, so a renamed copy deploys and checks its own", () => {
	assert.deepEqual(TARGETS, {
		production: { script: "hermes-meet-bot", app: "hermes-meet-bot-meetbot" },
		test: { script: "hermes-meet-bot-test", app: "hermes-meet-bot-test-meetbot" },
	});
	const fork = parseJsonc(`{
		// A fork's Worker, at "https://bots.example.com/b/" /* not a comment inside a string: */
		"name": "acme-bot", /* its own name */
		"routes": ["https://bots.example.com/*", "x // y"],
		"containers": [{ "class_name": "MeetBot", "image": "./container/Dockerfile", }],
		"env": { "test": { "containers": [{ "class_name": "MeetBot", }], }, },
	}`);
	assert.deepEqual(fork.routes, ["https://bots.example.com/*", "x // y"]);
	assert.deepEqual(targetNames(fork), {
		production: { script: "acme-bot", app: "acme-bot-meetbot" },
		test: { script: "acme-bot-test", app: "acme-bot-test-meetbot" },
	});
	assert.throws(() => targetNames({ ...fork, env: { test: { ...fork.env.test, name: "acme-bot" } } }),
		/shares its Worker or container app/);
	assert.throws(() => targetNames({ ...fork, env: {} }), /no test environment/);
	assert.throws(() => targetNames({ ...fork, env: { test: {} } }), /test needs a name and a container/);
	const dir = mkdtempSync(join(tmpdir(), "wrangler-names-"));
	try {
		writeFileSync(join(dir, "wrangler.jsonc"), `{ "name": "acme-bot", // x\n "containers": [{ "class_name": "MeetBot" }],
			"env": { "test": { "name": "acme-bot-staging", "containers": [{ "class_name": "MeetBot" }] } } }`);
		const run = (envName) => execFileSync(process.execPath, [SCRIPT, envName, join(dir, "wrangler.jsonc")], { encoding: "utf8" });
		assert.equal(run("production"), "acme-bot acme-bot-meetbot\n");
		assert.equal(run("test"), "acme-bot-staging acme-bot-staging-meetbot\n");
		assert.throws(() => run("staging"), /usage/);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});
