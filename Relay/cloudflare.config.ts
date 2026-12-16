import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { defineConfig, exports } from "cf/config";

function loadLocalWorkerName(): string | undefined {
	const envName = process.env.CLIPNEST_RELAY_WORKER_NAME?.trim();
	if (envName) {
		return envName;
	}
	for (const candidate of [resolve(".env.local"), resolve("../.env.local")]) {
		if (!existsSync(candidate)) continue;
		const content = readFileSync(candidate, "utf8");
		for (const rawLine of content.split(/\r?\n/)) {
			const line = rawLine.trim();
			if (!line || line.startsWith("#")) continue;
			const match = line.match(/^CLIPNEST_RELAY_WORKER_NAME\s*=\s*(.+)$/);
			if (match) {
				const value = match[1].trim().replace(/^["']|["']$/g, "");
				if (value) return value;
			}
		}
	}
	return undefined;
}

export default defineConfig({
	worker: {
		name: loadLocalWorkerName() ?? "clipnest-relay",
		compatibilityDate: "2026-01-01",
		entrypoint: "src/index.ts",
		exports: {
			ClipRoom: exports.durableObject({
				storage: "sqlite",
			}),
		},
	},
});
