# actions

GitHub Actions for defrostediceman's repositories, with no third-party actions, for Linux runners.
Each workflow uses these two to start, then runs `just` recipes.

| Action | What |
|---|---|
| `checkout` | Checks out the repository with git alone. Inputs: `ref`, `fetch-depth` (0 for all history, branches & tags), `persist-credentials`, `token` |
| `setup-just` | Installs a hash-checked `just`, uncached, on x86_64 or aarch64 |

```yaml
steps:
  - uses: defrostediceman/actions/checkout@<sha>
  - uses: defrostediceman/actions/setup-just@<sha>
  - run: just ci
```

Pin by commit SHA. `just ci` lints the scripts and workflows.

## Licence

Apache-2.0, see [LICENSE](LICENSE).
