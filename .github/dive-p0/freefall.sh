#!/bin/bash
set -euo pipefail
umask 077
pin=67d375713405aab12cea4bc5eadab121d822af71
[[ $# == 2 && "$1" == /* && "$2" =~ ^[0-9a-f]{64}$ && "$(uname -m)" == arm64 ]]
py="${RUNNER_TOOL_CACHE:?}/Python/3.12.10/arm64/bin/python3.12"
[[ -x "$py" ]]
dev=/Applications/Xcode_27.0.app/Contents/Developer
DEVELOPER_DIR="$dev" /usr/bin/xcodebuild -version | /usr/bin/grep -Fx 'Build version 27A266a'
DEVELOPER_DIR="$dev" /usr/bin/xcrun --sdk macosx27.0 --show-sdk-path >/dev/null
work=$(/usr/bin/mktemp -d "${RUNNER_TEMP:?}/dive-freefall.XXXXXXXX")
# This dedicated runner is disposable. Leave mounted Xcode assets in HOME intact.
trap '/bin/rm -rf -- "$work/source" "$work/wheels" "$work/tools" || true' EXIT
/bin/mkdir "$work/source" "$work/home" "$work/tmp" "$work/wheels" "$work/tools"
export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
/usr/bin/git -C "$work/source" init --quiet
/usr/bin/git -C "$work/source" fetch --quiet --no-tags --depth=1 https://github.com/walidboulanouar/freefall.git "$pin"
/usr/bin/git -C "$work/source" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
[[ "$(/usr/bin/git -C "$work/source" rev-parse HEAD)" == "$pin" ]]
[[ -z "$(/usr/bin/git -C "$work/source" status --porcelain)" ]]
"$py" -I -B - "$1" "$2" "$work/wheels" "$pin" <<'PY'
import hashlib,json,pathlib,platform,re,signal,sys,urllib.parse,urllib.request
assert platform.machine()=='arm64' and platform.python_version()=='3.12.10' and platform.mac_ver()[0].split('.')[:2]==['27','0']
def expired(*_): raise TimeoutError('wheel staging deadline')
signal.signal(signal.SIGALRM,expired); signal.alarm(120)
manifest=pathlib.Path(sys.argv[1]); assert manifest.stat().st_size<=128_000
raw=manifest.read_bytes(); assert hashlib.sha256(raw).hexdigest()==sys.argv[2]
m=json.loads(raw); w=pathlib.Path(sys.argv[3]); assert m['commit']==sys.argv[4] and m['metadata_only'] is True and m['target']=={'python':'3.12.10','platform':'macos-arm64','macos':'27.0'}
rows=m['wheels']; assert len(rows)==m['count']==54 and len({r['filename'] for r in rows})==len({r['package'] for r in rows})==54
assert all(type(r['size']) is int and 0<r['size']<=60_000_000 for r in rows)
assert sum(r['size'] for r in rows)==m['compressed_bytes']<=60_000_000
class NoRedirect(urllib.request.HTTPRedirectHandler):
 def redirect_request(self,*args,**kwargs): return None
op=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
for row in rows:
 name=row['filename']; assert re.fullmatch(r'[A-Za-z0-9_.+!-]+\.whl',name) and re.fullmatch(r'[0-9a-f]{64}',row['sha256'])
 u=urllib.parse.urlsplit(row['url']); assert (u.scheme,u.netloc,urllib.parse.unquote(u.path.rsplit('/',1)[-1]),u.query,u.fragment)==('https','files.pythonhosted.org',name,'','')
 left=row['size']; h=hashlib.sha256()
 with op.open(row['url'],timeout=10) as r,(w/name).open('xb') as out:
  assert r.status==200 and r.geturl()==row['url'] and r.headers['Content-Length']==str(left)
  while left:
   b=r.read(min(left,131072)); assert b; left-=len(b); out.write(b); h.update(b)
  assert not r.read(1) and h.hexdigest()==row['sha256']
signal.alarm(0)
print('54 checksum-verified offline wheels staged.')
PY
cd "$work/source"
# SwiftPM cannot initialize a nested sandbox under the outer network-deny policy.
# Route only the exact stock bundle.sh build calls through this job-local shim.
cat > "$work/tools/swift" <<'SWIFT_SHIM'
#!/bin/bash
set -euo pipefail
swift=/Applications/Xcode_27.0.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift
if [[ $# == 1 && "$1" == --version ]]; then exec "$swift" --version; fi
[[ "${1-} ${2-} ${3-}" == 'build -c release' ]] || exit 64
case "${4-}:${5-}:$#" in
  --product:FreefallApp:5|--product:FixtureApp:5|--product:freefall-client:5|--show-bin-path::4) ;;
  *) exit 64 ;;
esac
shift
exec "$swift" build --disable-sandbox "$@"
SWIFT_SHIM
/bin/chmod 700 "$work/tools/swift"
build_path="$work/tools:${py%/*}:/usr/bin:/bin:/usr/sbin:/sbin"
if PATH="$build_path" command -v uv >/dev/null; then echo 'Unexpected uv: refusing alternate installer path'; exit 1; fi
/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)' /usr/bin/env -i PATH="$build_path" HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp" DEVELOPER_DIR="$dev" PIP_CONFIG_FILE=/dev/null PIP_NO_INDEX=1 PIP_FIND_LINKS="$work/wheels" PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_CACHE_DIR=1 /usr/bin/make app-adhoc
for bin in app/build/Freefall.app app/build/FixtureApp.app app/build/freefall-client; do /usr/bin/codesign --verify --strict "$bin"; done
/usr/bin/plutil -lint app/build/Freefall.app/Contents/Info.plist app/build/FixtureApp.app/Contents/Info.plist
[[ -f "$work/home/Library/Application Support/Freefall/brain.json" && -z "$(/usr/bin/git status --porcelain=v1 --untracked-files=no)" ]]
echo 'FreeFall pinned P0 app, fixture and client verified without launching the app.'
