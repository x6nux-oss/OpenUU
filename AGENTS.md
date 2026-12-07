# Repository Guidelines for OpenUU

## Semantic Versioning & Release Policy (Required)

1. **Follow Semantic Versioning (`MAJOR.MINOR.PATCH`) with odd-only patch revisions**:
   - **New features (`MINOR`)**: Increment `MINOR` normally, starting at `PATCH = 0` (e.g., `v0.7.x` → `v0.8.0`).
   - **Bug fixes / maintenance (`PATCH`)**: Only use **odd** patch numbers (`1, 3, 5, 7, 9, ...`) — never publish a positive even patch version (`.2`, `.4`, `.6`, `.18`, `.20`, etc.) because patch revisions are iterative development builds rather than frozen even-numbered stable builds.
     - Examples: `v0.7.17` → `v0.7.19` → `v0.7.21`; after a feature release `v0.8.0` → `v0.8.1` → `v0.8.3` → `v0.8.5`.
   - **Breaking / milestone changes (`MAJOR`)**: Increment `MAJOR` normally starting at `X.0.0`, followed by odd patch revisions (`X.0.1` → `X.0.3` → ...).
   - Always sync versions via `./scripts/bump-version.sh <X.Y.Z>` (which enforces the `PATCH == 0 || PATCH % 2 == 1` rule and generates strictly monotonic build numbers `MAJOR*10000 + MINOR*100 + PATCH`).

2. **Beta Pre-release Lifecycle (Keep the Latest 10)**:
   - Increment the prerelease revision monotonically when publishing a new Beta build (`vX.Y.Z-pre.1` → `vX.Y.Z-pre.2` → `vX.Y.Z-pre.3`) rather than overwriting an existing tag.
   - After a new Beta is published and verified, use `gh release delete <old-beta-tag> --yes --cleanup-tag` to retain the **10 highest Beta versions by SemVer**, including legacy `vX.Y.Z-exp.N` releases. Preserve all Stable releases and apply Dev retention separately.

## Bilingual Documentation & Release Notes (Required)

1. **README files must always be maintained in both English and Simplified Chinese**:
   - `README.md` is the English version (default GitHub landing page).
   - `README.zh-CN.md` is the Simplified Chinese version.
   - Both files must keep a prominent top switcher linking to each other (`English · 简体中文`) and stay in sync whenever features, installation steps, supported platforms, or build commands change.

2. **All future release notes and `CHANGELOG.md` entries must include both English and Simplified Chinese**:
   - **GitHub Release title**: Include both English and Simplified Chinese summaries (e.g., `OpenUU vX.Y.Z — <English summary> / <简体中文摘要>`).
   - **GitHub Release body & `CHANGELOG.md`**: Include a clear `### English` section and a clear `### 简体中文` section covering the same changes accurately.
   - Keep `CHANGELOG.md` and the published GitHub Release notes in sync.

## Website Deployment (`deploy/cloudflare-worker`)

- When modifying static files in `deploy/cloudflare-worker/public/` (`styles.css`, `app.js`, `i18n.js`, or `i18n/*.json`), bump the `?v=...` cache-busting query string in both `deploy/cloudflare-worker/public/index.html` and `I18N_ASSET_VER` in `deploy/cloudflare-worker/public/i18n.js`.
- Always run `./node_modules/.bin/wrangler deploy --dry-run` before `./node_modules/.bin/wrangler deploy`.
