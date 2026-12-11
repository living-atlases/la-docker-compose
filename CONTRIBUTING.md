# Contributing to la-docker-compose

Thanks for helping. This repo deploys a [Living Atlas](https://living-atlases.gbif.org/) portal on Docker Compose, driven by Ansible. Most users never clone it: [la-toolkit](https://github.com/living-atlases/la-toolkit) and [generator-living-atlas](https://github.com/living-atlases/generator-living-atlas) pull it in. This guide is for people changing the repo itself.

## Where to start

- Issues labelled [`good first issue`](https://github.com/living-atlases/la-docker-compose/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22) are self-contained: a script or a check, with a clear way to prove it works, and no cluster needed.
- Issues labelled [`help wanted`](https://github.com/living-atlases/la-docker-compose/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22) are bigger or need knowledge we lack: a service we do not cover yet, Airflow ingestion, or experience running a real portal.
- Running a Living Atlas yourself? Reports of what breaks on your inventory are as valuable as code. Open an issue with the service, the symptom, and the first error line of the container log.

Comment on an issue before starting a large piece of work, so nobody duplicates it.

## Issues and labels

GitHub issues are the shared task list, for people and for agents. An issue has to make sense
to someone who wasn't in the conversation that produced it: a new contributor, or an agent
starting a fresh session.

- The body follows [`.github/ISSUE_TEMPLATE/task.md`](.github/ISSUE_TEMPLATE/task.md): what's
  wrong or could be better, why it matters, "done when" checkboxes, where to look, and a
  one-line status. Keep it short; it always shows the current state, so edit it instead of
  piling up corrections.
- **"Done when" has to be verifiable from this repo.** A check that fails without the fix, a
  rendered file, a command and its output. "Build N is green" proves nothing to anyone outside
  our CI.
- **No site-specific data**, in the body or in comments: no real hostnames, IPs, inventories or
  credentials. Name a secret, never paste its value; an edit does not remove it from the issue
  history.
- Each work session ends with one comment: what was done, what was checked and how, and what
  must not be touched. Agent-only detail goes in a collapsed
  `<details><summary>Agent handover</summary>` block in that comment.
- Commits reference the issue: `Refs #N` for partial work, `Fixes #N` when it closes it.

### Labels

Few labels, each with one meaning. The kind of work is the native issue type (Task, Bug,
Feature), not a label.

- **Urgency, exactly one per issue:** `urgent` (drop other work), `this-week`,
  `when-possible`. A maintainer sets it. An agent may propose a change in a comment, but never
  sets or raises it.
- **Area, one or more:** `ci`, `deploy`, `nginx`, `branding`, `hubs`, `monitoring`, `e2e`,
  `migration`, `performance`, `auth`, `images`, `docs`, `next-gen`. A new area is added to this
  list in the same change.
- **Security:** `security`, plus `severity: critical`, `high` or `medium`. Report what is
  affected and how to mitigate it; no exploitation steps, and nothing about the state of a
  particular installation.
- **State, only while it applies:** `blocked` (waiting on something outside the issue, and the
  status line says what) and `needs-decision` (waiting for a maintainer's call, assigned to
  them, with the question in the status line). Remove the label as soon as it stops applying.
- `good first issue` and `help wanted`, as described above. A maintainer sets them.

## Ground rules

1. **Every change goes through Ansible.** `/data/docker-compose/` (compose files, `.env`, nginx confs…) is generated. A fix made there by hand is lost on the next `ansiblew` run. Fix the role, task or template in this repo, regenerate, and check that a second run changes nothing. Editing the generated files is fine for finding the root cause, never as the fix.
2. **`ala-install/` is a submodule shared with VM deployments.** A change there must keep working when the same role is deployed on a VM. Gate container-only behaviour on the deployment type instead of changing the VM path. Before sending a change upstream, `scripts/upstream-render-diff.py` renders what it touches before and after for every deployment type and says whether anything existing changes; a change is merged upstream without a reviewer only when it exits 0, or exits 2 and each `[READ]` line it prints has been read and found harmless.
3. **Every fix comes with a check that fails without it.** That can be a molecule test case, a `scripts/test-*.sh` fixture, or a new check in `scripts/validate-config-gen.sh`. A check that stays green on the broken code does not count.
4. **No site-specific data.** No real hostnames, IPs, credentials or inventories in code, comments, tests or issues. Use `example.org` style names in fixtures.

## Setup

```bash
git clone --recurse-submodules git@github.com:living-atlases/la-docker-compose.git
```

See [Prerequisites](README.md#prerequisites) for the Docker Compose, Node and Ansible versions that matter, and [Testing & local development](README.md#testing--local-development) for the local deploy loop.

## Checks to run before opening a PR

Pick the ones that cover the files you touched. None of them needs a cluster.

A new `scripts/test-*.sh` runs in CI by being there: `scripts/run-tests.sh` finds it by glob, so it is not added to the `Jenkinsfile`. If it needs a docker daemon or the internet, say so in a line of its own, `# run-tests: docker network`; `serial` if it must not run next to another test, `manual <reason>` if it needs a deployed portal.

| You changed | Run |
|---|---|
| `roles/la-compose/**`, `molecule/**` | `python3 scripts/check-jinja-syntax.py`, `bash scripts/test-compose-includes.sh`, `molecule test -s unit`, `molecule test -s multihub` |
| Any Ansible YAML | `ansible-lint` (FQCN names are enforced) |
| `ala-install/**`, to send upstream | `scripts/upstream-render-diff.py --head <your branch>` (exit 0: nothing existing changes; 1: it prints what does; 2: the `[READ]` lines need a person). A role whose templates need real values to render gets them in `scripts/upstream-render-diff.d/<role>.yml` |
| `Jenkinsfile` | `bash scripts/check-jenkinsfile.sh` and `bash scripts/test-jenkinsfile-inline-shell.sh` (a stage carries at most 5 lines of shell: the rest goes in a `scripts/ci/*.sh` with a `scripts/test-ci-*.sh`) |
| `scripts/ci/**` | `bash scripts/run-tests.sh 'ci-*'` |
| A `scripts/foo.sh` with a `scripts/test-foo.sh` next to it | that test |
| Anything, before a PR | `bash scripts/ci-fast-lane.sh --no-submodule` (what the fast CI lane runs: Jinja parse, molecule `unit` and `multihub`, every `scripts/test-*.sh` but the docker-tagged ones; `--docker` adds them), or just `bash scripts/run-tests.sh --venv .venv-molecule` (every `scripts/test-*.sh`, ~5 min; `--no-docker` to skip the ones that need a daemon) |
| Rendered config (templates, vars) | `scripts/validate-config-gen.sh` (slow: it renders the whole stack) |

[`.andon/checks.json`](.andon/checks.json) maps file patterns to the check that covers them. It is a good index when you are unsure.

## Pull requests

- One topic per PR, with a description that says what was broken, why, and how you proved the fix.
- Commit messages explain the *why*. The diff already shows the *what*.
- Every push runs the fast lane ([`Jenkinsfile.fast`](Jenkinsfile.fast), no hosts, no docker tests, ~6 min). A new check belongs in `scripts/ci-fast-lane.sh` when it needs no deployed host; The full `Jenkinsfile` runs the same script with `--docker` in its 'Unit tests' stage, and `scripts/test-ci-fast-lane.sh` fails if that stage does anything else.
- CI deploys the full stack to a test cluster. Maintainers trigger it, so a PR from a fork will not run it by itself.

## License

By contributing you agree that your work is released under this repository's [LICENSE](LICENSE).
