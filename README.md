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

## RPM signing key

[RPM-GPG-KEY-defrostediceman](RPM-GPG-KEY-defrostediceman) is the public half of the key that signs the RPMs of
defrostediceman's repositories: an OpenPGP v6 key, ML-DSA-65 with Ed25519, which needs Fedora 45 or later.
Fingerprint `E3319381AA1F348D60172DD3B390925606D84E2CD2B8793B439F6918EF6EBB26`, expires 2028-12-14.

Import it, then check the fingerprint, since the address follows `main`:

```bash
sudo rpm --import https://raw.githubusercontent.com/defrostediceman/actions/main/RPM-GPG-KEY-defrostediceman
rpm -q gpg-pubkey --qf '%{version} %{summary}\n' | grep defrostediceman
# e3319381aa1f348d60172dd3b390925606d84e2cd2b8793b439f6918ef6ebb26 defrostediceman package signing public key
```
