#!/bin/sh
set -eu

version=1.138.0
archive_url=https://registry.npmjs.org/cesium/-/cesium-1.138.0.tgz
archive_sha512='YX7Ttd4LzAxunuzcKPyOCQa+BPc2RmenqnkM5uZkk/GVwor724bd+F3kdVP4IyMbTgxFkchXuX2Aa8L1Y0/ZxA=='

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ "${1##*/}" != CockpitRenderer ]; then
    printf '%s\n' "Usage: $0 /path/to/CockpitRenderer [cesium-$version.tgz]" >&2
    exit 2
fi

destination=$1
source_directory=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
if [ -d "$destination" ] && [ "$(CDPATH='' cd -- "$destination" && pwd -P)" = "$source_directory" ]; then
    printf '%s\n' 'Stage into a build output directory.' >&2
    exit 2
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/gev-cockpit-renderer.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

if [ "$#" -eq 2 ]; then
    cp -- "$2" "$scratch/cesium.tgz"
else
    curl --proto '=https' --tlsv1.2 --max-time 120 --fail --silent --show-error \
        --output "$scratch/cesium.tgz" "$archive_url"
fi

actual_sha512=$(openssl dgst -sha512 -binary "$scratch/cesium.tgz" | openssl base64 -A)
if [ "$actual_sha512" != "$archive_sha512" ]; then
    printf '%s\n' "Cesium $version archive does not match the pinned dependency integrity." >&2
    exit 1
fi

tar -xzf "$scratch/cesium.tgz" -C "$scratch" \
    package/Build/Cesium package/LICENSE.md package/ThirdParty.json package/ThirdParty.extra.json

mkdir -p -- "$destination/cesium"
for file in index.html cockpit.css cockpit.js; do
    cp -- "$source_directory/$file" "$destination/$file"
done

for entry in Cesium.js Assets Workers ThirdParty Widgets; do
    cp -R -- "$scratch/package/Build/Cesium/$entry" "$destination/cesium/"
done
for notice in LICENSE.md ThirdParty.json ThirdParty.extra.json; do
    cp -- "$scratch/package/$notice" "$destination/cesium/"
done

printf '%s\n' "Staged Cesium $version and Cockpit resources at $destination"
