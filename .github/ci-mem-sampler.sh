#!/usr/bin/env bash
# Experiment only (never merged): samples the macOS runner's memory while Gradle runs.
#
#   ci-mem-sampler.sh <out file> <interval s>   # loop until killed
#   ci-mem-sampler.sh <out file> once           # one sample
# SAMPLER_START (epoch seconds) sets the zero of the t= column, so a final "once" sample lines up.
#
# Every line goes to stdout (the job log, which survives a killed job) and to <out file>.
# Prefixes, for grep:
#   MEMHW|  the machine: CPU model, CPUs, memory (printed once)
#   MEM|    time, seconds since start, swap, vm_stat in MB, swap page counts, pressure, load
#   MEMP|   the eight biggest processes by footprint (top's MEM: resident plus compressed, which
#           ps's RSS leaves out), the compressed part, pid, command line (classpaths cut)
#   MEMJVM| the full command line of each java process, once per pid (its real heap flags)
#   MEMGC|  jstat -gc of every JVM but the Gradle client, in MB: old gen use/capacity, eden
#           use/capacity, metaspace use, full GCs, full GC seconds, all GC seconds
# This script runs without pipefail on purpose: head closing a pipe must not end a sample.

OUT="$1"
INTERVAL="$2"
SEEN="$OUT.seen"
START=${SAMPLER_START:-$(date +%s)}
JSTAT="${JAVA_HOME:+$JAVA_HOME/bin/}jstat"
touch "$OUT" "$SEEN"

emit() { echo "$1"; echo "$1" >> "$OUT"; }

# Classpaths run to thousands of characters and hide the heap flags behind them.
args_of() { ps -o args= -p "$1" 2>/dev/null | sed -E 's/(-cp|-classpath|--daemon-compilerClasspath) [^ ]+/\1 <cp>/g'; }

sample() {
  local now t swap vm
  now=$(date -u +%H:%M:%S)
  t=$(( $(date +%s) - START ))
  swap=$(sysctl -n vm.swapusage | tr -s ' ')
  # The page size comes from vm_stat's own header: 16384 on Apple silicon, 4096 on Intel. Each
  # count is the line's last field, whatever the label's word count.
  vm=$(vm_stat | awk '
    /page size of/ { ps = $8 }
    /^Pages free/                   { free = $NF }
    /^Pages wired down/             { wired = $NF }
    /^Anonymous pages/              { anon = $NF }
    /^File-backed pages/            { file = $NF }
    /^Pages stored in compressor/   { stored = $NF }
    /^Pages occupied by compressor/ { comp = $NF }
    /^Swapins/                      { si = $NF }
    /^Swapouts/                     { so = $NF }
    END {
      mb = ps / 1048576
      printf "free=%dM wired=%dM anonymous=%dM file=%dM compressed=%dM-in-%dM swapins=%d swapouts=%d",
        free * mb, wired * mb, anon * mb, file * mb, stored * mb, comp * mb, si, so
    }')
  emit "MEM|$now|t=${t}s|swap: $swap|$vm|pressure=$(sysctl -n kern.memorystatus_vm_pressure_level)|load=$(sysctl -n vm.loadavg)"

  top -l 1 -o mem -n 8 -stats pid,mem,cmprs 2>/dev/null | awk '/^PID/ { on = 1; next } on && NF == 3' |
    while read -r pid mem cmprs; do
      emit "MEMP|$now|$mem|cmprs=$cmprs|pid=$pid|$(args_of "$pid" | cut -c1-180)"
    done

  for pid in $(pgrep -x java); do
    args=$(args_of "$pid")
    case "$args" in *GradleWrapperMain*|*sun.tools.jstat*|"") continue ;; esac
    if ! grep -qx "$pid" "$SEEN"; then
      echo "$pid" >> "$SEEN"
      emit "MEMJVM|$now|pid=$pid|$args"
    fi
    gc=$("$JSTAT" -gc "$pid" 2>/dev/null | awk 'NR == 2 {
      printf "old=%d/%dM eden=%d/%dM meta=%dM fgc=%d fgct=%.0fs gct=%.0fs", $8/1024, $7/1024, $6/1024, $5/1024, $10/1024, $15, $16, $NF }')
    emit "MEMGC|$now|pid=$pid|${gc:-no jstat}"
  done
}

if [ "$INTERVAL" = "once" ]; then
  sample
  exit 0
fi
emit "MEMHW|$(sysctl -n machdep.cpu.brand_string)|ncpu=$(sysctl -n hw.ncpu)|memsize=$(( $(sysctl -n hw.memsize) / 1048576 ))M"
while true; do
  sample
  sleep "$INTERVAL"
done
