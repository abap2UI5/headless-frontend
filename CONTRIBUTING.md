# Contributing

## Setup

```sh
npm ci
npm run check         # abaplint (ABAP Standard, ABAP Cloud) and the rename check
npm run unit          # the ABAP Unit tests on abap2UI5's transpiled runtime
```

Install into a system with [abapGit](https://abapgit.org);
[abap2UI5](https://github.com/abap2UI5/abap2UI5) must be present.

## Gates

Three abaplint configurations, the unit tests and the namespace rename check
run on every push and pull request, and all of them must be green:

| Workflow | Config | Checks |
| --- | --- | --- |
| `ABAP_STANDARD` | `abaplint.jsonc` | v750 syntax plus the full style ruleset |
| `ABAP_CLOUD` | `.github/abaplint/abap_cloud.jsonc` | ABAP Cloud language version |
| `ABAP_702` | `.github/abaplint/abap_702.jsonc` | downports the source, then lints it as v702 |
| `ABAP_UNIT` | `.github/scripts/unit.mjs` | the ABAP Unit tests on the transpiled abap2UI5 of `@abap2ui5/node-runtime` (`npm run unit`) |
| `check-rename` | `.github/scripts/rename.mjs` | renames `z2ui5_` to the longest prefix a namespace rename allows, together with abap2UI5, and checks object name lengths and literals (`npm run rename`) |

`ABAP_702` runs `npm run downport` first, which rewrites the sources in place.
That transformation belongs to CI only — **never commit downported source**. The
repo is written in modern ABAP; 7.02 support is produced, not maintained by
hand.

Run `npm run check` before every commit and leave it at zero issues.

## Conventions

Same house style as [abap2UI5](https://github.com/abap2UI5/abap2UI5):

- Backticks for string literals, string templates (`|...{ }...|`) for
  concatenation.
- Prefix tables `t_` and structures `s_`; local types `ty_s_` / `ty_t_`;
  instance attributes `mv_` / `mo_` / `mt_` / `ms_`.
- `DATA` declarations inline where the version allows it.
- Keywords upper case, everything else lower case.
- Classes are named `z2ui5_cl_*`, interfaces `z2ui5_if_*`.

**ABAP Doc (`"!`) is parsed as HTML.** A raw `<...>` is read as an HTML tag, so
never put a literal UI5 element or any other `<tag>` in a `"!` comment — write it
plain or escape it as `&lt;tag&gt;`. abaplint flags it as both an unsupported and
an unclosed tag.

## Tests

Unit tests live in the class's `.clas.testclasses.abap` and use the simulator to
drive real apps. Keep `RISK LEVEL` honest: a test that reaches the shipped draft
store writes to `z2ui5_t_01` and commits — and every app start runs the draft
cleanup, sticky or not — which is not `HARMLESS`.

- `ltcl_frontend_simulator` is `HARMLESS` because its `setup` installs the
  in-memory store `ltd_draft_store` through `z2ui5_cl_ui5_srv_draft=>set_instance`
  and its `teardown` restores the default. New tests that do not need the real
  database go here.
- `ltcl_frontend_simulator_db` is `DANGEROUS` and runs against `z2ui5_t_01`.
  Pass every simulator to `track( )` after each roundtrip so `teardown` deletes
  the drafts it created.

### Running them without a system

The tests run on the transpiled runtime abap2UI5 uses for its own suite (SQLite
behind the database statements, so `ltcl_frontend_simulator_db` runs too):

```sh
npm run unit                                          # every Z2UI5_CL_FRONTEND_SIM* test
UNIT_FILTER=ltcl_frontend_simulator_db npm run unit   # only those whose "OBJECT: class->method" contains it
```

`.github/scripts/unit.mjs` is the whole recipe, and the `ABAP_UNIT` workflow
runs the same script. abap2UI5 is not downported and transpiled here: it comes
as the npm package [`@abap2ui5/node-runtime`](https://www.npmjs.com/package/@abap2ui5/node-runtime)
- the framework's ABAP of one release (`downport/`) and the tool that
transpiles a repository's own classes with it (`setup/transpile.mjs`, the
package's "Your own unit tests"). The script calls that tool's `transpile( )`
with `unitTests: true` - what `npx abap2ui5-transpile src .unit/output
--unit-tests` does: open-abap-core and express-icf-shim at the commits the
package records (fetched once into `node_modules/.cache/abap2ui5-node-runtime`),
`src/` and the package's `downport/` in one run into `.unit/output` with the
transpiler the package names, and the transpiler's ABAP Unit runner. It then
runs the generated tests of `Z2UI5_CL_FRONTEND*` with a runner of its own
(every test reported, `UNIT_FILTER`) - each one printed, exit code 1 on any
failure or when none ran. About half a minute.

The framework under test is the release `package.json` pins, not abap2UI5's
`main` - unless `src/` already calls what only `main` has (the lint reads
abap2UI5 from `main`). Then `CONFIG.framework.ref` in `unit.mjs` pins the
abap2UI5 commit to test against: the script checks it out under
`.unit/abap2UI5`, downports it there (`npm ci`, `npm run downport`, about a
minute) and transpiles `src/` with that `downport/` instead of the package's,
with the package's transpiler and libraries. `UNIT_ABAP2UI5_REF=<commit or
branch>` overrides the pin, `UNIT_ABAP2UI5_REF=release` takes the package.
Once a release with that commit is on npm, bump the package and set the ref
back to `null`. `@abaplint/transpiler-cli` is pinned to the version that package was
built with (`abap2ui5.transpiler` in its `package.json`) - the transpile
refuses another one, so move the two together.

Never commit `.unit/`. A green transpiled run is not a substitute for running
the tests on a system (see abap2UI5's `abap-check` skill for what the
transpiler cannot see).
