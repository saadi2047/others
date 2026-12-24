#!/bin/bash
# env-resources.sh - CPU/memory request, limit and allocatable report
# READ-ONLY on the cluster: runs only "oc describe nodes" and "oc whoami".
#
# Usage:
#   ./env-resources.sh                 full report
#   ./env-resources.sh nodes           nodes: master / infra / UAT workers / other workers
#   ./env-resources.sh pods            pods: one table per environment
#   ./env-resources.sh platform        OpenShift and other pods, per node type and namespace
#   ./env-resources.sh total           summary tables only
#   ./env-resources.sh pods uat2       only one environment
#   ./env-resources.sh pods "uat.*"    all uat environments
#   CSV=1 ./env-resources.sh pods      comma separated, for Excel
#
# Environment = namespace text before the first "-" (uat2-transaction = uat2).
# UAT worker  = worker where more than half of the environment pods are uat*.

VIEW=${1:-all}
ENVS=${2:-'.*'}
KNOWN='dev|sit|int|uat[0-9]*'
CSV=${CSV:-0}

case "$VIEW" in
  all|nodes|pods|platform|total) ;;
  *) echo "Usage: $0 [all|nodes|pods|platform|total] [environment]"; exit 1 ;;
esac

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
if ! oc describe nodes > "$TMP/raw"; then
  echo "ERROR: 'oc describe nodes' failed. Check oc login and node access." >&2
  exit 1
fi

