#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 JieXu and Duhs
# SPDX-License-Identifier: BSD-3-Clause
set -euo pipefail

usage() {
  cat <<'HELP'
Usage: ./package-macos.sh [VERSION] [--arch x64|arm64|all] [--output DIR]
       [--version X.Y.Z] [--singbox-ver TAG] [--nuget-cache DIR|--cached-nuget]

Builds v2rayN from the current checkout, with self-contained .NET 10,
upstream sing-box, rule assets and a drag-to-Applications DMG.
No certificate import, explicit code signing, notarization or keychain use.

  --arch          all by default; cross-publish either architecture on macOS
  --version       Must match Directory.Build.props (no automatic git checkout)
  --singbox-ver   Official sing-box tag; defaults to the latest stable release
  --nuget-cache   Restore exclusively from an existing local NuGet source
  --cached-nuget  Download the SIG NuGet cache for the source version
  --output        Output directory (default: dist, relative to repository root)
  --help          Show this help

Environment: GH_TOKEN (optional GitHub API token), SING_VER (optional tag),
             DOTNET_CHANNEL (default 10.0.1xx), MACOS_MIN_VERSION (default 14.0).
Requires macOS, Xcode Command Line Tools, Python >= 3.10 and jq.
Installs .NET in a temporary directory if no compatible SDK is found.
HELP
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '\n[+] %s\n' "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }
arch=all
version=
output=dist
sing_ref=${SING_VER:-}
cache=
fetch_cache=0
while (($#)); do
  case "$1" in
    --arch|-a) (($# >= 2)) || die 'Missing architecture'; arch=$2; shift 2 ;;
    --version|-v) (($# >= 2)) || die 'Missing version'; version=${2#v}; shift 2 ;;
    --output|-o) (($# >= 2)) || die 'Missing output directory'; output=$2; shift 2 ;;
    --singbox-ver) (($# >= 2)) || die 'Missing sing-box tag'; sing_ref=$2; shift 2 ;;
    --nuget-cache) (($# >= 2)) || die 'Missing NuGet source'; cache=$2; shift 2 ;;
    --cached-nuget) fetch_cache=1; shift ;;
    --help|-h) usage; exit 0 ;;
    -*) die "Unknown option: $1" ;;
    *) [[ -z $version ]] || die "Unexpected argument: $1"; version=${1#v}; shift ;;
  esac
done
case "$arch" in
  x64|amd64|x86_64) targets=(x64) ;;
  arm64|aarch64) targets=(arm64) ;;
  all) targets=(x64 arm64) ;;
  *) die 'Use --arch x64, arm64 or all' ;;
esac
[[ $(uname -s) == Darwin ]] || die 'Run this script on macOS'
for cmd in git curl jq tar python3 lipo file otool plutil hdiutil ditto sips shasum tiffutil install; do need "$cmd"; done
python3 -c 'import sys; assert sys.version_info >= (3,10), "Python 3.10+ required"'

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cd "$root"
[[ -f LICENSE ]] || die 'Missing repository LICENSE'
if [[ -f .gitmodules ]]; then
  git submodule sync --recursive
  git submodule update --init --recursive
fi
project_root="$root/v2rayN"
project="$project_root/v2rayN.Desktop/v2rayN.Desktop.csproj"
helper="$project_root/AmazTool/AmazTool.csproj"
props="$project_root/Directory.Build.props"
for item in "$project" "$helper" "$props"; do [[ -f $item ]] || die "Missing source: $item"; done
source_version=$(python3 - "$props" <<'PY'
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
versions = {e.text.strip() for e in root.iter() if e.tag.split('}')[-1] == 'Version' and e.text}
if len(versions) != 1:
    raise SystemExit('Expected exactly one source version in Directory.Build.props')
print(versions.pop())
PY
)
version=${version:-$source_version}
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || die "Invalid version: $version"
[[ $version == "$source_version" ]] || die "Requested $version, but source version is $source_version; check out the desired source first"
minimum=${MACOS_MIN_VERSION:-14.0}
[[ $minimum =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die 'Invalid MACOS_MIN_VERSION'
mkdir -p "$output"
output=$(cd "$output" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/v2rayn-macos.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fetch() { curl --fail --silent --show-error --location --retry 3 --connect-timeout 20 --output "$2" "$1"; }
api() {
  local headers=(-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')
  [[ -z ${GH_TOKEN:-} ]] || headers+=(-H "Authorization: Bearer $GH_TOKEN")
  curl --fail --silent --show-error --location --retry 3 --connect-timeout 20 "${headers[@]}" "$1"
}

# Use a host SDK to cross-publish the target RID; never run target binaries
# unless the target architecture is the host architecture.
if ! command -v dotnet >/dev/null 2>&1 || ! dotnet --version 2>/dev/null | grep -Eq '^10\.'; then
  log 'Installing .NET 10 SDK into temporary workspace'
  fetch https://dot.net/v1/dotnet-install.sh "$work/dotnet-install.sh"
  bash "$work/dotnet-install.sh" --channel "${DOTNET_CHANNEL:-10.0.1xx}" --install-dir "$work/dotnet"
  export DOTNET_ROOT="$work/dotnet"
  export PATH="$DOTNET_ROOT:$PATH"
fi
sdk_version=$(dotnet --version)
[[ $sdk_version == 10.* ]] || die "Expected .NET 10 SDK, got $sdk_version"
log "v2rayN $version / SDK $sdk_version"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
if ((fetch_cache)); then
  [[ -z $cache ]] || die 'Choose --nuget-cache or --cached-nuget, not both'
  log 'Downloading version-matched SIG NuGet cache'
  fetch "https://github.com/autorepobot/v2rayN-SIG-Nuget/releases/download/$version/nuget-cache.tar.xz" "$work/nuget-cache.tar.xz"
  mkdir "$work/cache"
  tar -xJf "$work/nuget-cache.tar.xz" -C "$work/cache"
  cache="$work/cache"
  [[ ! -d $cache/nuget-cache ]] || cache="$cache/nuget-cache"
fi
restore_args=()
if [[ -n $cache ]]; then
  [[ -d $cache ]] || die "NuGet source not found: $cache"
  cache=$(cd "$cache" && pwd -P)
  restore_args+=(--source "$cache" --packages "$work/nuget-packages")
fi

# Resolve official core once for both architectures.
release_path=releases/latest
if [[ -n $sing_ref ]]; then
  [[ $sing_ref =~ ^v?[0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid sing-box release tag'
  release_path="releases/tags/v${sing_ref#v}"
fi
api "https://api.github.com/repos/SagerNet/sing-box/$release_path" > "$work/sing-box.json"
sing_tag=$(jq -er '.tag_name | strings' "$work/sing-box.json")
sing_version=${sing_tag#v}
[[ $sing_version =~ ^[0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid upstream sing-box version'

assert_arch() {
  local actual
  [[ -f $1 ]] || die "Missing binary: $1"
  actual=$(lipo -archs "$1") || die "Not a Mach-O binary: $1"
  [[ $actual == "$2" ]] || die "Architecture mismatch: $1 ($actual, expected $2)"
}

stage_core() {
  local dest=$1 cpu=$2 macho=$3 asset url digest actual unpack core license lib
  asset="sing-box-$sing_version-darwin-$cpu.tar.gz"
  url=$(jq -er --arg name "$asset" '[.assets[] | select(.name == $name)] | if length == 1 then .[0].browser_download_url else error("Missing or ambiguous official asset: " + $name) end' "$work/sing-box.json")
  [[ $url == https://github.com/SagerNet/sing-box/releases/download/* ]] || die 'Unexpected upstream core URL'
  fetch "$url" "$work/$asset"
  digest=$(jq -r --arg name "$asset" '.assets[] | select(.name == $name) | .digest // empty' "$work/sing-box.json")
  if [[ $digest =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
    actual=$(shasum -a 256 "$work/$asset" | awk '{print $1}')
    [[ $actual == "$(printf %s "${BASH_REMATCH[1]}" | tr A-F a-f)" ]] || die "SHA256 mismatch: $asset"
  else
    printf 'WARNING: upstream did not provide SHA256 for %s\n' "$asset" >&2
  fi
  unpack="$work/core-$cpu"
  mkdir -p "$unpack" "$dest"
  tar -xzf "$work/$asset" -C "$unpack"
  core=$(find "$unpack" -type f -name sing-box -print)
  [[ -n $core && $core != *$'\n'* ]] || die "Missing or ambiguous sing-box in $asset"
  assert_arch "$core" "$macho"
  install -m 755 "$core" "$dest/sing-box"
  while IFS= read -r -d '' lib; do
    assert_arch "$lib" "$macho"
    install -m 755 "$lib" "$dest/$(basename "$lib")"
  done < <(find "$(dirname "$core")" -type f -name '*.dylib' -print0)
  license=$(find "$unpack" -type f \( -iname 'LICENSE' -o -iname 'LICENSE.txt' -o -iname 'COPYING' \) -print | sed -n '1p')
  if [[ -n $license ]]; then
    install -m 644 "$license" "$dest/LICENSE.txt"
  else
    die "Upstream license missing in $asset"
  fi
}

# Common data files follow the RHEL and Windows packaging layout.
# Download once, and fail rather than silently shipping incomplete assets.
stage_rules() {
  local dir=$1 f
  mkdir -p "$dir/srss"
  fetch 'https://github.com/Loyalsoldier/V2ray-rules-dat/releases/latest/download/geosite.dat' "$dir/geosite.dat"
  fetch 'https://github.com/Loyalsoldier/V2ray-rules-dat/releases/latest/download/geoip.dat' "$dir/geoip.dat"
  fetch 'https://raw.githubusercontent.com/Loyalsoldier/geoip/release/geoip-only-cn-private.dat' "$dir/geoip-only-cn-private.dat"
  fetch 'https://raw.githubusercontent.com/Loyalsoldier/geoip/release/Country.mmdb' "$dir/Country.mmdb"
  fetch 'https://github.com/MetaCubeX/meta-rules-dat/releases/latest/download/geoip.metadb' "$dir/geoip.metadb"
  for f in geoip-private.srs geoip-cn.srs geoip-facebook.srs geoip-fastly.srs geoip-google.srs geoip-netflix.srs geoip-telegram.srs geoip-twitter.srs; do
    fetch "https://raw.githubusercontent.com/2dust/sing-box-rules/refs/heads/rule-set-geoip/$f" "$dir/srss/$f"
  done
  for f in geosite-cn.srs geosite-gfw.srs geosite-google.srs geosite-greatfire.srs geosite-geolocation-cn.srs geosite-category-ads-all.srs geosite-private.srs; do
    fetch "https://raw.githubusercontent.com/2dust/sing-box-rules/refs/heads/rule-set-geosite/$f" "$dir/srss/$f"
  done
}
log 'Downloading rule assets'
stage_rules "$work/rules"

python3 -m venv "$work/venv"
"$work/venv/bin/python" -m pip install --disable-pip-version-check --quiet 'dmgbuild==1.6.7' 'Pillow>=11,<13'
cat > "$work/background.py" <<'PY'
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont
import sys
out, version, icon = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
W,H = 760,500

def font(n):
    for name in ('/System/Library/Fonts/PingFang.ttc', '/System/Library/Fonts/PingFang SC.ttc', '/System/Library/Fonts/Supplemental/Arial Unicode.ttf', '/System/Library/Fonts/STHeiti Medium.ttc'):
        try:
            return ImageFont.truetype(name,n)
        except OSError:
            pass
    raise SystemExit('Missing font for Chinese, English and French')

def render(s):
    im=Image.new('RGB',(W*s,H*s),'#faf8f8'); d=ImageDraw.Draw(im)
    def box(b): return tuple(round(v*s) for v in b)
    def text(x,y,t,n,c='#292222',anchor=None):
        d.text((x*s,y*s),t,font=font(n*s),fill=c,anchor=anchor)
    logo=Image.open(icon).convert('RGBA').resize((58*s,58*s),Image.Resampling.LANCZOS)
    im.paste(logo,(34*s,26*s),logo)
    text(110,26,'v2rayN',29); text(112,65,'A modern proxy client',14,'#966863')
    text(722,38,'v'+version,15,'#777070','ra')
    d.line(box((34,105,726,105)),fill='#e3dcdc',width=s)
    text(380,125,'将 v2rayN 拖入「应用程序」文件夹',25,anchor='ma')
    text(380,164,'Drag v2rayN to the Applications folder',16,'#625858','ma')
    text(380,190,'Glissez v2rayN dans le dossier Applications',16,'#625858','ma')
    for b in ((46,232,302,442),(458,232,714,442)):
        d.rounded_rectangle(box(b),radius=18*s,fill='#ffffff',outline='#e3dcdc',width=s)
    d.line(box((330,326,422,326)),fill='#966863',width=5*s)
    d.polygon([box((414,314)),box((432,326)),box((414,338))],fill='#966863')
    text(380,464,'v2rayN SIG',13,'#777070','ma')
    return im
render(1).save(out,dpi=(72,72))
render(2).save(out.with_name('background@2x.png'),dpi=(144,144))
PY
cat > "$work/dmg-settings.py" <<'PY'
import os
files = [os.environ['V2RAYN_APP']]
symlinks = {'Applications': '/Applications'}
background = os.environ['V2RAYN_BACKGROUND']
icon = os.environ['V2RAYN_ICON']
format = 'UDZO'
compression_level = 9
window_rect = ((160, 110), (760, 500))
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
default_view = 'icon-view'
include_icon_view_settings = True
arrange_by = None
icon_size = 110
text_size = 13
label_pos = 'bottom'
show_icon_preview = False
icon_locations = {'v2rayN.app': (174, 326), 'Applications': (586, 326)}
PY

# Inspect every native file; managed .NET PE assemblies are expected.
# Raise the declared minimum if a bundled native dependency requires it.
inspect_bundle() {
  python3 - "$1" "$2" "$minimum" <<'PY'
import os, pathlib, re, subprocess, sys
root, arch, baseline = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
def ver(v):
    p = tuple(map(int, v.split('.')))
    return p + (0,) * (3-len(p))
def cmd(*a):
    return subprocess.check_output(a, text=True, stderr=subprocess.STDOUT).strip()
maximum = baseline
for p in root.rglob('*'):
    if not p.is_file() or p.is_symlink(): continue
    desc = cmd('file', '-b', str(p))
    if desc.startswith('ELF'):
        raise SystemExit(f'Unexpected Linux ELF in macOS bundle: {p}')
    if 'Mach-O' not in desc: continue
    if arch not in cmd('lipo', '-archs', str(p)).split():
        raise SystemExit(f'Missing {arch} slice: {p}')
    data = cmd('otool', '-arch', arch, '-l', str(p))
    for chunk in re.split(r'(?m)^Load command \d+\s*$', data):
        if 'cmd LC_BUILD_VERSION' in chunk:
            platform = re.search(r'(?m)^\s*platform\s+(\S+)', chunk)
            if platform and platform.group(1).lower() not in ('macos', '1'):
                raise SystemExit(f'Non-macOS Mach-O: {p}: {platform.group(1)}')
            m = re.search(r'(?m)^\s*minos\s+([\d.]+)', chunk)
        elif 'cmd LC_VERSION_MIN_MACOSX' in chunk:
            m = re.search(r'(?m)^\s*version\s+([\d.]+)', chunk)
        else: continue
        if m and ver(m.group(1)) > ver(maximum):
            maximum = m.group(1)
            print(f'Minimum raised to {maximum}: {p.name}', file=sys.stderr)
print(maximum)
PY
}

build_one() {
  local name=$1 rid macho cpu dir app contents publish helper_out icon effective dmg tmpdmg suffix
  case "$name" in
    x64) rid=osx-x64; macho=x86_64; cpu=amd64; suffix=64 ;;
    arm64) rid=osx-arm64; macho=arm64; cpu=arm64; suffix=arm64 ;;
  esac
  dir="$work/$name"; app="$dir/v2rayN.app"; contents="$app/Contents"
  publish="$contents/MacOS"; helper_out="$dir/helper"
  mkdir -p "$publish" "$contents/Resources" "$helper_out"
  log "Publishing v2rayN $version ($rid)"
  # Arrays can be empty; ${arr[@]+...} is compatible with macOS Bash 3.2 + nounset.
  dotnet restore "$project" -r "$rid" ${restore_args[@]+"${restore_args[@]}"}
  dotnet publish "$project" -c Release -r "$rid" --self-contained true --no-restore \
    -p:PublishSingleFile=false -p:PublishTrimmed=false -p:PublishAot=false \
    -p:PublishReadyToRun=false -o "$publish" ${restore_args[@]+"${restore_args[@]}"}
  dotnet restore "$helper" -r "$rid" ${restore_args[@]+"${restore_args[@]}"}
  dotnet publish "$helper" -c Release -r "$rid" --self-contained true --no-restore \
    -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true \
    -p:PublishTrimmed=false -p:PublishAot=false -p:PublishReadyToRun=false \
    -o "$helper_out" ${restore_args[@]+"${restore_args[@]}"}
  assert_arch "$publish/v2rayN" "$macho"
  assert_arch "$helper_out/AmazTool" "$macho"
  install -m 755 "$helper_out/AmazTool" "$publish/AmazTool"
  chmod 755 "$publish/v2rayN"
  icon="$publish/v2rayN.icns"
  [[ -f $icon ]] || icon="$project_root/v2rayN.Desktop/v2rayN.icns"
  [[ -f $icon ]] || die 'Missing upstream v2rayN.icns'
  ditto "$icon" "$contents/Resources/AppIcon.icns"
  sips -s format png "$contents/Resources/AppIcon.icns" --out "$dir/icon.png" >/dev/null
  ditto "$root/LICENSE" "$publish/LICENSE.txt"
  [[ ! -e $project_root/LICENSE ]] || ditto "$project_root/LICENSE" "$contents/Resources/UPSTREAM-LICENSE.txt"
  printf '%s\n' 'When this file exists, app will not store configs under this folder' > "$publish/NotStoreConfigHere.txt"
  mkdir -p "$publish/bin"
  ditto "$work/rules" "$publish/bin"
  stage_core "$publish/bin/sing_box" "$cpu" "$macho"
  [[ ! -e $publish/bin/xray && ! -e $publish/bin/mihomo ]] || die 'Unexpected bundled core'
  effective=$(inspect_bundle "$app" "$macho")
  python3 - "$contents/Info.plist" "$version" "$effective" <<'PY'
import plistlib, sys
path, version, minimum = sys.argv[1:]
with open(path,'wb') as f:
    plistlib.dump(dict(CFBundleDevelopmentRegion='en', CFBundleLocalizations=['en','zh-Hans','zh-Hant','fa','fr','ru','hu'], CFBundleDisplayName='v2rayN', CFBundleExecutable='v2rayN', CFBundleIconFile='AppIcon.icns', CFBundleIconName='AppIcon', CFBundleIdentifier='2dust.v2rayN', CFBundleName='v2rayN', CFBundlePackageType='APPL', CFBundleShortVersionString=version, CFBundleVersion=version, CSResourcesFileMapped=True, NSHighResolutionCapable=True, LSMinimumSystemVersion=minimum), f)
PY
  plutil -lint "$contents/Info.plist"
  if [[ $(uname -m) == "$macho" ]]; then
    "$publish/bin/sing_box/sing-box" version
  else
    log "Skipping execution of cross-architecture core ($macho)"
  fi
  log "Creating unsigned DMG for $name (declared minimum macOS $effective)"
  "$work/venv/bin/python" "$work/background.py" "$dir/background.png" "$version" "$dir/icon.png"
  tiffutil -cathidpicheck "$dir/background.png" "$dir/background@2x.png" -out "$dir/background.tiff"
  dmg="$output/v2rayN-osx-$suffix.dmg"
  tmpdmg="$dir/package.dmg"
  V2RAYN_APP="$app" V2RAYN_BACKGROUND="$dir/background.tiff" V2RAYN_ICON="$contents/Resources/AppIcon.icns" \
    "$work/venv/bin/dmgbuild" -s "$work/dmg-settings.py" 'v2rayN Installer' "$tmpdmg"
  hdiutil verify "$tmpdmg" >/dev/null
  [[ -s $tmpdmg ]] || die 'Empty DMG'
  mv -f "$tmpdmg" "$dmg"
  printf 'Created: %s\n' "$dmg"
}
for target in "${targets[@]}"; do build_one "$target"; done
