#!/bin/bash
############################################################################################################
# amd-host-prepare.sh -- prepare an Ubuntu 24.04 server with AMD GPUs for a SQream AMD release.
#
# Checks every requirement, installs what is missing, and stops after cloning scailium-installers,
# with a report and the next steps. Installs only named packages (never apt upgrade, so the kernel is
# not changed).
#
#   sudo ./amd-host-prepare.sh                 check, install, clone
#   sudo ./amd-host-prepare.sh --check-only    check and report, change nothing
#   sudo ./amd-host-prepare.sh --skip-driver   for images whose AMD driver is managed by the image
#                                              (e.g. Azure's V710 marketplace image)
#
# The AMD driver: one already on the server -- AMD's amdgpu-dkms package or the kernel's own amdgpu --
# is used as it is, never reinstalled or updated. With none, AMD's amdgpu-dkms is installed with its
# amdgpu-install (--usecase=dkms: the kernel driver only; the release carries the ROCm runtime): 30.30.4,
# the driver ROCm 7.2.4 ships with, where it builds for the running kernel, else 31.50, the driver the
# releases were tested on. Then the script stops: reboot the server yourself and run it again. It never
# reboots.
#
# Running it again continues where it stopped: what it did is kept in /var/lib/amd-host-prepare/state,
# the steps before are checked again (quickly; nothing done twice), and the next steps follow.
#
# Exit: 0 ready, 2 reboot the server and run this again, 1 a requirement is not met (see the report).
# Environment: INSTALLER_REPO (default git@github.com:SQream/scailium-installers.git),
#              INSTALLER_DIR (default /opt/scailium-installers).
# Check AMD's ROCm 7.2.4 installation guide before using this on a production server.
############################################################################################################
set -u
LOG=/var/log/amd-host-prepare.log
STATE_DIR=/var/lib/amd-host-prepare; STATE=$STATE_DIR/state
INSTALLER_REPO=${INSTALLER_REPO:-git@github.com:SQream/scailium-installers.git}
INSTALLER_DIR=${INSTALLER_DIR:-/opt/scailium-installers}
	# the drivers to install when the server has none, the first that builds for the running kernel:
	# name|release digits in the package version|AMD's amdgpu-install|its sha256 (AMD publishes none: measured)
	#   30.30.4: ROCm 7.2.4's own; builds for Ubuntu 24.04's 6.8 kernels to 6.8.0-146 and for 6.17, not for
	#            6.8.0-147 and later or 7.0 (measured 3 Dec 2026)
	#   31.50:   the GPU tests passed on it (MI355X, 3 Dec 2026); builds for 6.8.0-151 and 7.0.0-44. AMD does
	#            not list 31.x for ROCm 7.2.x
DRIVERS=(
  "30.30.4|30300400|https://repo.radeon.com/amdgpu-install/7.2.4/ubuntu/noble/amdgpu-install_7.2.4.70204-1_all.deb|53c7ec5cace439f1ea97efebd59a3b32aa288c5c0bf76f57ab3cd7159dd98fad"
  "31.50|31500000|https://repo.radeon.com/amdgpu-install/31.50/ubuntu/noble/amdgpu-install_31.50.315000-1_all.deb|1b2d7613ac3d04ba74bb718ba28297eff8bd2c52f34a91e751d3044e7998e9cb"
)
	# what the release loads from the OS (the union of the releases' OS-PACKAGES), plus the installer's tools
OS_PACKAGES="monit jq git ca-certificates wget libaudit1 libbz2-1.0 libc6 libcap-ng0 libcrypt1 libdrm2 libdrm-amdgpu1
 libelf1t64 libexpat1 libffi8 libgmp10 libgnutls30t64 libhogweed6t64 libicu74 libidn2-0 libldap2 libltdl7 liblzma5
 libnettle8t64 libnuma1 libp11-kit0 libpam0g libsasl2-2 libsqlite3-0 libssl3t64 libtasn1-6 libtinfo6 libunistring5
 libuuid1 libxml2"
	# KFD's gfx_target_version (major*10000 + minor*100 + stepping) of the GPUs the releases have code for
