#!/usr/bin/env node
// Fetch deploy secrets from Infisical over HTTPS using Node's built-in fetch.
// Supports either a folder-scoped Service Token (INFISICAL_TOKEN) or a Machine Identity
// (INFISICAL_CLIENT_ID + INFISICAL_CLIENT_SECRET). Secret values are never printed except as
// GitHub Actions ::add-mask:: directives when --github-env is set.
//
// Usage:
//   node bot/scripts/infisical-secrets.mjs --github-env --require KEY1,KEY2
//   node bot/scripts/infisical-secrets.mjs --check --require KEY1,KEY2
import { appendFileSync, realpathSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { fileURLToPath } from "node:url";

const DEFAULT_HOST = "https://app.infisical.com";
const DEFAULT_ENV = "prod";

export function parseArgs(argv) {
	const opts = { githubEnv: false, check: false, require: [] };
	for (let i = 0; i < argv.length; i += 1) {
		const arg = argv[i];
		if (arg === "--github-env") opts.githubEnv = true;
		else if (arg === "--check") opts.check = true;
		else if (arg === "--require" && argv[i + 1]) {
			opts.require.push(...argv[++i].split(",").map((s) => s.trim()).filter(Boolean));
		} else {
			throw new Error(`unknown argument: ${arg}`);
		}
	}
	return opts;
}

async function resolveBearer({ host, token, clientId, clientSecret, fetchImpl }) {
	if (token) return token;
	if (clientId && clientSecret) {
		const res = await fetchImpl(`${host}/api/v1/auth/universal-auth/login`, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ clientId, clientSecret }),
			signal: AbortSignal.timeout(30_000),
		});
		const body = await res.json().catch(() => ({}));
		if (!res.ok || !body.accessToken) {
			throw new Error(`Infisical universal-auth login failed: HTTP ${res.status}`);
		}
		return body.accessToken;
	}
	throw new Error("set INFISICAL_TOKEN or INFISICAL_CLIENT_ID + INFISICAL_CLIENT_SECRET");
}

export async function fetchSecrets({
	host = DEFAULT_HOST,
	projectId,
	environment = DEFAULT_ENV,
	secretPath = "/",
	token = "",
	clientId = "",
	clientSecret = "",
	fetchImpl = fetch,
}) {
	if (!projectId) throw new Error("INFISICAL_PROJECT_ID is required");
	const base = host.replace(/\/+$/, "");
	const bearer = await resolveBearer({ host: base, token, clientId, clientSecret, fetchImpl });
	const params = new URLSearchParams({
		workspaceId: projectId,
		environment,
		secretPath,
		expandSecretReferences: "true",
	});
	const res = await fetchImpl(`${base}/api/v3/secrets/raw?${params.toString()}`, {
		headers: { Authorization: `Bearer ${bearer}` },
		signal: AbortSignal.timeout(30_000),
	});
	const body = await res.json().catch(() => ({}));
	if (!res.ok || !Array.isArray(body.secrets)) {
		throw new Error(`Infisical secrets fetch failed: HTTP ${res.status}`);
	}
	const secrets = {};
	for (const entry of body.secrets) {
		if (entry && typeof entry.secretKey === "string" && typeof entry.secretValue === "string") {
			secrets[entry.secretKey] = entry.secretValue;
		}
	}
	return secrets;
}

export function selectRequired(secrets, required) {
	const missing = required.filter((key) => !secrets[key]);
	if (missing.length > 0) {
		throw new Error(`missing required Infisical secrets: ${missing.join(", ")}`);
	}
	const selected = {};
	for (const key of required.length > 0 ? required : Object.keys(secrets).sort()) {
		if (!/^[A-Z_][A-Z0-9_]*$/.test(key)) {
			throw new Error(`invalid environment variable name: ${key}`);
		}
		selected[key] = secrets[key];
	}
	return selected;
}

export function formatGithubEnv(selected, delimiter = `INFISICAL_EOF_${randomBytes(12).toString("hex")}`) {
	const masks = [];
	const lines = [];
	for (const [key, value] of Object.entries(selected)) {
		for (const part of String(value).split(/\r?\n/)) {
			if (part) masks.push(`::add-mask::${part}`);
		}
		if (String(value).includes(delimiter)) {
			throw new Error(`secret ${key} collided with env delimiter`);
		}
		lines.push(`${key}<<${delimiter}\n${value}\n${delimiter}\n`);
	}
	return { masks, envBlock: lines.join("") };
}

async function main() {
	const opts = parseArgs(process.argv.slice(2));
	const secrets = await fetchSecrets({
		host: process.env.INFISICAL_HOST || DEFAULT_HOST,
		projectId: process.env.INFISICAL_PROJECT_ID || "",
		environment: process.env.INFISICAL_ENV || DEFAULT_ENV,
		secretPath: process.env.INFISICAL_PATH || "/",
		token: process.env.INFISICAL_TOKEN || "",
		clientId: process.env.INFISICAL_CLIENT_ID || "",
		clientSecret: process.env.INFISICAL_CLIENT_SECRET || "",
	});
	const selected = selectRequired(secrets, opts.require);
	if (opts.githubEnv) {
		const envFile = process.env.GITHUB_ENV;
		if (!envFile) throw new Error("GITHUB_ENV is not set");
		const { masks, envBlock } = formatGithubEnv(selected);
		for (const mask of masks) console.log(mask);
		appendFileSync(envFile, envBlock, "utf8");
		console.log(`loaded ${Object.keys(selected).length} secrets from Infisical (${Object.keys(selected).join(", ")})`);
		return;
	}
	console.log(`ok: ${Object.keys(selected).join(", ")}`);
}

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
	main().catch((err) => {
		console.error(`infisical-secrets: ${err.message}`);
		process.exit(1);
	});
}
