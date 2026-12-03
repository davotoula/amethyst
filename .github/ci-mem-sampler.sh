#!/usr/bin/env bash
# Experiment only (never merged): samples the macOS runner's memory while Gradle runs.
#
#   ci-mem-sampler.sh <out file> <interval s>   # loop until killed
#   ci-mem-sampler.sh <out file> once           # one sample
# SAMPLER_START (epoch seconds) sets the zero of the t= column, so a final "once" sample lines up.
#
# Every line goes to stdout (the job log, which survives a killed job) and to <out file>.
# Prefixes, for grep:
#   MEM|    time, seconds since start, swap, vm_stat in MB, swap page counts, pressure, load
#   MEMP|   the eight biggest processes by resident size (MB), pid, %cpu, command line (cut)
#   MEMJVM| the full command line of each java process, once per pid (its real heap flags)
#   MEMGC|  jstat -gcutil of each java process over 1 GB resident (GC time, heap use)

OUT="$1"
INTERVAL="$2"
SEEN="$OUT.seen"
START=${SAMPLER_START:-$(date +%s)}
JSTAT="${JAVA_HOME:+$JAVA_HOME/bin/}jstat"
touch "$OUT" "$SEEN"

emit() { echo "$1"; echo "$1" >> "$OUT"; }

sample() {
  local now t swap vm
  now=$(date -u +%H:%M:%S)
  t=$(( $(date +%s) - START ))
  swap=$(sysctl -n vm.swapusage | tr -s ' ')
  vm=$(vm_stat | awk '
    /page size of/ { ps = $8 }
    /^Pages free/                   { free = $3 }
    /^Pages active/                 { act = $3 }
    /^Pages inactive/               { inact = $3 }
    /^Pages wired down/             { wired = $4 }
    /^Pages occupied by compressor/ { comp = $5 }
    /^Swapins/                      { si = $2 }
    /^Swapouts/                     { so = $2 }
    END {
      mb = ps / 1048576
      printf "free=%dM active=%dM inactive=%dM wired=%dM compressor=%dM swapins=%d swapouts=%d",
        free * mb, act * mb, inact * mb, wired * mb, comp * mb, si, so
    }')
  emit "MEM|$now|t=${t}s|swap: $swap|$vm|pressure=$(sysctl -n kern.memorystatus_vm_pressure_level)|load=$(sysctl -n vm.loadavg)"

  ps -axo rss=,pid=,%cpu=,args= | sort -rn | head -8 | while read -r rss pid cpu args; do
    # Classpaths run to thousands of characters and hide the heap flags behind them.
    args=$(echo "$args" | sed -E 's/(-cp|-classpath|--daemon-compilerClasspath) [^ ]+/\1 <cp>/g')
    emit "MEMP|$now|$(( rss / 1024 ))M|pid=$pid|cpu=$cpu|${args:0:180}"
    case "$args" in
      *java*)
        if ! grep -qx "$pid" "$SEEN"; then
          echo "$pid" >> "$SEEN"
          emit "MEMJVM|$now|pid=$pid|$args"
        fi
        if [ "$rss" -gt 1048576 ]; then
          emit "MEMGC|$now|pid=$pid|$("$JSTAT" -gcutil "$pid" 2>&1 | tail -1 | tr -s ' ')"
        fi
        ;;
    esac
  done
}

if [ "$INTERVAL" = "once" ]; then
  sample
  exit 0
fi
emit "MEMGC|columns|S0 S1 E O M CCS YGC YGCT FGC FGCT CGC CGCT GCT (percent used; counts; seconds)"
while true; do
  sample
  sleep "$INTERVAL"
done
