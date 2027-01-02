# System extensions with mkosi

A system extension adds files to a Linux machine without changing its image: a **sysext** adds programs to `/usr` & `/opt`, a
**confext** adds settings to `/etc`. This folder builds them with [mkosi](https://github.com/systemd/mkosi), each from a small folder
of its own. It tests each one, signs it, & publishes it to a container registry.

You need `podman`, 5 or later, & `just`, 1.59 or later, on an x86-64 or arm64 computer. mkosi runs in a container.

| File here | |
|---|---|
| [justfile](justfile) | the commands. `_after-build` & `_checks` at its end are two scripts that mkosi runs: on what a `mkosi.build` made, & last on all files. They refuse what an extension mustn't do |
| [mkosi.conf](mkosi.conf) | the settings that all extensions share |
| [mkosi.postinst](mkosi.postinst) | a script that mkosi finds by this name & runs between those two, on the packages |
| [mkosi.sandbox](mkosi.sandbox) | settings for dnf |
| [Containerfile](Containerfile) | the image that mkosi runs in |
| [action.yaml](action.yaml) | the commands as a GitHub action |
| [example](example) | two extensions to try, & to start from |

## Try it

```sh
cd mkosi/example
just ext build hello     # into output/hello-x86-64
just ext test hello      # merges it in a container of the OS & runs its test. It asks for your password
just ext show hello      # lists what is in it
```

## An extension

It is a folder in `extensions/`, & the folder's name is its name:

```
extensions/
    mkosi.conf           what all of yours share
    hello/
        mkosi.conf       what is in it
        mkosi.extra/     files to add, as they are to be on the machine: mkosi.extra/usr/bin/hello
        test             a bash script. It runs where the extension is merged, & fails if any command in it does. Several
                         can have a link to the same one
```

`extensions/mkosi.conf` says where it all comes from & goes to:

```ini
[Build]
Environment=BASE=quay.io/fedora/fedora-bootc:45
            REGISTRY=ghcr.io/you/extensions
            TAG=45
```

`extensions/hello/mkosi.conf` can be as short as this:

```ini
[Content]
Packages=figlet
```

`just ext manual | less` shows mkosi's manual, which has every setting. A misspelt one is an error here, though mkosi only warns of it, &
so is a file where nothing looks for it. These are the settings you need most:

| In | Setting | |
|---|---|---|
| `[Content]` | `Packages=` | packages of Fedora. What they need that the OS hasn't got comes too |
| | `ExtraTrees=common/etc:/etc` | in `extensions/mkosi.conf`: files that several share, here those in `extensions/common/etc`. An extension's own in `mkosi.extra` win |
| `[Output]` | `Format=confext` | a confext. It has no packages, only files in `/etc` |
| | `ImageVersion=1.0` | its version, if it has one |
| `[Build]` | `Environment=` | the settings below: they are this folder's own, not mkosi's. An extension's own win over those that all share. Any other name must be one that a script in `extensions/` uses |

| In `Environment=` | |
|---|---|
| `BASE=` | the image of the OS that it is for. Packages are added to that, & its SELinux policy says how files are labelled |
| `REGISTRY=` | `publish` pushes to `REGISTRY/NAME:TAG-ARCH`. For one on `localhost` it doesn't ask for TLS |
| `TAG=` | `latest` if there is none |
| `SETUID=/usr/bin/sudo` | programs that stay setuid. Any other no longer is |
| `KERNEL=yes` | it is for the kernel of BASE alone, as kernel modules are. That is then in its name & is its tag. The os-release of BASE must have the kernel's version as `SYSEXT_LEVEL`. Nothing here checks that the modules are signed, as Secure Boot needs: sign them before, such as with [module-sign](../README.md) |

Four can be given for one run too, with `EXT_` in front, & win over the files: `EXT_BASE=localhost/my-os just ext build hello`. The others are
`EXT_REGISTRY`, `EXT_TAG` & `EXT_VERSION`.

The test uses root's podman. So with an image of your own on `localhost/`, build that, & build & test the extension, all as root. Or copy the
image there before the test: `podman save localhost/my-os | sudo podman load`.

Podman checks the signature of BASE only if the computer's `/etc/containers/policy.json` asks for it, & the usual one accepts any image. Files
of BASE can get into what you sign, so if its images are signed, put their key in that file first, on the CI runner too
(`man containers-policy.json`, & `man containers-registries.d` for where the signatures are).

More that its folder can have:

| | |
|---|---|
| `patches/*.patch` | changes to files of its packages. If one no longer fits, the build stops & names it |
| `Containerfile` | for what is easier to make in one. It gets `BASE` & `VERSION` as `ARG`s, & the files in its last stage are added to `mkosi.extra`. `COPY` can't see `keys/`, but `RUN --mount=type=bind` can: give that one file, never the whole folder |
| `mkosi.build` & mkosi's other files | as the manual says. `mkosi.sandbox/etc/yum.repos.d` can have more repositories |
| `mkosi.extra/usr/lib/extension-release.d/extension-release.NAME` | what the machine must be, if it isn't just BASE: `ID=`, `VERSION_ID=`. Also `EXTENSION_RESTART_UNITS=`, the units to start once it is merged. The merge waits for them, so each needs `DefaultDependencies=no` & an `After=` of no more than `local-fs.target`, or the boot can hang. mkosi adds the rest |

## Sign & publish

Machines can be told to take only signed extensions. Make the keys once:

```sh
just ext keygen          # in keys/. It says which files are secret, & what goes where
podman login ghcr.io
just ext publish hello   # signs it, pushes it, signs that too & moves the tag to it
```

It only publishes what has passed its test since it was built, & nothing if the registry has it already. In the registry it is one
file, the disk image. [stowah](https://github.com/defrostediceman/stowah) fetches it on a machine, or do it by hand:

```sh
skopeo copy docker://ghcr.io/you/extensions/hello:45-x86-64 dir:hello
```

The image is the largest file in `hello/`. The machine needs `extension.crt` in `/etc/verity.d`, & that file in `/var/lib/extensions`, or `/var/lib/confexts` for a confext, as
`hello.raw`. Then run `systemd-sysext refresh`, or `systemd-confext refresh`.

## What stops a build

| It says | |
|---|---|
| `the packages replace these of the OS` | A package needs newer ones than BASE has, & an extension can't replace those. Take a newer BASE, or put the package in it |
| `the OS has all of these packages already` | Then there is nothing to add: the programs are there |
| `an extension can't load SELinux modules` | The policy is loaded before extensions are. Put the packages that it names in the OS |
| `an extension can't give file capabilities` | The kernel ignores those of files in an extension. Put that program in the OS |
| `these programs are links to /etc/alternatives` | Fedora makes those links as it installs a package, & a sysext can't have them. In `mkosi.extra`, link the program's name to the real one: `ln -s whois.md mkosi.extra/usr/bin/whois` |
| `these would change what the machine is, or trusts` | It has an `os-release`, a certificate for extensions, or settings of the services that merge them |
| `these files of ExtraTrees= or mkosi.build are missing` | mkosi leaves out a file that the OS has too. In the `mkosi.extra` of the extension it always goes in |
| `doesn't fit any more` | What the patch changes is different now. Make it again, or delete it if it is no longer needed |
| `Operation not permitted` | The computer doesn't let programs make user namespaces, which mkosi needs. On Ubuntu: `sudo sysctl kernel.apparmor_restrict_unprivileged_userns=0`, until the next start |
| `it is signed already, but not with this key`, `it is damaged` | Build & test it again: `publish` then signs the new one |

- **A `note:` stops nothing.** Those of `build` are there again at its end, such as the files of packages in `/etc`, which it leaves out.
- **To see all that mkosi does:** `DEBUG=1 just ext build hello`.
- **It works on your computer & not on GitHub, or the reverse?** Your image with mkosi may be older, as it is kept until
  [Containerfile](Containerfile) changes. `podman images localhost/extension-tools` shows it. Delete it with `podman rmi`, & the next command
  makes a new one.

## In your repository

This recipe fetches this folder at the commit that your workflow names, below, so that both are always the same. The first run makes the
image with mkosi, which takes some minutes:

```just
# Build & test an extension: `just ext build hello`, `just ext test hello`. More: `just ext --list`
ext *args:
    #!/usr/bin/env bash
    # The folder mkosi of defrostediceman/actions, at the commit CI uses. Or of the clone that ACTIONS names, to try a change to it
    set -euo pipefail
    from=${ACTIONS:-}
    if [[ -z $from ]]; then
        ref=$(grep -ohP 'defrostediceman/actions/mkosi@\K\w+' {{ quote(justfile_directory()) }}/.github/workflows/*.yaml | sort -u)
        [[ $ref =~ ^[0-9a-f]{40}$ ]] || { echo "the workflows must name one commit of defrostediceman/actions/mkosi, with all 40 digits, not:" $ref >&2; exit 1; }
        from={{ quote(cache_directory()) }}/actions/$ref
        # The archive, as raw.githubusercontent.com often answers 503 to GitHub's own runners
        [[ -d $from ]] || {
            mkdir -p "${from%/*}" && new=$(mktemp -d "$from.XXXXXX")
            curl -fsSL --retry 8 "https://github.com/defrostediceman/actions/archive/$ref.tar.gz" | tar -xzC "$new" --strip-components=1 "actions-$ref/mkosi"
            mv -T "$new" "$from"
        }
    fi
    exec {{ quote(just_executable()) }} -f "$from/mkosi/justfile" -d . {{ args }}
```

In `.github/workflows/`, build & test in one job, & publish in another. Only that one has the keys, & it runs nothing of what was built:

```yaml
steps:
  - uses: defrostediceman/actions/checkout@main
  # Ubuntu doesn't let programs make user namespaces, which mkosi needs: this turns that off too
  - uses: defrostediceman/actions/setup-podman@main
  - uses: defrostediceman/actions/mkosi@COMMIT
    with:
      run: each build test
```

`each` does the commands that follow for every extension, goes on if one fails, & says at the end which did. `output/` has what was
built: hand that to the job that runs `each publish`. For another architecture, use a runner that has it. `root: true` runs it all
as root, for a runner whose user has no podman. Of the job's variables it then gets only `REGISTRY_AUTH_FILE`, `DEBUG` & the four with `EXT_` in front.

## How it works

`build` runs mkosi once, in the extension's folder. mkosi reads [mkosi.conf](mkosi.conf) here, then `extensions/mkosi.conf`, then the
extension's own. The package manager adds the packages to a copy of BASE, & mkosi keeps the files that are new. It makes a disk image of
them with systemd-repart: a partition with the files (erofs), & one with their hashes (dm-verity). `sign` adds a third, with the
signature. It is apart from `build`, so that no key is near while packages are installed.

mkosi leaves some things that an extension needs otherwise, & `_checks` in the [justfile](justfile) puts them right. Each has a comment there.

## Change this folder

1. Clone it, & try your change in your own repository: `ACTIONS=~/actions just ext build hello`. The path must be a full one.
2. In the clone: `just ci`, which looks for mistakes, some seconds, & `just test-mkosi`, about 10 minutes. That builds the example & tries all that must be
   refused. It asks for your password.
3. Once it is on `main`, put its commit in your workflow, wherever that names `actions/mkosi`.
