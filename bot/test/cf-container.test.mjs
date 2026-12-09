import test from "node:test";
import assert from "node:assert/strict";
import {
	activeInstances,
	digestOf,
	identifyContainer,
	settledContainer,
	tiedRollout,
	waitForRollout,
	waitUntilSettled,
} from "../scripts/cf-container.mjs";

const IMG_OLD = "registry.cloudflare.com/acct/bot@sha256:" + "a".repeat(64);
const IMG_NEW = "registry.cloudflare.com/acct/bot@sha256:" + "b".repeat(64);

test("settledContainer prefers fresh app record over stale list entry", async () => {
	const read = {
		list: async () => [{ id: "app-1", name: "bot-app", configuration: { image: IMG_OLD } }],
		app: async () => ({ id: "app-1", name: "bot-app", configuration: { image: IMG_NEW } }),
		rollouts: async () => [{ status: "completed", target_configuration: { image: IMG_NEW }, created_at: "2026-11-29T10:00:00Z" }],
	};
	const res = await settledContainer("bot-app", read, { tries: 3, gapMs: 1, wait: async () => {} });
	assert.equal(res.digest, digestOf(IMG_NEW));
	assert.equal(res.tries, 1);
});

test("settledContainer retries while rollout is progressing and stops immediately on failed rollout", async () => {
	let n = 0;
	const waits = [];
	const read = {
		list: async () => [{ id: "app-1", name: "bot-app" }],
		app: async () => {
			n += 1;
			return { id: "app-1", configuration: { image: n >= 2 ? IMG_NEW : IMG_OLD } };
		},
		rollouts: async () => [
			{ status: n >= 2 ? "completed" : "progressing", target_configuration: { image: IMG_NEW }, created_at: "2026-11-29T10:00:00Z" },
		],
	};
	const ok = await settledContainer("bot-app", read, { tries: 4, gapMs: 5, wait: async (ms) => waits.push(ms) });
	assert.equal(ok.digest, digestOf(IMG_NEW));
	assert.equal(ok.tries, 2);
	assert.equal(waits.length, 1);

	const failedRead = {
		list: async () => [{ id: "app-1", name: "bot-app" }],
		app: async () => ({ id: "app-1", configuration: { image: IMG_OLD } }),
		rollouts: async () => [{ status: "failed", target_configuration: { image: IMG_NEW }, created_at: "2026-11-29T10:00:00Z" }],
	};
	const failed = await settledContainer("bot-app", failedRead, { tries: 4, gapMs: 5, wait: async () => {} });
	assert.equal(failed.digest, "");
	assert.equal(failed.tries, 1);
	assert.equal(failed.final, true);
});

test("activeInstances reads from app record directly, not stale list", async () => {
	const read = {
		list: async () => [{ id: "app-1", name: "bot-app", health: { instances: { active: 0 } } }],
		app: async () => ({ id: "app-1", health: { instances: { active: 2 } } }),
	};
	assert.equal(await activeInstances("bot-app", read), 2);
});

test("waitUntilSettled and waitForRollout confirm rollout progression", async () => {
	let step = 0;
	const read = {
		list: async () => [{ id: "app-1", name: "bot-app" }],
		app: async () => ({ id: "app-1", configuration: { image: step >= 1 ? IMG_NEW : IMG_OLD } }),
		rollouts: async () => {
			step += 1;
			return [{
				status: step >= 2 ? "completed" : "progressing",
				target_configuration: { image: IMG_NEW },
				created_at: "2026-11-29T10:05:00Z",
			}];
		},
	};
	const settled = await waitUntilSettled("bot-app", read, { tries: 4, gapMs: 1, wait: async () => {} });
	assert.equal(settled.settled, true);
	assert.equal(settled.digest, digestOf(IMG_NEW));

	const rolled = await waitForRollout("bot-app", "2026-11-29T10:04:00Z", read, { tries: 2, gapMs: 1, wait: async () => {} });
	assert.equal(rolled.ok, true);
	assert.equal(rolled.target, digestOf(IMG_NEW));
});

test("identifyContainer ties worker tag to container rollout within window", async () => {
	const sha = "1".repeat(40);
	const read = {
		list: async () => [{ id: "app-1", name: "bot-app" }],
		app: async () => ({ id: "app-1", configuration: { image: IMG_NEW } }),
		rollouts: async () => [{ status: "completed", target_configuration: { image: IMG_NEW }, created_at: "2026-11-29T10:00:10Z" }],
		deployments: async () => ({
			deployments: [{ created_on: "2026-11-29T10:00:00Z", versions: [{ version_id: "v1", percentage: 100 }] }],
		}),
		version: async () => ({ annotations: { "workers/tag": sha } }),
	};
	const identified = await identifyContainer("bot-worker", "bot-app", read, { tries: 1, gapMs: 1, wait: async () => {} });
	assert.equal(identified.commit, sha);
	assert.equal(identified.build, digestOf(IMG_NEW));

	// Rollout started before worker deployment does not tie.
	assert.equal(tiedRollout(sha, "2026-11-29T09:59:00Z", Date.parse("2026-11-29T10:00:00Z")), "");
});
