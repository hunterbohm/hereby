import test from "node:test";
import assert from "node:assert/strict";
import { fetchSecrets, formatGithubEnv, parseArgs, selectRequired } from "../scripts/infisical-secrets.mjs";

test("fetches secrets using a service token", async () => {
	const calls = [];
	const fetchImpl = async (url, init) => {
		calls.push({ url, auth: init.headers.Authorization });
		return {
			ok: true,
			status: 200,
			json: async () => ({
				secrets: [
					{ secretKey: "CLOUDFLARE_API_TOKEN", secretValue: "cf-secret-val" },
					{ secretKey: "MEETING_BOT_API_TOKEN", secretValue: "bot-secret-val" },
				],
			}),
		};
	};
	const secrets = await fetchSecrets({
		projectId: "proj-1",
		environment: "prod",
		secretPath: "/deploy/bot",
		token: "st.svc.token",
		fetchImpl,
	});
	assert.equal(calls.length, 1);
	assert.equal(calls[0].auth, "Bearer st.svc.token");
	assert.match(calls[0].url, /workspaceId=proj-1/);
	assert.match(calls[0].url, /secretPath=%2Fdeploy%2Fbot/);
	assert.deepEqual(secrets, {
		CLOUDFLARE_API_TOKEN: "cf-secret-val",
		MEETING_BOT_API_TOKEN: "bot-secret-val",
	});
});

test("fetches secrets using universal-auth machine identity", async () => {
	const calls = [];
	const fetchImpl = async (url, init) => {
		calls.push({ url, method: init.method ?? "GET", auth: init.headers?.Authorization ?? "" });
		if (url.endsWith("/api/v1/auth/universal-auth/login")) {
			return { ok: true, status: 200, json: async () => ({ accessToken: "ua-bearer" }) };
		}
		return {
			ok: true,
			status: 200,
			json: async () => ({ secrets: [{ secretKey: "A", secretValue: "val-a" }] }),
		};
	};
	const secrets = await fetchSecrets({
		projectId: "proj-2",
		clientId: "cid",
		clientSecret: "csec",
		fetchImpl,
	});
	assert.equal(calls.length, 2);
	assert.equal(calls[0].method, "POST");
	assert.equal(calls[1].auth, "Bearer ua-bearer");
	assert.deepEqual(secrets, { A: "val-a" });
});

test("selectRequired rejects missing keys and invalid env names", () => {
	assert.throws(() => selectRequired({ A: "1" }, ["A", "B"]), /missing required Infisical secrets: B/);
	assert.throws(() => selectRequired({ "bad-name": "1" }, ["bad-name"]), /invalid environment variable name/);
	assert.deepEqual(selectRequired({ A: "1", B: "2" }, ["A"]), { A: "1" });
});

test("formatGithubEnv emits add-mask for every line and heredoc env block", () => {
	const { masks, envBlock } = formatGithubEnv({ TOKEN: "line1\nline2", SINGLE: "abc" }, "EOF_TEST");
	assert.deepEqual(masks, ["::add-mask::line1", "::add-mask::line2", "::add-mask::abc"]);
	assert.equal(envBlock, "TOKEN<<EOF_TEST\nline1\nline2\nEOF_TEST\nSINGLE<<EOF_TEST\nabc\nEOF_TEST\n");
});

test("parseArgs handles --github-env, --check, and --require", () => {
	const opts = parseArgs(["--github-env", "--require", "A, B", "--require", "C"]);
	assert.equal(opts.githubEnv, true);
	assert.equal(opts.check, false);
	assert.deepEqual(opts.require, ["A", "B", "C"]);
});
