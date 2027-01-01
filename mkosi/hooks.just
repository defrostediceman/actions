# mkosi needs executable files for its three build phases.
[positional-arguments]
[script]
_hooks dir:
    install -m 0755 /dev/stdin "$1/after-build" << 'HOOK'
    #!/bin/bash
    # mkosi runs this after an extension's own mkosi.build. It lists what that made, so that `checks` can tell if some is lost
    set -euo pipefail
    cd "$DESTDIR"
    odd=$(find . ! -type f ! -type d ! -type l) # mkosi would wait for ever for something to come out of a pipe
    [[ -z $odd ]] || {
        echo "mkosi.build made these, which are no files, folders or links: $odd" >&2
        exit 1
    }
    find . ! -type d -printf '/%P\n' > "$ARTIFACTDIR/made"
    HOOK
    install -m 0755 /dev/stdin "$1/mkosi.postinst" << 'HOOK'
    #!/bin/bash
    # mkosi runs this once the packages are in, with the OS still underneath. An extension only adds files, so what the OS has must
    # stay as it is
    set -euo pipefail
    [[ -e /usr/share/os/packages ]] || exit 0
    now=$(rpm --root "$BUILDROOT" -qa | sort)
    replaced=$(comm -23 /usr/share/os/packages - <<< "$now" | xargs)
    [[ -z $replaced ]] || {
        echo "the packages replace these of the OS, which an extension can't: $replaced. Is there a newer image of the OS?" >&2
        exit 1
    }
    new=$(comm -13 /usr/share/os/packages - <<< "$now")
    [[ -n $new ]] || {
        echo "the OS has all of these packages already" >&2
        exit 1
    }
    # shellcheck disable=SC2086 # a list of packages
    left=$(rpm --root "$BUILDROOT" -q --qf '[%{FILEMODES:perms} -%{FILEFLAGS:fflags} %{FILENAMES}\n]' $new |
        awk '$1 !~ /^d/ && $2 !~ /g/ && $3 !~ "^/(usr|opt|s?bin|lib|lib64)/" { printf "%s ", $3 }') # no folders, & none that a package only names
    [[ -z $left ]] || echo "note: left out, as a sysext only has files in /usr & /opt. If a program needs one in /etc, a confext can bring it: $left"
    HOOK
    install -m 0755 /dev/stdin "$1/checks" << 'HOOK'
    #!/bin/bash
    # mkosi runs this last, on the files of the extension alone, before it makes the image. It puts right what mkosi leaves, &
    # refuses what an extension can't do, or mustn't
    set -euo pipefail
    name=$(jq -r .Output "$MKOSI_CONFIG") kind=$(jq -r .Format "$MKOSI_CONFIG")
    if [[ $kind == sysext ]]; then tops=(usr opt) inside="^/(usr|opt)/" lib=usr/lib; else tops=(etc) inside="^/etc/" lib=etc; fi
    fail() { echo "$name: $*" >&2; exit 1; }
    cd "$BUILDROOT"

    # mkosi leaves out each file of ours that the OS has too, even where ours is another
    extra=$SRCDIR/mkosi.extra
    if [[ -d $extra ]]; then
        others=$(find "$extra" -mindepth 1 -maxdepth 1 -printf '%f\n' | grep -vxF "$(printf '%s\n' "${tops[@]}")" | xargs || true)
        [[ -z $others ]] || fail "a $kind only has files in: ${tops[*]}. But mkosi.extra has: $others"
        cp -r --update=none --preserve=mode,links "$extra/." .
    fi
    touch "$ARTIFACTDIR/made" # after-build lists there what a mkosi.build made
    left=$(grep -vE "$inside" "$ARTIFACTDIR/made" | xargs || true)
    [[ -z $left ]] || echo "note: left out of what mkosi.build made, as a $kind only has files in: ${tops[*]}. $left"
    lost=$({ cat /usr/share/os/files && grep -E "$inside" "$ARTIFACTDIR/made" || true; } | while read -r f; do [[ -e .$f || -L .$f ]] || echo "$f"; done | xargs)
    [[ -z $lost ]] || fail "these files of ExtraTrees= or mkosi.build are missing. mkosi leaves out one that the OS has too, so put it in mkosi.extra instead: $lost"
    for p in "$SRCDIR"/patches/*.patch; do
        [[ ! -e $p ]] || patch -p1 --fuzz=0 --forward --batch --no-backup-if-mismatch -r - < "$p" ||
            fail "${p##*/} doesn't fit any more: what it changes, or a line beside it, is different now"
    done
    # Units that the packages turned on, in /etc, are turned on in /usr instead
    for d in system user; do
        [[ $kind != sysext || ! -d etc/systemd/$d ]] || { mkdir -p usr/lib/systemd && cp -rP --update=none "etc/systemd/$d" -t usr/lib/systemd; }
    done

    [[ $kind != sysext || -d opt ]] || tops=(usr)
    [[ -n $(find "${tops[@]}" ! -type d ! -path '*/extension-release.d/*' -print -quit) ]] || fail "it holds no files in: ${tops[*]}"
    modules=$(find "${tops[@]}" -path 'usr/share/selinux/*' -type f \( -name '*.pp*' -o -name '*.cil*' \) -printf '/%p ')
    [[ -z $modules ]] || fail "an extension can't load SELinux modules. The OS image must have the packages of these: $modules"
    dead=$(find "${tops[@]}" -path 'usr/*bin/*' -lname '/etc/alternatives/*' -printf '/%p ')
    [[ -z $dead ]] || fail "these programs are links to /etc/alternatives, which a sysext can't bring. Put your own link to the real program in mkosi.extra, or take it out with RemoveFiles=: $dead"
    caps=$(getfattr -R -h -m '^security.capability$' "${tops[@]}" 2> /dev/null | sed -n 's|^# file: |/|p')
    [[ -z $caps ]] || fail "an extension can't give file capabilities, which these need: $caps"
    bad=$(find "${tops[@]}" \( ! -type f ! -type d ! -type l -o -name '*[[:cntrl:]]*' \) -printf '/%p ')
    [[ -z $bad ]] || fail "devices, sockets & names with control characters are refused: $bad"
    bad=$(find "${tops[@]}" -regextype posix-extended -regex '(usr/lib|usr/local/lib|etc)/(os-release|verity\.d|systemd/(sysext|confext|system)\.conf(\.d)?|systemd/system/((systemd-\.)?service\.d|systemd-(sysext|confext)[^/]*))' -printf '/%p ')
    [[ -z $bad ]] || fail "these would change what the machine is, or trusts: $bad"

    # Only the setuid programs that SETUID names stay so. They must be root's already, as every file of the image will be
    for f in ${SETUID:-}; do
        [[ -f .$f && ! -L .$f && -u .$f && -O .$f && -G .$f ]] || fail "SETUID names $f, which isn't there, or isn't setuid & root's"
    done
    find "${tops[@]}" -type f -perm /6000 | while read -r f; do
        [[ " ${SETUID:-} " != *" /$f "* ]] || continue
        echo "note: no longer setuid, as SETUID doesn't name it: /$f"
        mode=$(stat -c %a "$f")
        install -m "${mode: -3}" "$f" /tmp/plain && mv /tmp/plain "$f"
    done

    # The overlay that the packages went into leaves marks of its own
    for a in origin impure; do find "${tops[@]}" ! -type l -exec setfattr -x "user.overlay.$a" {} + 2> /dev/null || true; done

    # mkosi has written extension-release by now, from the OS's os-release
    release=$lib/extension-release.d/extension-release.$name
    others=$(find "${release%/*}" -type f ! -path "$release")
    [[ -z $others ]] || fail "an extension only has an extension-release of its own name, $name. It has: $others"
    # mkosi copies the OS's kernel version too, if it has it, & the extension would no longer merge after a kernel update
    [[ -n ${KERNEL:-} ]] || sed -i "/^${kind^^}_LEVEL=/d" "$release"
    # so that systemd reads its units as it merges it
    [[ -z $(find "$lib"/systemd/{system,user} ! -type d -print -quit 2> /dev/null) ]] || echo EXTENSION_RELOAD_MANAGER=1 >> "$release"
    # so that the image's file may have another name than the extension
    setfattr -n user.extension-release.strict -v 0 "$release"
    HOOK
