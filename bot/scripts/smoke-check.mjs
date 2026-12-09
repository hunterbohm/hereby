#!/usr/bin/env node
// Post-deploy smoke checks for the meeting bot Worker and container.
//
//   node bot/scripts/smoke-check.mjs --env test [--wait-seconds 600]
//   node bot/scripts/smoke-check.mjs --env production [--wait-seconds 600]
//
// Required env:
//   CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID, MEETBOT_URL, MEETBOT_API_TOKEN
// Optional env:
//   PREVIOUS_BUILD (sha256:...) — fail while this old image digest is still serving.
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createCloudflareClient, settledContainer } from "./cf-container.mjs";
import { wranglerTargets } from "./wrangler-names.mjs";

// Each target's Worker and container app, as bot/wrangler.jsonc names them.
export const TARGETS = wranglerTargets();

// A Zoom link the Worker accepts whose meeting id cannot exist.
const NO_MEETING = "https://zoom.us/j/000000000";

const defaultSleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export function parseArgs(argv) {
	let envName = "";
	let waitSeconds = 0;
	for (let i = 0; i < argv.length; i += 1) {
		if (argv[i] === "--env" && argv[i + 1]) envName = argv[++i];
		else if (argv[i] === "--wait-seconds" && argv[i + 1]) waitSeconds = Number(argv[++i]);
		else throw new Error(`unknown argument: ${argv[i]}`);
	}
	if (!Object.hasOwn(TARGETS, envName)) throw new Error("usage: smoke-check.mjs --env test|production [--wait-seconds N]");
	if (!Number.isFinite(waitSeconds) || waitSeconds < 0) throw new Error("--wait-seconds must be >= 0");
	return { envName, waitSeconds };
}

export async function runSmokeOnce({
	envName,
	url,
	apiToken,
	previousBuild = "",
	cfClient,
	fetchImpl = fetch,
	sleep = defaultSleep,
	log = console.log,
	botTimeoutMs = 240_000,
	botPollMs = 5_000,
	settledOpts = {},
}) {
	const target = TARGETS[envName];
	const base = url.replace(/\/+$/, "");
	const results = [];
	const check = (name, ok, detail = "") => {
		const passed = Boolean(ok);
		results.push(passed);
		log(`${passed ? "ok  " : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
		return passed;
	};

	const call = (path, init = {}, key = null) =>
		fetchImpl(`${base}${path}`, {
			...init,
			headers: {
				...(key ? { Authorization: `Bearer ${key}` } : {}),
				"Content-Type": "application/json",
				...init.headers,
			},
			signal: AbortSignal.timeout(60_000),
		});

	let build = "";
	try {
		const now = await settledContainer(target.app, cfClient, settledOpts);
		build = now.digest;
		const imageReady = check(
			"Cloudflare runs one image",
			build,
			build ? `${build.slice(0, 19)}, rollout ${now.rollout?.status ?? "ok"}` : now.why,
		);
		const failed = now.app?.health?.instances?.failed ?? 0;
		const noFailed = check("no failed instances", failed === 0, `${failed} failed`);
		let replaced = true;
		if (previousBuild) {
			replaced = check("the image before the deploy is gone", build !== previousBuild, previousBuild.slice(0, 19));
		}

		const unauth = await call("/bots", { method: "POST", body: "{}" });
		check("a call without the key is refused", unauth.status === 401, String(unauth.status));
		const bad = await call("/bots", { method: "POST", body: JSON.stringify({ meeting_url: "https://example.com/not-a-call" }) }, apiToken);
		check("a link that is not a call is refused", bad.status === 400, String(bad.status));

		// Only start a live test-copy container once the new image is settled and healthy.
		if (envName === "test" && imageReady && noFailed && replaced) {
			const started = await call(
				"/bots",
				{ method: "POST", body: JSON.stringify({ meeting_url: NO_MEETING, bot_name: "Deploy check" }) },
				apiToken,
			);
			const { id } = await started.json().catch(() => ({}));
			if (check("a bot starts", started.status === 201 && id, String(started.status))) {
				let status = null;
				try {
					const deadline = Date.now() + botTimeoutMs;
					while (Date.now() < deadline) {
						await sleep(botPollMs);
						const res = await call(`/bots/${id}/status`, {}, apiToken).catch(() => null);
						status = res?.ok ? await res.json().catch(() => status) : status;
						if (status && !["idle", "joining", "signing_in"].includes(status.state)) break;
					}
					const states = (status?.changes ?? []).map((c) => c.state);
					check("the bot opened the call's page", states.includes("joining"), states.join(" > ") || "no status");
					check("the test bot never signs in", !states.includes("signing_in"), states.join(" > "));
					check(
						"Zoom answered the driver: no such meeting, or no signed-out bots",
						status?.state === "failed" && ["bad_link", "bot_blocked"].includes(status.error) && Boolean(status.last_text),
						`${status?.state ?? "?"} ${status?.error ?? ""}`.trim(),
					);
				} finally {
					const gone = await call(`/bots/${id}`, { method: "DELETE" }, apiToken).catch(() => null);
					check("the bot ended", gone?.ok, String(gone?.status ?? "no answer"));
				}
			}
		}
	} catch (error) {
		check("the check ran", false, String(error?.message ?? error).slice(0, 300));
	}

	return { ok: results.length > 0 && results.every(Boolean), build };
}

export async function runSmokeWithWait(opts) {
	const { waitSeconds = 0, retryGapMs = 15_000, sleep = defaultSleep, now = () => Date.now(), log = console.log } = opts;
	const deadline = now() + waitSeconds * 1000;
	let attempt = 0;
	let last = { ok: false, build: "" };
	while (true) {
		attempt += 1;
		if (attempt > 1) log(`--- smoke check retry #${attempt} ---`);
		last = await runSmokeOnce(opts);
		if (last.ok || now() >= deadline) return { ...last, attempts: attempt };
		await sleep(Math.min(retryGapMs, Math.max(0, deadline - now())));
	}
}

async function main() {
	const { envName, waitSeconds } = parseArgs(process.argv.slice(2));
	const url = process.env.MEETBOT_URL || "";
	const apiToken = process.env.MEETBOT_API_TOKEN || "";
	if (!url || !apiToken) throw new Error("MEETBOT_URL and MEETBOT_API_TOKEN are required");
	const cfClient = createCloudflareClient();
	const result = await runSmokeWithWait({
		envName,
		url,
		apiToken,
		previousBuild: process.env.PREVIOUS_BUILD || "",
		waitSeconds,
		cfClient,
	});
	console.log(`build=${result.build}`);
	process.exit(result.ok ? 0 : 1);
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
	main().catch((err) => {
		console.error(`smoke-check: ${err.message}`);
		process.exit(1);
	});
}
