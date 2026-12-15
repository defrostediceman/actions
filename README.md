# actions

GitHub Actions for defrostediceman's repositories, with no third-party actions, for Linux runners.
Each workflow uses these to start, then runs `just` recipes.

| Action | What |
|---|---|
| `checkout` | Checks out the repository with git alone. Inputs: `ref`, `fetch-depth` (0 for all history, branches & tags), `persist-credentials`, `token` |
| `setup-just` | Installs a hash-checked `just`, uncached, on x86_64 or aarch64 |
| `setup-podman` | On a GitHub-hosted Ubuntu runner only, readies its rootless podman: allows user namespaces, and writes `~/.config/containers/containers.conf` for cgroupfs and a file event log; under act, changes nothing |
| `lint` | Lints conventional commits with the [shared config](commitlint.config.mjs): `title`, such as the pull request's for a repository that squash-merges, or else every commit after `from` (all zeros: from the start) up to `to` (default `HEAD`), which needs `fetch-depth: 0`; merges are skipped. A `from` that is no commit fails. Runs `setup-podman` first, so only where that runs |

The actions other than `checkout` and `setup-just` run recipes of [just/shared.just](just/shared.just) in the
caller's workspace, always with the `just` that `setup-just` installs, which then stays first on the PATH for the later steps. An action's inputs reach its recipe as
environment variables, never written into the command line.

```yaml
steps:
  - uses: defrostediceman/actions/checkout@<sha>
  - uses: defrostediceman/actions/setup-just@<sha>
  - run: just ci
```

Pin by commit SHA. `just ci` lints the scripts and workflows.

## Licence

Apache-2.0, see [LICENSE](LICENSE).