# ---------- Read the snapshot once into nodes.tsv and pods.tsv ----------
awk -v known="$KNOWN" -v nf="$TMP/nodes.tsv" -v pf="$TMP/pods.tsv" '
function cpu(v) { return v ~ /m$/ ? v/1000 : v+0 }
function mem(v) {
  if (v ~ /Ki$/) return v/1048576
  if (v ~ /Mi$/) return v/1024
  if (v ~ /Gi$/) return v+0
  if (v ~ /Ti$/) return v*1024
  if (v ~ /m$/)  return v/1000/1073741824
  if (v ~ /k$/)  return v*1000/1073741824
  if (v ~ /M$/)  return v*1000000/1073741824
  if (v ~ /G$/)  return v*1000000000/1073741824
  return v/1073741824
}
BEGIN { OFS = "\t" }
/^[A-Z]/  { sec = $1 }
/^Name:/  { n++; node[n] = $2 }
/^Roles:/ { role[n] = $2 }
sec == "Allocatable:" && $1 == "cpu:"    { ca[n] = cpu($2) }
sec == "Allocatable:" && $1 == "memory:" { ma[n] = mem($2) }
sec == "Allocated" && $1 == "cpu"        { cr[n] = cpu($2); cl[n] = cpu($4) }
sec == "Allocated" && $1 == "memory"     { mr[n] = mem($2); ml[n] = mem($4) }
sec == "Non-terminated" && NF >= 10 && $4 ~ /^\(/ {
  e = $1; sub(/-.*/, "", e)
  if ($1 !~ /-/ || e !~ ("^(" known ")$")) e = "platform"
  else {
    envp[n]++
    if (e ~ /^uat/) uatp[n]++
    if (!((n, e) in seen)) { seen[n,e] = 1; list[n] = list[n] (list[n] == "" ? "" : " ") e }
  }
  p++; pn[p] = n; cnt[n]++
  row[p] = e "\t" $1 "\t" $2 "\t" node[n] "\t" cpu($3) "\t" cpu($5) "\t" mem($7) "\t" mem($9)
}
END {
  for (i = 1; i <= n; i++) {
    r = role[i] " " node[i]
    if (r ~ /master|control-plane/)    g[i] = "1 MASTER"
    else if (r ~ /infra/)              g[i] = "2 INFRA"
    else if (uatp[i] * 2 > envp[i]+0)  g[i] = "3 UAT WORKER"
    else                               g[i] = "4 OTHER WORKER"
    print g[i], node[i], role[i], (list[i] == "" ? "-" : list[i]), cnt[i]+0, ca[i]+0, cr[i]+0, cl[i]+0, ma[i]+0, mr[i]+0, ml[i]+0 > nf
  }
  for (i = 1; i <= p; i++) print g[pn[i]], row[i] > pf
}' "$TMP/raw"
touch "$TMP/nodes.tsv" "$TMP/pods.tsv"
sort -o "$TMP/nodes.tsv" "$TMP/nodes.tsv"
sort -o "$TMP/pods.tsv" "$TMP/pods.tsv"

# ---------- Helpers ----------
FMT='
function num(v) { return v == 0 ? "-" : sprintf("%.2f", v) }
function pct(a, b) { return b > 0 ? sprintf("%.0f%%", a*100/b) : "-" }
function cap(a, q, l, x, y, z) {   # allocatable, request, limit for cpu then memory
  return num(a) OFS num(q) OFS pct(q,a) OFS num(l) OFS pct(l,a) OFS sprintf("%.2f",a-q) OFS num(x) OFS num(y) OFS pct(y,x) OFS num(z) OFS pct(z,x) OFS sprintf("%.2f",x-y)
}
BEGIN { FS = OFS = "\t"
  CAPH = "CPU ALLOC\tCPU REQ\tREQ%\tCPU LIM\tLIM%\tCPU FREE\tMEM ALLOC\tMEM REQ\tREQ%\tMEM LIM\tLIM%\tMEM FREE" }
'

# Prints tab separated rows as a table; first $1 columns are left aligned
table() {
  if [ "$CSV" = 1 ]; then tr ',\t' ';,'; echo; return; fi
  awk -F'\t' -v left="$1" '
    { for (i = 1; i <= NF; i++) { c[NR,i] = $i; if (length($i) > w[i]) w[i] = length($i) }
      if (NF > cols) cols = NF }
    function line(  i, j, s) {
      s = "+"
      for (i = 1; i <= cols; i++) { for (j = 0; j < w[i] + 2; j++) s = s "-"; s = s "+" }
      print s
    }
    END {
      line()
      for (r = 1; r <= NR; r++) {
        if (c[r,1] ~ /^TOTAL/) line()
        s = "|"
        for (i = 1; i <= cols; i++)
          s = s sprintf(i <= left ? " %-" w[i] "s |" : " %" w[i] "s |", c[r,i])
        print s
        if (r == 1) line()
      }
      line()
    }'
  echo
}
title() { echo "=== $* ==="; }

# ---------- Reports ----------
nodes() {
  local g
  cut -f1 "$TMP/nodes.tsv" | sort -u > "$TMP/groups"
  while IFS= read -r g; do
    title "${g#* } NODES (CPU cores, memory Gi, % of allocatable)"
    awk -v g="$g" "$FMT"'
      BEGIN { print "NODE", "ROLE", "ENVS ON NODE", "PODS", CAPH }
      $1 == g { print $2, $3, $4, $5, cap($6,$7,$8,$9,$10,$11)
                n++; p += $5; a += $6; b += $7; c += $8; d += $9; e += $10; f += $11 }
      END { print "TOTAL", n " nodes", "", p, cap(a,b,c,d,e,f) }' "$TMP/nodes.tsv" | table 3
  done < "$TMP/groups"
}

nodesum() {
  title "SUMMARY BY NODE TYPE (CPU cores, memory Gi, all pods)"
  awk "$FMT"'
    BEGIN { print "NODE TYPE", "NODES", "PODS", CAPH }
    function flush() { if (k != "") print substr(k,3), n, p, cap(a,b,c,d,e,f); n = p = a = b = c = d = e = f = 0 }
    $1 != k { flush(); k = $1 }
    { n++; p += $5; a += $6; b += $7; c += $8; d += $9; e += $10; f += $11
      N++; P += $5; A += $6; B += $7; C += $8; D += $9; E += $10; F += $11 }
    END { flush(); print "TOTAL", N+0, P+0, cap(A,B,C,D,E,F) }' "$TMP/nodes.tsv" | table 1
}

pods() {
  local e found=0
  for e in $(awk -F'\t' -v w="$ENVS" '$2 != "platform" && $2 ~ ("^(" w ")$") { print $2 }' "$TMP/pods.tsv" | sort -u); do
    found=1
    title "PODS: $e (CPU cores, memory Gi, - = not set)"
    sort -t'	' -k3,3 -k4,4 "$TMP/pods.tsv" | awk -v e="$e" "$FMT"'
      BEGIN { print "NAMESPACE", "POD", "NODE TYPE", "NODE", "CPU REQ", "CPU LIM", "MEM REQ", "MEM LIM" }
      $2 == e { print $3, $4, substr($1,3), $5, num($6), num($7), num($8), num($9)
                n++; a += $6; b += $7; c += $8; d += $9 }
      END { print "TOTAL", n " pods", "", "", num(a), num(b), num(c), num(d) }' | table 4
  done
  [ $found = 1 ] || echo "No running pods found for environment: $ENVS"
}

platform() {
  local g
  for g in "1 MASTER" "2 INFRA" "3 UAT WORKER" "4 OTHER WORKER"; do
    awk -F'\t' -v g="$g" '$1 == g && $2 == "platform" { f = 1 } END { exit !f }' "$TMP/pods.tsv" || continue
    title "PLATFORM PODS ON ${g#* } NODES, per namespace (CPU cores, memory Gi)"
    awk -v g="$g" "$FMT"'
      BEGIN { print "NAMESPACE", "PODS", "CPU REQ", "CPU LIM", "MEM REQ", "MEM LIM" }
      function flush() { if (k != "") print k, n, num(a), num(b), num(c), num(d); n = a = b = c = d = 0 }
      $1 != g || $2 != "platform" { next }
      $3 != k { flush(); k = $3 }
      { n++; a += $6; b += $7; c += $8; d += $9; N++; A += $6; B += $7; C += $8; D += $9 }
      END { flush(); print "TOTAL", N, num(A), num(B), num(C), num(D) }' "$TMP/pods.tsv" | table 1
  done
}

envsum() {
  title "SUMMARY BY ENVIRONMENT (CPU cores, memory Gi)"
  sort -t'	' -k2,2 "$TMP/pods.tsv" | awk -v w="$ENVS" "$FMT"'
    BEGIN { print "ENV", "PODS", "CPU REQ", "CPU LIM", "MEM REQ", "MEM LIM", "PODS WITHOUT REQUEST" }
    function flush() { if (k != "") print k, n, num(a), num(b), num(c), num(d), z+0; n = a = b = c = d = z = 0 }
    $2 !~ ("^(" w ")$") { next }
    $2 != k { flush(); k = $2 }
    { n++; a += $6; b += $7; c += $8; d += $9; N++; A += $6; B += $7; C += $8; D += $9
      if ($6 == 0 || $8 == 0) { z++; Z++ } }
    END { flush(); print "TOTAL", N+0, num(A), num(B), num(C), num(D), Z+0 }' | table 1
}

# $1 = title, $2 = column in pods.tsv (0 = count pods)
matrix() {
  title "$1"
  awk -v w="$ENVS" -v col="$2" "$FMT"'
    function show(v) { return v == 0 ? "-" : (col == 0 ? v : sprintf("%.2f", v)) }
    $2 !~ ("^(" w ")$") { next }
    { v = (col == 0 ? 1 : $col); x[$2,$1] += v; r[$2] += v; c[$1] += v; t += v }
    END {
      m = split("1 MASTER\t2 INFRA\t3 UAT WORKER\t4 OTHER WORKER", G, "\t")
      s = "ENV"; for (i = 1; i <= m; i++) s = s OFS substr(G[i],3); print s, "TOTAL"
      for (e in r) names[++k] = e
      for (i = 1; i <= k; i++) for (j = i+1; j <= k; j++) if (names[j] < names[i]) { q = names[i]; names[i] = names[j]; names[j] = q }
      for (j = 1; j <= k; j++) { s = names[j]; for (i = 1; i <= m; i++) s = s OFS show(x[names[j],G[i]]); print s, show(r[names[j]]) }
      s = "TOTAL"; for (i = 1; i <= m; i++) s = s OFS show(c[G[i]]); print s, show(t)
    }' "$TMP/pods.tsv" | table 1
}

total() {
  nodesum
  envsum
  matrix "PODS: ENVIRONMENT x NODE TYPE" 0
  matrix "CPU REQUEST (cores): ENVIRONMENT x NODE TYPE" 6
  matrix "MEMORY REQUEST (Gi): ENVIRONMENT x NODE TYPE" 8
}

echo "Cluster : $(oc whoami --show-server 2>/dev/null)"
echo "Time    : $(date '+%Y-%m-%d %H:%M:%S')"
echo
case "$VIEW" in
  all) nodes; pods; platform; total ;;
  *)   "$VIEW" ;;
esac
