#!/bin/bash
############################################################################################################
# sqream-nosystemd.sh -- start, stop and check SQream's services where systemd is not running: a docker
# container, a Kubernetes or RunPod pod.
#
# scailium-install-v1.sh writes systemd units (/usr/lib/systemd/system/*.service) and a monit config
# whose start/stop programs call systemctl, so without systemd nothing starts them. This script runs
# the same unit files the way systemd would: each unit's EnvironmentFile, ExecStartPre, ExecStart (in
# its own session), ExecStartPost with MAINPID -- which writes the /var/run/<name>.pid the unit's
# ExecStop reads -- and to stop, ExecStop, ExecStopPost, then the main process if it is still there.
# Nothing restarts a service that dies (monit's job under systemd): check with status.
#
#   sudo ./sqream-nosystemd.sh start   [unit ...]    all installed units in order, or the ones named
#   sudo ./sqream-nosystemd.sh stop    [unit ...]    in reverse order
#   sudo ./sqream-nosystemd.sh restart [unit ...]
#   sudo ./sqream-nosystemd.sh status  [unit ...]
#
# Units, in start order, those installed: metadataserver serverpicker md-service cbo-service
# iceberg-service sqream1 sqream2 ... Where systemd is running it refuses: use systemctl and monit.
# The open-file limit is raised to the hard limit first: SqreamStorage and sqreamd need more than the
# default 1024 on a many-core host (4 per CPU measured on 256 CPUs); amd-host-prepare.sh sets it for
# sqream in /etc/security/limits.conf as well.
# Exit: 0 all asked-for units are running (start/restart/status) or stopped (stop), 1 otherwise.
############################################################################################################
set -u
UNIT_DIR=/usr/lib/systemd/system
STATE=/var/run/sqream-nosystemd
ORDER="metadataserver serverpicker md-service cbo-service iceberg-service"

usage() { sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ $# -ge 1 ] || usage
cmd=$1; shift
case $cmd in start|stop|restart|status) ;; -h|--help) usage ;; *) echo "unknown command $cmd"; usage ;; esac
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo $0 $cmd $*"; exit 1; }
if [ "$(cat /proc/1/comm 2>/dev/null)" = systemd ]; then
  echo "systemd is running here: use systemctl and monit (sudo monit start all), not this script."; exit 1
fi
mkdir -p $STATE

	# the installed units, in start order: the fixed ones, then the workers by number
