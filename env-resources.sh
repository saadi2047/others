#!/bin/bash
# env-resources.sh - CPU/memory request, limit and allocatable report
# READ-ONLY on the cluster: runs only "oc describe nodes".
#
# Usage:
#   ./env-resources.sh                 full report (nodes + pods + totals)
#   ./env-resources.sh nodes           only nodes
#   ./env-resources.sh pods            only pods, grouped by environment
#   ./env-resources.sh total           only total per environment
#   ./env-resources.sh pods uat2       only one environment
#   ./env-resources.sh pods "uat.*"    all uat environments
#   CSV=1 ./env-resources.sh pods      comma separated, for Excel
#
# Environment = namespace text before the first "-" (uat2-transaction = uat2).
# New environments like uat5 are picked up automatically.

VIEW=${1:-all}
ENVS=${2:-'dev|sit|int|uat[0-9]*'}
CSV=${CSV:-0}

case "$VIEW" in
  all|nodes|pods|total) ;;
  *) echo "Usage: $0 [all|nodes|pods|total] [environment]"; exit 1 ;;
esac

SNAP=$(mktemp) || exit 1
trap 'rm -f "$SNAP"' EXIT
if ! oc describe nodes > "$SNAP"; then
  echo "ERROR: 'oc describe nodes' failed. Check oc login and node access." >&2
  exit 1
fi

# Shared: unit conversion (cores, Gi) and parsing of the node output
LIB='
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
function num(v) { return v == 0 ? "-" : sprintf("%.2f", v) }
function pct(a, b) { return b > 0 ? sprintf("%.0f%%", a*100/b) : "-" }
BEGIN { OFS = "\t" }
/^[A-Z]/ { sec = $1 }
/^Name:/ { node = $2 }
/^Roles:/ { role = $2 }
{ ispod = 0 }
sec == "Non-terminated" && NF >= 10 && $4 ~ /^\(/ {
  env = $1; sub(/-.*/, "", env)
  if ($1 ~ /-/ && env ~ ("^(" want ")$")) ispod = 1
}
'

# Prints tab separated rows as a table; column widths fit the data
table() {
  if [ "$CSV" = 1 ]; then tr '\t' ','; echo; return; fi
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

nodes() {
  title "NODES (CPU in cores, memory in Gi, % of allocatable)"
  awk -v want="$ENVS" "$LIB"'
    BEGIN { print "NODE","ROLE","ENVS ON NODE","CPU ALLOC","CPU REQ","REQ%","CPU LIM","LIM%","CPU FREE","MEM ALLOC","MEM REQ","REQ%","MEM LIM","LIM%","MEM FREE" }
    /^Name:/ { list = "" }
    ispod && !((node, env) in seen) { seen[node,env] = 1; list = list (list == "" ? "" : " ") env }
    sec == "Allocatable:" && $1 == "cpu:"    { ca = cpu($2) }
    sec == "Allocatable:" && $1 == "memory:" { ma = mem($2) }
    sec == "Allocated" && $1 == "cpu"        { cr = cpu($2); cl = cpu($4) }
    sec == "Allocated" && $1 == "memory" {
      mr = mem($2); ml = mem($4)
      print node, role, (list == "" ? "-" : list), num(ca), num(cr), pct(cr,ca), num(cl), pct(cl,ca), sprintf("%.2f",ca-cr), num(ma), num(mr), pct(mr,ma), num(ml), pct(ml,ma), sprintf("%.2f",ma-mr)
    }' "$SNAP" | table 3
}

pods() {
  local e found=0
  for e in $(awk -v want="$ENVS" "$LIB"'ispod { print env }' "$SNAP" | sort -u); do
    found=1
    title "PODS: $e (CPU in cores, memory in Gi, - = not set)"
    {
      printf 'NAMESPACE\tPOD\tNODE\tCPU REQ\tCPU LIM\tMEM REQ\tMEM LIM\n'
      awk -v want="$e" "$LIB"'ispod { print $1, $2, node, num(cpu($3)), num(cpu($5)), num(mem($7)), num(mem($9)) }' "$SNAP" | sort
      awk -v want="$e" "$LIB"'
        ispod { n++; a += cpu($3); b += cpu($5); c += mem($7); d += mem($9) }
        END { print "TOTAL", n " pods", "", num(a), num(b), num(c), num(d) }' "$SNAP"
    } | table 3
  done
  [ $found = 1 ] || echo "No running pods found for environment: $ENVS"
}

total() {
  title "TOTAL PER ENVIRONMENT (CPU in cores, memory in Gi)"
  {
    printf 'ENV\tPODS\tCPU REQ\tCPU LIM\tMEM REQ\tMEM LIM\tPODS WITHOUT CPU/MEM REQUEST\n'
    awk -v want="$ENVS" "$LIB"'
      ispod { n[env]++; a[env] += cpu($3); b[env] += cpu($5); c[env] += mem($7); d[env] += mem($9)
              if (cpu($3) == 0 || mem($7) == 0) z[env]++ }
      END { for (e in n) print e, n[e], num(a[e]), num(b[e]), num(c[e]), num(d[e]), z[e]+0 }' "$SNAP" | sort
    awk -v want="$ENVS" "$LIB"'
      ispod { n++; a += cpu($3); b += cpu($5); c += mem($7); d += mem($9)
              if (cpu($3) == 0 || mem($7) == 0) z++ }
      END { print "TOTAL", n+0, num(a), num(b), num(c), num(d), z+0 }' "$SNAP"
  } | table 1
}

echo "Cluster : $(oc whoami --show-server 2>/dev/null)"
echo "Time    : $(date '+%Y-%m-%d %H:%M:%S')"
echo
case "$VIEW" in
  nodes) nodes ;;
  pods)  pods ;;
  total) total ;;
  all)   nodes; pods; total ;;
esac
