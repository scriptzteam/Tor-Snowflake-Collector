bash snowflake-run.sh
#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# CONFIGURATION
: "${IPV4_IP:?Missing IPV4 environment variable}"
: "${IPV6_IP:?Missing IPV6 environment variable}"
SOURCE_BASE_URL="${SOURCE_BASE_URL:-http://${IPV4_IP}}"
SOURCES=("ips.txt" "ipv4.txt" "ipv6.txt")
MY_IPS=("$IPV4_IP" "$IPV6_IP")
OUTPUT_DIR="${1:-$SCRIPT_DIR}"
for dependency in curl awk jq sort comm flock; do
  command -v "$dependency" >/dev/null || { echo "Missing dependency: $dependency" >&2; exit 1; }
done
[[ -n "${SOURCE_BASE_URL:-}" && "$SOURCE_BASE_URL" != *YOUR-SERVER* ]] || {
  echo 'Set SOURCE_BASE_URL at the top of the script or in your environment.' >&2; exit 1;
}
(( ${#SOURCES[@]} > 0 )) || { echo 'No sources configured.' >&2; exit 1; }
mkdir -p -- "$OUTPUT_DIR"
exec 9>"$OUTPUT_DIR/.update.lock"
flock -n 9 || { echo 'Another updater is running.' >&2; exit 1; }
WORK=$(mktemp -d "$OUTPUT_DIR/.update.XXXXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
normalize() {
  awk -f <(cat <<'AWK'
# Validate and normalize IPv4 and IPv6 without another language runtime.
function ipv4(s, a,n,i,r) {
    n=split(s,a,"."); if(n!=4) return ""
    r=""
    for(i=1;i<=4;i++) {
        if(a[i]!~/^[0-9]+$/ || length(a[i])>3 || a[i]+0>255 || (length(a[i])>1 && substr(a[i],1,1)=="0")) return ""
        r=r (i==1?"":".") (a[i]+0)
    }
    return r
}
function hexnum(s, i,n) {
    n=0
    for(i=1;i<=length(s);i++) n=n*16+index("0123456789abcdef",substr(s,i,1))-1
    return n
}
function ipv6(s, p,left,right,n,m,a,b,h,i,k,gap,v,dotted,q,run,start,best,bs,r) {
    s=tolower(s)
    if(s!~/^[0-9a-f:.]+$/) return ""
    if(index(s,".")) {
        dotted=s; sub(/^.*:/,"",dotted)
        v=ipv4(dotted); if(v=="") return ""
        split(v,q,"."); sub(/[^:]*$/,"",s)
        s=s sprintf("%x:%x",q[1]*256+q[2],q[3]*256+q[4])
    }
    p=index(s,"::")
    if(p) {
        left=substr(s,1,p-1); right=substr(s,p+2)
        if(index(right,"::")) return ""
        n=(left==""?0:split(left,a,":")); m=(right==""?0:split(right,b,":"))
        if(n+m>=8) return ""
        gap=8-n-m
    } else {
        n=split(s,a,":"); m=0; gap=0
        if(n!=8) return ""
    }
    k=0
    for(i=1;i<=n;i++) {
        if(length(a[i])<1 || length(a[i])>4 || a[i]!~/^[0-9a-f]+$/) return ""
        h[++k]=hexnum(a[i])
    }
    for(i=1;i<=gap;i++) h[++k]=0
    for(i=1;i<=m;i++) {
        if(length(b[i])<1 || length(b[i])>4 || b[i]!~/^[0-9a-f]+$/) return ""
        h[++k]=hexnum(b[i])
    }
    run=0; best=1; bs=0
    for(i=1;i<=9;i++) {
        if(i<=8 && h[i]==0) { if(!run) start=i; run++ }
        else { if(run>best) { best=run; bs=start }; run=0 }
    }
    r=""; i=1
    while(i<=8) {
        if(i==bs) { r=r "::"; i+=best }
        else { if(r!="" && substr(r,length(r),1)!=":") r=r ":"; r=r sprintf("%x",h[i]); i++ }
    }
    return r
}
{
    sub(/^\357\273\277/,""); sub(/#.*/,""); gsub(/,/," ")
    for(field=1;field<=NF;field++) {
        value=(index($field,":")?ipv6($field):ipv4($field))
        if(value=="") { printf "Invalid IP in input at line %d; stopping.\n", NR > "/dev/stderr"; exit 1 }
        print value
    }
}
AWK
  ) "$@"
}
count() { awk 'END {print NR+0}' "$1"; }
{ printf '%s\n' "${MY_IPS[@]}"; printf '%s\n' "${EXCLUDE_IPS:-}"; } |
  normalize | sort -u > "$WORK/excluded"
: > "$WORK/incoming"
index=0
for source in "${SOURCES[@]}"; do
  index=$((index+1))
  case "$source" in
    http://*|https://*) url="$source" ;;
    *) url="${SOURCE_BASE_URL%/}/${source#/}" ;;
  esac
  if ! code=$(curl --silent --show-error --fail --location --compressed \
      --proto '=http,https' --proto-redir '=http,https' \
      --connect-timeout 20 --max-time 120 -w '%{http_code}' \
      -o "$WORK/feed" "$url"); then
    echo "Source $index: download failed; generated files unchanged." >&2; exit 1
  fi
  [[ "$code" == 200 ]] || { echo "Source $index: HTTP $code; stopping." >&2; exit 1; }
  normalize "$WORK/feed" >> "$WORK/incoming"
done
[[ -s "$WORK/incoming" ]] || { echo 'All feeds are empty; generated files unchanged.' >&2; exit 1; }
: > "$WORK/previous.raw"
for family in 4 6; do
  path="$OUTPUT_DIR/snowflake_v$family.txt"
  if [[ -f "$path" ]]; then
    normalize "$path" > "$WORK/old$family"
    awk -v family="$family" '(index($0,":")?6:4)!=family {exit 1}' "$WORK/old$family" || {
      echo "Wrong address family in snowflake_v$family.txt" >&2; exit 1;
    }
    cat "$WORK/old$family" >> "$WORK/previous.raw"
  fi
done
sort -u "$WORK/previous.raw" > "$WORK/previous"
sort -u "$WORK/previous" "$WORK/incoming" > "$WORK/combined"
comm -23 "$WORK/combined" "$WORK/excluded" > "$WORK/collected"
comm -13 "$WORK/previous" "$WORK/collected" > "$WORK/added"
comm -23 "$WORK/previous" "$WORK/collected" > "$WORK/removed"
for type in collected added; do
  awk '!index($0,":")' "$WORK/$type" > "$WORK/${type}4"
  awk 'index($0,":")' "$WORK/$type" > "$WORK/${type}6"
done
V4=$(count "$WORK/collected4"); V6=$(count "$WORK/collected6")
A4=$(count "$WORK/added4"); A6=$(count "$WORK/added6")
REMOVED=$(count "$WORK/removed"); TOTAL=$((V4+V6))
# Both are derived from one UTC clock reading to avoid a midnight split.
STAMP=$(date -u '+%Y-%m-%d %H:%M:%S UTC'); DAY=${STAMP%% *}
if [[ -f "$OUTPUT_DIR/stats.json" ]]; then
  cp -- "$OUTPUT_DIR/stats.json" "$WORK/state"
else
  printf '{"schema":1,"days":{}}\n' > "$WORK/state"
fi
jq --arg day "$DAY" --arg stamp "$STAMP" \
   --argjson v4 "$V4" --argjson v6 "$V6" \
   --argjson a4 "$A4" --argjson a6 "$A6" --argjson removed "$REMOVED" '
  if .schema != 1 or (.days|type) != "object" then error("Invalid stats state") else . end |
  .days[$day] = (.days[$day] // {added_v4:0,added_v6:0,removed:0,updates:0}) |
  .days[$day].added_v4 += $a4 | .days[$day].added_v6 += $a6 |
  .days[$day].removed += $removed | .days[$day].updates += 1 |
  .days[$day].total_v4 = $v4 | .days[$day].total_v6 = $v6 |
  .updated_at=$stamp | .total_v4=$v4 | .total_v6=$v6 | .total=($v4+$v6) |
  del(.observed_this_update)
' "$WORK/state" > "$WORK/stats.json"
TODAY4=$(jq -r --arg day "$DAY" '.days[$day].added_v4' "$WORK/stats.json")
TODAY6=$(jq -r --arg day "$DAY" '.days[$day].added_v6' "$WORK/stats.json")
cat > "$WORK/README.md" <<MD
# ❄️ Snowflake IP Collector

**Last successful update:** $STAMP

| Address family | Collected IPs | Added today | Download |
| :--- | ---: | ---: | :--- |
| IPv4 | **$V4** | +$TODAY4 | [snowflake_v4.txt](snowflake_v4.txt) |
| IPv6 | **$V6** | +$TODAY6 | [snowflake_v6.txt](snowflake_v6.txt) |
| **Total** | **$TOTAL** | **+$((TODAY4+TODAY6))** | |

📅 [Daily history](STATS.md)

Unique, sorted peer IPs collected from the configured feeds. Lists accumulate
across updates, and configured server IPs are excluded. These are observed
addresses; STUN/DTLS alone does not verify a Snowflake role.
MD
cat > "$WORK/STATS.md" <<MD
# 📊 Snowflake IP statistics

**Last successful update:** $STAMP

**IPv4:** $V4 · **IPv6:** $V6 · **Combined:** $TOTAL

## Daily additions

Dates use UTC. New means first collected here; the initial import counts as new.
Totals reflect the last successful update that day. Repeated IPs do not count again.
Removed addresses are explicit exclusions, not peers missing from a later feed.

| Date (UTC) | New IPv4 | New IPv6 | New total | Total IPv4 | Total IPv6 | Total IPs | Removed |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
MD
jq -r '.days | to_entries | sort_by(.key) | reverse[] |
  "| \(.key) | +\(.value.added_v4) | +\(.value.added_v6) | **+\(.value.added_v4+.value.added_v6)** | \(.value.total_v4) | \(.value.total_v6) | **\(.value.total_v4+.value.total_v6)** | \(.value.removed) |"
' "$WORK/stats.json" >> "$WORK/STATS.md"
# All downloads, validation and generation finish before publishing outputs.
mv -- "$WORK/collected4" "$WORK/snowflake_v4.txt"
mv -- "$WORK/collected6" "$WORK/snowflake_v6.txt"
for file in snowflake_v4.txt snowflake_v6.txt stats.json STATS.md README.md; do
  mv -- "$WORK/$file" "$OUTPUT_DIR/$file"
done
printf 'IPv4: %s (+%s) | IPv6: %s (+%s) | Total: %s | Removed: %s\n' "$V4" "$A4" "$V6" "$A6" "$TOTAL" "$REMOVED"
