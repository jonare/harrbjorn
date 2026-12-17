# CLAUDE.md — harrbjorn

Isolated rootless Podman sandbox for autonomous agents (Claude Code, pi). One
CLI (`harrbjorn`, which sets the contract per usecase), two usecases (`code` /
`security`), a shared isolation core in `lib/` (entry point `lib/sandbox.sh`,
one module per topic) and one image per usecase.

## Language

English is the language for all code (comments and tests included), docs and
commit messages.

## Images must be rebuilt after changes

`sbx_build_image` in `lib/runtime.sh` builds **only** when the image is
missing, unless `--rebuild` is given. Changes to sources baked into the
images — `code/sbx-init.sh`, `code/Dockerfile`, `pentest/Dockerfile`,
`proxy/Dockerfile`, `relay/Dockerfile`, `relay/relay.sh` — do **not
propagate** to images already built. An existing image is stale until it is
rebuilt, even when its source has changed.

Consequences:

- `harrbjorn/pentest:latest` builds `FROM harrbjorn/code:latest`, so changes
  to the code image (e.g. `code/sbx-init.sh`) reach pentest **only** when
  pentest is rebuilt *after* code.
- If you change something baked into the images, rebuild **both** (in order:
  code first, then pentest), or use `--rebuild`. Run it from a project
  directory, not the repo: the workdir guard refuses the harrbjorn repo.

  ```
  harrbjorn code --rebuild true       # builds code:latest + sbx-proxy:latest
  harrbjorn security --rebuild true   # builds code:latest + pentest:latest + sbx-proxy:latest
  ```

  `sbx-relay:latest` is only built with `-p` (a relay change needs
  `--rebuild -p HOST:PORT`).

  What extends a usecase's image (`SBX_CODE_EXTEND_IMAGE` /
  `SBX_SECURITY_EXTEND_IMAGE`) is the exception: it is built at every
  start, but on top of whatever base image exists, so a stale base still
  makes it stale.

An example of the failure this causes: the Burp CA auto-install (recognised
by `>> Burp CA installed from …/cert` on stderr) was added to
`code/sbx-init.sh` and the code image was rebuilt, but the stale pentest
image did not pick it up — `code` mode worked, `security` mode failed with
"self-signed certificate" on `curl` through `-p`.

## The agent's scope file

`harrbjorn security` always mounts `/etc/harrbjorn/scope.json` read-only
(the contract: README «Scope for the agent»). Its exclusions are the
`exclude-host` / `exclude-path` directives of the `--net` set files
(`lib/net.sh`, collected into `SBX_NET_EXCL_*`, never into the proxy's
allowlist); `lib/scope.sh` resolves the targets and writes the file per
session on the host (`.sandbox/scope-<S>.json`, removed by the EXIT trap),
`lib/scope.py` builds the JSON. It is fail-closed: no file, no session.
Never move it into the workdir, never add a separate flag or env/.env
source for the exclusions (they must travel with `--net @name`), and keep
set files outside the workdir: the agent must not be able to write what
governs the next session. Changing the path or the fields is a change of
contract with the agents' instructions.

## Test coverage and red-green

The code must be covered by tests — never leave a new change or fix without
one. Develop **red-green** (test first):

1. **Red:** Write a test that fails against the intended change or the bug.
2. **Green:** Write as little code as possible to make it pass — minimal, no
   more.
3. (Refactor while everything stays green.)

The tests live in `tests/`. The bash tests run as plain bash (no test
framework); the Python code in `lib/*.py` is tested with `unittest`:

- Unit tests are self-contained (bash + python3, no podman/network) — run
  them all with `bash tests/run-unit.sh`, or one, e.g.
  `bash tests/test-net.sh`.
- Integration tests need podman + KVM — `bash tests/test-proxy-integration.sh`.
  `tests/test-cli-integration.sh` runs the CLI the way a user does. Every
  container they start runs under `SBX_RUNTIME` (default krun), as in
  production; `tests/test-itest-runtime.sh` checks it.

A change is not done until its test passes; a bug being fixed is caught by a
test first (red) and then locked in (green).

## Workflow

Create a branch and do the work there. You do not merge to main — the user
decides when to merge.

## Public repository

The repo is public: everything pushed is published at once and cannot be
taken back. That covers file contents, commit messages, author/committer
identity, branch names and PR/issue text.

- No internal or personal info: hostnames, URLs, IPs, names, usernames,
  local paths, tokens or keys. Describe environments generically; use
  `example.com` and `192.0.2.0/24` in tests and docs.
- Check the commit identity (`git config user.email`) before committing.
- Stage files by name, never `git add -A` / `git add .`; untracked notes stay
  local.
- Before a push, review `git log` and `git diff` against `origin/main` for
  the above.
