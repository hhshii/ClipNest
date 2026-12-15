# ClipNest Site

剪存（ClipNest）的官方站点与 App Store 合规文档（使用 **Vite+ (`vite-plus`) + Bun + React + Tailwind CSS v4** 构建，多页静态输出，部署在 **Cloudflare Pages**）。

- 线上地址：`https://clipnest-app.pages.dev`

## 页面与 App Store Connect 对应关系

| App Store Connect 字段             | 线上路径                                  | 构建产物                  |
| ---------------------------------- | ----------------------------------------- | ------------------------- |
| 营销网址（Marketing URL）          | `https://clipnest-app.pages.dev/`         | `dist/index.html`         |
| 隐私政策网址（Privacy Policy URL） | `https://clipnest-app.pages.dev/privacy/` | `dist/privacy/index.html` |
| 技术支持网址（Support URL）        | `https://clipnest-app.pages.dev/support/` | `dist/support/index.html` |
| 使用条款（Terms of Use）           | `https://clipnest-app.pages.dev/terms/`   | `dist/terms/index.html`   |

上线 App Store 后，在 `src/lib/appContext.tsx` 中更新 `SITE_CONFIG`（`appStoreUrl`、`appStoreReady: true`、`supportEmail`）。

## 本地开发

```sh
cd site
bun install
bun run dev
```

## 构建与校验

```sh
bun run check   # Vite+ 格式化、Lint 与类型检查
bun run build   # 输出静态站点到 dist/
bun run preview # 本地预览生产产物
```

## 自动部署与 CI

- **Cloudflare Pages**：项目 `clipnest-app` 通过 Cloudflare Pages 部署，构建参数为 `root_dir: site`、`bun install --frozen-lockfile && bun run build`、`dist`。
- **持续集成（GitHub Actions）**：`.github/workflows/deploy-site.yml` 会在 `site/**` 变更时自动执行 `bun run check`、`tsc --noEmit` 与 `bun run build`。
