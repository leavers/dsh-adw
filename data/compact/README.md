# Compatibility matrix (`data/compact/`)

- `matrix.json`: signed compatibility matrix (`schema: 1`) using `transpose` + half-open SemVer 2.0.0 selectors with `!` exclusions over an enumerated column list.
  - When `transpose` is `true` (default), `dsh` is the sorted enumerated version list and `clients` maps each client version to its selector array (e.g. `["..", "!0.2.3-alpha.2"]`).
  - When `transpose` is `false`, `clients` is the sorted enumerated version list and `dsh` maps each dsh version to its selector array.
  - Selector tokens are exact versions (must appear in the enumerated list) or half-open intervals `[start, end)` (`a..b`, `a..`, `..b`, `..`), evaluated strictly under SemVer 2.0.0 order against the enumerated list; `!` exclusions always win regardless of token order.
  - Rolling window retains the newest 10 clients and 50 dsh versions in `matrix.json`; evicted pairs are merged into `compat/archive/matrix.json`.
- `matrix.json.sig`: base64 Ed25519 detached signature over the raw bytes of `matrix.json`.
- `public_key.b64`: base64 of the 32-byte Ed25519 public key. It must match `public_key_b64` in `src/update/matrix_verify.zig`.
- `README.md`: this file.

CI failure accounting lives in `compat/attempted.json` (not read by clients). Local client cache lives in `$XDG_CACHE_HOME/dsh-adw/compat-matrix/`. Release PR checks (`verify-release`) verify the signature, schema, public-key anchor, and built-in/Flatpak pin alignment without requiring an unreleased client row ahead of time; `dsh-matrix.yml` backfills and signs newly merged `build.zig.zon` versions on `main`.

## Signing key

The production Ed25519 private key is never committed. Store its PKCS#8 PEM (or base64 of that PEM) in GitHub Actions secret `MATRIX_SIGNING_KEY`. To let matrix pull requests trigger required `pull_request` checks and merge automatically, store a PAT with `contents`, `pull_requests`, and `issues` read/write permissions on this repository in secret `MATRIX_BOT_TOKEN` (otherwise CI leaves the PR open for manual review). Auto-merge is enabled by default and can be turned off with repository variable `MATRIX_AUTO_MERGE=false`: `collect` retries a squash merge through `PUT /pulls/{n}/merge` until required status checks pass (never bypassing `main-ci`; if the PAT belongs to a user who bypasses `main-review`, that review requirement is skipped without changing rulesets). If required checks fail, conflict, or do not pass within 25 minutes, the PR stays open.

To sign locally after editing `matrix.json` (canonical format: `json.dumps(data, ensure_ascii=False, indent=2) + "\n"`):

```sh
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); open(sys.argv[1],"w").write(json.dumps(d, ensure_ascii=False, indent=2)+"\n")' data/compact/matrix.json
python3 scripts/ci/compat_matrix.py verify-matrix # after signing with:
openssl pkeyutl -sign -rawin -inkey matrix_ed25519.pem -in data/compact/matrix.json | base64 -w0 > data/compact/matrix.json.sig
# append a newline after the base64 signature
python3 scripts/ci/compat_matrix.py verify-matrix
```

For a public-key rotation, update `matrix_verify.zig` and `data/compact/public_key.b64`, re-sign `matrix.json` with the new private key, and update `MATRIX_SIGNING_KEY` in the same release PR.
