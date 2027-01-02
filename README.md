# actions

GitHub Actions for defrostediceman's repositories, with no third-party actions but GitHub's own, for Linux runners.
Each workflow uses these to start, then runs `just` recipes.

| Action | What |
|---|---|
| `checkout` | Checks out the repository with git alone. Inputs: `ref`, `fetch-depth` (0 for all history, branches & tags), `persist-credentials`, `token`. Under `just act`, copies the code under test instead |
| `setup-just` | Installs a hash-checked `just`, uncached, on x86_64 or aarch64, first on the PATH |
| `release-tag` | On a push to `main`, works out the next version from the conventional commits since the last release (a breaking change is a major, or a minor before 1.0; `feat` a minor; `fix`, `perf`, `revert` & GitHub's Revert button a patch; anything else releases nothing), makes the annotated tag through the API, and starts `workflow` (default `release.yaml`; empty only tags) on it. Run again, it starts `workflow` on a tag that has no release and no run in progress; an older push run again releases nothing. A breaking change is a `!` in the title, or a `BREAKING CHANGE:` footer where the commit on `main` keeps its body. `floor` is the version to count from when there is no release yet, such as `v0.0.0`, or only older ones. Output: `tag`. Needs `fetch-depth: 0`, `contents: write` & `actions: write`. Under act, only says what it would release |
| `verify-tag` | In a run started on a tag, fails unless the tag is a release's, annotated, on `main` and names the run's commit. Outputs: `tag`, `commit`. It takes no tag: a workflow that has a tag as an input uses these outputs, not the input. Needs `fetch-depth: 0`; skip it under act |
| `rpm-sign` | Signs every RPM in `dir` with the shared post-quantum key, `key` (the `RPM_SIGNING_KEY` secret of a tag-only `release` environment), as rpm 6's v6 signatures, then checks each against [the published key](#rpm-signing-key): a key that is not its private half fails. `test: true` signs with a key made for the run, for dry runs & act. Any signature already there is replaced. Test signing is refused on a `v*` tag, unless under act. Runs `setup-podman` first, so only where that runs. Sign before the sums & Sigstore signatures, since it changes the files. The job needs `environment: release`, and a reusable workflow's caller must still pass the secret: one it does not pass is empty |
| `mkosi` | Builds the systemd extensions in a repository's `extensions/` folder with mkosi, tests, signs & publishes them, as [its README](mkosi/README.md) says. Inputs: `run`, what to do, such as `each build test`, & `root`. Put `setup-podman` before it |
| `chunk` | Splits a built [bootc](https://bootc.dev) image into layers by package with [chunkah](https://github.com/coreos/chunkah), in place, so that an update downloads only the packages that changed: [bootc images](#bootc-images). Inputs: `image`, `min-layers` (default 64) & `root`, for an image in root's podman. Put `setup-podman` before the build |
| `seal` | Adds a UKI to a built bootc image, signed or not, & checks the result: [bootc images](#bootc-images). Inputs: `image`, `out`, the sealed image's name, `allow-missing-verity`, `ukify-args`, `secureboot-key` & `secureboot-cert`, `pcr-key` & `pcr-public-key`, & `root`. Put `setup-podman` before the build |
| `module-sign` | Signs every kernel module, `*.ko`, under `dir` with `key` (a PEM private key, such as a MOK's) for `cert` (PEM or DER), with the kernel's own `sign-file` & SHA-256, replacing a signature already there, and checks each: one signature, which the certificate verifies over the rest. A compressed module is refused: sign it first. `test: true` signs with a key made for the run, & is refused on any tag, under act too; output `cert`. Run it before the modules are packed, in a job of the tag-only `release` environment |
| `release-step` | One step of a release on a directory of files, for [the release workflow](#releases). A caller uses only `step: dry-run`, with `dir`, the files its build wrote: it signs a copy with keys made for the run, checks it as a release is checked, and publishes nothing. For pull requests & act |
| `setup-podman` | On a GitHub-hosted Ubuntu runner only, installs a current podman over Ubuntu's, for `sudo` too, and readies it for rootless use. `version` is `5`, the default, or `6`: the release pinned in [setup-podman/5](setup-podman/5/Containerfile) or [setup-podman/6](setup-podman/6/Containerfile), which Renovate keeps current. It is the [static build](https://github.com/mgoltzsche/podman-static) with its own crun, conmon and network helpers, from its image on Docker Hub, pinned by digest and uncached, in `/usr/local`; to `/etc/containers` it adds only drop-ins, and it lets the host forward packets, which Docker stops. That build is a third party's, run as root. The release workflow builds and signs with it too, so that a release is made as its pull requests were. It has no quadlet, so units made from `.container` files do not work after it. Rootless: allows user namespaces, and writes `~/.config/containers/containers.conf` for cgroupfs and a file event log. Put it before any step that uses podman. Actions here that run podman themselves install it too, unless the job already has. Under act, changes nothing |
| `free-space` | On a GitHub-hosted runner only, deletes the large tools that GitHub puts there & no build here uses: .NET, Swift, Haskell, Android's & GitHub's own tool cache. It shows the free space before & after. For builds of large images. Put it right after `checkout`, before anything that installs a tool: a later action such as `setup-python` downloads its own again |
| `lint` | Lints conventional commits with the [shared config](commitlint.config.mjs): `title`, such as the pull request's for a repository that squash-merges, or else every commit after `from` (all zeros: from the start) up to `to` (default `HEAD`), which needs `fetch-depth: 0`; merges are skipped. A `from` that is no commit fails. Runs `setup-podman` first, so only where that runs |

Each action first installs the `just` that `setup-just` does, with the same step, unless the job has that one already,
and it then stays first on the PATH for the later steps. Each but `setup-just` & `mkosi`, which has [a justfile of its
own](mkosi/justfile), runs a recipe of [just/shared.just](just/shared.just) in the caller's workspace with that
`just`, never one the job has from elsewhere. There are no shell scripts here, but [the one that mkosi finds by its
name](mkosi/mkosi.postinst): the recipes hold the code. An action's inputs reach its recipe as environment variables,
never written into the command line.

```yaml
steps:
  - uses: defrostediceman/actions/checkout@main
  - uses: defrostediceman/actions/setup-just@main
  - run: just ci
```

Use `@main`: a change here reaches every repository at once, and `main` takes changes only through pull
requests that pass CI. `just ci` lints the actions' shell steps, the shell inside every recipe and the workflows, and checks that each action installs `just` as `setup-just` does, and that each image used here is pinned by its digest.

A repository tags its releases with this workflow, and no release pull request or hand-made tag:

```yaml
name: Tag
on:
  push:
    branches: [main]
permissions:
  contents: read
concurrency:
  group: tag
  cancel-in-progress: false
jobs:
  tag:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    permissions:
      actions: write
      contents: write
    steps:
      - uses: defrostediceman/actions/checkout@main
        with:
          fetch-depth: 0
      - uses: defrostediceman/actions/release-tag@main
```

## Releases

[release.yaml](.github/workflows/release.yaml) releases the tag `release-tag` made. It verifies the tag, lints the
commits since the last release, runs the caller's checks and build, signs what was built, and publishes it through a
draft:

```yaml
name: Release
on:
  push:
    tags: ["v*"]
  workflow_dispatch:
permissions: {}
jobs:
  release:
    if: github.ref_type == 'tag'
    permissions:
      attestations: write
      contents: write
      id-token: write
    uses: defrostediceman/actions/.github/workflows/release.yaml@main
    with:
      check: ci
      assets: release-assets
    secrets:
      RPM_SIGNING_KEY: ${{ secrets.RPM_SIGNING_KEY }}
      SUMS_SIGNING_KEY: ${{ secrets.SUMS_SIGNING_KEY }}
```

- `check` names the `just` recipes that must pass, on one line or several. `assets` names the one that writes the release's files, given the
  tag and an empty directory: plain files, in letters, digits, `_`, `+`, `-` and single dots, since GitHub renames any
  other. A prerelease's RPM, whose version has a `~`, needs a file name without it.
  It does not write `SHA256SUMS`, which the workflow does, and sums of its own, such as a `checksums.txt`, leave the
  RPMs out, since signing changes them.
- `lint: false` skips linting the commits since the last release. They are on `main`, where one that fails cannot be
  mended, and would fail every release after it; or they are older than the convention.
- The caller's code runs only in jobs with no secret, identity or write access. The job that signs has none of it,
  and signs only files whose sums the build gave.
- Every file, and `SHA256SUMS`, has a Sigstore bundle beside it, `<file>.sigstore.json`, and
  `<repository>-<tag>-provenance.sigstore.json` is their build provenance. RPMs are signed with [the shared key](#rpm-signing-key).
- With `SUMS_SIGNING_KEY`, `SHA256SUMS` is also signed by [the sums key](#sums-signing-key) as `SHA256SUMS.gpg`, a
  detached OpenPGP signature, which systemd-sysupdate's `Verify=yes` checks. It has a Sigstore bundle as the rest.
  Without the key, a public repository's release that has a `.raw` image fails before anything is published.
- The repository needs an environment `release`, for `v*` tags only, with the secret `RPM_SIGNING_KEY` if it releases
  RPMs, and `SUMS_SIGNING_KEY` if it releases `.raw` images, for systemd-sysupdate. The workflow must be called at `@main`: the signatures name it, and any other ref fails
  before anything is built. So does a tag that is published already.
- `promote: false` leaves the draft, for jobs of the caller's that [try it first](#trying-a-draft-first).
- A prerelease, such as `v1.2.0-rc.1`, is tagged by hand, and is never the latest. A private repository's release has
  sums but no signatures.
- The notes are the titles of the commits.

The workflow signs for every repository that calls it, so a check must name the repository and the tag too:

```bash
cosign verify-blob --bundle FILE.sigstore.json \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/defrostediceman/actions/.github/workflows/release.yaml@refs/heads/main \
  --certificate-github-workflow-repository OWNER/REPOSITORY \
  --certificate-github-workflow-ref refs/tags/TAG FILE

gh attestation verify FILE --repo OWNER/REPOSITORY --source-ref refs/tags/TAG \
  --cert-identity https://github.com/defrostediceman/actions/.github/workflows/release.yaml@refs/heads/main
```

### Trying a draft first

With `promote: false` in the job above, these come after it. Only a job with `contents: write` sees a draft, and the
draft must keep exactly its files: promote.yaml refuses any other.

```yaml
  try:
    needs: release
    runs-on: ubuntu-latest
    permissions:
      contents: write
    steps:
      - run: gh release download "$TAG" --repo "$GITHUB_REPOSITORY" --dir draft
        env:
          GH_TOKEN: ${{ github.token }}
          TAG: ${{ needs.release.outputs.tag }}
  promote:
    needs: [release, try]
    permissions:
      contents: write
    uses: defrostediceman/actions/.github/workflows/promote.yaml@main
    with:
      sums: ${{ needs.release.outputs.sums }}
```

promote.yaml compares the draft with what was signed only at the end. A job that makes something else of a draft's file
& signs or publishes that, such as a container image, must check the file first, with the `gh attestation verify`
command above: anything with write access to the repository could have changed the draft since.

## Building RPMs

`rpm-build` packs files that are already built, such as Go binaries, into an RPM for x86_64 and one for aarch64, with
`rpmbuild`. A project keeps a spec file, and calls the recipe from the one that writes its release's files:

```bash
just --justfile "$actions/just/shared.just" --working-directory . rpm-build packaging/tool.spec "$version" dist
```

- `$actions` is a clone of this repository's `main`. `$version` is SemVer without its `v`.
- `dist` holds the binaries, and gets the RPMs: `tool-1.2.3-1.x86_64.rpm`.
- In the spec file, `Version` is `%{version}`. `%install` takes the binary from `%{dist_dir}`, such as
  `%{dist_dir}/tool-linux-%{goarch}` (`amd64` or `arm64`), and other files from `%{_sourcedir}`, the project's root.
- Files are packed as they are, not stripped, and dated `SOURCE_DATE_EPOCH` or the last commit. Reproducible for one
  build of its tools image, which has that day's Fedora packages.
- The RPMs are unsigned: the release workflow, or `rpm-sign`, signs them.

## Extensions

Systemd extensions, sysexts & confexts, are built with mkosi: [mkosi/README.md](mkosi/README.md) is the guide.

If you still use the older actions `ext` or `sysext`, which are gone: pin a commit that has them, such as
`88654a8dc579ec207bae2a294f6a3afa3128c61e`, or move to [mkosi/](mkosi/README.md).

## Bootc images

An image that a machine starts from, built with a Containerfile, needs two more steps before it is published:

- **`chunk`** makes a layer for each package. Without it, an update downloads everything that one `RUN` wrote, even if one
  package changed. It changes only times: it compares the modes, owners, sizes, link targets, capabilities & the config
  before & after. Begin each `RUN` that installs packages with `export SOURCE_DATE_EPOCH=0`, or files that the installation
  writes, such as the package database, hold the time of the build, & are new each time.
  An image built on `quay.io/fedora/fedora-bootc` has each file twice, the second in `/sysroot/ostree`, which a sealed image
  doesn't need: `RUN rm -rf /sysroot/ostree`, or `chunk` nearly doubles its size.
- **`seal`** makes the UKI, one file with the kernel, the initramfs & the kernel's command line, & puts it in
  `/boot/EFI/Linux`. The command line holds a digest of all other files, so that UKI starts that image only. By default it is
  strict: a file that has no fs-verity, the kernel's check of a file each time it is read, isn't used. Only bootc 1.17.5 or
  later enforces that fully: an older one can be made to skip the check. A disk whose
  filesystem has no fs-verity needs `allow-missing-verity`. [seal/Containerfile](seal/Containerfile) has the steps.

In a workflow, after the build:

```yaml
steps:
  - uses: defrostediceman/actions/checkout@main
  - uses: defrostediceman/actions/free-space@main
  - uses: defrostediceman/actions/setup-podman@main
  - run: podman build -t localhost/server:45 .
  - uses: defrostediceman/actions/chunk@main
    with:
      image: localhost/server:45
  - uses: defrostediceman/actions/seal@main
    with:
      image: localhost/server:45
      out: localhost/server:45-sealed
      # without these two it is not signed, & starts only with Secure Boot off
      secureboot-key: ${{ secrets.SECUREBOOT_KEY }}
      secureboot-cert: keys/secureboot.crt
```

By hand, from a clone of this repository in `../actions`, with podman, `just` & `jq`:

```console
$ recipe() { just --justfile ../actions/just/shared.just --working-directory . "$@"; }
$ IMAGE=localhost/server:45 recipe chunk
$ IMAGE=localhost/server:45 OUT=localhost/server:45-sealed recipe seal
$ IMAGE=localhost/server:45-sealed recipe seal-check
```

To sign, also give `seal` `SECUREBOOT_KEY="$(< my.key)" SECUREBOOT_CERT=my.crt`. The keys are secrets of `podman build`: they
get into no layer. The comments in [just/bootc.just](just/bootc.just) explain every variable. `seal` checks its own result as
`seal-check` does: the files have the digest that is in the UKI, & the signature is the certificate's. An image that has a UKI
already is refused.

What only one repository needs, such as shim, add-ons for the UKI or rules for the command line, stays there: what goes into `/usr`
before `seal`, & checks after it.

### An image of your own

For your own version of an image that is published & sealed already, you need neither of the two, nor a clone. Its layers are
already split, & yours go on top. Copy [seal/example/Containerfile](seal/example/Containerfile), put your packages & files where
`htop` is, & run `podman build -t localhost/my-server .` beside it. It takes the old UKI out & makes the new one.

Push it to a registry. A machine that runs the published image then takes yours with `bootc switch REGISTRY/my-server`, as root,
& a restart. Without a signature that the machine trusts, it starts only with Secure Boot off.

## Running CI locally with act

`just act [JOB] [WORKFLOW] [EVENT]` runs a repository's workflow under [act](https://github.com/nektos/act),
on this host, as CI would: by default every job of `.github/workflows/ci.yaml` for a pull request against
`origin/main`; `list` names the jobs. It runs a clean clone with the tracked edits, with a pinned, hash-checked act,
a throwaway `HOME` and no secrets, and fetches the shared actions from `main` as CI does; `ACTIONS=<path>` runs a
local copy of this repository in their place. It needs Linux, podman, the network (act fetches the actions each run) and `origin/main` fetched. The steps run
as you, on this host, with your files and session: run only branches you trust.

Under act a workflow runs on the host, so every shared action leaves the host as it is, and a repository gates
with `if: ${{ !env.ACT }}` each step of its own that would change the host, or that needs GitHub alone, such as
signing or attestation. A step's `sudo` runs as it would in CI, so gate any that should not touch this host. Podman's images stay in the
real `XDG_DATA_HOME`, and every job runs on this host's architecture, whatever its label.

A repository gets `just act`, and `just commitlint`, which lints its commits since `origin/main` (or
`TITLE="..."`) with the shared config as CI does, with these recipes:

```just
# The shared actions: the copy ACTIONS names, as under act, or main, cached
_actions:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -n ${ACTIONS:-} ]]; then realpath -e -- "$ACTIONS"; exit 0; fi
    d=${XDG_CACHE_HOME:-$HOME/.cache}/defrostediceman-actions/repo
    if [[ ! -d "$d/.git" ]]; then
        rm -rf "$d.new"
        git clone -q https://github.com/defrostediceman/actions "$d.new"
        rm -rf "$d" && mv "$d.new" "$d"
    elif git -C "$d" fetch -q origin main; then
        git -C "$d" checkout -q --force --detach FETCH_HEAD && git -C "$d" clean -qfdx
    else
        echo "offline: using the cached actions at $(git -C "$d" rev-parse --short HEAD)" >&2
    fi
    echo "$d"

# CI under act, with the shared actions: just act [JOB] [WORKFLOW] [EVENT]
[positional-arguments]
act *args:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$({{ just_executable() }} --justfile {{ justfile() }} _actions)
    # the shared actions at the same commit as the recipe
    ACTIONS=${ACTIONS:-$d} exec {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . act "$@"

# Lints the commits after FROM up to TO, or TITLE, as CI does
[positional-arguments]
commitlint from="origin/main" to="HEAD":
    #!/usr/bin/env bash
    set -euo pipefail
    d=$({{ just_executable() }} --justfile {{ justfile() }} _actions)
    FROM=$1 TO=$2 exec {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . lint
```

## Renovate

[renovate/default.json](renovate/default.json) holds the Renovate settings every repository shares. A repository's
`renovate.json` extends it with `local>defrostediceman/actions//renovate/default`, and adds only what is its own.

Renovate checks weekly and proposes only releases at least 7 days old. Patch, minor and digest updates merge once the
required checks pass. Here they don't, since a change here reaches every repository at once.

Updates are titled `chore`, or `ci` for actions, which release nothing. One that mends a known vulnerability, from
GitHub's Dependabot alerts, comes at once and is titled `fix`, so that it is released.

Beyond the usual files, it updates images pinned by tag and digest in justfiles, and Go tools run by version, such as
golangci-lint. The just and act versions here are pinned by checksum too. Renovate moves the version, and
`just ci` fails until `just repin` on its branch writes the checksums the release publishes.

## Sums signing key

[SUMS-GPG-KEY-defrostediceman](SUMS-GPG-KEY-defrostediceman) is the public half of the key that signs a release's
`SHA256SUMS` as `SHA256SUMS.gpg`: an Ed25519 OpenPGP key, which the GnuPG of systemd-sysupdate and importctl checks,
as it checks no post-quantum key. Fingerprint `8C6B7F56D40A521D14B12B90A119E03F2C621DB5`. The `SUMS_SIGNING_KEY` of
each repository is its private half: any other is refused before anything is signed.

For a host's systemd-sysupdate, check the fingerprint, then put it where systemd-pull looks:

```bash
curl -fsSL https://raw.githubusercontent.com/defrostediceman/actions/main/SUMS-GPG-KEY-defrostediceman -o sums-key.asc
gpg --show-keys --with-colons sums-key.asc | awk -F: '/^fpr:/ {print $10; exit}'
# 8C6B7F56D40A521D14B12B90A119E03F2C621DB5
gpg --dearmor < sums-key.asc | sudo tee /etc/systemd/import-pubring.pgp >/dev/null
```

systemd 262 reads `/etc/systemd/import-pubring.pgp` beside its own keyring. An older one takes
`/etc/systemd/import-pubring.gpg`, the name some tools still look for, in place of its own: importctl then trusts this key
alone.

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
