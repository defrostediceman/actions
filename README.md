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
| `mkosi` | Builds the systemd extensions in a repository's `extensions/` folder with mkosi, tests, signs & publishes them, as [its README](mkosi/README.md) says. Inputs: `run`, what to do, such as `each build test`, & `root`. Put `setup-podman` before it. New extensions use this one, not the next two |
| `chunk` | Splits a built [bootc](https://bootc.dev) image into layers by package with [chunkah](https://github.com/coreos/chunkah), in place, so that an update downloads only the packages that changed: [bootc images](#bootc-images). Inputs: `image`, `min-layers` (default 64) & `root`, for an image in root's podman. Put `setup-podman` before the build |
| `seal` | Adds a UKI to a built bootc image, signed or not, & checks the result: [bootc images](#bootc-images). Inputs: `image`, `out`, the sealed image's name, `allow-missing-verity`, `ukify-args`, `secureboot-key` & `secureboot-cert`, `pcr-key` & `pcr-public-key`, & `root`. Put `setup-podman` before the build |
| `sysext` | The oldest builder, kept for its callers, whose checks read its squashfs. Builds a [systemd-sysext](https://www.freedesktop.org/software/systemd/man/latest/systemd-sysext.html) image, `<out>/<name>-<version>[-<arch>].raw`, from `tree` (a directory holding `usr/` and/or `opt/`) or `rpms` (RPM files or directories, unpacked together). It writes the extension-release from `id` (`_any`, the default, for every distribution, or an os-release ID with `version-id` or `level`, a `SYSEXT_LEVEL` of 0-9, a-z, `.`, `_` & `-` that the host's os-release must hold too, such as a kernel's version for its modules) and `arch` (`x86-64`, `arm64` or empty for any), and with `reload-manager: true` has systemd reload its units after the merge (`EXTENSION_RELOAD_MANAGER=1`, systemd 255 or later). A reload starts nothing, so a unit the image wants at boot goes in `restart-units` (`EXTENSION_RESTART_UNITS`, systemd 262 or later): it is started after each merge or refresh and stopped when the image is unmerged. The merge waits for that start, so each must be the image's own, with `DefaultDependencies=no` and ordered (`After=`, its drop-ins in the image included) after only `local-fs.target`, `local-fs-pre.target`, `systemd-remount-fs.service` or units of the image that are the same, or the boot can hang; the builder refuses any other. A drop-in on the host can still order it later. It gives every path the label Fedora's SELinux policy gives it, and is reproducible from `SOURCE_DATE_EPOCH`, the newest RPM's build time or the last commit. It refuses what would not merge or would merge unsafely: anything outside `/usr` and `/opt`, a `/usr/lib/os-release` or extension-release of its own, a setuid or setgid file of an owner other than root, file capabilities, and paths with spaces, quotes or backslashes. It warns that RPM scriptlets, triggers and `%ghost` files are left out. `id: _any` needs systemd 252 or later. Reproducible for one build of its tools image, which follows the pinned Fedora 45 with that day's packages. Output `image`: the image's path. Runs `setup-podman` first, so only where that runs. Sums & signatures are the caller's |
| `ext` | An older builder, kept for its callers. Builds a [systemd-sysext](https://www.freedesktop.org/software/systemd/man/latest/systemd-sysext.html) or systemd-confext image (`kind`) as a dm-verity signed disk image, for hosts whose image policy takes signed extensions only, & with `repository` publishes it as a signed OCI artifact that [stowah](https://github.com/defrostediceman/stowah) fetches. It holds `tree` (`usr/` & `opt/` for a sysext, `etc/` for a confext), and for a sysext `packages` & `rpms`, which [mkosi](https://github.com/systemd/mkosi) installs with what they need onto `base` (a bootc image, Fedora only, default `ghcr.io/defrostediceman/fedora-bootc:45`) so that only what they add ships; with packages, `arch` must be the runner's. Its extension-release comes from `id`, `version-id`, `level` (`SYSEXT_LEVEL`/`CONFEXT_LEVEL`, of 0-9, a-z, `.`, `_` & `-`, which the host's os-release must hold too, such as a kernel's version), `arch`, `reload-manager` & `restart-units`, as for `sysext`. Each path has the label the base's SELinux policy gives it (or `file-contexts`'s, an SELinux file_contexts of the hosts that merge it, for a tree whose files need a module of theirs), the root `root_t`; it is an erofs file system, reproducible from `SOURCE_DATE_EPOCH` or the last commit when built from a tree alone (with packages, it is as reproducible as the repositories they come from), named `<name>-<version>[-<arch>].raw` or `file`. It refuses what `sysext` refuses, and a file both the tree & the packages ship, setuid or setgid files from packages (whose owners the base decides) or in the tree unless `setuid: true`, packages that upgrade or remove the base's (mkosi would ship only part of them: build on a base that has them), a `verity.d` directory, whose certificates hosts would trust, or a `sysext.conf` or `confext.conf` (or `.d`), whose policy they would merge by, or `system.conf`, or a unit or drop-in of the services that merge (`systemd-sysext`/`systemd-confext` and their `-initrd`, `-sysroot`, `@` & socket units, prefix drop-ins, `service.d` & `socket.d`, and systemd-sysupdate's `systemd-sysupdate-notify-sysext` socket & service, which run systemd-sysext), and unsigned kernel modules. Files of packages outside a sysext's directories are left out, with a warning. Then `key`, a PEM private key, signs its verity root hash for `cert`, after checking the hash tree against the data; `test: true` signs with keys made for the run, is refused on any tag (under act too), & publishes to a registry on localhost only. With `repository` it is pushed, only if signed for `cert` (root hash, hash tree, certificate & signature checked), signed by skopeo's sigstore signature (`sigstore-key`, `sigstore-passphrase`, attached), and each of `tags` is moved to it by digest through a policy that takes only `sigstore-pub`'s signature; `registry-token` logs in. Outputs: `image`, `roothash`, `cert`, `digest`, `reference`. Runs `setup-podman` first. See [extensions](#extensions) |
| `module-sign` | Signs every kernel module, `*.ko`, under `dir` with `key` (a PEM private key, such as a MOK's) for `cert` (PEM or DER), with the kernel's own `sign-file` & SHA-256, replacing a signature already there, and checks each: one signature, which the certificate verifies over the rest. A compressed module is refused: sign it first. `test: true` signs with a key made for the run, & is refused on any tag, under act too; output `cert`. Run it before `ext` packs the modules, in a job of the tag-only `release` environment |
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

This is about `ext`, the older builder. [mkosi/README.md](mkosi/README.md) is the guide for new extensions.

`ext` writes a disk image of three partitions: the erofs data, its dm-verity hash tree, and the signature of the root
hash, a PKCS#7 by `key` in the JSON systemd reads. A host takes it under an image policy such as
`root=signed+absent:usr=signed+absent` (`ImagePolicy=` in `sysext.conf.d` & `confext.conf.d`) only if the certificate is in
`/usr/lib/verity.d` or `/etc/verity.d` (in the initramfs too, for a merge there), or if the kernel takes the signature:
systemd asks the kernel first, and a kernel built with `CONFIG_DM_VERITY_VERIFY_ROOTHASH_SIG_SECONDARY_KEYRING` &
`_PLATFORM_KEYRING`, as Fedora's is, trusts its built-in & secondary keys and the platform keyring too, which holds the
firmware's `db` & every enrolled MOK. So a MOK key can sign extensions as well as modules: keep it apart from the verity
key, and as safe. `systemd-dissect --validate` does not
check the signature: mounting does. The signature is written apart from the build, by `ext-sign`, so a job can build
without the key; its partition is left out until then.

The same image is a release's file for systemd-sysupdate (its `SHA256SUMS.gpg` signed as for any `.raw`) and, with
`repository`, an OCI artifact: one layer, the image, titled with its file name, with a skopeo sigstore signature
attached, as stowah fetches with `image` & `key` (the public key of `sigstore-key`). It is pushed signed to
`:staged`, so nothing unsigned is in the registry, and each tag is then copied by digest through the policy hosts use.
The repository needs `packages: write` for the job's token, or `registry-token`.

What a repository supplies: the verity key & certificate (the certificate is public, and hosts ship it), the
sigstore key pair, and for kernel modules a MOK key & certificate. Keep the private keys as secrets of a tag-only
`release` environment, and use `test: true` on pull requests.

A kernel module is signed before it is packed, which needs the key in the job that builds the image. The release
workflow gives the build job no secret, so a repository with modules builds its release's image in a job of its own,
with `environment: release`: its build, then `module-sign`, then `ext`, as the action of these actions; and
`ext-build` refuses an unsigned module, so an image of one never ships. With `level` set to the kernel's version,
& a base whose os-release has that `SYSEXT_LEVEL`, an image merges only on its kernel: a host keeps those of the
booted & the staged OS side by side.

A repository that builds the base too, such as novatron, builds its extensions in the same job, right after the
base & from its kernel: `base: localhost/<image>` takes that image from podman's storage rather than the registry.
The action is the recipes `ext-build`, `ext-sign`, `ext-publish` & `module-sign`, whose inputs are the environment
variables their comments in `just/ext.just` & `just/module.just` list, so a repository's own recipe can call them as
`just --justfile "$(just _actions)/just/shared.just" --working-directory . ext-build out`, with `_actions` as below.

A new base or kernel needs a new image, but `release-tag` releases only for `feat` & `fix` commits. Pin the base
by digest in the repository (`base: ghcr.io/defrostediceman/fedora-bootc:45@sha256:...`), and let Renovate (or a
scheduled job) bump the pin with a `fix(deps): ...` commit: that commit is the release.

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