declare -A SUPPORTED=([90402]="gfx942 (MI300X / MI325X)" [90500]="gfx950 (MI350X / MI355X)" [110001]="gfx1101 (Radeon PRO V710)")

CHECK_ONLY=0; SKIP_DRIVER=0
for a in "$@"; do
  case $a in
    --check-only) CHECK_ONLY=1 ;;
    --skip-driver) SKIP_DRIVER=1 ;;
    -h|--help) sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $a (see --help)"; exit 1 ;;
  esac
done

REPORT=(); FAILED=0
log()    { echo "[$(date '+%F %T')] $*" >> "$LOG"; }
row()    { REPORT+=("$(printf '%-7s %-28s %s' "$1" "$2" "$3")"); log "$1 $2: $3"; }
pass()   { row PASS "$1" "$2"; }
warn()   { row WARN "$1" "$2"; }
fail()   { row FAIL "$1" "$2"; FAILED=1; }
did()    { row DONE "$1" "$2"; }
step()   { echo "== $*"; log "== $*"; }
apt_q()  { DEBIAN_FRONTEND=noninteractive apt-get "$@" >> "$LOG" 2>&1; }
report() {
  echo; echo "################################ AMD host preparation report ################################"
  printf '%s\n' "${REPORT[@]}"
  echo "##############################################################################################"
  echo "Log: $LOG"
}
	# state kept between runs: key=value lines
state_get() { [ -r "$STATE" ] && awk -F= -v k="$1" '$1==k{v=substr($0,length(k)+2)} END{print v}' "$STATE"; }
state_set() { [ $CHECK_ONLY = 1 ] && return 0; mkdir -p "$STATE_DIR"; touch "$STATE"
              grep -v "^$1=" "$STATE" > "$STATE.tmp" 2>/dev/null; echo "$1=$2" >> "$STATE.tmp"; mv "$STATE.tmp" "$STATE"; }
	# the driver, in functions the checks and the reboot logic share
boot_id()        { cat /proc/sys/kernel/random/boot_id; }
driver_loaded()  { [ -d /sys/module/amdgpu ] && [ -e /dev/kfd ]; }
	# installed means configured: a DKMS build that failed leaves the package unpacked or half-configured,
	# and dpkg -s still exits 0 for it
dkms_status()    { dpkg-query -W -f='${db:Status-Status}' amdgpu-dkms 2>/dev/null; }
dkms_installed() { [ "$(dkms_status)" = installed ]; }
dkms_broken()    { case $(dkms_status) in ""|installed|not-installed|config-files) return 1 ;; esac; }
	# the compiler's first error in the newest DKMS build log of amdgpu
