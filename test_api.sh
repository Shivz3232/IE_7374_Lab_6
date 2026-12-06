#!/usr/bin/env bash
# Usage: ./test_api.sh <base-url> [image-file]
#   ./test_api.sh "$(terraform -chdir=terraform output -raw service_url)" ~/Pictures/cat.jpg
set -euo pipefail
URL="${1:?base url required}"
IMG="${2:-}"

echo "== health";            curl -s "$URL/"; echo
echo "== bad login (401)";   curl -s -X POST "$URL/login" -H 'Content-Type: application/json' \
                               -d '{"username":"alice","password":"wrong"}'; echo
echo "== login as alice"
TOKEN=$(curl -s -X POST "$URL/login" -H 'Content-Type: application/json' \
          -d '{"username":"alice","password":"alice123"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')
echo "token: ${TOKEN:0:25}..."
AUTH="Authorization: Bearer $TOKEN"

echo "== list without token (401)"; curl -s "$URL/images"; echo

if [[ -n "$IMG" ]]; then
  echo "== upload $IMG"
  ID=$(curl -s -X POST "$URL/images" -H "$AUTH" -F "file=@$IMG" -F "caption=hello from the lab" \
         | tee /dev/stderr | python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])')
  echo
  echo "== download image $ID -> downloaded_$ID"
  curl -s -H "$AUTH" "$URL/images/$ID" -o "downloaded_$ID"
  file "downloaded_$ID"
fi

echo "== list images"; curl -s -H "$AUTH" "$URL/images" | python3 -m json.tool
