# The ext recipes: a systemd-sysext or systemd-confext image as a verity-signed disk image (DDI), for systemd's
# signed image policy, and published as a signed OCI artifact for stowah.

# The image with the tools that build, sign & publish an extension, built here from Containerfile's ext stage
# once for each version of that file, and printed
[private]
_ext-image:
    #!/usr/bin/env bash
    set -euo pipefail
    repo=localhost/defrostediceman-actions-ext
    image=$repo:$(sha256sum < "{{ containerfile }}" | cut -c1-16)
    if ! podman image exists "$image"; then
        context=$(mktemp -d)
        trap 'rm -rf -- "$context"' EXIT
        podman build -q --target ext -t "$image" -f "{{ containerfile }}" "$context" >/dev/null
        # the images of older versions of Containerfile, unless another run may be using one: only
        # after a week, & without -f, which would take its containers too
        podman images --format '{{{{.Repository}}:{{{{.Tag}}' --filter "reference=$repo" --filter until=168h | grep -vxF "$image" \
            | xargs -rn1 podman rmi >/dev/null 2>&1 || true
    fi
    printf '%s\n' "$image"

# Builds an extension image, OUT/NAME-VERSION[-ARCH].raw (or EXT_FILE), from EXT_TREE, a directory of files, and
# for a sysext also EXT_PACKAGES & EXT_RPMS, installed with mkosi onto EXT_BASE: only what they add ships. Its
# verity signature partition is left empty, for ext-sign. EXT_KIND is sysext, the default, whose tree holds usr/
# and/or opt/, or confext, whose tree holds etc/. The image is an erofs file system, each path labelled as the
# SELinux policy of EXT_FILE_CONTEXTS, else the base (or, without packages, Fedora 45's) labels it, the root too, with a dm-verity hash
# tree. From a tree alone it is reproducible from SOURCE_DATE_EPOCH (or else the last commit); with packages it
# is as reproducible as the repositories it installs from, which change.
#
# EXT_NAME & EXT_VERSION name it. EXT_ARCH (x86-64, arm64, or empty for any) and EXT_ID (_any by default) with
# EXT_VERSION_ID or EXT_LEVEL (one needed unless _any) say which hosts merge it: EXT_LEVEL is written as SYSEXT_LEVEL
# or CONFEXT_LEVEL, which a host's os-release must match, such as a kernel's version for its modules; EXT_RELOAD_MANAGER=1 & EXT_RESTART_UNITS are those
# of the sysext recipe, for either kind. EXT_PACKAGES are package names, separated by spaces, & EXT_RPMS RPM files
# or directories of them: dnf installs them & what they need onto EXT_BASE, a bootc image (default
# ghcr.io/defrostediceman/fedora-bootc:45, Fedora only), for this machine's architecture, which EXT_ARCH must then
# name. A localhost/ base, such as one this job has just built, is used from podman's storage & not pulled. Their files outside /usr & /opt are left out, with a warning: a confext carries configuration.
# It refuses what the sysext recipe refuses: anything outside the kind's directories, an os-release or
# extension-release of its own, setuid or setgid files not owned by root, file capabilities, paths with control
# characters (tabs, newlines), quotes or backslashes, and anything but files, directories & links; a file both the
# tree & the packages ship;
# setuid or setgid files from packages, whose owners the base decides, & in the tree unless EXT_SETUID=1;
# packages that upgrade or remove the base's (mkosi would ship only part of them); a verity.d directory, whose
# certificates hosts would trust; a sysext.conf or confext.conf, system.conf, or a unit or drop-in (their own, by prefix
# or for every service) of the services that merge, which would change how they merge; and unsigned kernel modules.
# The image is checked from what was written: its files, modes, extension-release & labels (the labels only
# where the host has no SELinux of its own, which shows its own on FUSE). It needs /dev/fuse.
[group('ext')]
[positional-arguments]
ext-build out:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() { echo "ext-build: $*" >&2; exit 1; }
    kind=${EXT_KIND:-sysext} name=${EXT_NAME:-} version=${EXT_VERSION:-} arch=${EXT_ARCH:-}
    id=${EXT_ID:-_any} version_id=${EXT_VERSION_ID:-} base=${EXT_BASE:-ghcr.io/defrostediceman/fedora-bootc:45}
    [[ $kind =~ ^(sysext|confext)$ ]] || fail "EXT_KIND is sysext or confext, not '$kind'"
    [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "EXT_NAME must be letters, digits, '.', '_' or '-': '$name'"
    [[ $version =~ ^[A-Za-z0-9][A-Za-z0-9._+~-]*$ ]] || fail "EXT_VERSION must be letters, digits, '.', '_', '+', '~' or '-': '$version'"
    [[ $arch =~ ^(x86-64|arm64)?$ ]] || fail "EXT_ARCH is x86-64, arm64 or empty, not '$arch'"
    [[ $id =~ ^(_any|[a-z0-9._-]+)$ ]] || fail "EXT_ID is _any or an os-release ID, not '$id'"
    [[ $version_id =~ ^[a-z0-9._-]*$ ]] || fail "EXT_VERSION_ID is not an os-release VERSION_ID (0-9, a-z, '.', '_' & '-'): '$version_id'"
    level=${EXT_LEVEL:-}
    [[ $level =~ ^[a-z0-9._-]*$ ]] || fail "EXT_LEVEL is not a SYSEXT_LEVEL or CONFEXT_LEVEL (0-9, a-z, '.', '_' & '-'): '$level'"
    [[ $id == _any || -n $version_id || -n $level ]] || fail "EXT_ID=$id needs EXT_VERSION_ID or EXT_LEVEL, or the image merges on no host"
    [[ $id != _any || -z $version_id ]] || fail "EXT_VERSION_ID means nothing with EXT_ID=_any"
    [[ $id != _any || -z $level ]] || fail "EXT_LEVEL means nothing with EXT_ID=_any: give the os-release ID"
    setuid=${EXT_SETUID:-}
    [[ $setuid =~ ^1?$ ]] || fail "EXT_SETUID is 1 or empty, not '$setuid'"
    reload=${EXT_RELOAD_MANAGER:-}
    [[ $reload =~ ^1?$ ]] || fail "EXT_RELOAD_MANAGER is 1 or empty, not '$reload'"
    [[ ${EXT_RESTART_UNITS:-} != *$'\n'* ]] || fail "EXT_RESTART_UNITS: separate the units with spaces, on one line"
    read -ra restart <<< "${EXT_RESTART_UNITS:-}"
    for u in "${restart[@]}"; do
        [[ $u =~ ^[A-Za-z0-9:_.@-]+\.(service|socket|timer|path|target)$ && $u != *@.* ]] \
            || fail "EXT_RESTART_UNITS: '$u' is no unit name, such as foo.service or foo@bar.service"
    done
    file=${EXT_FILE:-$name-$version${arch:+-$arch}.raw}
    [[ $file =~ ^[A-Za-z0-9][A-Za-z0-9._+~-]*\.raw$ ]] || fail "EXT_FILE must be letters, digits, '.', '_', '+', '~' or '-', ending .raw: '$file'"
    set -f
    read -ra packages <<< "${EXT_PACKAGES:-}"
    read -ra given <<< "${EXT_RPMS:-}"
    set +f
    for p in "${packages[@]}"; do
        [[ $p =~ ^[A-Za-z0-9@][A-Za-z0-9@._+:/*()-]*$ ]] || fail "EXT_PACKAGES: '$p' is no package name"
    done
    [[ -n ${EXT_TREE:-} || ${#packages[@]} -gt 0 || ${#given[@]} -gt 0 ]] || fail "give EXT_TREE, EXT_PACKAGES or EXT_RPMS"
    native=$(uname -m)
    case $native in x86_64) native=x86-64 goarch=amd64 ;; aarch64) native=arm64 goarch=arm64 ;; *) fail "no build on $native" ;; esac
    # partitions are typed for one architecture: an image for any is typed for this machine's
    part_arch=${arch:-$native}
    install=false
    if (( ${#packages[@]} + ${#given[@]} )); then
        [[ $kind == sysext ]] || fail "packages go in a sysext: a confext carries configuration in EXT_TREE"
        [[ $arch == "$native" ]] || fail "packages are installed for this machine's architecture: set EXT_ARCH=$native, or build on a machine of '$arch'"
        [[ $base =~ ^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+(:[A-Za-z0-9._-]+)?(@sha256:[0-9a-f]{64})?$ ]] || fail "EXT_BASE is no image reference: '$base'"
        install=true
    fi
    epoch=${SOURCE_DATE_EPOCH:-}
    if [[ -z $epoch ]]; then
        epoch=$(git log -1 --format=%ct 2>/dev/null) || fail "set SOURCE_DATE_EPOCH: there is no commit to take the time from"
    fi
    [[ $epoch =~ ^[0-9]+$ ]] || fail "SOURCE_DATE_EPOCH is not a number: '$epoch'"
    mkdir -p -- "$1"
    out=$(realpath -e -- "$1")
    work=$(mktemp -d)
    # what the containers wrote belongs to their users
    trap 'podman unshare rm -rf -- "$work"' EXIT
    mkdir "$work/rpms"
    mounts=(-v "$out:/out" -v "$work:/var/tmp")
    # EXT_FILE_CONTEXTS: an SELinux file_contexts that labels the image, in place of the base's or Fedora 45's: the
    # policy of the hosts that merge it, with modules a tree-only sysext's files need (cockpit's, say)
    if [[ -n ${EXT_FILE_CONTEXTS:-} ]]; then
        [[ -s $EXT_FILE_CONTEXTS ]] || fail "EXT_FILE_CONTEXTS: no file_contexts at '$EXT_FILE_CONTEXTS'"
        mounts+=(-v "$(realpath -e -- "$EXT_FILE_CONTEXTS"):/file_contexts:ro")
    fi
    if [[ -n ${EXT_TREE:-} ]]; then
        tree=$(realpath -e -- "$EXT_TREE")
        [[ -d $tree ]] || fail "EXT_TREE is not a directory: $EXT_TREE"
        mounts+=(-v "$tree:/tree:ro")
    fi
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
    image=$("{{ just_executable() }}" --justfile "{{ justfile() }}" _ext-image)
    labels=()
    if [[ $install == true ]]; then
        if [[ $base == localhost/* ]]; then
            podman image exists "$base" || fail "EXT_BASE $base is not in this user's podman storage: build it first"
            got=$(podman image inspect --format '{{ "{{.Architecture}}" }}' "$base")
            [[ $got == "$goarch" ]] || fail "EXT_BASE $base is for $got, not $goarch"
        else
            podman pull -q --arch="$goarch" "$base" >/dev/null
        fi
        labels=(--mount "type=image,src=$base,dst=/base")
        # mkosi mounts overlays & runs dnf in namespaces of its own: privileged, in this user's namespace
        podman run --rm --privileged --security-opt label=disable "${labels[@]}" -v "$work:/var/tmp" \
            -e ARCH="$arch" -e EPOCH="$epoch" -e PACKAGES="${packages[*]}" "$image" bash -euo pipefail -c '
            fail() { echo "ext-build: $*" >&2; exit 1; }
            osr() { sed -n "s/^$1=//p" /base/usr/lib/os-release | tr -d "\"'"'"'"; }
            [[ $(osr ID) == fedora ]] || fail "packages go on a Fedora base only, not $(osr ID)"
            shopt -s nullglob
            for r in /var/tmp/rpms/*.rpm; do PACKAGES+=" $(rpm -qp --nosignature --qf "%{NAME}" "$r")"; done
            rpmdir=$(echo /var/tmp/rpms/*.rpm)
            set -f
            # an overlay cannot stack on the image mount, which is one already
            cp -a /base /var/tmp/base
            mkdir /var/tmp/conf /var/tmp/delta
            # mkosi drops every file of the overlay the base holds too, so an upgraded package would ship only its
            # new paths: what the base holds must stay as it is
            q="%{NAME}.%{ARCH} %{EPOCH}:%{VERSION}-%{RELEASE}\n"
            rpm --root /var/tmp/base -qa --qf "$q" | sort > /var/tmp/conf/base.pkgs
            printf "%s\n" "#!/bin/bash" "set -euo pipefail" \
                "changed=\$(comm -23 \"\$SRCDIR/base.pkgs\" <(rpm --root \"\$BUILDROOT\" -qa --qf \"$q\" | sort))" \
                "[[ -z \$changed ]] || { echo \"ext-build: the packages upgrade or remove what the base holds, which a sysext cannot: build on a base that has them, or re-pin it: \$(echo \$changed)\" >&2; exit 1; }" \
                | install -m 0755 /dev/stdin /var/tmp/conf/mkosi.postinst
            {
                printf "%s\n" "[Distribution]" "Distribution=fedora" "Release=$(osr VERSION_ID)" "Architecture=$ARCH" ""
                printf "%s\n" "[Output]" "Format=directory" "Output=delta" "OutputDirectory=/var/tmp/delta" "Overlay=yes" ""
                printf "%s\n" "[Content]" "BaseTrees=/var/tmp/base" "Bootable=no" "SELinuxRelabel=no" "SourceDateEpoch=$EPOCH"
                for p in $PACKAGES; do echo "Packages=$p"; done
                [[ -z $rpmdir ]] || echo "PackageDirectories=/var/tmp/rpms"
            } > /var/tmp/conf/mkosi.conf
            mkosi --directory=/var/tmp/conf -f build >&2'
    fi
    podman run --rm --network=none --security-opt label=disable --device /dev/fuse --cap-add SYS_ADMIN "${labels[@]}" "${mounts[@]}" \
        -e KIND="$kind" -e NAME="$name" -e FILE="$file" -e ARCH="$arch" -e PART_ARCH="$part_arch" -e ID="$id" \
        -e VERSION_ID="$version_id" -e LEVEL="$level" -e EPOCH="$epoch" -e SETUID="$setuid" -e RELOAD="$reload" -e RESTART="${restart[*]}" "$image" bash -euo pipefail -c '
        fail() { echo "ext-build: $*" >&2; exit 1; }
        if [[ $KIND == sysext ]]; then tops=(usr opt) where="/usr and /opt"; else tops=(etc) where="/etc"; fi
        root=/var/tmp/root
        install -d -m 0755 "$root"
        nottops=()
        for t in "${tops[@]}"; do nottops+=(! -name "$t"); done
        xattrs() { (cd "$1" && { getfattr -R -h --absolute-names -m "$2" . 2>/dev/null || true; } | sed -n "s|^# file: \./|/|p"); }
        caps() { xattrs "$1" "^security\.capability$"; }
        delta=/var/tmp/delta/delta
        if [[ -d $delta ]]; then
            c=$(caps "$delta")
            [[ -z $c ]] || fail "the packages give files capabilities, which an image cannot carry: $(echo $c)"
            # removed files, which an extension cannot carry either
            w=$(xattrs "$delta" "^(user|trusted)\.overlay\.(whiteout|opaque)$")
            [[ -z $w ]] || fail "the packages remove or replace what the base holds: $(echo $w)"
            # rpm gives a user or group the base does not list in /etc to root: setgid tty would become setgid root
            sg=$(cd "$delta" && find "${tops[@]}" -perm /6000 -printf "/%p\n" 2>/dev/null | head -20 || true)
            [[ -z $sg ]] || fail "the packages install setuid or setgid files, whose owners the base decides, maybe as root: $(echo $sg)"
            left=$(cd "$delta" && find etc ! -type d -printf "/%p\n" 2>/dev/null | head -20 || true)
            [[ -z $left ]] || echo "ext-build: warning: left out, as a sysext merges $where only: $(echo $left)" >&2
            for t in "${tops[@]}"; do [[ ! -d $delta/$t ]] || cp -a --no-preserve=xattr "$delta/$t" "$root/"; done
            # what dnf left of its database, as mkosi leaves it in a directory
            find "$root" -mindepth 1 -depth -type d -empty -delete
        fi
        if [[ -d /tree ]]; then
            others=$(cd /tree && find . -mindepth 1 -maxdepth 1 "${nottops[@]}" -printf "/%P\n")
            [[ -z $others ]] || fail "only $where merge, but it holds: $(echo $others)"
            c=$(caps /tree)
            [[ -z $c ]] || fail "files with capabilities, which an image cannot carry: $(echo $c)"
            s=$(cd /tree && find . -perm /6000 -printf "/%P\n" | head -20)
            [[ -z $s || $SETUID == 1 ]] || fail "setuid or setgid files, which run as their owner: set EXT_SETUID=1 if they are meant to: $(echo $s)"
            both=$(cd /tree && find . ! -type d -printf "%P\n" | while IFS= read -r p; do [[ ! -e $root/$p && ! -L $root/$p ]] || echo "/$p"; done)
            [[ -z $both ]] || fail "both the tree & the packages ship: $(echo $both)"
            cp -a --no-preserve=xattr /tree/. "$root/"
        fi
        present=()
        for t in "${tops[@]}"; do
            [[ ! -L $root/$t ]] || fail "/$t is a symbolic link"
            [[ ! -d $root/$t ]] || present+=("$t")
        done
        (( ${#present[@]} )) || fail "it holds nothing in $where"
        if [[ $KIND == sysext ]]; then
            [[ ! -e $root/usr/lib/os-release && ! -L $root/usr/lib/os-release ]] || fail "it holds /usr/lib/os-release, which would replace the host'"'"'s"
            release=usr/lib/extension-release.d/extension-release.$NAME sys=$root/usr/lib/systemd/system
        else
            [[ ! -e $root/etc/os-release && ! -L $root/etc/os-release ]] || fail "it holds /etc/os-release, which would replace the host'"'"'s"
            release=etc/extension-release.d/extension-release.$NAME sys=$root/etc/systemd/system
        fi
        [[ ! -e $root/${release%/*} ]] || fail "it holds /${release%/*}: the builder writes it"
        # a certificate there would be trusted for every image merged after this one, & a policy there would
        # loosen what the host merges
        for d in etc/verity.d usr/lib/verity.d usr/local/lib/verity.d \
            {etc,usr/lib,usr/local/lib}/systemd/{sysext,confext}.conf{,.d} \
            {etc,usr/lib,usr/local/lib}/systemd/system.conf{,.d} \
            {etc,usr/lib,usr/local/lib}/systemd/system/systemd-{sysext,confext}{,-initrd,-sysroot,@}.service{,.d} \
            {etc,usr/lib,usr/local/lib}/systemd/system/systemd-sysext.socket{,.d} \
            {etc,usr/lib,usr/local/lib}/systemd/system/{service.d,socket.d,systemd-.socket.d,systemd{,-sysext,-confext}-.service.d} \
            {etc,usr/lib,usr/local/lib}/systemd/system/systemd-sysupdate-notify-sysext{.socket,@.service}{,.d} \
            {etc,usr/lib,usr/local/lib}/systemd/system/systemd-sysupdate{,-notify,-notify-sysext}-.{service,socket}.d; do
            [[ ! -e $root/$d && ! -L $root/$d ]] || fail "it holds /$d, which would change what the host trusts or merges: that ships in the OS"
        done
        # owned by root in the image: a setuid or setgid file of another owner would gain root
        suid=$(cd "$root" && find . \( \( -perm /4000 ! -user 0 \) -o \( -perm /2000 ! -group 0 \) \) -printf "/%P\n")
        [[ -z $suid ]] || fail "setuid or setgid files not owned by root would become root'"'"'s: $(echo $suid)"
        # spaces are fine: the lists below are separated by tabs
        odd=$(cd "$root" && find . -name "*[[:cntrl:]\\\"]*" -printf "/%P\n" | head -5)
        [[ -z $odd ]] || fail "paths with control characters (tabs, newlines), quotes or backslashes are not supported: $(echo $odd)"
        special=$(cd "$root" && find . ! -type f ! -type d ! -type l -printf "/%P\n" | head -5)
        [[ -z $special ]] || fail "only files, directories & links, not: $(echo $special)"
        scope=SYSEXT_SCOPE levelkey=SYSEXT_LEVEL
        [[ $KIND == sysext ]] || scope=CONFEXT_SCOPE levelkey=CONFEXT_LEVEL
        # a kernel module unsigned would not load where Secure Boot is on: sign it first, with module-sign
        {{ _module_sigtail }}
        unsigned=$(cd "$root" && find . -type f -name "*.ko*" -printf "%P\n" | while IFS= read -r m; do
            case $m in
                *.ko) f=$root/$m ;;
                *.ko.xz) xz -dc "$root/$m" > /var/tmp/ko; f=/var/tmp/ko ;;
                *.ko.zst) zstd -qdc "$root/$m" > /var/tmp/ko; f=/var/tmp/ko ;;
                *.ko.gz) gzip -dc "$root/$m" > /var/tmp/ko; f=/var/tmp/ko ;;
                *) continue ;;
            esac
            [[ -n $(sigtail "$f") ]] || echo "/$m"
        done)
        [[ -z $unsigned ]] || fail "unsigned kernel modules: sign them with module-sign first: $(echo $unsigned | head -c 400)"
        {
            echo "ID=$ID"
            [[ -z $VERSION_ID ]] || echo "VERSION_ID=$VERSION_ID"
            [[ -z $LEVEL ]] || echo "$levelkey=$LEVEL"
            [[ -z $ARCH ]] || echo "ARCHITECTURE=$ARCH"
            echo "$scope=system"
            [[ -z $RELOAD ]] || echo "EXTENSION_RELOAD_MANAGER=1"
            [[ -z $RESTART ]] || echo "EXTENSION_RESTART_UNITS=$RESTART"
        } | install -D -m 0644 /dev/stdin "$root/$release"
        # the image carries its version in its file name, not only in its extension-release name
        setfattr -n user.extension-release.strict -v false "$root/$release"
        shopt -s nullglob
        {{ _restart_units_check }}
        shopt -u nullglob

        # the labels of the policy hosts load, each path & the root, before the image is written
        fc=/etc/selinux/targeted/contexts/files/file_contexts
        [[ ! -d /base ]] || fc=/base$fc
        [[ ! -e /file_contexts ]] || fc=/file_contexts
        [[ -s $fc ]] || fail "no SELinux file contexts at $fc"
        tab=$(printf "\t")
        (cd "$root" && find . -printf "%y\t%P\n") | LC_ALL=C sort -t "$tab" -k2 > /var/tmp/paths
        while IFS="$tab" read -r type path; do
            case $type in d) mode=dir ;; l) mode=lnk_file ;; f) mode=file ;; esac
            label=$(matchpathcon -n -f "$fc" -m "$mode" "/$path") || fail "no SELinux label for /$path"
            [[ $label =~ ^[a-z_]+:[a-z_]+:[A-Za-z0-9_]+:s0$ ]] || fail "no SELinux label for /$path: $label"
            printf "/%s\t%s\n" "$path" "$label"
        done < /var/tmp/paths > /var/tmp/labels
        grep -qx "/${tab}system_u:object_r:root_t:s0" /var/tmp/labels || fail "the root would not be root_t: $(head -1 /var/tmp/labels)"

        mkdir /var/tmp/defs
        {
            printf "%s\n" "[Partition]" "Type=root" "Format=erofs" "Compression=lz4hc"
            for t in "${present[@]}"; do echo "CopyFiles=/$t/"; done
            printf "%s\n" "Verity=data" "VerityMatchKey=root" "Minimize=best"
        } > /var/tmp/defs/10-root.conf
        printf "%s\n" "[Partition]" "Type=root-verity" "Verity=hash" "VerityMatchKey=root" "Minimize=best" > /var/tmp/defs/20-root-verity.conf
        printf "%s\n" "[Partition]" "Type=root-verity-sig" "Verity=signature" "VerityMatchKey=root" > /var/tmp/defs/30-root-verity-sig.conf
        # the same UUIDs from the same name, version & kind
        seed=$(printf "%s\n" "$KIND" "$NAME" "$FILE" | sha256sum | sed -E "s/^(.{8})(.{4})(.{4})(.{4})(.{12}).*/\1-\2-\3-\4-\5/")
        rm -f -- "/out/$FILE" "/out/.$FILE.new"
        SOURCE_DATE_EPOCH=$EPOCH SYSTEMD_REPART_MKFS_OPTIONS_EROFS="--file-contexts=$fc --all-root -T$EPOCH" \
            systemd-repart --empty=create --size=auto --dry-run=no --offline=yes --root="$root" --definitions=/var/tmp/defs \
            --architecture="$PART_ARCH" --seed="$seed" --defer-partitions=root-verity-sig --json=short "/out/.$FILE.new" \
            > /var/tmp/parts.json 2> /var/tmp/repart.log || { cat /var/tmp/repart.log >&2; fail "systemd-repart failed"; }
        roothash=$(jq -r "[.[].roothash | select(.)] | unique | if length == 1 then .[0] else empty end" /var/tmp/parts.json)
        [[ $roothash =~ ^[0-9a-f]{64}$ ]] || fail "the image has no single verity root hash"
        offset=$(jq -r ".[] | select(.type == \"root-$PART_ARCH\") | .offset" /var/tmp/parts.json)
        [[ $offset =~ ^[0-9]+$ ]] || fail "the image has no root-$PART_ARCH partition"

        # check what was written, from the image
        mnt=/var/tmp/mnt
        mkdir "$mnt"
        erofsfuse --offset="$offset" "/out/.$FILE.new" "$mnt" >/dev/null 2>&1 || fail "the image does not mount"
        trap "fusermount3 -u $mnt" EXIT
        [[ $(cat "$mnt/$release") == "$(cat "$root/$release")" ]] || fail "the image lost its extension-release"
        [[ $(getfattr -h --absolute-names --only-values -n user.extension-release.strict "$mnt/$release") == false ]] \
            || fail "the image lost the strict=false mark of its extension-release"
        diff -r --no-dereference "$root" "$mnt" >&2 || fail "the image does not hold the files it was given"
        listing() { (cd "$1" && find . -printf "%y %m %P %l\n" | LC_ALL=C sort -k3); }
        diff <(listing "$root") <(listing "$mnt") >&2 || fail "the image does not keep the types & modes it was given"
        notroot=$(cd "$mnt" && find . \( ! -uid 0 -o ! -gid 0 \) -printf "/%P\n" | head -5)
        [[ -z $notroot ]] || fail "not owned by root: $(echo $notroot)"
        # a host with SELinux shows its own label on FUSE, not the image'"'"'s
        if [[ $(getfattr -h --absolute-names --only-values -n security.selinux "$mnt" | tr -d "\0") == *:fusefs_t:* ]]; then
            echo "ext-build: this host'"'"'s SELinux hides the image'"'"'s labels: not read back" >&2
        else
            while IFS="$tab" read -r path label; do
                got=$(getfattr -h --absolute-names --only-values -n security.selinux "$mnt$path" 2>/dev/null | tr -d "\0") || got=
                [[ $got == "$label" ]] || fail "$path is labelled ${got:-nothing}, not $label"
            done < /var/tmp/labels
        fi
        fusermount3 -u "$mnt"
        trap - EXIT
        mv -- "/out/.$FILE.new" "/out/$FILE"
        echo "$roothash" > /var/tmp/roothash
        echo "ext-build: /out/$FILE, $(grep -vc "^d" /var/tmp/paths) files, $(sed "s/$/;/" "$root/$release" | tr -d "\n") roothash $roothash, unsigned"'
    roothash=$(<"$work/roothash")
    echo "ext-build: $out/$file"
    [[ -z ${GITHUB_OUTPUT:-} ]] || printf 'image=%s\nroothash=%s\n' "$out/$file" "$roothash" >> "$GITHUB_OUTPUT"

# Signs the verity root hash of IMAGE, which ext-build wrote, with EXT_SIGNING_KEY, a PEM private key, whose
# certificate is the file EXT_CERT, and writes the signature into its empty signature partition. The hash tree is
# checked against the data first, & the signature after. EXT_SIGN_TEST=1 signs with a key made for the run
# instead, for dry runs & act, & refuses any tag, under act too; its certificate is the output `cert`. Hosts trust a
# certificate in /usr/lib/verity.d (or /etc/verity.d).
[group('ext')]
[positional-arguments]
ext-sign image:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() { echo "ext-sign: $*" >&2; exit 1; }
    img=$(realpath -e -- "$1")
    [[ -f $img && $img == *.raw ]] || fail "not an image: $1"
    # not /tmp, which can be a small tmpfs: the image's partitions are copied here
    keys=$(mktemp -d -p "${RUNNER_TEMP:-/var/tmp}")
    trap 'rm -rf -- "$keys"' EXIT
    mounts=(-v "$(dirname "$img"):/img" -v "$keys:/keys")
    test=false
    if [[ "${EXT_SIGN_TEST:-}" == 1 ]]; then
        if [[ "${GITHUB_REF:-}" == refs/tags/* || "${GITHUB_REF_TYPE:-}" == tag ]]; then
            fail "test signing refused on the tag ${GITHUB_REF#refs/tags/}, under act too"
        fi
        echo "ext-sign: signing with a key made for the run: hosts trust no such certificate" >&2
        test=true
        certdir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ext-test-cert.XXXXXX")
        mounts+=(-v "$certdir:/cert")
    else
        [[ -n "${EXT_SIGNING_KEY:-}" ]] || fail "EXT_SIGNING_KEY is not set"
        [[ -n "${EXT_CERT:-}" ]] || fail "EXT_CERT, the certificate's file, is not set"
        cert=$(realpath -e -- "$EXT_CERT")
        mounts+=(-v "$cert:/cert/cert.pem:ro")
    fi
    image=$("{{ just_executable() }}" --justfile "{{ justfile() }}" _ext-image)
    # the key reaches the container by name, never in a command line
    podman run --rm --network=none --security-opt label=disable "${mounts[@]}" -e EXT_SIGNING_KEY -e TEST="$test" \
        -e FILE="${img##*/}" "$image" bash -euo pipefail -c '
        fail() { echo "ext-sign: $*" >&2; exit 1; }
        img=/img/$FILE
        if [[ $TEST == true ]]; then
            openssl req -quiet -new -x509 -newkey rsa:4096 -nodes -keyout /keys/key.pem -out /cert/cert.pem -days 1 \
                -subj "/CN=ext-sign test" 2>/dev/null
        else
            (umask 077 && printf "%s\n" "$EXT_SIGNING_KEY" > /keys/key.pem)
        fi
        unset EXT_SIGNING_KEY
        openssl x509 -in /cert/cert.pem -noout 2>/dev/null || fail "EXT_CERT is no PEM certificate"
        [[ $(openssl pkey -in /keys/key.pem -pubout 2>/dev/null) == "$(openssl x509 -in /cert/cert.pem -noout -pubkey)" ]] \
            || fail "EXT_SIGNING_KEY is not the key of the certificate"
        table=$(sfdisk --json "$img") || fail "$FILE is no disk image"
        part() { jq -c --arg re "$1" "[.partitiontable as \$t | \$t.partitions[] | select(.name | test(\$re)) | . + {ss: \$t.sectorsize}] | if length == 1 then .[0] else empty end" <<<"$table"; }
        data=$(part "^(root|usr)-(x86-64|arm64)$") || true
        hash=$(part "^(root|usr)-(x86-64|arm64)-verity$") || true
        sig=$(part "^(root|usr)-(x86-64|arm64)-verity-sig$") || true
        [[ -n $data && -n $hash ]] || fail "$FILE does not hold one data & one verity partition, as ext-build writes"
        arch=$(jq -r ".name | sub(\"^(root|usr)-\"; \"\")" <<<"$data")
        extract() { jq -r "\"bs=\(.ss) skip=\(.start) count=\(.size)\"" <<<"$1"; }
        dd if="$img" of=/keys/data $(extract "$data") status=none
        dd if="$img" of=/keys/hash $(extract "$hash") status=none
        # ext-build leaves the signature partition out, & systemd-repart adds it
        [[ -z $sig ]] || fail "$FILE is signed already"
        # the root hash names the two partitions; the hash tree must be the data'"'"'s
        roothash=$(jq -r .uuid <<<"$data")$(jq -r .uuid <<<"$hash")
        roothash=$(tr -d "-" <<<"${roothash,,}")
        [[ $roothash =~ ^[0-9a-f]{64}$ ]] || fail "$FILE has no root hash"
        veritysetup verify /keys/data /keys/hash "$roothash" >/dev/null 2>&1 || fail "the verity hash tree of $FILE is not its data'"'"'s"
        printf %s "$roothash" > /keys/roothash
        openssl smime -sign -in /keys/roothash -inkey /keys/key.pem -signer /cert/cert.pem -noattr -binary -outform der -out /keys/roothash.p7s
        rm -f /keys/key.pem
        mkdir /keys/defs
        printf "%s\n" "[Partition]" "Type=root" "Verity=data" "VerityMatchKey=root" > /keys/defs/10-root.conf
        printf "%s\n" "[Partition]" "Type=root-verity" "Verity=hash" "VerityMatchKey=root" > /keys/defs/20-root-verity.conf
        printf "%s\n" "[Partition]" "Type=root-verity-sig" "Verity=signature" "VerityMatchKey=root" > /keys/defs/30-root-verity-sig.conf
        systemd-repart --definitions=/keys/defs --dry-run=no --offline=yes --architecture="$arch" \
            --seed="$(jq -r .partitiontable.id <<<"$table")" --join-signature="$roothash:/keys/roothash.p7s" \
            --certificate=/cert/cert.pem "$img" >/dev/null 2>/keys/repart.log || { cat /keys/repart.log >&2; fail "systemd-repart failed"; }
        # what a host reads
        table=$(sfdisk --json "$img")
        sig=$(part "^(root|usr)-(x86-64|arm64)-verity-sig$")
        dd if="$img" $(extract "$sig") status=none | tr -d "\0" > /keys/sig.json
        [[ $(jq -r .rootHash /keys/sig.json) == "$roothash" ]] || fail "the signature partition names another root hash"
        fp=$(openssl x509 -in /cert/cert.pem -outform der | sha256sum | cut -d" " -f1)
        [[ $(jq -r .certificateFingerprint /keys/sig.json) == "$fp" ]] || fail "the signature partition names another certificate"
        jq -r .signature /keys/sig.json | base64 -d > /keys/sig.der
        openssl smime -verify -binary -inform der -in /keys/sig.der -content /keys/roothash -certfile /cert/cert.pem \
            -nointern -noverify >/dev/null 2>&1 || fail "the signature does not verify with the certificate"
        echo "ext-sign: $FILE, root hash $roothash, signed by $(openssl x509 -in /cert/cert.pem -noout -subject) ($fp)"'
    if [[ $test == true ]]; then
        echo "ext-sign: the certificate is $certdir/cert.pem"
        [[ -z ${GITHUB_OUTPUT:-} ]] || echo "cert=$certdir/cert.pem" >> "$GITHUB_OUTPUT"
    else
        [[ -z ${GITHUB_OUTPUT:-} ]] || echo "cert=$cert" >> "$GITHUB_OUTPUT"
    fi

# Publishes IMAGE, a signed ext image, to EXT_REPOSITORY as an OCI artifact of that one file, as stowah fetches
# it, and moves each of EXT_TAGS (separated by spaces) to it. It is signed as it is pushed, with skopeo's sigstore
# signature stored as an attachment, by EXT_SIGSTORE_KEY (the private key's content, with EXT_SIGSTORE_PASSPHRASE
# if it has one), so nothing unsigned is in the registry; each tag is then copied by digest through a policy that
# takes only that signature, by the public key in the file EXT_SIGSTORE_PUB. EXT_PUBLISH_TEST=1 signs with a key
# made for the run, for dry runs & act, to a registry on localhost only, & refuses any tag. Only an image signed
# for EXT_CERT, the certificate hosts trust, is published: its root hash, hash tree, certificate & signature are checked.
# EXT_REGISTRY_USER & EXT_REGISTRY_TOKEN log in;
# EXT_TLS_VERIFY=false is for a registry on localhost only. Outputs: `digest`, `reference` & `pub`, the public key.
[group('ext')]
[positional-arguments]
ext-publish image:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() { echo "ext-publish: $*" >&2; exit 1; }
    img=$(realpath -e -- "$1")
    [[ -f $img && $img == *.raw ]] || fail "not an image: $1"
    repo=${EXT_REPOSITORY:-} tls=${EXT_TLS_VERIFY:-true}
    [[ $repo =~ ^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+$ ]] || fail "EXT_REPOSITORY is no repository, such as ghcr.io/OWNER/NAME: '$repo'"
    [[ $tls =~ ^(true|false)$ ]] || fail "EXT_TLS_VERIFY is true or false, not '$tls'"
    [[ $tls == true || $repo =~ ^(localhost|127\.0\.0\.1)(:[0-9]+)?/ ]] || fail "EXT_TLS_VERIFY=false is for a registry on localhost only"
    read -ra tags <<< "${EXT_TAGS:-}"
    (( ${#tags[@]} )) || fail "EXT_TAGS, the tags to move to the image, is not set"
    for t in "${tags[@]}"; do
        [[ $t =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ && $t != staged ]] || fail "EXT_TAGS: '$t' is no tag of its own"
    done
    [[ -n "${EXT_CERT:-}" ]] || fail "EXT_CERT, the certificate hosts trust, is not set: only an image it signed is published"
    # not /tmp, which can be a small tmpfs: the image's partitions are copied here
    keys=$(mktemp -d -p "${RUNNER_TEMP:-/var/tmp}")
    trap 'rm -rf -- "$keys"' EXIT
    mounts=(-v "$(dirname "$img"):/img:ro" -v "$keys:/keys" -v "$(realpath -e -- "$EXT_CERT"):/cert.pem:ro")
    test=false
    if [[ "${EXT_PUBLISH_TEST:-}" == 1 ]]; then
        [[ $repo =~ ^(localhost|127\.0\.0\.1)(:[0-9]+)?/ ]] || fail "a test key publishes to a registry on localhost only, not $repo"
        if [[ "${GITHUB_REF:-}" == refs/tags/* || "${GITHUB_REF_TYPE:-}" == tag ]]; then
            fail "test signing refused on the tag ${GITHUB_REF#refs/tags/}, under act too"
        fi
        echo "ext-publish: signing with a key made for the run: no published key verifies it" >&2
        test=true
        pubdir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ext-test-pub.XXXXXX")
        mounts+=(-v "$pubdir:/pub")
    else
        [[ -n "${EXT_SIGSTORE_KEY:-}" ]] || fail "EXT_SIGSTORE_KEY is not set"
        [[ -n "${EXT_SIGSTORE_PUB:-}" ]] || fail "EXT_SIGSTORE_PUB, the public key's file, is not set"
        mounts+=(-v "$(realpath -e -- "$EXT_SIGSTORE_PUB"):/pub/key.pub:ro")
    fi
    image=$("{{ just_executable() }}" --justfile "{{ justfile() }}" _ext-image)
    # host networking, for a registry on localhost; the secrets reach the container by name
    podman run --rm --network=host --security-opt label=disable "${mounts[@]}" -e EXT_SIGSTORE_KEY -e EXT_SIGSTORE_PASSPHRASE \
        -e EXT_REGISTRY_USER -e EXT_REGISTRY_TOKEN -e TEST="$test" -e FILE="${img##*/}" -e REPO="$repo" -e TLS="$tls" \
        -e TAGS="${tags[*]}" "$image" bash -euo pipefail -c '
        fail() { echo "ext-publish: $*" >&2; exit 1; }
        img=/img/$FILE
        export REGISTRY_AUTH_FILE=/keys/auth.json
        # only an image signed for the certificate hosts trust: they refuse any other
        openssl x509 -in /cert.pem -noout 2>/dev/null || fail "EXT_CERT is no PEM certificate"
        table=$(sfdisk --json "$img") || fail "$FILE is no disk image"
        part() { jq -c --arg re "$1" "[.partitiontable as \$t | \$t.partitions[] | select(.name | test(\$re)) | . + {ss: \$t.sectorsize}] | if length == 1 then .[0] else empty end" <<<"$table"; }
        extract() { jq -r "\"bs=\(.ss) skip=\(.start) count=\(.size)\"" <<<"$1"; }
        sig=$(part "^(root|usr)-(x86-64|arm64)-verity-sig$")
        [[ -n $sig ]] || fail "$FILE is not signed: run ext-sign first"
        data=$(part "^(root|usr)-(x86-64|arm64)$") hash=$(part "^(root|usr)-(x86-64|arm64)-verity$")
        [[ -n $data && -n $hash ]] || fail "$FILE does not hold one data & one verity partition, as ext-build writes"
        dd if="$img" $(extract "$sig") status=none | tr -d "\0" > /keys/sig.json
        jq -e ".rootHash and .signature" /keys/sig.json >/dev/null 2>&1 || fail "$FILE is not signed: run ext-sign first"
        roothash=$(jq -r .uuid <<<"$data")$(jq -r .uuid <<<"$hash")
        roothash=$(tr -d "-" <<<"${roothash,,}")
        [[ $(jq -r .rootHash /keys/sig.json) == "$roothash" ]] || fail "the signature of $FILE names another root hash than its partitions"
        dd if="$img" of=/keys/data $(extract "$data") status=none
        dd if="$img" of=/keys/hash $(extract "$hash") status=none
        veritysetup verify /keys/data /keys/hash "$roothash" >/dev/null 2>&1 || fail "the verity hash tree of $FILE is not its data'"'"'s"
        rm -f /keys/data /keys/hash
        fp=$(openssl x509 -in /cert.pem -outform der | sha256sum | cut -d" " -f1)
        [[ $(jq -r .certificateFingerprint /keys/sig.json) == "$fp" ]] || fail "$FILE is signed for another certificate than EXT_CERT"
        printf %s "$roothash" > /keys/roothash
        jq -r .signature /keys/sig.json | base64 -d > /keys/sig.der
        openssl smime -verify -binary -inform der -in /keys/sig.der -content /keys/roothash -certfile /cert.pem \
            -nointern -noverify >/dev/null 2>&1 || fail "the signature of $FILE does not verify with EXT_CERT"
        if [[ $TEST == true ]]; then
            : > /keys/pass
            skopeo generate-sigstore-key --output-prefix /keys/test --passphrase-file /keys/pass >/dev/null
            mv /keys/test.private /keys/key && cp /keys/test.pub /pub/key.pub
        else
            (umask 077 && printf "%s\n" "$EXT_SIGSTORE_KEY" > /keys/key && printf "%s" "${EXT_SIGSTORE_PASSPHRASE:-}" > /keys/pass)
        fi
        unset EXT_SIGSTORE_KEY EXT_SIGSTORE_PASSPHRASE
        if [[ -n ${EXT_REGISTRY_TOKEN:-} ]]; then
            printf "%s" "$EXT_REGISTRY_TOKEN" | skopeo login -u "${EXT_REGISTRY_USER:-token}" --password-stdin --tls-verify="$TLS" "${REPO%%/*}" >/dev/null
        fi
        unset EXT_REGISTRY_TOKEN
        # an OCI artifact holding the one file, as podman artifact add makes it
        oci=/keys/oci
        mkdir -p "$oci/blobs/sha256"
        layer=$(sha256sum < "$img" | cut -d" " -f1)
        cp "$img" "$oci/blobs/sha256/$layer"
        empty=44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a
        printf "{}" > "$oci/blobs/sha256/$empty"
        jq -cn --arg d "sha256:$layer" --argjson n "$(stat -c %s "$img")" --arg t "$FILE" --arg e "sha256:$empty" "{schemaVersion: 2,
            mediaType: \"application/vnd.oci.image.manifest.v1+json\", artifactType: \"application/vnd.unknown.artifact.v1\",
            config: {mediaType: \"application/vnd.oci.empty.v1+json\", size: 2, digest: \$e, data: \"e30=\"},
            layers: [{mediaType: \"application/octet-stream\", digest: \$d, size: \$n,
                annotations: {\"org.opencontainers.image.title\": \$t}}]}" > /keys/manifest
        manifest=$(sha256sum < /keys/manifest | cut -d" " -f1)
        mv /keys/manifest "$oci/blobs/sha256/$manifest"
        jq -cn --arg d "sha256:$manifest" --argjson n "$(stat -c %s "$oci/blobs/sha256/$manifest")" "{schemaVersion: 2,
            manifests: [{mediaType: \"application/vnd.oci.image.manifest.v1+json\", digest: \$d, size: \$n,
                annotations: {\"org.opencontainers.image.ref.name\": \"ext\"}}]}" > "$oci/index.json"
        echo "{\"imageLayoutVersion\": \"1.0.0\"}" > "$oci/oci-layout"
        mkdir /keys/registries.d
        printf "docker:\n  %s:\n    use-sigstore-attachments: true\n" "$REPO" > /keys/registries.d/ext.yaml
        jq -n --arg r "$REPO" "{default: [{type: \"reject\"}], transports: {docker: {(\$r):
            [{type: \"sigstoreSigned\", keyPath: \"/pub/key.pub\", signedIdentity: {type: \"matchRepository\"}}]}}}" > /keys/policy.json
        skopeo --insecure-policy --registries.d /keys/registries.d copy -q --dest-tls-verify="$TLS" \
            --sign-by-sigstore-private-key /keys/key --sign-passphrase-file /keys/pass "oci:$oci:ext" "docker://$REPO:staged"
        rm -f /keys/key /keys/pass
        # by digest, through the policy hosts use, so a wrong key or a swapped staged tag stops here
        for t in $TAGS; do
            skopeo --policy /keys/policy.json --registries.d /keys/registries.d copy -q --src-tls-verify="$TLS" --dest-tls-verify="$TLS" \
                "docker://$REPO@sha256:$manifest" "docker://$REPO:$t"
        done
        echo "sha256:$manifest" > /keys/digest
        echo "ext-publish: $REPO@sha256:$manifest as $TAGS, signed, of $FILE"'
    digest=$(<"$keys/digest")
    pub=${pubdir:+$pubdir/key.pub}
    [[ -z $pub ]] || echo "ext-publish: the public key is $pub"
    [[ -z ${GITHUB_OUTPUT:-} ]] || printf 'digest=%s\nreference=%s\npub=%s\n' "$digest" "$repo@$digest" "${pub:-$(realpath -e -- "$EXT_SIGSTORE_PUB")}" >> "$GITHUB_OUTPUT"
