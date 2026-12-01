#!/usr/bin/env bash
# ==============================================================================
# llama-top — live view of llama-server: slots, per-request speed, cache hits.
#
#   llama-top              refresh every second (q to quit)
#   llama-top -n 30        show the last 30 requests (default: fit the terminal)
#   llama-top --once       print one snapshot and exit
#
# Reads llama-server's own journal lines (no /metrics or API key needed):
#   new     prompt tokens actually processed this request
#   cached  prompt tokens reused from the prompt cache (high = fast)
#   hit     cached / (cached + new)
# Totals are colored: green < 3 s, yellow < 10 s, red beyond.
# ==============================================================================
set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:${PATH}"

SERVICE="${LLAMA_SERVICE:-llama-cpp}"
BIN="${LLAMA_BIN_DIR:-/opt/llama-cpp}"
ENV_FILE="${LLAMA_ENV_FILE:-/opt/llama-cpp.env}"
# Not a systemd service (e.g. a hand-started server logging to a file):
#   LLAMA_TOP_LOG_CMD  any command printing lines as `<epoch> <host> <proc>: <log line>`
#   LLAMA_TOP_PID_FILE file holding the server's PID (for CPU/RAM)
LOG_CMD="${LLAMA_TOP_LOG_CMD:-journalctl -u $SERVICE -o short-unix -n 5000 --no-pager -f}"

ROWS="" ONCE=0
while (($#)); do
  case "$1" in
  -n) ROWS="${2:?}"; shift ;;
  --once) ONCE=1 ;;
  -h | --help) sed -n '2,14p' "$0"; exit 0 ;;
  *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

