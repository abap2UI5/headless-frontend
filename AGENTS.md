# AGENTS.md — abap2UI5 headless frontend

Single source of truth for agents working on **headless-frontend**: an ABAP
implementation of the browser side of the abap2UI5 wire protocol.
`z2ui5_cl_frontend_sim` builds the request the UI5 frontend builds, hands it
to `z2ui5_cl_ui5_headless` (abap2UI5's released roundtrip without HTTP, `src/02`)
and replays the response - so an abap2UI5 app can
be driven from ABAP Unit, without a browser. `CLAUDE.md` next to this file is
a pointer at it, nothing more. Human-facing docs: [README](README.md),
[CONTRIBUTING](CONTRIBUTING.md), [ROADMAP](ROADMAP.md).

**Language:** English for all code, comments, docs, commit messages, PRs.

## Layout

| Path | What |
|---|---|
| `src/z2ui5_cl_frontend_sim.clas.abap` | the simulator: request building, response parsing (VIEWS / NAV / ACTIONS), layers, model |
| `src/z2ui5_cl_frontend_sim.clas.locals_imp.abap` | `lcl_caller`, the caller `start_called( )` puts in front of the app under test |
| `src/z2ui5_cl_frontend_sim.clas.testclasses.abap` | its tests, with an in-memory draft store double |
| `src/z2ui5_cl_frontend_view.clas.abap` | the view rules (V1-V11) on view XML - `check_view( )` of the simulator runs them over every open layer |
| `src/z2ui5_cl_frontend_{example,form,layers}.clas.abap` | example apps the tests drive |
| `abaplint.jsonc`, `.github/abaplint/abap_{cloud,702}.jsonc` | the three lint configurations |
| `abap2ui5lint.jsonc`, `abap2ui5lint-baseline.json` | the abap2UI5 linter over the apps under `src` and the views they build (`npm run lint:abap2ui5`, workflow `ABAP2UI5_LINT`); the findings at adoption are in the baseline - fix one, then `npx abap2ui5lint --update-baseline` |
| `.github/scripts/unit.mjs` | ABAP Unit on the transpiled abap2UI5 of `@abap2ui5/node-runtime` |
| `.github/scripts/rename.mjs` | the namespace rename check, shared with the addons - change it everywhere or nowhere |
| `.github/scripts/downport-fixes.mjs` | the text rewrites of `npm run auto_downport` (`syfixes`, `strip_trailing_ws`, `abaplintpathfix`) - node, not `sed -i`, so they run on BSD/macOS sed too |

## The contract it follows

- It speaks the **wire protocol of abap2UI5** (`c_protocol`, currently 3) as
  specified in [abap2UI5/protocol](https://github.com/abap2UI5/protocol).
  A new protocol revision in abap2UI5 means a change here; a response with
  another protocol number is refused with `PROTOCOL_MISMATCH`.
- Its public methods (`start`, `resume`, `click`, `set_value`, `get_view`,
  `get_layers`, `get_actions`, `get_nav`, ...) are API for
  [abap2UI5-addons/mcp-app-endpoint](https://github.com/abap2UI5-addons/mcp-app-endpoint),
  which pins this repository in its `.github/deps.json`. Change them only
  additively; run that repository's `npm run check` and `npm run unit` against
  your change before pushing.
- Every roundtrip goes through `z2ui5_cl_ui5_headless` - never back to the
  internal `z2ui5_cl_ui5_handler`. What the simulator needs of the framework
  and that entry does not offer is added THERE (abap2UI5, `src/02`), not
  reached for here. It is in abap2UI5 from the release after 1.151.0 on.
- Test doubles implement framework interfaces (`z2ui5_if_ui5_draft_store`):
  a new method there is a compile error here.

## Commands

```sh
npm ci
npm run check   # lint (standard), lint:cloud, lint:abap2ui5, rename
npm run unit    # ABAP Unit on @abap2ui5/node-runtime
```

The unit tests run on the PUBLISHED runtime of abap2UI5
(`@abap2ui5/node-runtime` in package.json) - its transpiler and libraries,
and its framework ABAP unless `CONFIG.framework.ref` in `.github/scripts/unit.mjs`
pins an abap2UI5 commit: then the framework is that commit, downported under
`.unit/abap2UI5`. Pin one whenever `src/` calls what no npm release has yet
(the lint reads abap2UI5 `main`, so lint and unit must agree); set it back to
`null` with the bump to the release that contains it.

## Rules

- `npm run check` stays at zero issues before every commit.
- Never commit downported source (`ABAP_702` rewrites it in CI only).
- abap2UI5 is linted as `/src/0[0-2]/**/*.*`: its `src/03` (ICF handler on
  `IF_HTTP_EXTENSION`, BSP) is the installation package, nothing here uses it.
- House style of abap2UI5 (see CONTRIBUTING).
