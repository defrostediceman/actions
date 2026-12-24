containerfile := source_directory() / "../Containerfile"

# The check of EXTENSION_RESTART_UNITS, for the bash of a recipe that has set root, the image's tree, sys,
# its directory of units, & RESTART: each is a unit the image brings, or a template it instantiates, which the
# merge can start at boot without waiting for the boot it is part of. It holds no single quote, so that it
# can go inside a bash -c '...'.
_restart_units_check := '''
    unitfile() {
        local u=$1
        if [[ -f $sys/$u && ! -L $sys/$u ]]; then echo "$sys/$u"; return; fi
        [[ $u == *@*.* ]] && u=${u%%@*}@.${u##*.}
        [[ -f $sys/$u && ! -L $sys/$u ]] || return 1
        echo "$sys/$u"
    }
    readunit() {
        local u=$1 line joined key val sect d f
        local main=$2
        # most specific first: the unit, its template, its name cut at each "-", its type; of
        # drop-ins of one name only the first counts, and they apply in order of name
        local type=${u##*.} stem=${u%.*}
        [[ $u != *@*.* ]] || stem=${u%%@*}
        local dirs=("$sys/$u.d")
        [[ $u != *@*.* ]] || dirs+=("$sys/$stem@.$type.d")
        local inst=
        [[ $u != *@*.* ]] || { inst=${u#*@}; inst=${inst%.*}; }
        while [[ $stem == *-* ]]; do
            stem=${stem%-*}
            dirs+=("$sys/$stem-.$type.d")
            [[ $u != *@*.* ]] || dirs+=("$sys/$stem-@$inst.$type.d" "$sys/$stem-@.$type.d")
        done
        dirs+=("$sys/$type.d")
        local -A named=()
        local sorted=()
        for d in "${dirs[@]}"; do
            for f in "$d"/*.conf; do
                [[ -z ${named[${f##*/}]:-} ]] || continue
                named[${f##*/}]=$f
            done
        done
        # by name (a name holds no "/")
        (( ${#named[@]} == 0 )) || mapfile -t sorted < <(for d in "${!named[@]}"; do printf "%s/%s\n" "$d" "${named[$d]}"; done | LC_ALL=C sort -t / -k1,1 | cut -d / -f 2-)
        dd=yes after=()
        for f in "$main" "${sorted[@]}"; do
            sect= joined=
            while IFS= read -r line || [[ -n $line ]]; do
                # a comment inside a continued line is skipped, the line goes on
                if [[ -n $joined && ${line#"${line%%[![:space:]]*}"} == [#\;]* ]]; then continue; fi
                if [[ $line == *\\ ]]; then joined+="${line%\\} "; continue; fi
                line=$joined$line joined=
                line=${line#"${line%%[![:space:]]*}"}
                [[ -z $line || $line == [#\;]* ]] && continue
                if [[ $line == \[*\]* ]]; then sect=${line%%]*}]; continue; fi
                [[ $sect == "[Unit]" && $line == *=* ]] || continue
                key=${line%%=*} val=${line#*=}
                key=${key%"${key##*[![:space:]]}"}
                case $key in
                    DefaultDependencies) dd=${val//[[:space:]]/} ;;
                    After) set -f; after+=($val); set +f ;;
                esac
            done < "$f"
        done
    }
    declare -A seen=()
    checkunit() {
        local u=$1 why=$2 f a dd after
        [[ -z ${seen[$u]:-} ]] || return 0
        seen[$u]=1
        local want=$u
        [[ $u != *@*.* ]] || want="$u or ${u%%@*}@.${u##*.}"
        f=$(unitfile "$u") || fail "EXTENSION_RESTART_UNITS: the image has no ${sys#"$root"}/$want$why"
        readunit "$u" "$f"
        [[ ${dd,,} =~ ^(no|n|false|f|off|0)$ ]] \
            || fail "EXTENSION_RESTART_UNITS: $u$why needs DefaultDependencies=no, or its start at boot waits for sysinit.target, which waits for the merge"
        for a in "${after[@]}"; do
            case $a in
                local-fs-pre.target|local-fs.target|systemd-remount-fs.service) ;;
                *) unitfile "$a" >/dev/null \
                    || fail "EXTENSION_RESTART_UNITS: $u$why is ordered after $a, which is not in the image and may wait for the boot, which waits for the merge: the boot would hang"
                   checkunit "$a" " (which $u is ordered after)" ;;
            esac
        done
    }
    for u in $RESTART; do checkunit "$u" ""; done
'''


