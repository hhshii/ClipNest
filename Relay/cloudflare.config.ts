import { defineConfig, exports } from "cf/config";

export default defineConfig({
	worker: {
		name: "clipnest-relay",
		compatibilityDate: "2026-01-01",
		entrypoint: "src/index.ts",
		exports: {
			ClipRoom: exports.durableObject({
				storage: "sqlite",
			}),
		},
	},
});
