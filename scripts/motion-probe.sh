#!/usr/bin/env bash
# Read-only probe: can Apple Music motion artwork (editorialVideo) be fetched, and in what shape?
# Usage: bash motion-probe.sh            (optional: MUSICKIT_TOKEN=<official developer JWT> bash motion-probe.sh)
set -u
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
SF="${SF:-tw}"
tmp=$(mktemp -d)
echo "== 1. web player token"
curl -s -A "$UA" https://music.apple.com/us/browse -o "$tmp/browse.html"
js=$(grep -oE '/assets/index[^"]*\.js' "$tmp/browse.html" | head -1)
echo "bundle: $js"
curl -s -A "$UA" "https://music.apple.com$js" -o "$tmp/index.js"
TOKEN=$(grep -oE 'eyJh[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+' "$tmp/index.js" | head -1)
echo "token found: ${TOKEN:+yes (${#TOKEN} chars)}"
python3 - "$TOKEN" <<'PY'
import sys,json,base64
t=sys.argv[1]
if t:
    p=t.split('.')[1]; p+='='*(-len(p)%4)
    print("token payload:", json.loads(base64.urlsafe_b64decode(p)))
PY
api() { # $1 token, $2 path
  curl -s -A "$UA" -H "Authorization: Bearer $1" -H "Origin: https://music.apple.com" -w '\nHTTP %{http_code}\n' "https://amp-api.music.apple.com$2"
}
summ() { python3 -c '
import sys,json
raw=sys.stdin.read(); body,_,code=raw.rpartition("\nHTTP "); print("HTTP",code.strip())
try: d=json.loads(body)
except Exception: print(body[:400]); sys.exit()
def walk(items):
  for it in items:
    a=it.get("attributes",{})
    print(" -",it.get("type"),it.get("id"),"|",a.get("name"),"|",a.get("artistName"),"|",a.get("albumName"),"| dur",a.get("durationInMillis"),"| isrc",a.get("isrc"))
    ev=a.get("editorialVideo")
    if ev:
      for k,v in ev.items(): print("     editorialVideo.%s:"%k, (v or {}).get("video"))
    for r,rv in (it.get("relationships") or {}).items():
      print("     rel",r,[x.get("id") for x in rv.get("data",[])])
res=d.get("results",{})
for k,v in res.items(): print("results",k); walk(v.get("data",[]))
if "data" in d: walk(d["data"])
if "errors" in d: print(d["errors"])
'; }
for q in "The Weeknd Blinding Lights" "Taylor Swift Fortnight" "周杰倫 晴天"; do
  echo "== 2. search ($SF): $q"
  term=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$q")
  api "$TOKEN" "/v1/catalog/$SF/search?term=$term&types=songs&limit=3&extend=editorialVideo&include=albums" | summ
done
echo "== 3. album with editorialVideo (After Hours, us 1499378108)"
api "$TOKEN" "/v1/catalog/us/albums/1499378108?extend=editorialVideo" | tee "$tmp/album.json" | summ
URL=$(python3 -c '
import json,sys
raw=open(sys.argv[1]).read().rpartition("\nHTTP ")[0]
ev=json.loads(raw)["data"][0]["attributes"].get("editorialVideo",{})
v=(ev.get("motionDetailSquare") or ev.get("motionSquareVideo1x1") or {}).get("video","")
print(v)' "$tmp/album.json" 2>/dev/null)
echo "== 4. HLS master: $URL"
if [ -n "$URL" ]; then
  curl -s "$URL" | head -40
  VAR=$(curl -s "$URL" | grep -v '^#' | grep -m1 . )
  case "$VAR" in http*) VURL="$VAR";; *) VURL="${URL%/*}/$VAR";; esac
  echo "== 5. first variant playlist: $VURL"
  curl -s "$VURL" | head -25
fi
if [ -n "${MUSICKIT_TOKEN:-}" ]; then
  echo "== 6. official MusicKit token against amp-api"
  api "$MUSICKIT_TOKEN" "/v1/catalog/us/albums/1499378108?extend=editorialVideo" | summ
  echo "== 7. official MusicKit token against api.music.apple.com"
  curl -s -H "Authorization: Bearer $MUSICKIT_TOKEN" -w '\nHTTP %{http_code}\n' "https://api.music.apple.com/v1/catalog/us/albums/1499378108?extend=editorialVideo" | summ
fi
rm -rf "$tmp"