# The image with the tools that build a sysext, built here from Containerfile's sysext stage once
# for each version of that file, and printed
[private]
_sysext-image:
    #!/usr/bin/env bash
    set -euo pipefail
    repo=localhost/defrostediceman-actions-sysext
    image=$repo:$(sha256sum < "{{ containerfile }}" | cut -c1-16)
    if ! podman image exists "$image"; then
        context=$(mktemp -d)
        trap 'rm -rf -- "$context"' EXIT
        podman build -q --target sysext -t "$image" -f "{{ containerfile }}" "$context" >/dev/null
        # the images of older versions of Containerfile, unless another run may be using one: only
        # after a week, & without -f, which would take its containers too
        podman images --format '{{{{.Repository}}:{{{{.Tag}}' --filter "reference=$repo" --filter until=168h | grep -vxF "$image" \
            | xargs -rn1 podman rmi >/dev/null 2>&1 || true
    fi
    printf '%s\n' "$image"

# Builds a systemd-sysext image, OUT/NAME-VERSION[-ARCH].raw, from SYSEXT_TREE (a directory that
# holds usr/ and/or opt/) or SYSEXT_RPMS (RPM files or directories of them, unpacked together):
# a zstd squashfs, owned by root, with the SELinux labels Fedora's policy gives each path, and an
# extension-release the builder writes. Reproducible for one build of the tools image: every
# timestamp is SOURCE_DATE_EPOCH, or the newest RPM's build time, or else the caller's last commit.
# ID=_any needs systemd 252 or later on the host.
#
# SYSEXT_NAME and SYSEXT_VERSION name it. SYSEXT_ARCH (x86-64, arm64, or empty for any) and
# SYSEXT_ID (_any by default, for any distribution) with SYSEXT_VERSION_ID or SYSEXT_LEVEL (one needed
# unless _any) say which hosts merge it: SYSEXT_LEVEL (0-9, a-z, '.', '_' & '-'), which the host's
# os-release must hold too, such as a kernel's version for its modules. SYSEXT_RELOAD_MANAGER=1 has systemd reload its units after each merge
# (systemd 255 or later), so the units the image brings are known. A reload starts none of them: one
# wanted at boot is not started, as the merge comes after the boot's units are queued. So
# SYSEXT_RESTART_UNITS, unit names separated by spaces, are (re)started after each merge or refresh
# and stopped when it is unmerged (systemd 262 or later; an older one ignores it). Each is a unit
# the image holds, with DefaultDependencies=no and ordered after only local-fs.target,
# local-fs-pre.target, systemd-remount-fs.service or units of the image that are the same: the merge
# waits for each start, so one that waits for a unit that waits for sysinit.target, which waits for
# the merge, hangs the boot. Drop-ins on the host can still order it later. The image is then checked: only usr/ and opt/, every path labelled,
# the extension-release as written. The action readies podman first, so it runs only where
# setup-podman does.
[group('sysext')]
[positional-arguments]
sysext out:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() { echo "sysext: $*" >&2; exit 1; }
    name=${SYSEXT_NAME:-} version=${SYSEXT_VERSION:-} arch=${SYSEXT_ARCH:-}
    id=${SYSEXT_ID:-_any} version_id=${SYSEXT_VERSION_ID:-} level=${SYSEXT_LEVEL:-}
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "SYSEXT_NAME must be letters, digits, '.', '_' or '-': '$name'"
    [[ $version =~ ^[A-Za-z0-9][A-Za-z0-9._+~-]*$ ]] || fail "SYSEXT_VERSION must be letters, digits, '.', '_', '+', '~' or '-': '$version'"
    [[ $arch =~ ^(x86-64|arm64)?$ ]] || fail "SYSEXT_ARCH is x86-64, arm64 or empty, not '$arch'"
    [[ $id =~ ^(_any|[a-z0-9._-]+)$ ]] || fail "SYSEXT_ID is _any or an os-release ID, not '$id'"
    [[ $version_id =~ ^[A-Za-z0-9._~-]*$ ]] || fail "SYSEXT_VERSION_ID is not an os-release VERSION_ID: '$version_id'"
    [[ $level =~ ^[a-z0-9._-]*$ ]] || fail "SYSEXT_LEVEL is not a SYSEXT_LEVEL (0-9, a-z, '.', '_' & '-'): '$level'"
    [[ $id == _any || -n $version_id || -n $level ]] || fail "SYSEXT_ID=$id needs SYSEXT_VERSION_ID or SYSEXT_LEVEL, or the image merges on no host"
    [[ $id != _any || -z $version_id ]] || fail "SYSEXT_VERSION_ID means nothing with SYSEXT_ID=_any"
    [[ $id != _any || -z $level ]] || fail "SYSEXT_LEVEL means nothing with SYSEXT_ID=_any: give the os-release ID"
    reload=${SYSEXT_RELOAD_MANAGER:-}
    [[ $reload =~ ^1?$ ]] || fail "SYSEXT_RELOAD_MANAGER is 1 or empty, not '$reload'"
    [[ ${SYSEXT_RESTART_UNITS:-} != *$'\n'* ]] || fail "SYSEXT_RESTART_UNITS: separate the units with spaces, on one line"
    read -ra restart <<< "${SYSEXT_RESTART_UNITS:-}"
    for u in "${restart[@]}"; do
        [[ $u =~ ^[A-Za-z0-9:_.@-]+\.(service|socket|timer|path|target)$ && $u != *@.* ]] \
            || fail "SYSEXT_RESTART_UNITS: '$u' is no unit name, such as foo.service or foo@bar.service"
    done
    if [[ -n ${SYSEXT_TREE:-} && -n ${SYSEXT_RPMS:-} ]] || [[ -z ${SYSEXT_TREE:-} && -z ${SYSEXT_RPMS:-} ]]; then
        fail "give SYSEXT_TREE or SYSEXT_RPMS, not both or neither"
    fi
    mkdir -p -- "$1"
    out=$(realpath -e -- "$1")
    file=$name-$version${arch:+-$arch}.raw
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    mkdir "$work/rpms"
    mounts=(-v "$out:/out" -v "$work/rpms:/rpms:ro")
    if [[ -n ${SYSEXT_TREE:-} ]]; then
        tree=$(realpath -e -- "$SYSEXT_TREE")
        mounts+=(-v "$tree:/tree:ro")
    else
        # split on spaces, but no pattern in it is expanded: give files or directories
        set -f
        read -ra given <<< "$SYSEXT_RPMS"
        set +f
        for r in "${given[@]}"; do
            if [[ -d $r ]]; then
                found=("$r"/*.rpm)
                [[ -e ${found[0]} ]] || fail "no RPMs in $r"
            else
                [[ -f $r && $r == *.rpm ]] || fail "not an RPM: $r"
                found=("$r")
            fi
            for f in "${found[@]}"; do
                [[ ! -e $work/rpms/${f##*/} ]] || fail "two RPMs named ${f##*/}"
                cp -- "$f" "$work/rpms/"
            done
        done
    fi
    epoch=${SOURCE_DATE_EPOCH:-}
    if [[ -z $epoch && -z ${SYSEXT_RPMS:-} ]]; then
        epoch=$(git log -1 --format=%ct 2>/dev/null) || fail "set SOURCE_DATE_EPOCH: there is no commit to take the time from"
    fi
    [[ -z $epoch || $epoch =~ ^[0-9]+$ ]] || fail "SOURCE_DATE_EPOCH is not a number: '$epoch'"
    image=$("{{ just_executable() }}" --justfile "{{ justfile() }}" _sysext-image)
    # label=disable, not :z, which would relabel the caller's files
    podman run --rm --security-opt label=disable "${mounts[@]}" \
        -e NAME="$name" -e FILE="$file" -e ARCH="$arch" -e ID="$id" -e VERSION_ID="$version_id" -e LEVEL="$level" -e EPOCH="$epoch" \
        -e RELOAD="$reload" -e RESTART="${restart[*]}" \
        "$image" bash -euo pipefail -c '
        fail() { echo "sysext: $*" >&2; exit 1; }
        root=$(mktemp -d)
        chmod 0755 "$root"
        shopt -s nullglob
        rpms=(/rpms/*.rpm)
        if (( ${#rpms[@]} )); then
            for r in "${rpms[@]}"; do
                read -r rarch built < <(rpm -qp --nosignature --qf "%{ARCH} %{BUILDTIME}\n" "$r")
                case $rarch in noarch) ;; x86_64) want=x86-64 ;; aarch64) want=arm64 ;; *) fail "$r is for $rarch" ;; esac
                [[ $rarch == noarch || $ARCH == "$want" ]] || fail "$r is for $rarch: set SYSEXT_ARCH=$want"
                (( built > ${newest:-0} )) && newest=$built
                # what an RPM does beyond its payload, which an image cannot carry
                caps=$(rpm -qp --nosignature --qf "[%{FILECAPS}\n]" "$r" | grep -v "^$" || true)
                [[ -z $caps ]] || fail "$r gives files capabilities, which an image cannot carry: $(echo $caps)"
                ghosts=$(rpm -qp --nosignature --qf "[%{FILEFLAGS:fflags} %{FILENAMES}\n]" "$r" | awk "\$1 ~ /g/ {print \$2}")
                [[ -z $ghosts ]] || echo "sysext: warning: $r owns files it does not ship (%ghost), left out: $(echo $ghosts)" >&2
                scripts=$(rpm -qp --nosignature --scripts --triggers "$r")
                [[ -z $scripts ]] || echo "sysext: warning: $r has scriptlets or triggers, which never run for an image" >&2
                # through a file: cpio may stop reading before rpm2cpio stops writing
                rpm2cpio "$r" > /tmp/payload.cpio
                (cd "$root" && cpio -idm --quiet < /tmp/payload.cpio)
            done
            EPOCH=${EPOCH:-$newest}
        else
            cp -a /tree/. "$root/"
        fi
        # systemd-sysext merges /usr and /opt only: anything else would be lost without a word
        others=$(cd "$root" && find . -mindepth 1 -maxdepth 1 ! -name usr ! -name opt -printf "/%P\n")
        [[ -z $others ]] || fail "only /usr and /opt merge, but it holds: $(echo $others)"
        [[ -d $root/usr || -d $root/opt ]] || fail "it holds neither /usr nor /opt"
        for t in usr opt; do [[ ! -L $root/$t ]] || fail "/$t is a symbolic link"; done
        [[ ! -e $root/usr/lib/os-release && ! -L $root/usr/lib/os-release ]] || fail "it holds /usr/lib/os-release, which would replace the host'"'"'s"
        [[ ! -e $root/usr/lib/extension-release.d ]] || fail "it holds /usr/lib/extension-release.d: the builder writes it"
        # owned by root in the image: a setuid or setgid file of another owner would gain root
        suid=$(cd "$root" && find . \( \( -perm /4000 ! -user 0 \) -o \( -perm /2000 ! -group 0 \) \) -printf "/%P\n")
        [[ -z $suid ]] || fail "setuid or setgid files not owned by root would become root'"'"'s: $(echo $suid)"
        # the label listing is one path per line, with spaces between fields
        odd=$(cd "$root" && find . -name "*[[:space:]\\\"]*" -printf "/%P\n" | head -5)
        [[ -z $odd ]] || fail "paths with spaces, quotes or backslashes are not supported: $(echo $odd)"
        release=usr/lib/extension-release.d/extension-release.$NAME
        mkdir -p "$root/${release%/*}"
        {
            echo "ID=$ID"
            [[ -z $VERSION_ID ]] || echo "VERSION_ID=$VERSION_ID"
            [[ -z $LEVEL ]] || echo "SYSEXT_LEVEL=$LEVEL"
            [[ -z $ARCH ]] || echo "ARCHITECTURE=$ARCH"
            echo "SYSEXT_SCOPE=system"
            [[ -z $RELOAD ]] || echo "EXTENSION_RELOAD_MANAGER=1"
            [[ -z $RESTART ]] || echo "EXTENSION_RESTART_UNITS=$RESTART"
        } > "$root/$release"
        # a unit to restart is one the image brings, or a template it instantiates, which the merge
        # can start at boot without waiting for the boot it is part of: DefaultDependencies=no, and
        # ordered after only what comes before the merge, or units of the image that are the same.
        # Read as systemd reads it: [Unit] only, continued lines joined, the last DefaultDependencies=
        # wins and every After= adds (an empty one clears nothing), the image drop-ins after the file.
        sys=$root/usr/lib/systemd/system
        {{ _restart_units_check }}
        chmod 0644 "$root/$release"
        # the labels the targeted policy gives each path on a host
        tops=()
        for t in usr opt; do [[ ! -d $root/$t ]] || tops+=("$t"); done
        # the root too: one that is not labelled mounts as unlabeled_t, which an enforcing host may refuse
        {
        label=$(matchpathcon -n -m dir /) && [[ $label =~ ^[a-z_]+:[a-z_]+:[A-Za-z0-9_]+:s0 ]] || fail "no SELinux label for /: ${label:-}"
        printf "/ x security.selinux=%s\n" "$label"
        (cd "$root" && find "${tops[@]}" -printf "%y %p\n") | while read -r type path; do
            case $type in d) mode=dir ;; l) mode=lnk_file ;; f) mode=file ;; *) fail "/$path is neither a file, a directory nor a link" ;; esac
            label=$(matchpathcon -n -m "$mode" "/$path") || fail "no SELinux label for /$path"
            [[ $label =~ ^[a-z_]+:[a-z_]+:[A-Za-z0-9_]+:s0 ]] || fail "no SELinux label for /$path: $label"
            printf "%s x security.selinux=%s\n" "$path" "$label"
        done
        } > "$root.pseudo"
        # the image carries its version in its file name, not only in its extension-release name
        printf "%s x user.extension-release.strict=false\n" "$release" >> "$root.pseudo"
        rm -f -- "/out/$FILE"
        mksquashfs "$root" "/out/$FILE" -quiet -no-progress -all-root -comp zstd -xattrs-exclude ".*" \
            -pf "$root.pseudo" -mkfs-time "$EPOCH" -all-time "$EPOCH"

        # check what was written, from the image
        check=$(mktemp -d)
        unsquashfs -q -n -no-xattrs -d "$check/root" "/out/$FILE"
        [[ $(cat "$check/root/$release") == "$(cat "$root/$release")" ]] || fail "the image lost its extension-release"
        # the definitions only: unsquashfs puts every file'"'"'s data after them, and binary data can
        # look like more entries
        unsquashfs -q -pf /tmp/listing.pf "/out/$FILE"
        listing=$(LC_ALL=C awk '"'"'/^[^ ]+ (x [^ ]+|[A-Z]( .*)?)$/ { print; next } { exit }'"'"' /tmp/listing.pf)
        # every inode has a label, the root too; a hard link (L) is its target'"'"'s inode
        unlabelled=$(grep -a -oE "^[^ ]+ [A-KM-WYZa-wyz] " <<<"$listing" | cut -d" " -f1 | LC_ALL=C sort \
            | comm -23 - <(grep -a -oE "^[^ ]+ x security\.selinux=[a-z_]+:[a-z_]+:[A-Za-z0-9_]+:s0" <<<"$listing" | cut -d" " -f1 | LC_ALL=C sort))
        [[ -z $unlabelled ]] || fail "paths with no SELinux label: $(echo $unlabelled)"
        [[ $(cd "$check/root" && stat -c %u:%g "${tops[@]}" | sort -u) == 0:0 ]] || fail "not owned by root"
        echo "sysext: /out/$FILE, $(find "$check/root" ! -type d | wc -l) files, $(sed "s/$/;/" "$root/$release" | tr -d "\n")"'
    echo "sysext: $out/$file"
    [[ -z ${GITHUB_OUTPUT:-} ]] || echo "image=$out/$file" >> "$GITHUB_OUTPUT"
