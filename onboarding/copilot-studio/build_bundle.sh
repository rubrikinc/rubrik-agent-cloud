#!/usr/bin/env bash
# Build the customer bundle for Copilot Studio onboarding:
#   1. take the managed solution solution/RubrikAgentCloudReader_managed.zip,
#   2. embed its version and SHA-256 in a copy of Initialize-RubrikAgentCloud.ps1,
#   3. zip script + solution + README into dist/RubrikAgentCloud-CopilotStudio-<script version>.zip and print its SHA-256.
#
# The managed zip is produced by Dataverse, not by this script: pac can't pack unmanaged source as managed. To change
# the role, edit solution/RubrikAgentCloudReader, bump <Version> in Other/Solution.xml, then run
#   bash build_bundle.sh --export <build environment ID>
# which packs the source, imports it into that environment, exports it as managed over the committed zip, and
# continues with the bundle. That needs the Power Platform CLI (pac, .NET 9+) signed in to the tenant. Set PAC and
# PAC_DOTNET_ROOT if pac isn't at the defaults: PAC_DOTNET_ROOT=$HOME/.cache/dotnet10 PAC=$HOME/.cache/pac-tool/pac
#
# Run from anywhere: bash build_bundle.sh

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
solution_src="$here/solution/RubrikAgentCloudReader"
managed_zip="$here/solution/RubrikAgentCloudReader_managed.zip"
script_src="$here/Initialize-RubrikAgentCloud.ps1"
readme_src="$here/README.md"

source_version() {
    python3 -I -c 'import sys, xml.etree.ElementTree as ET; print(ET.parse(sys.argv[1]).find("SolutionManifest/Version").text)' \
        "$solution_src/Other/Solution.xml"
}

script_version() {
    python3 -I - "$script_src" <<'PY'
import re, sys
m = re.search(r"^\$script:ScriptVersion = '(\d+\.\d+\.\d+)'$", open(sys.argv[1], encoding="utf-8").read(), re.M)
if not m:
    sys.exit(f"ScriptVersion line missing from {sys.argv[1]}")
print(m.group(1))
PY
}

zip_version() {
    python3 -I - "$1" <<'PY'
import sys, zipfile, xml.etree.ElementTree as ET
with zipfile.ZipFile(sys.argv[1]) as z:
    root = ET.fromstring(z.read("solution.xml"))
manifest = root.find("SolutionManifest")
if manifest.find("Managed").text != "1":
    sys.exit(f"{sys.argv[1]} is not a managed solution")
print(manifest.find("Version").text)
PY
}

sha256() { python3 -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"; }

if [ "${1:-}" = "--export" ]; then
    env_id="${2:?usage: build_bundle.sh --export <build environment ID>}"
    # pac needs .NET 9+. DOTNET_ROOT may point at an older .NET, so use PAC_DOTNET_ROOT.
    export DOTNET_ROOT="${PAC_DOTNET_ROOT:-$HOME/.cache/dotnet10}" DOTNET_CLI_TELEMETRY_OPTOUT=1
    PAC="${PAC:-$HOME/.cache/pac-tool/pac}"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    "$PAC" solution pack --folder "$solution_src" --zipfile "$work/unmanaged.zip" --packagetype Unmanaged >/dev/null
    "$PAC" solution import --environment "$env_id" --path "$work/unmanaged.zip" --publish-changes
    "$PAC" solution export --environment "$env_id" --name RubrikAgentCloudReader --path "$managed_zip" --managed --overwrite
fi

version="$(source_version)"
[ -f "$managed_zip" ] || { echo "$managed_zip missing; run with --export <environment ID>" >&2; exit 1; }
built="$(zip_version "$managed_zip")"
if [ "$built" != "$version" ]; then
    echo "managed zip is version $built but the source is $version; run with --export <environment ID>" >&2
    exit 1
fi

dist="$here/dist"
release="$(script_version)"
name="RubrikAgentCloud-CopilotStudio-$release"
stage="$dist/$name"
# Replace the bundle files in place rather than the folder: the folder may hold run reports from testing, and a
# terminal sitting in it would otherwise be left in a deleted directory.
rm -f "$stage.zip" "$stage/Initialize-RubrikAgentCloud.ps1" "$stage/README.md" "$stage/RubrikAgentCloudReader_managed.zip"
mkdir -p "$stage"

cp "$managed_zip" "$stage/RubrikAgentCloudReader_managed.zip"
solution_hash="$(sha256 "$stage/RubrikAgentCloudReader_managed.zip")"
python3 -I - "$script_src" "$stage/Initialize-RubrikAgentCloud.ps1" "$solution_hash" "$version" <<'PY'
import sys
src, dst, digest, version = sys.argv[1:]
text = open(src, encoding="utf-8").read()
for placeholder, value in (("__SOLUTION_SHA256__", digest), ("__SOLUTION_VERSION__", version)):
    if placeholder not in text:
        sys.exit(f"placeholder {placeholder} missing from {src}")
    text = text.replace(placeholder, value)
open(dst, "w", encoding="utf-8", newline="\n").write(text)
PY
cp "$readme_src" "$stage/README.md"

# Zip only the bundle files, never run reports or other local files in the folder.
(cd "$dist" && zip -qX "$name.zip" "$name/Initialize-RubrikAgentCloud.ps1" "$name/README.md" "$name/RubrikAgentCloudReader_managed.zip")
echo "script   $release (release tag copilot-studio-onboarding/v$release)"
echo "solution $version sha256 $solution_hash"
echo "bundle   $stage.zip"
echo "bundle   sha256 $(sha256 "$stage.zip")"
