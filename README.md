# actions

GitHub Actions for defrostediceman's repositories, with no third-party actions, for Linux runners.
Each workflow uses these to start, then runs `just` recipes.

| Action | What |
|---|---|
| `checkout` | Checks out the repository with git alone. Inputs: `ref`, `fetch-depth` (0 for all history, branches & tags), `persist-credentials`, `token` |
| `setup-just` | Installs a hash-checked `just`, uncached, on x86_64 or aarch64 |
| `setup-podman` | Readies rootless podman, which the runner must have, as GitHub's Ubuntu runners do: allows user namespaces, and writes `~/.config/containers/containers.conf` for cgroupfs and a file event log |

The actions other than `checkout` and `setup-just` run recipes of [just/shared.just](just/shared.just) in the
caller's workspace, and install `just` themselves if the job has none. An action's inputs reach its recipe as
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