dkms_build_error() { local l; l=$(ls -t /var/lib/dkms/amdgpu/*/build/make.log 2>/dev/null | head -1)
                     [ -n "$l" ] && grep -m1 -oE '[^/ ]+\.[ch]:[0-9]+:[0-9]+: error: .*' "$l"; }
	# what matters is the running kernel: AMD's package builds for every kernel with headers installed,
	# and one that fails leaves the package half-configured even when the running kernel's build worked
built_for_running() { dkms status -m amdgpu -k "$(uname -r)" 2>/dev/null | grep -q ': installed'; }
other_kernels_failed() { local d k out=""; for d in /usr/src/linux-headers-*-generic; do [ -d "$d" ] || continue
                           k=${d#/usr/src/linux-headers-}; [ "$k" = "$(uname -r)" ] && continue
                           dkms status -m amdgpu -k "$k" 2>/dev/null | grep -q ': installed' || out="$out $k"; done; echo $out; }
	# apt's exit is no answer here: it also fails when it retries a half-configured amdgpu-dkms
get_headers()    { apt_q install -y "linux-headers-$(uname -r)"
                   [ "$(dpkg-query -W -f='${db:Status-Status}' "linux-headers-$(uname -r)" 2>/dev/null)" = installed ]; }
	# the driver built for the running kernel: say so, and warn about the kernels it did not build for
driver_built()   { local o; did "AMD driver" "$1"; o=$(other_kernels_failed)
                   [ -z "$o" ] || warn "AMD driver, other kernels" "did not build for$( printf ' %s' $o) (headers installed, not running): those kernels would boot without it, and apt reports amdgpu-dkms half-configured until it builds for all -- remove the headers of kernels you will not boot, then: sudo dpkg --configure amdgpu-dkms"; }
build_failed()   { local e; e=$(dkms_build_error); echo "amdgpu-dkms $1 did not build for kernel $(uname -r)${e:+: $e}"; }
driver_source()  { local v; if dkms_installed || dkms_broken; then v=$(dpkg-query -W -f='${Version}' amdgpu-dkms 2>/dev/null); echo "AMD's amdgpu-dkms${v:+ $v}"
                   else v=$(cat /sys/module/amdgpu/version 2>/dev/null)
	# AMD's driver reports <module>.<release as 8 digits>, e.g. 6.16.13 + 30300400 = driver 30.30.4;
	# without a package here it is the kernel's own, or -- in a container -- the host's
                     if [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+\.([0-9]{2})([0-9]{2})([0-9]{2})[0-9]{2}$ ]]; then
                       echo "AMD's amdgpu driver $((10#${BASH_REMATCH[1]})).$((10#${BASH_REMATCH[2]})).$((10#${BASH_REMATCH[3]})) ($v), not installed by a package here"
                     else echo "the kernel's own amdgpu (${v:-$(uname -r)})"; fi; fi; }
install_driver() {  # name url sha256
  local t deb; t=$(mktemp -d); deb=$t/$(basename "$2")
  wget -q -O "$deb" "$2" || { echo "amdgpu-dkms $1: download failed"; rm -rf "$t"; return 1; }
  [ "$(sha256sum < "$deb" | cut -c1-64)" = "$3" ] || { echo "amdgpu-dkms $1: amdgpu-install is not the expected file (sha256)"; rm -rf "$t"; return 1; }
  apt_q install -y "$deb" && apt_q update && DEBIAN_FRONTEND=noninteractive amdgpu-install -y --usecase=dkms >> "$LOG" 2>&1
  built_for_running \
    || { if dkms_broken || dkms_installed; then build_failed "$1"; else echo "amdgpu-dkms $1: amdgpu-install --usecase=dkms failed (see $LOG)"; fi; rm -rf "$t"; return 1; }
  rm -rf "$t"
}
	# the driver and AMD's installer package, with its repositories, before the next driver is tried
remove_driver() {
  DEBIAN_FRONTEND=noninteractive apt-get purge -y amdgpu-dkms amdgpu-dkms-firmware amdgpu-install >> "$LOG" 2>&1
  ! dpkg -s amdgpu-dkms >/dev/null 2>&1
}
	# DRIVERS in order, the first that builds for the running kernel; one that fails is removed first.
	# $1: the release digits of a driver already known to fail here, skipped. Prints what was installed.
install_supported_driver() {
  local d name code url sha out why=""
  for d in "${DRIVERS[@]}"; do
    IFS='|' read -r name code url sha <<< "$d"
    [ -n "${1:-}" ] && [ "$code" = "$1" ] && continue
    if dkms_broken || dkms_installed; then
      remove_driver || { echo "${why:+$why; }the failed amdgpu-dkms could not be removed before trying $name (see $LOG)"; return 1; }
    fi
    if out=$(install_driver "$name" "$url" "$sha"); then echo "AMD's amdgpu-dkms $name${why:+ ($why)}"; return 0; fi
    why="${why:+$why; }$out"
  done
  echo "$why. No driver here builds for kernel $(uname -r): boot a kernel one of them supports and run this again"; return 1
}
	# the release digits of the installed amdgpu-dkms (30300400 for 30.30.4)
driver_code()    { dpkg-query -W -f='${Version}' amdgpu-dkms 2>/dev/null | sed -n 's/^[0-9]*:[0-9.]*\.\([0-9]\{8\}\)-.*/\1/p'; }
stop_for_reboot() {
  report
  echo; echo ">>> Reboot the server and re-run this script. <<<   (it does not reboot by itself)"
  exit 2
}

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo $0 $*"; exit 1; }
touch "$LOG" 2>/dev/null || LOG=/tmp/amd-host-prepare.log
log "amd-host-prepare $* (check-only=$CHECK_ONLY skip-driver=$SKIP_DRIVER boot=$(boot_id))"
runs=$(state_get runs); [ -n "$runs" ] && echo "Continuing: run $((runs + 1)); the previous run was $(state_get last_run)."
state_set runs $(( ${runs:-0} + 1 )); state_set last_run "$(date '+%F %T')"

############################################ 1. the machine ###############################################
step "Operating system"
. /etc/os-release 2>/dev/null
if [ "${ID:-}" = ubuntu ] && [ "${VERSION_ID:-}" = 24.04 ]; then pass "OS" "Ubuntu 24.04 ($PRETTY_NAME)"
else fail "OS" "${PRETTY_NAME:-unknown}: the releases need Ubuntu 24.04"; fi
[ "$(uname -m)" = x86_64 ] && pass "Architecture" "x86_64" || fail "Architecture" "$(uname -m): x86_64 needed"
g=$(ldd --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+$')
if [ -n "$g" ] && [ "${g%%.*}" -ge 2 ] && [ "${g#*.}" -ge 38 ]; then pass "glibc" "$g (2.38 or newer needed)"
else fail "glibc" "${g:-unknown}: 2.38 or newer needed"; fi

step "AMD GPUs on the PCI bus"
gpus=0
for d in /sys/bus/pci/devices/*; do
  [ "$(cat $d/vendor 2>/dev/null)" = 0x1002 ] || continue
  case $(cat $d/class 2>/dev/null) in 0x0300*|0x0380*|0x1200*) gpus=$((gpus + 1)) ;; esac
done
if [ $gpus -gt 0 ]; then pass "AMD GPU (PCI)" "$gpus AMD device(s) on the PCI bus (the GPUs usable here are counted once the driver is loaded)"
else fail "AMD GPU (PCI)" "no AMD GPU on the PCI bus"; fi

step "Network access for the installs"
	# host:port pairs, tested with bash alone (no curl or wget on a minimal install)
for hp in repo.radeon.com:443 archive.ubuntu.com:80 github.com:22; do
  if timeout 15 bash -c "exec 3<>/dev/tcp/${hp%:*}/${hp#*:}" 2>/dev/null; then pass "Reach $hp" "connects"
  elif [ "$hp" = github.com:22 ]; then warn "Reach $hp" "no connection: cloning scailium-installers over SSH will fail"
  else fail "Reach $hp" "no connection: the installs need it"; fi
done

if [ $FAILED = 1 ]; then report; echo "Stopped: fix the FAIL lines above and run again."; exit 1; fi

############################################ 2. OS packages and the sqream user ###########################
step "Ubuntu packages (OpenSSL and the others the release loads, monit, jq, git)"
missing=$(for p in $OS_PACKAGES; do dpkg -s $p >/dev/null 2>&1 || echo $p; done | tr '\n' ' ')
if [ -z "$missing" ]; then pass "Ubuntu packages" "all $(echo $OS_PACKAGES | wc -w) installed"
elif [ $CHECK_ONLY = 1 ]; then warn "Ubuntu packages" "missing: $missing"
else
  apt_q update
  if apt_q install -y --no-install-recommends $missing; then did "Ubuntu packages" "installed: $missing"
  else fail "Ubuntu packages" "apt could not install: $missing (see the log)"; fi
fi

step "User sqream with access to the GPU"
if id sqream >/dev/null 2>&1; then pass "User sqream" "exists"
elif [ $CHECK_ONLY = 1 ]; then warn "User sqream" "missing (would be created)"
else useradd -m -s /bin/bash sqream && did "User sqream" "created" || fail "User sqream" "useradd failed"; fi
	# the units start everything with su - sqream -c "... &>> log": a shell other than bash (Ubuntu's
	# /bin/sh is dash) reads &>> as "run it in the background", so the service detaches and su exits
if id sqream >/dev/null 2>&1; then
  sh_=$(getent passwd sqream | cut -d: -f7)
  if [ "$(basename "$sh_")" = bash ]; then pass "Login shell" "sqream: $sh_"
  elif [ $CHECK_ONLY = 1 ]; then warn "Login shell" "sqream: ${sh_:-none} (would set /bin/bash: the units need bash)"
  else usermod -s /bin/bash sqream && did "Login shell" "sqream: $sh_ -> /bin/bash (the units need bash)" || fail "Login shell" "usermod -s /bin/bash sqream failed"; fi
fi
if id sqream >/dev/null 2>&1; then
  need=""; for grp in render video; do id -nG sqream | tr ' ' '\n' | grep -qx $grp || need="$need $grp"; done
  if [ -z "$need" ]; then pass "GPU groups" "sqream is in render and video"
  elif [ $CHECK_ONLY = 1 ]; then warn "GPU groups" "sqream not in:$need"
  else
	# render and video own the GPU devices; on a fresh system render may not exist until the driver comes
    groupadd -f render; groupadd -f video
    usermod -aG render,video sqream && did "GPU groups" "sqream added to render and video" || fail "GPU groups" "usermod -aG render,video sqream failed"
  fi
fi
step "Limits for sqream (open files, processes)"
	# what diag-sqream-v1.sh expects in /etc/security/limits.conf. With the default 1024 open files,
	# SqreamStorage cannot create the cluster ("Too many open files", measured on a 256-CPU MI355X host)
	# and the installer's create_storage reports success all the same. The units start everything with
	# "su -", whose PAM session applies these limits.
LIMIT_WANT=1000000
limit_ok() { local v; v=$(su - sqream -c "ulimit -$1" 2>/dev/null); [ "$v" = unlimited ] || [ "${v:-0}" -ge "$2" ] 2>/dev/null; }
	# a container without CAP_SYS_RESOURCE cannot raise a hard limit above its own, and pam_limits then
	# refuses every su: there, the highest value it allows
limit_max() { if ( ulimit -H$1 $LIMIT_WANT ) 2>/dev/null; then echo $LIMIT_WANT; else ulimit -H$1; fi; }
if id sqream >/dev/null 2>&1; then
  nf=$(limit_max n); np=$(limit_max u); [ "$np" = unlimited ] && np=$LIMIT_WANT
  if limit_ok Sn $nf && limit_ok Hn $nf && limit_ok Su $np && limit_ok Hu $np; then
    pass "Limits" "sqream: open files $(su - sqream -c 'ulimit -Sn'), processes $(su - sqream -c 'ulimit -Su')"
  elif [ $CHECK_ONLY = 1 ]; then warn "Limits" "sqream: open files $(su - sqream -c 'ulimit -Sn' 2>/dev/null), processes $(su - sqream -c 'ulimit -Su' 2>/dev/null) (would set $nf / $np)"
  else
    sed -i -E '/^sqream[[:space:]]+(soft|hard)[[:space:]]+(nofile|nproc)[[:space:]]/d' /etc/security/limits.conf
    printf 'sqream soft nofile %s\nsqream hard nofile %s\nsqream soft nproc %s\nsqream hard nproc %s\n' $nf $nf $np $np >> /etc/security/limits.conf
    if limit_ok Sn $nf && limit_ok Su $np; then did "Limits" "sqream: open files $nf, processes $np (/etc/security/limits.conf)"
    else fail "Limits" "written to /etc/security/limits.conf, but su - sqream still gets $(su - sqream -c 'ulimit -Sn' 2>&1 | head -1) open files: is pam_limits in /etc/pam.d/su?"; fi
    [ "$nf" = $LIMIT_WANT ] || warn "Limits" "this system allows at most $nf open files (a container?): diag-sqream expects $LIMIT_WANT"
  fi
fi
if [ $FAILED = 1 ]; then report; echo "Stopped: fix the FAIL lines above and run again."; exit 1; fi

############################################ 3. the AMD driver ############################################
step "AMD kernel driver"
installed_boot=$(state_get driver_installed_boot)
if [ $SKIP_DRIVER = 1 ]; then
  driver_loaded && pass "AMD driver" "managed by the image: $(driver_source), loaded" || fail "AMD driver" "--skip-driver, but no amdgpu driver is loaded"
elif driver_loaded; then
	# already there -- installed by this script before a reboot, or by anyone else: used as it is
  if [ -n "$installed_boot" ]; then did "AMD driver" "$(state_get driver_note); loaded after the reboot: $(driver_source)"
  else pass "AMD driver" "already installed and loaded: $(driver_source); not changed"; fi
  state_set driver_installed_boot ""
elif [ -n "$installed_boot" ] && [ "$installed_boot" = "$(boot_id)" ]; then
  warn "AMD driver" "$(state_get driver_note); the server has not been rebooted since"
  stop_for_reboot
elif [ -n "$installed_boot" ]; then
  fail "AMD driver" "installed and the server rebooted, but amdgpu did not load: check 'dkms status', Secure Boot (mokutil --sb-state) and 'dmesg | grep -i amdgpu'"
elif dkms_broken; then
	# an earlier install whose DKMS build failed: build it again for the running kernel, not reinstalled
  if [ $CHECK_ONLY = 1 ]; then
    if built_for_running; then warn "AMD driver" "amdgpu-dkms built for kernel $(uname -r), not for:$(printf ' %s' $(other_kernels_failed))"
    else warn "AMD driver" "amdgpu-dkms is $(dkms_status): its build failed for kernel $(uname -r) (would retry)"; fi
  elif ! get_headers; then
    fail "Kernel headers" "linux-headers-$(uname -r) not available: DKMS cannot build the driver"
  elif { built_for_running || { DEBIAN_FRONTEND=noninteractive dpkg --configure amdgpu-dkms >> "$LOG" 2>&1; built_for_running; }; }; then
    driver_built "$(driver_source): the build that failed before now built for kernel $(uname -r)"
    state_set driver_installed_boot "$(boot_id)"; state_set driver_note "built by the run of $(date '+%F %T')"
    stop_for_reboot
  elif [ "$(state_get driver_ours)" != 1 ]; then
    fail "AMD driver" "$(build_failed "$(driver_code)"): this script did not install it, so it is left as it is"
	# one this script installed: the next driver of DRIVERS, the failed one removed first
  elif msg=$(install_supported_driver "$(driver_code)"); then
    driver_built "$msg installed, built for kernel $(uname -r)"
    state_set driver_installed_boot "$(boot_id)"; state_set driver_note "installed by the run of $(date '+%F %T')"
    stop_for_reboot
  else fail "AMD driver" "$msg"; fi
elif dkms_installed; then
	# someone installed amdgpu-dkms and the server has not loaded it yet: not reinstalled
  warn "AMD driver" "$(driver_source) is installed but not loaded"
  state_set driver_installed_boot "$(boot_id)"; state_set driver_note "found installed but not loaded by the run of $(date '+%F %T')"
  [ $CHECK_ONLY = 1 ] || stop_for_reboot
elif [ $CHECK_ONLY = 1 ]; then
  warn "AMD driver" "none installed (would install amdgpu-dkms 30.30.4, or 31.50 where 30.30.4 does not build for kernel $(uname -r), then ask for a reboot)"
else
  sb=$(mokutil --sb-state 2>/dev/null || true)
  if echo "$sb" | grep -qi "enabled"; then warn "Secure Boot" "enabled: at the next boot enroll the DKMS key (MOK) when asked, or turn Secure Boot off"
  else pass "Secure Boot" "${sb:-not reported (mokutil missing or legacy boot)}"; fi
  apt_q update
  if ! get_headers; then
    fail "Kernel headers" "linux-headers-$(uname -r) not available: DKMS cannot build the driver"
  else
    state_set driver_ours 1
    if msg=$(install_supported_driver); then
      driver_built "$msg installed, built for kernel $(uname -r)"
      state_set driver_installed_boot "$(boot_id)"; state_set driver_note "installed by the run of $(date '+%F %T')"
      stop_for_reboot
    else fail "AMD driver" "$msg"; fi
  fi
fi
if [ $FAILED = 1 ]; then report; echo "Stopped: fix the FAIL lines above and run again."; exit 1; fi

############################################ 4. what the driver shows ######################################
step "GPUs as the driver sees them"
if driver_loaded; then
  if runuser -u sqream -- test -r /dev/kfd -a -w /dev/kfd 2>/dev/null; then pass "/dev/kfd" "sqream can open it"
  else warn "/dev/kfd" "sqream cannot open it yet (groups apply to new logins)"; fi
  n=0; unsupported=""; found=""
  for p in /sys/class/kfd/kfd/topology/nodes/*/properties; do
    [ -r "$p" ] || continue
	# in a container, the nodes of GPUs not given to it can be listed but not read
    v=$(awk '$1=="gfx_target_version"{print $2}' "$p" 2>/dev/null); [ -n "$v" ] && [ "$v" != 0 ] || continue
    n=$((n + 1)); [ -n "${SUPPORTED[$v]:-}" ] && found="${found}${found:+, }${SUPPORTED[$v]}" || unsupported="$unsupported $v"
  done
  if [ $n -gt 0 ] && [ -z "$unsupported" ]; then pass "GPU models" "$n GPU(s): $found"
  elif [ $n -gt 0 ]; then fail "GPU models" "not supported by the releases (gfx_target_version:$unsupported); supported: gfx942, gfx950, gfx1101"
  else warn "GPU models" "the driver lists no GPU yet"; fi
elif [ $CHECK_ONLY = 1 ]; then warn "GPU models" "checked once the driver is loaded"
fi

############################################ 5. scailium-installers #######################################
step "scailium-installers"
if [ -x "$INSTALLER_DIR/Scailium_Engine/scailium-install-v1.sh" ]; then
  pass "scailium-installers" "$INSTALLER_DIR at $(git -C "$INSTALLER_DIR" log -1 --format='%h %ad' --date=short 2>/dev/null)"
elif [ $CHECK_ONLY = 1 ]; then warn "scailium-installers" "not cloned yet ($INSTALLER_DIR)"
elif [ $FAILED = 1 ]; then warn "scailium-installers" "not cloned: fix the FAIL lines first"
elif err=$(git clone -q "$INSTALLER_REPO" "$INSTALLER_DIR" 2>&1); then
  did "scailium-installers" "cloned to $INSTALLER_DIR ($(git -C "$INSTALLER_DIR" log -1 --format='%h' 2>/dev/null))"
else
  log "$err"
  fail "scailium-installers" "could not clone $INSTALLER_REPO: $(echo "$err" | grep -m1 -E 'fatal|denied|error' || echo "$err" | head -1). Copy the repository to $INSTALLER_DIR, or give this server access, and run again"
fi
if [ -x "$INSTALLER_DIR/Scailium_Engine/scailium-install-v1.sh" ]; then
  grep -q -- '-amd|--amd)' "$INSTALLER_DIR/Scailium_Engine/scailium-install-v1.sh" && pass "Installer -amd" "available" || fail "Installer -amd" "this installer has no -amd option: update it"
elif [ $CHECK_ONLY = 0 ] && [ -d "$INSTALLER_DIR" ]; then
	# a clone that checked out nothing (an empty branch) leaves the folder without the installer
  fail "Installer -amd" "$INSTALLER_DIR has no Scailium_Engine/scailium-install-v1.sh: the clone checked out nothing (branch?)"
fi

############################################ report and next steps ########################################
report
if [ $FAILED = 1 ]; then echo "Not ready: fix the FAIL lines and run this again (it continues from here)."; exit 1; fi
if [ $CHECK_ONLY = 1 ]; then echo "Check only: nothing was changed. Run without --check-only to install."; exit 0; fi
state_set ready "$(date '+%F %T')"
cat <<EOF

Ready. Next:
  1. Copy the SQream AMD release (.tar.gz and .sha256) here and check it:  sha256sum -c <release>.tar.gz.sha256
  2. Install it:   cd $INSTALLER_DIR/Scailium_Engine && sudo ./scailium-install-v1.sh -amd /path/<release>.tar.gz
                   (develop_ai_ml: then sudo ./scailium-install-v1.sh -cbo)
  3. License:      sudo cp license.enc /etc/sqream/ && sudo chown sqream:sqream /etc/sqream/license.enc
  4. Start:        sudo systemctl enable --now monit && sudo monit start all && sudo monit status
The full procedure and troubleshooting: the guide "Deploying SQream for AMD GPUs".
EOF
exit 0
