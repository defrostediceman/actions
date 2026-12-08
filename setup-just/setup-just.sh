#!/usr/bin/env bash
set -euo pipefail

# Uncached: a cache written by a job running untrusted code could reach one holding secrets.
version=1.59.0
case "$(uname -m)" in
    x86_64) arch=x86_64 sum=409044617b6f06517c1035e55ca38c8c856ff8b650e41bc2aa1ef82d5903a23e ;;
    aarch64) arch=aarch64 sum=23871b1702bfd550fb5f901778fd4290ecf2ee034a45a889fbe96d89b188086d ;;
    *) echo "::error::no just for $(uname -m)"; exit 1 ;;
esac

dir="$RUNNER_TEMP/just"
mkdir -p "$dir"
curl -fsSL --retry 3 -o "$dir/just.tgz" \
    "https://github.com/casey/just/releases/download/$version/just-$version-$arch-unknown-linux-musl.tar.gz"
echo "$sum  $dir/just.tgz" | sha256sum -c --quiet -
tar -xzf "$dir/just.tgz" -C "$dir" just
echo "$dir" >> "$GITHUB_PATH"
"$dir/just" --version
