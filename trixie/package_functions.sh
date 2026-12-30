# AeroJudge release package functions for Trixie, shared by judge_setup.sh and
# judge_update.sh. Loaded by them, never run by itself.
#
# The caller defines as_judge, fetch, fail, note and sha256_of, and sets WORK, DOWNLOADS,
# VOLUME_DIR and AUDIO_HELPER. KIND is app, figures or volume, and names the folders
# $DOWNLOADS/KIND and $WORK/KIND.

# check_metadata COMPONENT DIRECTORY TAG ZIP NEED BOARD
# 0: accepted. 10: valid, but not for this device. Anything else: not trustworthy.
# NEED and BOARD are the OS and board for volume. For figures, NEED is the list of figure
# formats the app reads. The app passes both empty.
check_metadata() {
    python3 -I - "$@" <<'PY'
import hashlib, json, re, sys
from pathlib import Path
component, folder, tag, archive, need, board = sys.argv[1:]
folder = Path(folder)
sums = {}
for line in (folder / 'SHA256SUMS').read_text().splitlines():
    match = re.fullmatch(r'([0-9a-f]{64}) [ *](\S+)', line)
    if not match or match[2] in sums:
        sys.exit('SHA256SUMS is unreadable')
    sums[match[2]] = match[1]
if set(sums) != {archive, 'package.json'}:
    sys.exit('SHA256SUMS does not list exactly %s and package.json' % archive)
data = (folder / 'package.json').read_bytes()
if hashlib.sha256(data).hexdigest() != sums['package.json']:
    sys.exit('package.json does not match SHA256SUMS')
try:
    package = json.loads(data)
except ValueError:
    sys.exit('package.json is not valid JSON')
header = package.get('header') if isinstance(package, dict) else None
limits = package.get('compatibility') if isinstance(package, dict) else None
if not isinstance(header, dict) or not isinstance(limits, dict):
    sys.exit('package.json has no header and compatibility')
contract = header.get('packageContractVersion')
if not isinstance(contract, str) or not re.fullmatch(r'1\.(0|[1-9]\d*)', contract):
    sys.exit('package.json contract version is not supported')
if header.get('component') != component:
    sys.exit('package.json is for another component')
if 'v%s' % header.get('version') != tag:
    sys.exit('package.json version does not match %s' % tag)

def value_list(key, kind):
    value = limits.get(key)
    if not isinstance(value, list) or not value or not all(type(v) is kind and v for v in value):
        sys.exit('package.json has no usable %s list' % key)
    return value

if component == 'device-volume-svc':
    systems, boards = value_list('supportedOs', str), value_list('supportedBoardRevisions', str)
    suitable = need in systems and board in boards
elif component == 'device-figures-pkg':
    if type(limits.get('figureFormat')) is not int:
        sys.exit('package.json has no usable figureFormat')
    suitable = str(limits['figureFormat']) in need.split()
else:
    suitable = bool(value_list('supportedFigureFormats', int))
if not suitable:
    sys.exit(10)
PY
}

# check_archive DIRECTORY ZIP ROOT [REQUIRED-MEMBER...]
# With members given, the archive must hold exactly those files.
# An empty ROOT means judge.jar, which has no single root folder.
check_archive() {
    python3 -I - "$@" <<'PY'
import hashlib, stat, sys, zipfile
from pathlib import Path
folder, name, root = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
members = set(sys.argv[4:])
digest = hashlib.sha256((folder / name).read_bytes()).hexdigest()
if digest not in [line.split()[0] for line in (folder / 'SHA256SUMS').read_text().splitlines() if line.endswith(name)]:
    sys.exit('%s does not match SHA256SUMS' % name)
try:
    archive = zipfile.ZipFile(folder / name)
except zipfile.BadZipFile:
    sys.exit('%s is not a readable ZIP' % name)
seen, files = set(), set()
for item in archive.infolist():
    # orig_filename still shows a backslash or NUL that Python would tidy away.
    path = item.orig_filename.rstrip('/')
    parts = path.split('/')
    if '\\' in path or '\0' in path or (root and parts[0] != root) or any(p in ('', '.', '..') for p in parts):
        sys.exit('unsafe or unexpected path in %s: %r' % (name, path))
    if path in seen:
        sys.exit('duplicate path in %s: %s' % (name, path))
    seen.add(path)
    kind = stat.S_IFMT(item.external_attr >> 16)
    if kind not in (0, stat.S_IFREG, stat.S_IFDIR):
        sys.exit('link or special file in %s: %s' % (name, path))
    if not item.is_dir():
        files.add('/'.join(parts[1:] if root else parts))
if members and files != members:
    sys.exit('%s has missing or unexpected files: %s' % (name, ' '.join(sorted(files ^ members))))
inside = 'package.json' if root else 'BOOT-INF/classes/package.json'
if inside not in files or archive.read(root + '/' + inside if root else inside) != (folder / 'package.json').read_bytes():
    sys.exit('package.json inside %s differs from the separate copy' % name)
if archive.testzip():
    sys.exit('%s has a damaged file' % name)
PY
}

