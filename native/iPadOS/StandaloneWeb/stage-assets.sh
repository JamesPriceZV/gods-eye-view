#!/bin/sh
set -eu

if [ "$#" -ne 1 ] || [ "${1##*/}" != StandaloneWeb ]; then
    printf '%s\n' "Usage: $0 /path/to/StandaloneWeb" >&2
    exit 2
fi

destination=$1
source_directory=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
root=$(CDPATH='' cd -- "$source_directory/../../.." && pwd -P)

node=$(command -v "${NODE_BINARY:-node}" || true)
if [ -z "$node" ] || ! env -i PATH="$PATH" "$node" -e '
    const version = /^(\d+)\.(\d+)\.\d+$/.exec(process.versions.node);
    if (!version || !(Number(version[1]) === 26 || (Number(version[1]) === 24 && Number(version[2]) >= 14))) {
      process.exit(1);
    }
'; then
    printf '%s\n' 'Select Node.js 24.14 or later in the 24 series, or Node.js 26, on PATH or via NODE_BINARY.' >&2
    exit 1
fi
node=$(CDPATH='' cd -- "$(dirname -- "$node")" && pwd -P)/$(basename -- "$node")

if [ ! -f "$root/node_modules/vite/bin/vite.js" ] ||
   [ ! -f "$root/node_modules/.package-lock.json" ]; then
    printf '%s\n' 'Install this checkout’s locked build dependencies first with npm ci.' >&2
    exit 1
fi

env -i PATH="$PATH" "$node" --input-type=module - "$root" <<'JS'
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
const root = process.argv[2];
function packages(path) {
  return JSON.parse(readFileSync(join(root, path), 'utf8')).packages;
}
const expected = packages('package-lock.json');
const installed = packages('node_modules/.package-lock.json');
for (const [path, entry] of Object.entries(installed)) {
  if (!path) continue;
  if (entry.version !== expected[path]?.version || entry.integrity !== expected[path]?.integrity) {
    throw new Error(`Build dependency ${path} differs from package-lock.json. Run npm ci.`);
  }
}
JS

destination_parent=$(dirname -- "$destination")
mkdir -p -- "$destination_parent"
destination_parent=$(CDPATH='' cd -- "$destination_parent" && pwd -P)
destination="$destination_parent/StandaloneWeb"
scratch=$(mktemp -d "$destination_parent/.gev-standalone-web.XXXXXXXX")
trap 'if [ ! -d "$scratch/previous" ]; then rm -rf -- "$scratch"; fi' EXIT
trap 'exit 1' HUP INT TERM

# The locked Cesium Vite plugin joins this argument to the configured root.
out_directory=$(env -i PATH="$PATH" "$node" -e 'console.log(require("node:path").relative(process.argv[1], process.argv[2]))' \
    "$root" "$scratch/StandaloneWeb")
(
    cd -- "$root"
    env -i PATH="$PATH" "$node" "$root/node_modules/vite/bin/vite.js" build \
        --config "$source_directory/vite.config.mjs" --outDir "$out_directory" --emptyOutDir --logLevel warn
)

test -f "$scratch/StandaloneWeb/index.html"
test -f "$scratch/StandaloneWeb/standalone-cesium.js"
test -f "$scratch/StandaloneWeb/cesium/Workers/createVerticesFromQuantizedTerrainMesh.js"

cp -- "$root/LICENSE" "$scratch/StandaloneWeb/LICENSE.txt"
cp -- "$root/THIRD_PARTY_NOTICES.md" "$scratch/StandaloneWeb/THIRD_PARTY_NOTICES.md"
for notice in LICENSE.md ThirdParty.json ThirdParty.extra.json; do
    cp -- "$root/node_modules/cesium/$notice" "$scratch/StandaloneWeb/cesium/"
done

env -i PATH="$PATH" "$node" --input-type=module - "$scratch" "$destination" <<'JS'
import { lstatSync, mkdirSync, readFileSync, renameSync, rmSync, rmdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const [scratch, destination] = process.argv.slice(2);
const staged = join(scratch, 'StandaloneWeb');
const previous = join(scratch, 'previous');
const lock = `${destination}.staging`;
const marker = 'standalone-assets.json';
const ownership = '{"kind":"GodsEyeView StandaloneWeb generated assets","schema":1}\n';
writeFileSync(join(staged, marker), ownership);

function readText(path) {
  const entry = lstatSync(path, { throwIfNoEntry: false });
  return entry?.isFile() && entry.size <= 65_536 ? readFileSync(path, 'utf8') : null;
}

mkdirSync(lock);
try {
  const existing = lstatSync(destination, { throwIfNoEntry: false });
  if (existing) {
    const refuse = () => new Error(`Refusing to replace an unowned StandaloneWeb directory: ${destination}`);
    if (!existing.isDirectory()) throw refuse();
    const marked = readText(join(destination, marker)) === ownership;
    // Accept the initial staging format only when its entry and app-owned
    // bootstrap match this build exactly.
    const original = !marked && ['index.html', 'standalone-cesium.js'].every((name) =>
      readText(join(destination, name)) === readText(join(staged, name)),
    );
    if (!marked && !original) throw refuse();
    renameSync(destination, previous);
  }
  try {
    renameSync(staged, destination);
  } catch (error) {
    if (existing) renameSync(previous, destination);
    throw error;
  }
  if (existing) rmSync(previous, { recursive: true });
} finally {
  rmdirSync(lock);
}
JS

printf '%s\n' "Staged StandaloneWeb at $destination"
