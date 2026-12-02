#!/usr/bin/env bash
# Does a running Voxt lose the microphone when an update replaces its bundle?
#
# On a disposable GitHub Actions macOS runner: builds two versions of Voxt with the microphone probe
# (-tags micprobe, Voxt/mic_probe.go), signs both with one self-signed identity and the same designated
# requirement (as one team's releases are), installs the old one in /Applications, grants it the
# microphone (repro/tcc-grant.sh), and records from the running app before and after the updater's
# swap (MyGo's swapBundle, Voxt/third_party/mygo/updater.go), then after a restart. Two controls: the
# same swap keeping the old bundle on disk, and no update at all. Every request leaves its evidence
# (the probe's answer, codesign of the running processes and of the bundle, the TCC log) in OUT.
#
#   repro/mac-mic-after-update.sh --out DIR [--assert]
set -uo pipefail

[[ "$(uname -s)" == Darwin ]] || { echo "run it on a macOS runner" >&2; exit 2; }
[[ "${1:-}" == --out && -n "${2:-}" && ( $# == 2 || ( $# == 3 && $3 == --assert ) ) ]] || { echo "usage: $0 --out DIR [--assert]" >&2; exit 2; }
ASSERT=${3:-}
mkdir -p "$2" || exit 1
OUT="$(cd "$2" && pwd)"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VOXT="$ROOT/Voxt"
ID=dev.hehehai.voxtnew
TEAM=Q7TESTTEAM
OLD_V=2.1.6 NEW_V=2.1.7
APP=/Applications/Voxt.app
# The runner's own architecture: arm64, or x86_64 on an Intel runner (Go and MyGo call it amd64).
ARCH="$(uname -m)"
GOARCH=arm64
[[ "$ARCH" == x86_64 ]] && GOARCH=amd64
WORK="$(mktemp -d)"
KC="$WORK/repro.keychain-db"
PASS="repro-$$"
PROBE_PID="" PROBE_DIR="" SERVER_PID=""
read -r -a SEARCH <<<"$(security list-keychains -d user | tr -d '"' | xargs)"

note() { echo "== $*" | tee -a "$OUT/steps.txt"; }

cleanup() {
  [[ -n "$PROBE_DIR" ]] && probe_quit
  if [[ -n "$SERVER_PID" ]]; then kill "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null; fi
  cp "$WORK/mygo.json" "$VOXT/mygo.json" 2>/dev/null
  cp "$WORK/Info.plist" "$VOXT/helper/Support/Info.plist" 2>/dev/null
  security list-keychains -d user -s "${SEARCH[@]}"
  security delete-keychain "$KC" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
cp "$VOXT/mygo.json" "$WORK/mygo.json"
cp "$VOXT/helper/Support/Info.plist" "$WORK/Info.plist"

note "environment"
{
  sw_vers; uname -a; echo "build: darwin/$GOARCH"; csrutil status; xcodebuild -version; go version; openssl version; /usr/bin/openssl version
} >"$OUT/env.txt" 2>&1

note "a self-signed code signing identity, team $TEAM"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Voxt Repro Code Signing/OU=$TEAM" \
  -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:false" -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null || exit 1
# Apple's LibreSSL with SHA1/3DES: a PKCS#12 format security import reads, whatever openssl the image puts on PATH.
/usr/bin/openssl pkcs12 -export -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -out "$WORK/id.p12" -passout "pass:$PASS" || exit 1
security create-keychain -p "$PASS" "$KC"
security set-keychain-settings -lut 7200 "$KC"
security unlock-keychain -p "$PASS" "$KC"
security import "$WORK/id.p12" -k "$KC" -P "$PASS" -T /usr/bin/codesign >/dev/null || exit 1
security set-key-partition-list -S apple-tool:,apple: -s -k "$PASS" "$KC" >/dev/null
security list-keychains -d user -s "$KC" "${SEARCH[@]}"
IDENTITY="$(security find-identity -p codesigning "$KC" | sed -nE 's/^ *[0-9]+\) ([0-9A-F]{40}) .*/\1/p' | head -1)"
[[ -n "$IDENTITY" ]] || { echo "no signing identity" >&2; exit 1; }
note "prepare the signed loopback feed"
mkdir -p "$WORK/feed" "$WORK/keys" || exit 1
(cd "$VOXT" && go build -o "$WORK/update-server" ./scripts/update-server && go tool mygo keygen -o "$WORK/keys" >/dev/null) || exit 1
"$WORK/update-server" -dir "$WORK/feed" -cert "$WORK/feed-cert.pem" -url "$WORK/feed-url.txt" >"$OUT/feed-server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 50); do [[ -s "$WORK/feed-url.txt" ]] && break; sleep 0.1; done
[[ -s "$WORK/feed-url.txt" ]] || { echo 'feed server did not start' >&2; exit 1; }
SITE=$(cat "$WORK/feed-url.txt")

# build VERSION: the helper, then the signed app and update archive.
build() (
    set -e
    local v="$1" bin
    cd "$VOXT"
    jq --arg v "$v" --arg key "$(cat "$WORK/keys/mygo-update.pub")" --arg url "$SITE" \
      '.version = $v | .updates = {publicKey: $key, url: $url, deltas: 0}' "$WORK/mygo.json" >mygo.json
    cp "$WORK/Info.plist" helper/Support/Info.plist
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $v" helper/Support/Info.plist
    # SwiftPM does not relink when only the embedded Info.plist changed: remove the binary first.
    bin="$(cd helper && swift build -c release --arch "$ARCH" --show-bin-path)/voxtnew-helper"
    rm -f "$bin"
    (cd helper && swift build -c release --arch "$ARCH")
    grep -a -A1 '<key>CFBundleShortVersionString</key>' "$bin" | grep -q "<string>$v</string>" ||
      { echo "the helper was not linked with version $v"; exit 1; }
    mkdir -p "resources/darwin-$GOARCH/helper"
    cp -f "$bin" "resources/darwin-$GOARCH/helper/voxtnew-helper"
    GOFLAGS="${GOFLAGS:-} -tags=micprobe" MYGO_UPDATER_PRIVATE_KEY="$(<"$WORK/keys/mygo-update.key")" \
      go tool mygo build -platform "darwin/$GOARCH" -skip-dmg -sign "$IDENTITY" -o "$WORK/out-$v"
)

for v in "$OLD_V" "$NEW_V"; do
  note "build and sign $v"
  build "$v" >"$OUT/build-$v.log" 2>&1
  if [[ $? != 0 ]]; then tail -40 "$OUT/build-$v.log" >&2; exit 1; fi
  dir="$WORK/out-$v/darwin-$GOARCH"
  app="$dir/Voxt.app"
  manifest="update-darwin-$GOARCH.json"
  [[ -s "$dir/$manifest" ]] || { echo "missing update manifest: $dir/$manifest" >&2; exit 1; }
  {
    codesign -dvvv "$app" 2>&1
    codesign -d -r- "$app" 2>&1
    codesign --verify --deep --strict -vvv "$app" 2>&1
    rc=$?; echo "verify exit $rc"; [[ $rc == 0 ]] || exit 1
  } >"$OUT/codesign-$v.txt"
done
OLD="$WORK/out-$OLD_V/darwin-$GOARCH/Voxt.app" NEW="$dir/Voxt.app"
find "$dir" -mindepth 1 -maxdepth 1 -type f -exec cp {} "$WORK/feed/" \; || exit 1
jq . "$WORK/feed/$manifest" >"$OUT/feed-manifest.json" || exit 1
{
  for v in "$OLD_V" "$NEW_V"; do
    echo "$v: $(grep -m1 '^CDHash=' "$OUT/codesign-$v.txt") $(grep -m1 '^designated' "$OUT/codesign-$v.txt")"
  done
  old_req=$(grep -m1 '^designated' "$OUT/codesign-$OLD_V.txt")
  new_req=$(grep -m1 '^designated' "$OUT/codesign-$NEW_V.txt")
  if [[ -n "$old_req" && "$old_req" == "$new_req" ]]; then echo 'designated requirements equal: yes';
  else echo 'designated requirements equal: no'; exit 1; fi
} | tee "$OUT/versions.txt" || exit 1

note "a virtual microphone (BlackHole)"
{
  HOMEBREW_NO_AUTO_UPDATE=1 brew install --cask blackhole-2ch
  HOMEBREW_NO_AUTO_UPDATE=1 brew install switchaudio-osx
  sudo killall coreaudiod
  for _ in $(seq 30); do
    SwitchAudioSource -a -t input 2>/dev/null | grep -q BlackHole && break
    sleep 1
  done
  SwitchAudioSource -t input -s "BlackHole 2ch"
  SwitchAudioSource -a -t input
  echo "current input: $(SwitchAudioSource -c -t input)"
  system_profiler SPAudioDataType
} >"$OUT/audio.txt" 2>&1 || echo "virtual microphone: see audio.txt" | tee -a "$OUT/steps.txt"

install_old() {
  sudo rm -rf "$APP" /Applications/.Voxt.app.*
  ditto "$OLD" "$APP"
}

# launch: the installed app through LaunchServices, as a user starts it; sets PROBE_PID.
launch() {
  PROBE_DIR="$(mktemp -d "$WORK/probe-XXXXXX")"
  open -n --env "SSL_CERT_FILE=$WORK/feed-cert.pem" "$APP" --args --mic-probe "$PROBE_DIR"
  for _ in $(seq 600); do
    [[ -s "$PROBE_DIR/ready.json" ]] && break
    sleep 0.1
  done
  if [[ ! -s "$PROBE_DIR/ready.json" ]]; then
    echo "the probe did not start" | tee -a "$OUT/steps.txt"
    cat "$PROBE_DIR/probe.log" >>"$OUT/steps.txt" 2>/dev/null
    return 1
  fi
  PROBE_PID="$(jq -r .pid "$PROBE_DIR/ready.json")"
  echo "launched pid $PROBE_PID: $(jq -c . "$PROBE_DIR/ready.json")" | tee -a "$OUT/steps.txt"
}

# request SCENARIO N LABEL REQ: the running probe answers its request REQ (one recording); the evidence goes to OUT/SCENARIO.
request() {
  local sc="$1" n="$2" label="$3" ev="$OUT/$1" req="$4" kind="${5:-}" ticks=600 since res hpid
  since="$(date '+%Y-%m-%d %H:%M:%S')"
  mkdir -p "$ev"
  sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" \
    "SELECT service, client, auth_value, length(csreq) FROM access WHERE client = '$ID';" >"$ev/$n-tcc-row.txt" 2>&1
  if [[ "$kind" == update ]]; then
    printf 'update\n' >"$PROBE_DIR/req.tmp" && mv "$PROBE_DIR/req.tmp" "$PROBE_DIR/req-$req" || exit 1
    ticks=3000
  else
    touch "$PROBE_DIR/req-$req"
  fi
  res="$PROBE_DIR/res-$req.json"
  for _ in $(seq "$ticks"); do
    [[ -s "$res" ]] && break
    sleep 0.1
  done
  if [[ -s "$res" ]]; then
    jq --arg label "$label" --argjson n "$n" '. + {label: $label, n: $n}' "$res" >"$ev/$n-result.json"
  else
    jq -n --arg label "$label" --argjson n "$n" '{n: $n, label: $label, captureOK: false, errMessage: "no answer from the probe"}' >"$ev/$n-result.json"
  fi
  hpid="$(jq -r '.helperPID // 0' "$ev/$n-result.json")"
  {
    echo "--- app pid $PROBE_PID: codesign -dvvv"; codesign -dvvv "$PROBE_PID" 2>&1
    echo "--- app pid $PROBE_PID: codesign --verify"; codesign --verify -vvvv "$PROBE_PID" 2>&1; echo "exit $?"
    if [[ "$hpid" != 0 ]]; then
      echo "--- helper pid $hpid: codesign -dvvv"; codesign -dvvv "$hpid" 2>&1
      echo "--- helper pid $hpid: codesign --verify"; codesign --verify -vvvv "$hpid" 2>&1; echo "exit $?"
    fi
    echo "--- $APP on disk"; codesign --verify --deep --strict -vvv "$APP" 2>&1; echo "exit $?"
    echo "--- processes"; ps -o pid,ppid,comm -p "$PROBE_PID${hpid:+,$hpid}"
    echo "--- mapped executables"; lsof -p "$PROBE_PID" 2>/dev/null | grep ' txt ' | head -20
  } >"$ev/$n-codesign.txt" 2>&1
  codesign --verify -vvvv "$PROBE_PID" >/dev/null 2>"$ev/$n-app-verify.txt"
  echo "exit $?" >>"$ev/$n-app-verify.txt"
  sleep 2 # let the log catch up
  log show --start "$since" --info --debug --style compact --predicate \
    'subsystem == "com.apple.TCC" OR process == "tccd" OR process == "Voxt" OR process == "voxtnew-helper" OR subsystem == "com.apple.securityd" OR process == "amfid"' \
    2>&1 | head -20000 >"$ev/$n-log.txt"
  grep -E "$ID|\[$PROBE_PID[]:]${hpid:+|\[$hpid[]:]}" "$ev/$n-log.txt" | head -400 >"$ev/$n-log-voxt.txt"
  echo "$sc #$n $label: $(jq -c '{captureOK, errCode, errMessage, stale, version, diskVersion, frames}' "$ev/$n-result.json")" | tee -a "$OUT/steps.txt"
}

# swap_like_updater NEW_APP: what MyGo's installUpdate and swapBundle do to the running app's bundle.
swap_like_updater() {
  local tmp old="/Applications/.Voxt.app.old-$PROBE_PID"
  tmp="$(mktemp -d /Applications/.Voxt.app.update-XXXXXX)" # os.MkdirTemp(filepath.Dir(target), "."+base+".update-")
  ditto "$1" "$tmp/app/Voxt.app"                          # update.ExtractArchive / ApplyDelta into work/app
  mv "$APP" "$old"                                         # os.Rename(target, old)
  mv "$tmp/app/Voxt.app" "$APP"                            # os.Rename(new, target)
  [[ "${KEEP_OLD:-0}" == 1 ]] || rm -rf "$old"             # os.RemoveAll(old)
  rm -rf "$tmp"                                            # defer os.RemoveAll(work)
  echo "swapped $APP (old bundle $([[ "${KEEP_OLD:-0}" == 1 ]] && echo kept || echo removed))" | tee -a "$OUT/steps.txt"
}

probe_quit() {
  touch "$PROBE_DIR/quit"
  for _ in $(seq 100); do
    kill -0 "$PROBE_PID" 2>/dev/null || break
    sleep 0.1
  done
  kill "$PROBE_PID" 2>/dev/null
  PROBE_DIR="" PROBE_PID=""
}

note "install $OLD_V and grant it the microphone"
install_old
"$ROOT/repro/tcc-grant.sh" "$APP" "$ID" "$OUT/tcc-grant.txt" || echo "the grant failed: see tcc-grant.txt" | tee -a "$OUT/steps.txt"

note "A: update-while-running"
if launch; then
  request update-while-running 1 "baseline" 1
  request update-while-running 2 "after update (real updater)" 2 update
  ls -la /Applications | grep -i voxt >"$OUT/update-while-running/2-applications.txt"
  sleep 65
  request update-while-running 3 "after update +65 s" 3
  probe_quit
fi
if launch; then
  request update-while-running 4 "after restart" 1
  probe_quit
fi
sudo rm -rf /Applications/.Voxt.app.*

note "B: update-keep-old-bundle"
install_old
if launch; then
  request update-keep-old-bundle 1 "baseline" 1
  KEEP_OLD=1 swap_like_updater "$NEW"
  sleep 2
  request update-keep-old-bundle 2 "after update, old bundle kept" 2
  probe_quit
fi
sudo rm -rf /Applications/.Voxt.app.old-*

note "C: no-update"
install_old
if launch; then
  request no-update 1 "baseline" 1
  sleep 2
  request no-update 2 "no update" 2
  probe_quit
fi

note "summary"
python3 -I - "$OUT" "$NEW_V" "$ASSERT" <<'EOF'
import json, pathlib, sys
out = pathlib.Path(sys.argv[1])
summary = {}
for sc in ("update-while-running", "update-keep-old-bundle", "no-update"):
    rows = []
    for f in sorted((out / sc).glob("*-result.json"), key=lambda p: int(p.name.split("-")[0])):
        r = json.loads(f.read_text())
        mic = None
        if isinstance(r.get("permissions"), dict):
            mic = r["permissions"].get("microphone")
        verify = (out / sc / f"{r['n']}-app-verify.txt").read_text().splitlines()
        rows.append({k: r.get(k) for k in ("n", "label", "captureOK", "errCode", "errMessage", "stale", "frames", "version", "diskVersion",
                                            "updateFound", "updateCheckErr", "updateInstallErr", "updaterEnabled")}
                    | {"microphone": mic, "appVerify": verify[-1] if verify else "", "appVerifyFirst": verify[0] if verify else ""})
    summary[sc] = rows
(out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
lines = ["| scenario | # | when | version (disk) | update found | install error | microphone | recorded | error | running app's signature |", "|---|---|---|---|---|---|---|---|---|---|"]
for sc, rows in summary.items():
    for r in rows:
        lines.append(f"| {sc} | {r['n']} | {r['label']} | {r['version']} ({r['diskVersion']}) | {r['updateFound'] or ''} | {r['updateInstallErr'] or ''} | {r['microphone']} | "
                     f"{'yes, %s frames' % r['frames'] if r['captureOK'] else 'no'} | {r['errCode'] or ''} {r['errMessage'] or ''} | "
                     f"{r['appVerifyFirst']} ({r['appVerify']}) |")
new = sys.argv[2]
checks = [("update-while-running", 1, "captureOK", True),
          ("update-while-running", 2, "updateFound", new), ("update-while-running", 2, "updateInstallErr", ""),
          ("update-while-running", 2, "diskVersion", new), ("update-while-running", 2, "captureOK", True),
          ("update-while-running", 3, "captureOK", True),
          ("update-while-running", 4, "captureOK", True), ("update-while-running", 4, "version", new),
          ("no-update", 1, "captureOK", True), ("no-update", 2, "captureOK", True)]
results = {(sc, r['n']): r for sc, rows in summary.items() for r in rows}
failures = []
for sc, n, key, expected in checks:
    actual = results.get((sc, n), {}).get(key)
    if actual != expected:
        failures.append(f"- {sc} #{n}: expected `{key}` = `{expected!r}`, got `{actual!r}`")
lines += ["", "### Verdict", "", *(failures or ["All regression checks passed."])]
(out / "summary.md").write_text("\n".join(lines) + "\n")
print("\n".join(lines))
sys.exit(1 if failures and sys.argv[3] == "--assert" else 0)
EOF
rc=$?
[[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && cat "$OUT/summary.md" "$OUT/versions.txt" >>"$GITHUB_STEP_SUMMARY"
exit "$rc"
