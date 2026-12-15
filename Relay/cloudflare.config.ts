import { bindings, defineConfig, exports } from "cf/config";

export default defineConfig({
	worker: {
		name: "clipnest-relay",
		compatibilityDate: "2026-01-01",
		entrypoint: "src/index.ts",
		env: {
			CLIP_ROOM: bindings.durableObject({
				/**
				 * cf migrate: `CLIP_ROOM` binds to `ClipRoom`, which this Worker exports. Use `exports.ClipRoom` from `cloudflare:workers` (or `ctx.exports.ClipRoom`) instead: it's typed, and in a Preview it stays inside the Preview. Then remove `CLIP_ROOM` from `worker.env`.
				 * @see https://developers.cloudflare.com/workers/runtime-apis/context/#exports
				 */
				worker: "clipnest-relay",
				exportName: "ClipRoom",
			}),
		},
		exports: {
			ClipRoom: exports.durableObject({
				storage: "sqlite",
			}),
		},
	},
});
