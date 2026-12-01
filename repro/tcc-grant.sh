#!/usr/bin/env bash
# Grants the microphone to an app on a disposable GitHub Actions macOS runner, as a user's "Allow"
# would: a row in the user TCC database bound to the app's designated requirement. GitHub-hosted
# macOS images run with SIP disabled so that CI can set up TCC this way; never run this on a Mac
# someone uses.
#
#   repro/tcc-grant.sh /Applications/Voxt.app dev.hehehai.voxtnew OUTFILE
set -uo pipefail
app="$1" id="$2" out="$3"
db="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

req="$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')"
if [[ -z "$req" ]]; then
  echo "tcc-grant: no designated requirement for $app" | tee -a "$out"
  exit 1
fi
csreq -r "=$req" -b "$work/req.bin" || { echo "tcc-grant: csreq failed" | tee -a "$out"; exit 1; }
hex="$(xxd -p "$work/req.bin" | tr -d '\n')"

# Columns differ between macOS versions: fill every NOT NULL column this table has.
cols=() vals=()
while IFS='|' read -r _ name type notnull dflt _; do
  case "$name" in
    service) v="'kTCCServiceMicrophone'" ;;
    client) v="'$id'" ;;
    client_type) v=0 ;;
    auth_value) v=2 ;;
    auth_reason) v=3 ;;
    auth_version) v=1 ;;
    csreq) v="X'$hex'" ;;
    flags) v=0 ;;
    last_modified) v="CAST(strftime('%s','now') AS INTEGER)" ;;
    indirect_object_identifier) v="'UNUSED'" ;;
    indirect_object_identifier_type) v=0 ;;
    boot_uuid) v="'UNUSED'" ;;
    *)
      if [[ "$notnull" == 1 && -z "$dflt" ]]; then
        [[ "$type" == *TEXT* ]] && v="'UNUSED'" || v=0
      else
        continue
      fi
      ;;
  esac
  cols+=("$name") vals+=("$v")
done < <(sqlite3 "$db" 'PRAGMA table_info(access);')

sql="INSERT OR REPLACE INTO access ($(IFS=,; echo "${cols[*]}")) VALUES ($(IFS=,; echo "${vals[*]}"));"
if ! sqlite3 "$db" "$sql" 2>>"$out"; then
  echo "tcc-grant: the insert failed (SIP enabled?)" | tee -a "$out"
  exit 1
fi
killall tccd 2>/dev/null || true
sleep 1
{
  echo "designated => $req"
  sqlite3 "$db" "SELECT service, client, auth_value, auth_reason, length(csreq) FROM access WHERE client = '$id';"
} >>"$out"
