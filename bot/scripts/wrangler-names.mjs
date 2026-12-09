#!/usr/bin/env node
// The Worker and container app names each deploy target gets, read from bot/wrangler.jsonc, so a copy that renames its
// Worker there deploys and checks its own (deploy.sh, smoke-check.mjs).
//
//   node bot/scripts/wrangler-names.mjs test|production [path/to/wrangler.jsonc]   prints "<worker> <app>"
import { readFileSync, realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

const CONFIG = fileURLToPath(new URL("../wrangler.jsonc", import.meta.url));

// JSONC as JSON: comments and trailing commas go, and nothing inside a string is touched (so "https://..." stays).
export function parseJsonc(text) {
	let out = "";
	for (let i = 0; i < text.length; i += 1) {
		const c = text[i];
		if (c === '"') {
			const start = i;
			for (i += 1; i < text.length && text[i] !== '"'; i += 1) if (text[i] === "\\") i += 1;
			out += text.slice(start, i + 1);
		} else if (c === "/" && text[i + 1] === "/") {
			while (i < text.length && text[i] !== "\n") i += 1;
			out += "\n";
		} else if (c === "/" && text[i + 1] === "*") {
			const end = text.indexOf("*/", i + 2);
			if (end < 0) throw new Error("wrangler.jsonc: a /* comment is never closed");
			i = end + 1;
			out += " ";
		} else if (c === ",") {
			const rest = text.slice(i + 1).match(/^(?:\s|\/\/[^\n]*|\/\*[\s\S]*?\*\/)*/)[0];
			if (!/[}\]]/.test(text[i + 1 + rest.length] ?? "")) out += c;
		} else out += c;
	}
	return JSON.parse(out);
}

// { production: { script, app }, test: { script, app } }. A container app nobody named gets Cloudflare's own name for
// it: the Worker's name and the class's, in lower case.
export function targetNames(config) {
	const target = (envName) => {
		const env = envName === "production" ? config : config.env?.[envName];
		if (!env) throw new Error(`wrangler.jsonc has no ${envName} environment`);
		const script = env.name ?? `${config.name}-${envName}`;
		// Not inherited: an environment names its own containers, as wrangler.jsonc's test does.
		const container = env.containers?.[0];
		if (!script || !container?.class_name) throw new Error(`wrangler.jsonc: ${envName} needs a name and a container`);
		return { script, app: container.name ?? `${script}-${container.class_name.toLowerCase()}` };
	};
	const targets = { production: target("production"), test: target("test") };
	// The test copy must never deploy over, or check, the real one.
	if (targets.test.script === targets.production.script || targets.test.app === targets.production.app) {
		throw new Error("wrangler.jsonc: the test environment shares its Worker or container app with production");
	}
	return targets;
}

export const wranglerTargets = (path = CONFIG) => targetNames(parseJsonc(readFileSync(path, "utf8")));

if (process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1])) {
	try {
		const [envName, path] = process.argv.slice(2);
		const targets = wranglerTargets(path);
		if (!Object.hasOwn(targets, envName ?? "")) throw new Error("usage: wrangler-names.mjs test|production [config]");
		console.log(`${targets[envName].script} ${targets[envName].app}`);
	} catch (err) {
		console.error(`wrangler-names: ${err.message}`);
		process.exit(2);
	}
}