# read_releases FILE ASSET...
# Prints "tag url url ..." for each stable release in a GitHub release or release list.
read_releases() {
    as_judge python3 -I - "$@" <<'PY'
import json, re, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
for release in data if isinstance(data, list) else [data]:
    tag = release['tag_name']
    if release['draft'] or release['prerelease'] or not re.fullmatch(r'v(0|[1-9]\d*)\.(0|[1-9]\d*)', tag):
        continue
    urls = {asset['name']: asset['browser_download_url'] for asset in release['assets']}
    print(tag, *(urls.get(name, '-') for name in sys.argv[2:]))
PY
}

# list_packages KIND ZIP URL
# Writes "tag source source source" lines to $WORK/KIND.list. A source is a local file or
# an address. Transferred packages, when present, are the only candidates. A caller that
# sets PACKAGES_DIR uses only that folder, and a KIND with no folder there has no releases.
list_packages() {
    local kind=$1 archive=$2 url=$3 local_dir=${PACKAGES_DIR:-$WORK/trixie/packages}/$1 list=$WORK/$1.list
    local dir tag page=0 next name
    : > "$list"
    if [ -d "$local_dir" ]; then
        for dir in "$local_dir"/*; do
            tag=${dir##*/}
            [[ $tag =~ ^v(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$ ]] || fail "transferred $kind package folder has an invalid name: $tag"
            for name in package.json SHA256SUMS "$archive"; do
                [ -f "$dir/$name" ] || fail "transferred $kind package $tag is missing $name"
            done
            echo "$tag $dir/package.json $dir/SHA256SUMS $dir/$archive" >> "$list"
        done
        note "Using the transferred $kind packages"
        return 0
    fi
    [ -z "${PACKAGES_DIR:-}" ] || return 0
    while [ -n "$url" ]; do
        page=$((page + 1))
        fetch "$url" "$DOWNLOADS/$kind-$page.json" "$DOWNLOADS/$kind-$page.headers" \
            || fail "could not fetch the $kind release list"
        read_releases "$DOWNLOADS/$kind-$page.json" package.json SHA256SUMS "$archive" >> "$list" \
            || fail "the $kind release list is unreadable"
        next=$(sed -nE 's/^[Ll]ink:.*<([^>]*)>; *rel="next".*/\1/p' "$DOWNLOADS/$kind-$page.headers")
        [[ -z $next || $next = https://api.github.com/* ]] || fail "the $kind release list has an unexpected next page"
        url=$next
    done
}

# get_package_file KIND TAG SOURCE NAME
get_package_file() {
    local kind=$1 tag=$2 source=$3 name=$4 target=$DOWNLOADS/$1/$2/$4
    as_judge mkdir -p "$DOWNLOADS/$kind/$tag"
    case "$source" in
        /*) as_judge tee "$target" < "$source" >/dev/null || fail "could not copy $kind $tag $name" ;;
        https://*) fetch "$source" "$target" "$DOWNLOADS/headers" || fail "could not download $kind $tag $name" ;;
        *) fail "$kind release $tag does not publish $name" ;;
    esac
}

# Prints a tag such as v27.1 as one number, so that v27.10 is newer than v27.9.
tag_number() {
    local version=${1#v}
    echo $((${version%.*} * 1000000 + ${version#*.}))
}

# choose_package KIND COMPONENT ZIP INSTALLED NEED BOARD
# Takes the newest release in $WORK/KIND.list that suits this device and is newer than
# INSTALLED, or any release when INSTALLED is empty. Writes its line to $WORK/KIND.chosen.
# 0: chosen. 10: none. A release that cannot be fetched or trusted ends in fail.
choose_package() {
    local kind=$1 component=$2 archive=$3 installed=$4 need=$5 board=$6
    local tag metadata sums source oldest status
    # Earlier volume and figures releases predate this package format and are for Bullseye.
    case "$kind" in
        volume) oldest=v3.0 ;;
        figures) oldest=v2027.1 ;;
        *) oldest=v0.0 ;;
    esac
    while read -r tag metadata sums source <&3; do
        [ "$(tag_number "$tag")" -ge "$(tag_number "$oldest")" ] || break
        [ -z "$installed" ] || [ "$(tag_number "$tag")" -gt "$(tag_number "$installed")" ] || break
        get_package_file "$kind" "$tag" "$metadata" package.json
        get_package_file "$kind" "$tag" "$sums" SHA256SUMS
        status=0
        as_judge_check check_metadata "$component" "$DOWNLOADS/$kind/$tag" "$tag" "$archive" "$need" "$board" || status=$?
        case "$status" in
            0) echo "$tag $metadata $sums $source" > "$WORK/$kind.chosen" || fail "could not record $kind $tag"
               return 0 ;;
            10) note "The $kind release $tag is not for this device" ;;
            *) fail "$kind $tag has metadata that cannot be trusted. An older release was not used in its place." ;;
        esac
    done 3< <(sort -t. -k1.2,1nr -k2,2nr "$WORK/$kind.list")
    return 10
}

# protect_package KIND COMPONENT TAG ZIP ROOT NEED BOARD [REQUIRED-MEMBER...]
# Copies a checked package into root's directory and checks the copy, because judge could
# have changed the original in between.
protect_package() {
    local kind=$1 component=$2 tag=$3 archive=$4 root=$5 need=$6 board=$7 name
    shift 7
    local from=$DOWNLOADS/$kind/$tag to=$WORK/$kind
    as_judge_check check_archive "$from" "$archive" "$root" "$@" || fail "$kind $tag was rejected"
    mkdir "$to"
    for name in package.json SHA256SUMS "$archive"; do
        cp -- "$from/$name" "$to/$name" || fail "could not stage $kind $tag"
    done
    check_metadata "$component" "$to" "$tag" "$archive" "$need" "$board" || fail "$kind $tag changed while being staged"
    (cd "$to" && sha256sum --check --strict --quiet SHA256SUMS) || fail "$kind $tag changed while being staged"
    note "Selected $kind $tag, $archive SHA-256 $(sha256_of "$to/$archive")"
}

# Runs one of the check functions above as judge.
as_judge_check() {
    as_judge bash -c "$(declare -f "$1"); \"\$@\"" check "$@"
}

# package_value FILE KEY   Prints one value from header or compatibility, a list as words.
package_value() {
    python3 -I - "$@" <<'PY'
import json, sys
package = json.load(open(sys.argv[1], encoding='utf-8'))
value = {**package['header'], **package['compatibility']}[sys.argv[2]]
print(*(value if isinstance(value, list) else [value]))
PY
}

# Unpacks $WORK/figures/figures.zip in place, ready to be moved to the application folder.
unpack_figures() {
    local to=$WORK/figures
    unzip -q "$to/figures.zip" -d "$to" \
        && find "$to/figures" -type d -exec chmod 0755 {} + \
        && find "$to/figures" -type f -exec chmod 0644 {} + \
        && chown -R judge:judge "$to/figures"
}

# install_volume_files FROM   FROM holds the seven files under their package names.
install_volume_files() {
    local from=$1
    install -d -o root -g root -m 0755 "$VOLUME_DIR" \
        && install -o root -g root -m 0755 "$from/volume.py" "$VOLUME_DIR/" \
        && install -o root -g root -m 0644 "$from/tone-up.wav" "$from/tone-down.wav" "$from/package.json" "$VOLUME_DIR/" \
        && install -o root -g root -m 0755 "$from/audio_hardware.sh" "$AUDIO_HELPER" \
        && install -o root -g root -m 0644 "$from/audio-hardware.service" "$from/volume.service" /etc/systemd/system/
}