installed() {
  local u
  for u in $ORDER; do [ -f $UNIT_DIR/$u.service ] && echo $u; done
  ls $UNIT_DIR 2>/dev/null | sed -n 's/^\(sqream[0-9][0-9]*\)\.service$/\1/p' | sort -V
}
units=("$@"); [ ${#units[@]} -gt 0 ] || mapfile -t units < <(installed)
[ ${#units[@]} -gt 0 ] || { echo "No SQream units in $UNIT_DIR: install with scailium-install-v1.sh first."; exit 1; }
for u in "${units[@]}"; do [ -f $UNIT_DIR/$u.service ] || { echo "No unit $UNIT_DIR/$u.service"; exit 1; }; done

	# a unit's KEY= lines, in order, with systemd's prefixes (-, @, +, !) dropped. "\_" in the release's
	# units is systemd's escaping of "_", which bash would keep.
unit_lines() { sed -n "s/^$2=[-@+!]*//p" "$UNIT_DIR/$1.service" | sed 's/\\_/_/g'; }
	# run one unit command as systemd would: a clean environment, the unit's EnvironmentFile(s) and
	# MAINPID, ${VAR} expanded (bash eval for systemd's expansion)
	# KEY=value pairs, NUL-separated: an EnvironmentFile value is the rest of its line, spaces included,
	# less one pair of surrounding quotes, as systemd reads it
unit_env() {
  local f l k v
  { echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"; echo "LANG=C.UTF-8"
    while read -r f; do [ -r "$f" ] && grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$f"; done < <(unit_lines "$1" EnvironmentFile)
    sed -n 's/^Environment=//p' "$UNIT_DIR/$1.service" | tr ' ' '\n' | grep '='
  } | while IFS= read -r l; do
        k=${l%%=*}; v=${l#*=}; v=${v%"${v##*[![:space:]]}"}
        case $v in \"*\") v=${v#\"}; v=${v%\"} ;; \'*\') v=${v#\'}; v=${v%\'} ;; esac
        printf '%s=%s\0' "$k" "$v"
      done
}
LOADENV='while IFS= read -r -d "" l; do export "$l"; done < "$1"'
run_in_unit_env() {  # unit mainpid command
  local u=$1 pid=$2 c=$3
  env -i bash -c "$LOADENV"'; export MAINPID=$2; eval "$3"' _ <(unit_env "$u") "$pid" "$c"
}
mainpid() { local p; p=$(cat $STATE/$1.pid 2>/dev/null); [ -n "$p" ] && kill -0 "$p" 2>/dev/null && echo "$p"; }
	# a unit's processes: its main process and every descendant (su starts its child in a session of
	# its own, so the session alone does not find the service)
tree() { local c; echo "$1"; for c in $(ps -o pid= --ppid "$1" 2>/dev/null); do tree $c; done; }
alive_tree() { local p; for p in $(tree "$1"); do kill -0 $p 2>/dev/null && echo $p; done; }
programs() { local p; for p in $(alive_tree "$1"); do printf "%s(%s) " "$(ps -o comm= -p $p)" $p; done; }
logfile() { unit_env "$1" | tr '\0' '\n' | sed -n 's/^\(LOGFILE\|LOG_DIR\)=//p' | head -1; }

start_unit() {
  local u=$1 c p log
  if p=$(mainpid $u); then echo "$u: already running (pid $p)"; return 0; fi
  while IFS= read -r c; do run_in_unit_env $u 0 "$c" > /dev/null 2>&1; done < <(unit_lines $u ExecStartPre)
  c=$(unit_lines $u ExecStart | head -1)
  log=$STATE/$u.out
	# a new session, so stop can find everything the unit started; its leader's pid is MAINPID
  setsid env -i bash -c "$LOADENV"'; echo $$ > "$2"; eval exec "$3"' _ \
    <(unit_env $u) $STATE/$u.pid "$c" < /dev/null > "$log" 2>&1 &
  sleep 1; p=$(cat $STATE/$u.pid 2>/dev/null)
  while IFS= read -r c; do run_in_unit_env $u "$p" "$c" >> "$log" 2>&1; done < <(unit_lines $u ExecStartPost)
  sleep 1
  if p=$(mainpid $u); then echo "$u: started (pid $p) $(programs $p)"; return 0; fi
  echo "$u: FAILED to start -- $(tail -3 "$log" 2>/dev/null | tr '\n' ' ')"
  echo "  its log: $(logfile $u)"; return 1
}

stop_unit() {
  local u=$1 c p i procs left q
  p=$(mainpid $u) || { echo "$u: not running"; rm -f $STATE/$u.pid; return 0; }
  procs=$(alive_tree $p)
  while IFS= read -r c; do run_in_unit_env $u "$p" "$c" > /dev/null 2>&1; done < <(unit_lines $u ExecStop)
  while IFS= read -r c; do run_in_unit_env $u "$p" "$c" > /dev/null 2>&1; done < <(unit_lines $u ExecStopPost)
	# what ExecStop did not end, by the process tree taken before it ran: TERM, then KILL (systemd's
	# TimeoutSec is 30s here)
  for i in $(seq 1 30); do
    left=$(for q in $procs; do kill -0 $q 2>/dev/null && echo $q; done)
    [ -z "$left" ] && break; [ $i = 5 ] && kill -TERM $left 2>/dev/null; sleep 1
  done
  [ -n "$left" ] && { kill -KILL $left 2>/dev/null; sleep 1; }
  rm -f $STATE/$u.pid
  left=$(for q in $procs; do kill -0 $q 2>/dev/null && echo $q; done)
  if [ -n "$left" ]; then echo "$u: still running: pids $left"; return 1; fi
  echo "$u: stopped"
}

status_unit() {
  local p
  if p=$(mainpid $1); then echo "$1: running (pid $p, since $(ps -o lstart= -p $p)) $(programs $p)"; return 0; fi
  echo "$1: not running (log: $(logfile $1))"; return 1
}

rc=0
case $cmd in
  start)   ulimit -n "$(ulimit -Hn)" 2>/dev/null
           for u in "${units[@]}"; do start_unit $u || rc=1; done ;;
  stop)    for ((i=${#units[@]}-1; i>=0; i--)); do stop_unit "${units[i]}" || rc=1; done ;;
  restart) for ((i=${#units[@]}-1; i>=0; i--)); do stop_unit "${units[i]}" || rc=1; done
           ulimit -n "$(ulimit -Hn)" 2>/dev/null
           for u in "${units[@]}"; do start_unit $u || rc=1; done ;;
  status)  for u in "${units[@]}"; do status_unit $u || rc=1; done ;;
esac
exit $rc