STATE="$(mktemp -d)"
# The log reader (journalctl -f / tail -F) and the awk parser sit several levels
# below this shell; stop the whole tree, or they outlive llama-top.
killtree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do killtree "$child"; done
  kill "$1" 2>/dev/null
}
cleanup() {
  [[ -n "${PARSER_PID:-}" ]] && killtree "$PARSER_PID"
  for c in $(pgrep -P $$ 2>/dev/null); do killtree "$c"; done
  rm -rf "$STATE"
  ((ONCE)) || { tput cnorm 2>/dev/null; tput rmcup 2>/dev/null; }
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

# ── parser: journal lines -> $STATE/{requests,slots,status,unauth} ───────────
# Plain POSIX awk (Debian ships mawk): no gawk-only match() arrays.
# mawk fills a large input buffer before processing a pipe, so with `journalctl -f`
# it would sit on a short backlog forever; -W interactive makes it read line by line.
AWK=(awk)
awk -W version 2>&1 | grep -qi mawk && AWK=(awk -W interactive)
parse() {
  "${AWK[@]}" -v D="$STATE" '
  function num_after(s, key,   i, t) {
    i = index(s, key); if (!i) return ""
    t = substr(s, i + length(key)); sub(/^[ =:\/]+/, "", t)
    if (match(t, /^-?[0-9.]+/)) return substr(t, RSTART, RLENGTH)
    return ""
  }
  function tps(s,   t) { t = s; sub(/ tokens per second.*/, "", t); sub(/.*, +/, "", t); return t }
  function slot_of(s) { return num_after(s, ": id") }
  function write_slots(   f, i) {
    f = D "/slots.tmp"
    for (i = 0; i < nslots; i++) print i "\t" (st[i] == "" ? "idle" : st[i]) "\t" pr[i] "\t" since[i] > f
    close(f); system("mv -f \"" f "\" \"" D "/slots\"")
  }
  function write_status(s,   f) { f = D "/status"; print s > f; close(f) }
  BEGIN { nslots = 4; unauth = 0 }
  {
    ts = $1; line = $0
    if (index(line, "load_model: loading model")) { write_status("loading"); next }
    if (index(line, "n_slots =")) { n = num_after(line, "n_slots ="); if (n != "") nslots = n + 0 }
    if (index(line, "model loaded") || index(line, "listening on")) { write_status("ready"); write_slots(); next }
    if (index(line, "unauthorized")) {
      unauth++; f = D "/unauth"; print unauth "\t" ts > f; close(f); next
    }
    if (index(line, "processing task")) {
      id = slot_of(line); st[id] = "prompt"; pr[id] = 0; since[id] = ts; write_slots(); next
    }
    if (index(line, "prompt processing, n_tokens")) {
      id = slot_of(line); st[id] = "prompt"; pr[id] = num_after(line, "progress ="); write_slots(); next
    }
    if (index(line, "prompt eval time =")) {
      id = slot_of(line); task = num_after(line, "| task")
      pms[task] = num_after(line, "prompt eval time ="); pn[task] = num_after(line, "ms /"); ptps[task] = tps(line)
      next
    }
    if (index(line, " eval time =") && !index(line, "prompt eval")) {
      task = num_after(line, "| task")
      gms[task] = num_after(line, "eval time ="); gn[task] = num_after(line, "ms /"); gtps[task] = tps(line)
      next
    }
    if (index(line, "total time =")) { task = num_after(line, "| task"); tms[task] = num_after(line, "total time ="); next }
    if (index(line, "stop processing: n_tokens")) {
      id = slot_of(line); task = num_after(line, "| task"); rel = num_after(line, "stop processing: n_tokens")
      if (task in pn) {
        cached = rel - pn[task] - gn[task] + 1; if (cached < 0) cached = 0
        f = D "/requests"
        printf "%s\t%s\t%s\t%d\t%d\t%.0f\t%.1f\t%d\t%.1f\t%.0f\n", ts, task, id, pn[task], cached, pms[task], ptps[task], gn[task], gtps[task], tms[task] >> f
        close(f)
        delete pn[task]; delete gn[task]; delete pms[task]; delete gms[task]; delete ptps[task]; delete gtps[task]; delete tms[task]
      }
      st[id] = "idle"; pr[id] = ""; since[id] = ""; write_slots(); next
    }
    # Prompt done, generation running: the next timing line arrives at the end.
    if (index(line, "prompt done") || index(line, "n_decoded")) { id = slot_of(line); if (id != "") { st[id] = "reply"; write_slots() } }
  }'
}

# ── header data ──────────────────────────────────────────────────────────────
envval() { sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | tail -1; }
# Re-read whenever the env file or build changes (model switch, update), so the
# header never shows a model that is no longer loaded.
HEADER_SIG=""
load_header() {
  local sig
  sig="$(stat -c '%Y %s' "$ENV_FILE" "$BIN/.ref" "$BIN/.backend" 2>/dev/null | tr '\n' ' ')"
  [[ "$sig" == "$HEADER_SIG" ]] && return
  HEADER_SIG="$sig"
  local prev="${MODEL:-}"
  MODEL="$(envval LLAMA_ARG_HF_REPO)"; [[ -z "$MODEL" ]] && MODEL="$(basename "$(envval LLAMA_ARG_MODEL)" 2>/dev/null)"
  # A different model: start the request list and averages over.
  if [[ -n "$prev" && "$MODEL" != "$prev" ]]; then
    : >"$STATE/requests" 2>/dev/null
  fi
  BUILD="$(cat "$BIN/.ref" 2>/dev/null || echo ?) ($(cat "$BIN/.backend" 2>/dev/null || echo ?)$([[ "$(envval LLAMA_ARG_DEVICE)" == none ]] && echo ', serving on CPU'))"
  CFG=""
  local kv v
  for kv in threads:LLAMA_ARG_THREADS batch:LLAMA_ARG_UBATCH ctx:LLAMA_ARG_CTX_SIZE; do
    v="$(envval "${kv#*:}")"; [[ -n "$v" ]] && CFG+="${CFG:+  }${kv%%:*} $v"
  done
  [[ -z "$CFG" ]] && CFG="defaults"
  NTHREADS="$(envval LLAMA_ARG_THREADS)"; [[ "$NTHREADS" =~ ^[1-9][0-9]*$ ]] || NTHREADS="$(nproc)"
}
load_header
TICK="$(getconf CLK_TCK 2>/dev/null || echo 100)"

if [[ -t 1 ]]; then
  B=$'\e[1m' D=$'\e[2m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' C=$'\e[36m' N=$'\e[0m'
else
  B="" D="" G="" Y="" R="" C="" N=""
fi

LAST_CPU="" LAST_T="" PROC=""
# Runs in the main shell (not $(...)) so the CPU delta state survives between frames.
proc_update() {
  local pid cpu="" rss="" now ticks
  if [[ -n "${LLAMA_TOP_PID_FILE:-}" ]]; then
    pid="$(cat "$LLAMA_TOP_PID_FILE" 2>/dev/null)"
  else
    pid="$(systemctl show -p MainPID --value "$SERVICE" 2>/dev/null)"
  fi
  if [[ -n "$pid" && "$pid" != 0 && -r "/proc/$pid/stat" ]]; then
    [[ "$pid" != "${LAST_PID:-}" ]] && LAST_CPU="" && LAST_PID="$pid"
    ticks="$(awk '{print $14 + $15}' "/proc/$pid/stat")"
    now="$(date +%s.%N)"
    if [[ -n "$LAST_CPU" ]]; then
      # Share of the threads llama.cpp was given: 1 of 4 busy = 25%. Capped at 100,
      # since the HTTP and housekeeping threads can push it slightly past.
      cpu="$(awk -v a="$LAST_CPU" -v b="$ticks" -v t0="$LAST_T" -v t1="$now" -v hz="$TICK" -v n="$NTHREADS" \
        'BEGIN { d = t1 - t0; if (d <= 0) d = 1; p = (b - a) / hz / d / n * 100; if (p > 100) p = 100; printf "%.0f", p }')"
    fi
    LAST_CPU="$ticks" LAST_T="$now"
    # Container RAM in use, as `free` reports it (lxcfs scopes /proc/meminfo to the
    # container). The process RSS would also count the mmap'd model file and driver
    # mappings, and can exceed the container limit.
    rss="$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf "%.1f / %.1f", (t-a)/1048576, t/1048576}' /proc/meminfo)"
    PROC="$(printf 'CPU %s%% of %s threads  RAM %s GiB  pid %s' "${cpu:-…}" "$NTHREADS" "$rss" "$pid")"
  else
    PROC="${R}service not running${N}"
  fi
}

# GPU line: NVIDIA via nvidia-smi or, in containers without it (NVIDIA's Debian
# nvidia-smi package is a dummy), a tiny NVML query built here once; AMD via sysfs.
GPU="" NVQ=""
NVQ_SRC='/* VRAM/load/temp/power of GPU 0 through NVML, printed like
   nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw (MiB, W) */
#include <dlfcn.h>
#include <stdio.h>
typedef struct { unsigned long long total, free, used; } mem_t;
typedef struct { unsigned int gpu, memory; } util_t;
typedef struct { unsigned int version; unsigned long long total, reserved, free, used; } mem2_t; /* used excludes reserved, like nvidia-smi */
int main(void) {
  void *h = dlopen("libnvidia-ml.so.1", RTLD_NOW);
  if (!h) return 1;
  int (*init)(void) = dlsym(h, "nvmlInit_v2");
  int (*byidx)(unsigned, void **) = dlsym(h, "nvmlDeviceGetHandleByIndex_v2");
  int (*name)(void *, char *, unsigned) = dlsym(h, "nvmlDeviceGetName");
  int (*mem)(void *, mem_t *) = dlsym(h, "nvmlDeviceGetMemoryInfo");
  int (*mem2)(void *, mem2_t *) = dlsym(h, "nvmlDeviceGetMemoryInfo_v2");
  int (*util)(void *, util_t *) = dlsym(h, "nvmlDeviceGetUtilizationRates");
  int (*temp)(void *, int, unsigned *) = dlsym(h, "nvmlDeviceGetTemperature");
  int (*power)(void *, unsigned *) = dlsym(h, "nvmlDeviceGetPowerUsage");
  void *d; char n[96] = "GPU"; mem_t m = {0}; util_t u = {0}; unsigned t = 0, p = 0;
  if (!init || !byidx || !mem || init() || byidx(0, &d) || mem(d, &m)) return 1;
  mem2_t m2 = {0}; m2.version = (unsigned)sizeof(mem2_t) | (2u << 24);
  if (mem2 && !mem2(d, &m2)) { m.used = m2.used; m.total = m2.total; }
  if (name) name(d, n, sizeof n);
  if (util) util(d, &u);
  if (temp) temp(d, 0, &t);
  if (power) power(d, &p);
  printf("%s, %llu, %llu, %u, %u, %.2f\n", n, m.used >> 20, m.total >> 20, u.gpu, t, p / 1000.0);
  return 0;
}
'
nvml_query() {
  if [[ -z "$NVQ" ]]; then
    local d f
    for d in /usr/local/libexec "$STATE"; do
      f="$d/llama-nvml-query"
      if [[ -x "$f" ]]; then NVQ="$f"; break; fi
      if mkdir -p "$d" 2>/dev/null && command -v cc >/dev/null 2>&1 &&
        printf '%s\n' "$NVQ_SRC" | cc -O2 -x c -o "$f" - -ldl 2>/dev/null; then NVQ="$f"; break; fi
    done
    [[ -n "$NVQ" ]] || NVQ=none
  fi
  [[ "$NVQ" != none ]] && timeout 2 "$NVQ"
}
gpu_update() {
  local q name used total util temp pw pct c
  q=""
  if command -v nvidia-smi >/dev/null 2>&1; then
    q="$(timeout 2 nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu,temperature.gpu,power.draw \
      --format=csv,noheader,nounits 2>/dev/null | head -1)"
  fi
  [[ -z "$q" && -e /dev/nvidia0 ]] && q="$(nvml_query 2>/dev/null)"
  if [[ -n "$q" ]]; then
    IFS=',' read -r name used total util temp pw <<<"$q"
    name="$(echo "$name" | sed 's/^ *//; s/NVIDIA //; s/GeForce //')"
    pct=$((${used// /} * 100 / (${total// /} > 0 ? ${total// /} : 1)))
    c="$G"; ((pct >= 75)) && c="$Y"; ((pct >= 92)) && c="$R"
    GPU="$(printf 'GPU %s  VRAM %s%.1f / %.1f GiB (%d%%)%s  load %s%%  %s°C  %s W' "$name" "$c" \
      "$(awk -v m="${used// /}" 'BEGIN{print m/1024}')" "$(awk -v m="${total// /}" 'BEGIN{print m/1024}')" "$pct" "$N" \
      "${util// /}" "$(printf '%.0f' "${temp// /}" 2>/dev/null || echo "${temp// /}")" "$(printf '%.0f' "${pw// /}" 2>/dev/null || echo "${pw// /}")")"
    return
  fi
  local f
  for f in /sys/class/drm/card*/device/mem_info_vram_used; do
    [[ -r "$f" ]] || continue
    used="$(cat "$f")"; total="$(cat "${f%_used}_total" 2>/dev/null || echo 0)"
    ((total > 0)) || continue
    pct=$((used * 100 / total)); c="$G"; ((pct >= 75)) && c="$Y"; ((pct >= 92)) && c="$R"
    GPU="$(printf 'GPU (amdgpu)  VRAM %s%.1f / %.1f GiB (%d%%)%s' "$c" "$(awk -v b="$used" 'BEGIN{print b/1073741824}')" \
      "$(awk -v b="$total" 'BEGIN{print b/1073741824}')" "$pct" "$N")"
    return
  done
  if [[ -e /dev/nvidia0 ]]; then
    GPU="${D}GPU NVIDIA: VRAM unknown (no nvidia-smi, and NVML could not be queried)${N}"
  else
    GPU=""
  fi
}

color_total() { # ms
  awk -v ms="$1" -v g="$G" -v y="$Y" -v r="$R" -v n="$N" \
    'BEGIN { s = ms / 1000; c = (s < 3) ? g : (s < 10) ? y : r; printf "%s%6.1f s%s", c, s, n }'
}

render() {
  local cols lines rows status unauth="" now
  cols="$(tput cols 2>/dev/null || echo 100)"; lines="$(tput lines 2>/dev/null || echo 40)"
  rows="${ROWS:-$((lines - 13))}"; ((rows < 3)) && rows=3
  status="$(cat "$STATE/status" 2>/dev/null || echo '?')"
  # Start-up line older than the journal backlog: a running service is serving.
  [[ "$status" == '?' && "$PROC" != *"not running"* ]] && status=ready
  now="$(date +%H:%M:%S)"

  printf '%sllama-top%s · %s · %s · %s\n' "$B" "$N" "${MODEL:-?}" "$BUILD" "$now"
  printf '%s · %s · status %s\n' "$PROC" "$CFG" \
    "$([[ "$status" == ready ]] && echo "${G}ready${N}" || echo "${Y}${status}${N}")"
  [[ -n "$GPU" ]] && printf '%s\n' "$GPU"
  if [[ -s "$STATE/unauth" ]]; then
    IFS=$'\t' read -r unauth _ <"$STATE/unauth"
    printf '%srejected requests (bad/missing API key): %s%s\n' "$Y" "$unauth" "$N"
  fi
  echo

  printf '%sSLOTS%s ' "$B" "$N"
  if [[ -s "$STATE/slots" ]]; then
    while IFS=$'\t' read -r id st pr since; do
      case "$st" in
      prompt) printf ' %s%s ▶ prompt %3.0f%%%s ' "$C" "$id" "$(awk -v p="${pr:-0}" 'BEGIN{print p*100}')" "$N" ;;
      reply) printf ' %s%s ▶ reply%s ' "$C" "$id" "$N" ;;
      *) printf ' %s%s idle%s ' "$D" "$id" "$N" ;;
      esac
    done <"$STATE/slots"
  else
    printf ' %s(no activity yet)%s' "$D" "$N"
  fi
  printf '\n\n'

  printf '%s%-9s %6s %6s %5s %8s %7s %5s %7s %9s%s\n' "$B" "time" "new" "cached" "hit" "prompt" "pp t/s" "out" "tg t/s" "total" "$N"
  if [[ -s "$STATE/requests" ]]; then
    tail -n "$rows" "$STATE/requests" | tac | while IFS=$'\t' read -r ts task id pn cached pms ptps gn gtps tms; do
      printf '%-9s %6s %6s %4s%% %6.1f s %7s %5s %7s %s\n' \
        "$(date -d "@${ts%.*}" +%H:%M:%S 2>/dev/null || echo ?)" "$pn" "$cached" \
        "$(awk -v c="$cached" -v n="$pn" 'BEGIN{ t = c + n; printf "%.0f", t ? c / t * 100 : 0 }')" \
        "$(awk -v ms="$pms" 'BEGIN{print ms/1000}')" "$ptps" "$gn" "$gtps" "$(color_total "$tms")"
    done
    echo
    awk -F'\t' -v d="$D" -v n="$N" '
      { c++; tg += $9; tt += $10; if ($5 > 0) { w++; wt += $10; wp += $7 } else cold++ }
      END {
        printf "%slast %d: reply %.1f t/s avg", d, c, tg / c
        if (w) printf " · cached %d, avg %.1f s, prompt %.0f t/s", w, wt / w / 1000, wp / w
        if (cold) printf " · uncached %d", cold
        printf "%s\n", n
      }' < <(tail -n 50 "$STATE/requests")
  else
    printf '%s(waiting for requests)%s\n' "$D" "$N"
  fi
  ((ONCE)) || printf '%sq quits%s' "$D" "$N"
}

# ── run ──────────────────────────────────────────────────────────────────────
command -v journalctl >/dev/null || [[ -n "${LLAMA_TOP_LOG_CMD:-}" ]] || { echo "journalctl not found" >&2; exit 1; }
( eval "$LOG_CMD" 2>/dev/null | parse 2>/dev/null ) &
PARSER_PID=$!

if ((ONCE)); then
  # Wait until the parser has worked through the backlog (state files unchanged
  # for 0.6 s, at most 15 s), then print one frame.
  last="" quiet=0
  for _ in $(seq 1 75); do
    sleep 0.2
    now="$(stat -c '%i %s %n' "$STATE"/* 2>/dev/null | md5sum)"
    if [[ "$now" == "$last" ]]; then ((++quiet >= 3)) && break; else quiet=0; fi
    last="$now"
  done
  proc_update; sleep 0.5; proc_update; gpu_update
  render
  exit 0
fi

tput smcup 2>/dev/null; tput civis 2>/dev/null
while :; do
  load_header
  proc_update
  gpu_update
  frame="$(render)"
  printf '\e[H\e[2J%s' "$frame"
  if read -rsn1 -t 1 key 2>/dev/null; then [[ "$key" == q || "$key" == Q ]] && break; fi
done
