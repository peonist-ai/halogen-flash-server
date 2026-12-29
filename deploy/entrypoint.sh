#!/bin/bash
# halogen-flash-server: source shipped as-is, comments stripped. The README is the documentation.
set -euo pipefail

if [ -n "${HALOGEN_KV_SLOTS+x}" ] && [ -z "${HALOGEN_KV_SLOTS}" ]; then unset HALOGEN_KV_SLOTS; fi

if [ "${1:-}" = halogen ]; then shift; exec /opt/halogen/bin/halogen "$@"; fi

export HSA_DISABLE_COREDUMP_ON_EXCEPTION="${HSA_DISABLE_COREDUMP_ON_EXCEPTION:-1}"
ulimit -c 0

_ag_mode="$(printf '%s' "${HALOGEN_AGENT_GUARD:-}" | tr 'A-Z' 'a-z')"
case "$_ag_mode" in
  ""|0|off|false|no|none) ;;
  watch|hold)
    _ag_set="halogen-spotter-0.6b"
    [ "$_ag_mode" = hold ] && _ag_set="halogen-spotter-0.6b decider-4b"
    for _ag in $_ag_set; do
      case ",${HALOGEN_NPU_MODELS:-}," in
        *,"$_ag",*) ;;
        ,,) export HALOGEN_NPU_MODELS="$_ag" ;;
        *) export HALOGEN_NPU_MODELS="${HALOGEN_NPU_MODELS},$_ag" ;;
      esac
    done
    if [ "$_ag_mode" = hold ]; then
      echo "halogen: HALOGEN_AGENT_GUARD=${HALOGEN_AGENT_GUARD}: halogen-spotter-0.6b (reads tool results) and decider-4b (whether a tool acts outside the conversation) are served on the NPU" >&2
    else
      echo "halogen: HALOGEN_AGENT_GUARD=${HALOGEN_AGENT_GUARD}: halogen-spotter-0.6b (reads tool results) is served on the NPU" >&2
    fi ;;
  *) echo "halogen: HALOGEN_AGENT_GUARD=${HALOGEN_AGENT_GUARD} is not a mode: use off, watch or hold" >&2; exit 1 ;;
esac

oom_adj_raise() {
  local want="${HALOGEN_OOM_SCORE_ADJ:-500}" f="${_hg_proc:-/proc}/$$/oom_score_adj" cur
  case "$want" in
    0) return 0 ;;
    ''|*[!0-9]*) echo "halogen: HALOGEN_OOM_SCORE_ADJ=$want is not 0..1000; left as inherited" >&2; return 0 ;;
  esac
  if [ "$want" -gt 1000 ]; then echo "halogen: HALOGEN_OOM_SCORE_ADJ=$want is not 0..1000; left as inherited" >&2; return 0; fi
  cur=$(cat "$f" 2>/dev/null) || return 0
  case "$cur" in ''|*[!0-9-]*) return 0 ;; esac
  [ "$cur" -ge "$want" ] && return 0
  if echo "$want" > "$f" 2>/dev/null; then
    echo "halogen: oom_score_adj $cur -> $want: if the host runs out of memory, the kernel ends this server before the desktop session or the container runtime (HALOGEN_OOM_SCORE_ADJ=0 leaves it)" >&2
  else
    echo "halogen: NOTE could not raise oom_score_adj from $cur (read-only /proc?); a host out of memory may end other processes first" >&2
  fi
}
oom_adj_raise

ENG_PORT="${HALOGEN_PORT:-8730}"
API_PORT="${HALOGEN_API_PORT:-8731}"
BIND="${HALOGEN_BIND:-127.0.0.1}"

export HALOGEN_VERBOSE="${HALOGEN_VERBOSE:-0}"

default_checkpoint() {
  if [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && [ -f "$1/qwen38-flash-next-w4b.hgn" ]; then
    echo "$1/qwen38-flash-next-w4b.hgn"
  elif [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && [ -f "$1/qwen38-flash-next-ht43.hgn" ]; then

    echo "$1/qwen38-flash-next-ht43.hgn"
  elif [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && [ -f "$1/qwen38-27b-ht4.hgn" ]; then
    echo "$1/qwen38-27b-ht4.hgn"
  elif [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && case "${HALOGEN_DOWNLOAD:-}" in *27b*|*27B*) true ;; *) false ;; esac; then
    echo "$1/qwen38-27b-ht4.hgn"
  elif [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && [ -f "$1/qwen4-35b-a3b-ht4.hgn" ]; then

    echo "$1/qwen4-35b-a3b-ht4.hgn"
  elif [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && [ -f "$1/qwen4-35b-a3b-ht5.hgn" ]; then
    echo "$1/qwen4-35b-a3b-ht5.hgn"
  elif [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && case "${HALOGEN_DOWNLOAD:-}" in *qwen4*ht5*|*Qwen4*ht5*) true ;; *) false ;; esac; then
    echo "$1/qwen4-35b-a3b-ht5.hgn"
  elif [ ! -f "$1/qwen38-flash-next-v2.hgn" ] && case "${HALOGEN_DOWNLOAD:-}" in *qwen4*|*Qwen4*) true ;; *) false ;; esac; then
    echo "$1/qwen4-35b-a3b-ht4.hgn"
  else
    echo "$1/qwen38-flash-next-v2.hgn"
  fi
}
resolve_checkpoint() {
  LEGACY_W4B=0
  if [ -z "${HALOGEN_CHECKPOINT:-}" ]; then
    HALOGEN_CHECKPOINT="$(default_checkpoint "$1")"
    case "$HALOGEN_CHECKPOINT" in */qwen38-flash-next-w4b.hgn) LEGACY_W4B=1 ;; esac
  fi
}
resolve_checkpoint /models
export HALOGEN_CHECKPOINT

hgn_model_id() {
  [ -r "$1" ] || return 0
  [ "$(head -c 4 "$1" 2>/dev/null)" = "HGN1" ] || return 0
  dd if="$1" bs=1 skip=40 count=64 2>/dev/null | tr -d '\000'
}
ENGINE_GEOM="" ENGINE_BIN="" ENGINE_TOOLS=""
engine_refuse() {
  [ "${ENGINE_SOFT:-0}" = 1 ] && return 0
  echo "halogen: $(basename "$1") $2" >&2
  echo "  this image serves Qwen3.8-Flash-Next (qwen38-flash-next-v2.hgn and its other published files) and Qwen3.8-27B" >&2
  echo "  (qwen38-27b-ht4.hgn, from peonist-ai/halogen-qwen3.8-27b-ht4); name one with -e HALOGEN_CHECKPOINT=/models/<file>" >&2
  case " ${HALOGEN_IMAGE_ENGINES:-} " in *" qwen4a3 "*)
    echo "  It serves Qwen4-35B-A3B too (qwen4-35b-a3b-ht4.hgn or qwen4-35b-a3b-ht5.hgn, with the lookup table qwen4-35b-a3b-ht4-ngram.hgn beside it)." >&2 ;; esac
  exit 1
}

verify_engine_file() {
  local f="$1" e="$1" prev="" a; shift
  for a in "$@"; do [ "$prev" = --base ] && e="$a"; prev="$a"; done
  if [ "$e" = "$f" ] && [ -n "${HALOGEN_CHECKPOINT:-}" ]; then
    case "$(hgn_model_id "$f" 2>/dev/null)" in qwen3.8-27b) e="$HALOGEN_CHECKPOINT" ;; esac
  fi
  printf '%s\n' "$e"
}
engine_for_checkpoint() {
  local f="$1" id="" geom=""
  ENGINE_GEOM=flash_next; ENGINE_BIN=/usr/local/bin/flash_serve; ENGINE_TOOLS=/usr/local/bin/halogen-tools
  NGRAM_TABLE_NAME="qwen38-flash-next-ngram.hgn"
  if [ -z "${HALOGEN_IMAGE_ENGINES:-}" ]; then
    ENGINE_GEOM="${HALOGEN_IMAGE_GEOM:-flash_next}"
    if [ "$ENGINE_GEOM" = qwen4a3 ]; then

      NGRAM_TABLE_NAME="qwen4-35b-a3b-ht4-ngram.hgn"
      [ -n "${HALOGEN_MODEL_ID:-}" ] || export HALOGEN_MODEL_ID=halogen-qwen4-35b-a3b
      case "$f" in *.gguf) id="a GGUF" ;; *) if [ -f "$f" ]; then id="$(hgn_model_id "$f")"; fi ;; esac
      case "$id" in ""|qwen4-35b-a3b*) ;; *)
        if [ "${ENGINE_SOFT:-0}" != 1 ]; then
          echo "halogen: $(basename "$f") is not a Qwen4-35B-A3B checkpoint (it is $id); this build serves qwen4-35b-a3b-ht4.hgn and qwen4-35b-a3b-ht5.hgn only." >&2
          exit 1
        fi ;; esac
    fi
    return 0
  fi
  case "$f" in
    *.gguf) geom=flash_next ;;
    *)
      if [ -f "$f" ]; then
        id="$(hgn_model_id "$f")"
        [ -n "$id" ] || { engine_refuse "$f" "is not a halogen checkpoint (no HGN1 header) nor a GGUF."; return 0; }
      fi
      case "$id" in
        qwen3.8-flash-next-mtp*|qwen3.8-flash-next-ngram*|qwen3.8-flash-next-vision*|qwen3.8-flash-next-drafter*|qwen3.8-27b-vision*)

          if [ "${ENGINE_COMPANION_OK:-0}" = 1 ]; then
            case "$id" in qwen3.8-27b-*) geom=dense27 ;; *) geom=flash_next ;; esac
          else
            engine_refuse "$f" "is a companion file ($id), not a model checkpoint."; return 0
          fi ;;
        qwen3.8-flash-next*) geom=flash_next ;;
        qwen3.8-27b-*) geom=dense27 ;;
        qwen4-35b-a3b*ngram*|qwen4-35b-a3b*mtp*|qwen4-35b-a3b*vision*|qwen4-35b-a3b*drafter*)
          if [ "${ENGINE_COMPANION_OK:-0}" = 1 ]; then geom=qwen4a3
          else engine_refuse "$f" "is a companion file ($id), not a model checkpoint."; return 0; fi ;;
        qwen4-35b-a3b*) geom=qwen4a3 ;;
        Qwen/Qwen3.8-27B*|Qwen3.8-27B*)
          engine_refuse "$f" "is a Qwen3.8-27B file in halogen 0.1.x's format ($id); the halogen:0.1.4 image serves it, this one serves the 27B from qwen38-27b-ht4.hgn."; return 0 ;;
        "")
          case "$(basename "$f")" in
            qwen38-27b-*.hgn) geom=dense27 ;;
            qwen4-35b-a3b-*.hgn) geom=qwen4a3 ;;
            *) geom=flash_next ;;
          esac ;;
        *) engine_refuse "$f" "declares the model \"$id\", which no engine in this image serves."; return 0 ;;
      esac ;;
  esac
  case " ${HALOGEN_IMAGE_ENGINES} " in *" $geom "*) ;; *)
    engine_refuse "$f" "needs the $geom engine, which this image does not carry."; return 0 ;; esac
  ENGINE_GEOM="$geom"
  if [ "$geom" != flash_next ]; then
    ENGINE_BIN="/usr/local/bin/flash_serve-$geom"; ENGINE_TOOLS="/usr/local/bin/halogen-tools-$geom"
  fi
  export HALOGEN_IMAGE_GEOM="$geom" HALOGEN_TOOLS_BIN="$ENGINE_TOOLS"

  if [ "$geom" = dense27 ] && [ -z "${HALOGEN_MODEL_ID:-}" ]; then export HALOGEN_MODEL_ID=halogen-qwen3.8-27b; fi
  if [ "$geom" = qwen4a3 ]; then
    NGRAM_TABLE_NAME="qwen4-35b-a3b-ht4-ngram.hgn"
    [ -n "${HALOGEN_MODEL_ID:-}" ] || export HALOGEN_MODEL_ID=halogen-qwen4-35b-a3b
  fi
  return 0
}
ENGINE_SOFT=1 engine_for_checkpoint "$HALOGEN_CHECKPOINT"

CTX_NATIVE=262144 CTX_SERVED=262144 CTX_CAP=1048576 CTX_YARN_CFG=0 CTX_YARN_OPT=4
ctx_info() {
  local out f
  out=$("${_hg_flash_serve:-${ENGINE_BIN:-/usr/local/bin/flash_serve}}" --ctx-info 2>/dev/null) || return 0
  f=$(printf '%s\n' "$out" | awk '$1 == "ctx" && NF == 6 && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9.]+$/ && $6 ~ /^[0-9]+$/ {print $2, $3, $4, $5, $6; exit}')
  [ -n "$f" ] || return 0
  read -r CTX_NATIVE CTX_SERVED CTX_CAP CTX_YARN_CFG CTX_YARN_OPT <<< "$f"
  return 0
}
ctx_info
export HALOGEN_NATIVE_CTX="$CTX_NATIVE"

ENG_SLOTS_DEF=4
[ "${ENGINE_GEOM:-}" = qwen4a3 ] && ENG_SLOTS_DEF=8
ENG_SLOTS="${HALOGEN_KV_SLOTS:-$ENG_SLOTS_DEF}"

ENG_CTX_DEF=262144
[ "$CTX_SERVED" -lt "$ENG_CTX_DEF" ] && ENG_CTX_DEF="$CTX_SERVED"
ENG_CTX="${HALOGEN_CTX:-$ENG_CTX_DEF}"

ENG_POOL="${HALOGEN_KV_POOL_POSITIONS:-}"
if [ -z "$ENG_POOL" ]; then
  ENG_POOL=$(( ENG_CTX * 2 ))
  [ "$ENG_POOL" -gt 1048576 ] && ENG_POOL=1048576
  [ "$ENG_POOL" -lt "$ENG_CTX" ] && ENG_POOL="$ENG_CTX"
fi

kv_rates() {
  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ]; then
    KV_PP=74816; KV_ROWS=69632; SLOT_B=160781653
    if [ "${HALOGEN_KV8:-}" = 1 ]; then KV_PP=41360; KV_ROWS=36176; fi
  elif [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ]; then

    KV_PP=25280; KV_ROWS=22528; SLOT_B=67108864
    if [ "${HALOGEN_KV8:-}" = 1 ]; then KV_PP=14456; KV_ROWS=11704; fi
  else
    KV_PP=29500; KV_ROWS=26624; SLOT_B=120586240
    if [ "${HALOGEN_KV8:-}" = 1 ]; then KV_PP=16712; KV_ROWS=13832; fi
  fi
}

BIG_CTX=262144
BIG_WHY="$BIG_CTX positions"
[ "$CTX_NATIVE" = "$BIG_CTX" ] && BIG_WHY="the native $BIG_CTX"

arena_fits_q4() {
  local KV_PP KV_ROWS SLOT_B f total=""; kv_rates
  for f in "${_hg_sys:-/sys}"/class/drm/card*/device/mem_info_gtt_total; do
    [ -r "$f" ] && total=$(cat "$f" 2>/dev/null) && [ -n "$total" ] && break
  done
  if ! [ "$total" -gt 0 ] 2>/dev/null; then [ "$ENG_POOL" -le 1048576 ]; return; fi
  awk -v s="$ENG_SLOTS" -v c="$ENG_CTX" -v p="$ENG_POOL" -v pool="${HALOGEN_KV_POOL:-1}" -v pp="$KV_PP" -v rr="$KV_ROWS" \
      -v sb="$SLOT_B" -v t="$total" 'BEGIN{ g = 1073741824; kv = (pool == "0" ? s * c * rr : p * pp + s * sb) / g
      exit !(kv + 3.1 + 8.8 + 0.115 * s + 1.5 <= t / g) }'
}
ENG_MAX_TOK="${HALOGEN_MAX_TOK:-32768}"
if [ "$ENG_CTX" -gt "$BIG_CTX" ]; then
  if [ "$ENG_MAX_TOK" -gt 16384 ]; then
    if [ "${ENGINE_GEOM:-flash_next}" != qwen4a3 ]; then
      echo "halogen: context $ENG_CTX is past $BIG_WHY: HALOGEN_MAX_TOK $ENG_MAX_TOK is capped at 16384 here (a larger prefill arena leaves a 1M KV cache no room to stay resident)." >&2
      ENG_MAX_TOK=16384
    elif ! arena_fits_q4; then
      echo "halogen: a ${ENG_POOL}-position KV pool and the HALOGEN_MAX_TOK $ENG_MAX_TOK prefill arena do not both fit this machine's GPU memory limit: HALOGEN_MAX_TOK is capped at 16384 here, so the pool you asked for stays (a smaller HALOGEN_KV_POOL_POSITIONS, or HALOGEN_KV8=1, keeps the larger arena)." >&2
      ENG_MAX_TOK=16384
    fi
  fi
  if [ "${HALOGEN_PROMPT_CACHE:-2}" != "0" ] && [ "${HALOGEN_CACHE_INPLACE:-1}" = "0" ] && [ -z "${HALOGEN_CACHE_FILE:-}" ]; then

    export HALOGEN_CACHE_FILE=/var/tmp/halogen-cache.snapshot
    echo "halogen: context $ENG_CTX is past $BIG_WHY with HALOGEN_CACHE_INPLACE=0: the prompt cache snapshot goes to HALOGEN_CACHE_FILE=$HALOGEN_CACHE_FILE (up to 26.6 GiB at 1M; mount fast storage there, or set the path)." >&2
  fi
fi
[ "$ENG_MAX_TOK" -gt "$ENG_CTX" ] && ENG_MAX_TOK="$ENG_CTX"

ROPE_YARN="${HALOGEN_ROPE_YARN:-}"
if [ "$CTX_YARN_CFG" != 0 ]; then
  if [ -n "$ROPE_YARN" ] && awk -v a="$ROPE_YARN" -v b="$CTX_YARN_CFG" 'BEGIN { exit !(a + 0 > 1 && a + 0 != b + 0) }'; then
    echo "halogen: HALOGEN_ROPE_YARN=$ROPE_YARN, but this model's own config applies static YaRN"        "(factor $CTX_YARN_CFG) at every position. Unset HALOGEN_ROPE_YARN." >&2
    exit 2
  fi
  if [ "$ENG_CTX" -gt "$CTX_SERVED" ]; then
    echo "halogen: HALOGEN_CTX=$ENG_CTX is past $CTX_SERVED, the longest context this model"        "supports (its config's own static YaRN). Lower HALOGEN_CTX." >&2
    exit 2
  fi
elif [ "$CTX_CAP" -le "$CTX_SERVED" ]; then
  if [ "$ENG_CTX" -gt "$CTX_SERVED" ]; then
    echo "halogen: HALOGEN_CTX=$ENG_CTX is past $CTX_SERVED, the longest context this model"        "supports in this engine (native $CTX_NATIVE). Lower HALOGEN_CTX." >&2
    exit 2
  fi
elif [ "$ENG_CTX" -gt "$CTX_NATIVE" ] && [ -z "$ROPE_YARN" ]; then
  cap_name="$CTX_CAP"; [ "$CTX_CAP" = 1048576 ] && cap_name=1M
  factors="$((CTX_CAP / CTX_NATIVE)) for $cap_name"
  [ "$((CTX_CAP / CTX_NATIVE))" -gt 2 ] && factors="$factors, 2 for $((CTX_NATIVE * 2))"
  echo "halogen: HALOGEN_CTX=$ENG_CTX is past the native $CTX_NATIVE. Contexts up to"        "$CTX_CAP need HALOGEN_ROPE_YARN=<factor> ($factors), the"        "model's documented static YaRN, which changes its numerics at every"        "position. Set it deliberately, or lower HALOGEN_CTX." >&2
  exit 2
fi
if [ "$CTX_YARN_CFG" = 0 ] && [ -n "$ROPE_YARN" ] && [ "$ENG_CTX" -le "$CTX_SERVED" ]; then
  echo "halogen: WARNING: HALOGEN_ROPE_YARN=$ROPE_YARN with HALOGEN_CTX=$ENG_CTX at or"        "under the native $CTX_SERVED. Static YaRN rescales every position; the model"        "card advises it only when the context needs it." >&2
fi

kv_budget_note() {

  local KV_PP KV_ROWS SLOT_B; kv_rates
  local kv_gib avail_gib

  kv_gib=$(awk -v s="$ENG_SLOTS" -v c="$ENG_CTX" -v p="$ENG_POOL" -v pool="${HALOGEN_KV_POOL:-1}" -v pp="$KV_PP" -v rr="$KV_ROWS" -v sb="$SLOT_B" 'BEGIN{printf "%.1f", (pool=="0"?s*c*rr:p*pp+s*sb)/1073741824}')

  cache_gib=$(awk -v c="$ENG_CTX" -v on="${HALOGEN_PROMPT_CACHE:-2}" -v ip="${HALOGEN_CACHE_INPLACE:-1}" -v f="${HALOGEN_CACHE_FILE:-}" -v n="${HALOGEN_CACHE_ENTRIES:-}" -v s="$ENG_SLOTS" -v br="${HALOGEN_CACHE_BRANCHES:-2}" -v s3="${HALOGEN_CACHE_SNAP3:-1}" -v rr="$KV_ROWS" -v fu="${HALOGEN_CACHE_FULL:-1}" -v rp="${HALOGEN_CACHE_REPLY:-1}" -v pm="${HALOGEN_PROMPT_CACHE:-2}" -v sb="$SLOT_B" 'BEGIN{if (n=="") n = s * (1 + br*((s3=="0")?1:2) + ((fu=="0")?0:1) + ((rp=="0" || pm=="1")?0:1)); printf "%.1f", (on==0 || f!="")?0:(ip!="0"?n*sb/1073741824:c*rr/1073741824)}')

  local mi="${_hg_proc:-/proc}/meminfo" cma_gib=0 free_gib=""
  avail_gib=$(awk '/^MemAvailable/{a=$2} /^CmaFree/{c=$2} /^CmaTotal/{ct=$2; hc=1} END{if (hc && c > ct) c = ct; if (a != "") printf "%.1f", (a-c)/1048576}' "$mi" 2>/dev/null || echo "?")
  cma_gib=$(awk '/^CmaFree/{c=$2; f=1} /^CmaTotal/{ct=$2; hc=1} END{if (!f) print "0.0"; else {if (hc && c > ct) c = ct; printf "%.1f", c/1048576}}' "$mi" 2>/dev/null || echo 0)
  free_gib=$(awk '/^MemFree/{printf "%.1f", $2/1048576}' "$mi" 2>/dev/null || echo "")

  local wt="68 GiB" w_gib=68 ft=""
  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] && { wt="19 GiB"; w_gib=19; case "$HALOGEN_CHECKPOINT" in *-ht5.hgn) wt="23 GiB"; w_gib=23 ;; esac; }
  if ckpt_facts; then
    wt="${CK_RES_GIB} GiB (read from the checkpoint)"; w_gib=$CK_RES_GIB
  elif is_gguf; then
    ft=$(gguf_file_type "$HALOGEN_CHECKPOINT")
    case "$ft" in
      15) wt="80 GiB (a K-quant GGUF trunk, file type 15, repacked into RAM)"; w_gib=80 ;;
      30) wt="72 GiB (an 8-bit GGUF trunk, file type 30, repacked into RAM)"; w_gib=72 ;;
      *)  wt="72 GiB or more (a GGUF trunk of file type ${ft:-unknown}, repacked into RAM; measured for types 30 and 15 only)"; w_gib=72 ;;
    esac
  fi

  local scratch_gib tower_gib=0 ws
  ws=$(work_split)
  scratch_gib=$(echo "$ws" | awk '{printf "%.1f", $1 + $2}')
  [ -n "${HALOGEN_VISION_TOWER:-}" ] && [ "${HALOGEN_VISION_TOWER:-0}" != "0" ] && tower_gib=0.84
  [ "$tower_gib" = 0.84 ] && [ "${ENGINE_GEOM:-flash_next}" = dense27 ] && tower_gib=0.86
  local w0_gib=$w_gib
  w_gib=$(awk -v w="$w_gib" -v s="$scratch_gib" -v t="$tower_gib" 'BEGIN{printf "%.1f", w + s + t}')
  used_gib=$(awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} /^CmaFree/{c=$2} /^CmaTotal/{ct=$2; hc=1} END{if (hc && c > ct) c = ct; printf "%.1f", (t-a+c)/1048576}' "$mi" 2>/dev/null || echo "0")

  if [ -n "$free_gib" ] && [ "$avail_gib" != "?" ] && [ -n "$avail_gib" ] \
     && awk -v f="$free_gib" -v a="$avail_gib" 'BEGIN{exit !(f < 1.5 && a >= 4)}'; then
    echo "halogen: NOTE only ${free_gib} GiB of host RAM is free right now (MemFree), though ${avail_gib} GiB is reclaimable (MemAvailable). A start can stall while the kernel frees file cache for the GPU's allocations; if loading hangs, dropping the page cache on the host (sync; echo 3 > /proc/sys/vm/drop_caches, as root) releases it." >&2
  fi
  if awk -v c="$cma_gib" 'BEGIN{exit !(c >= 1)}'; then
    echo "halogen: NOTE ${cma_gib} GiB of the memory counted as available is a contiguous-allocator pool the GPU cannot use; the budget below leaves it out." >&2
  fi

  if [ "${ENGINE_GEOM:-flash_next}" != dense27 ] && awk -v u="$used_gib" 'BEGIN{exit !(u >= 10)}'; then
    echo "halogen: WARNING ${used_gib} GiB of host RAM is in use before this server starts. The server sizes itself from the machine's total and leaves a fixed" \
         "reserve for the OS and the model's $([ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] && echo 19.1 || echo 47.7) GiB lookup table, which is read through the file cache; whatever is already using those ${used_gib} GiB comes out of that cache." \
         "Expect every prompt to read the table from disk, prefill to run several times slower than published, and pauses of a minute or more. Stop the other" \
         "workloads, or run this server on a host of its own." >&2
  fi
  local tbl_note="including the large lookup table it reads from disk and never holds. "
  [ "${ENGINE_GEOM:-flash_next}" = dense27 ] && tbl_note="in its startup ledger. "
  if [ "${HALOGEN_KV_POOL:-1}" = "0" ]; then
    echo "halogen: KV budget ${ENG_SLOTS} slot(s) x ${ENG_CTX} ctx = ${kv_gib} GiB" \
         "(~$((KV_ROWS / 1024)) KiB/position/slot, HALOGEN_KV_POOL=0) + ${cache_gib} GiB prompt cache in RAM${HALOGEN_CACHE_FILE:+ (snapshot on file)}, on top of roughly ${wt}" \
         "of weights and ${scratch_gib} GiB of working memory (HALOGEN_MAX_TOK ${ENG_MAX_TOK}). Those last two are estimates for this pre-flight check; the engine prints its measured figures once loaded," \
         "${tbl_note}MemAvailable now ${avail_gib} GiB."
  else
    echo "halogen: KV budget ${ENG_SLOTS} slot(s) over one ${ENG_POOL}-position pool (each request up to ${ENG_CTX}) = ${kv_gib} GiB" \
         "(~$((KV_PP / 1024)) KiB/position incl. block scratch + ~$((SLOT_B / 1048576)) MiB/slot) + ${cache_gib} GiB prompt cache in RAM${HALOGEN_CACHE_FILE:+ (snapshot on file)}, on top of roughly ${wt}" \
         "of weights and ${scratch_gib} GiB of working memory (HALOGEN_MAX_TOK ${ENG_MAX_TOK}). Those last two are estimates for this pre-flight check; the engine prints its measured figures once loaded," \
         "${tbl_note}MemAvailable now ${avail_gib} GiB."
  fi

  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ]; then
    local d_floor
    d_floor=$(awk -v pool="$ENG_POOL" -v pp="$KV_PP" -v mt="$ENG_MAX_TOK" -v s="$ENG_SLOTS" -v pl="${HALOGEN_KV_POOL:-1}" -v kt="${HALOGEN_PREFILL_KEEP_TRUNK:-}" \
      'BEGIN{ p = pool * pp / 1073741824; if (pl == "0") p *= s; f = p + 4.9 + 0.29 * mt / 1024 + 0.17 * ((s < 1 ? 1 : s) - 1) + 2.7 + 1.5; if (f > 16 || kt == "1") f = 16; printf "%.1f", f }')

    awk -v w="$(awk -v a="$w0_gib" -v t="$tower_gib" 'BEGIN{printf "%.2f", a + t}')" -v fl="$d_floor" -v av="$avail_gib" 'BEGIN{ if (av != "?" && w+fl > av)
      printf "halogen: WARNING: the weights (%.1f GiB) and this start'"'"'s pin floor (%.1f GiB: the pool, the working memory, the server'"'"'s own share and a margin) are more than the %.1f GiB this host has available now.\n  If startup ends in \"checkpoint: refusing to pin\", the message names what to lower: HALOGEN_MAX_TOK, HALOGEN_KV8=1, HALOGEN_KV_POOL_POSITIONS, HALOGEN_KV_SLOTS.\n", w, fl, av > "/dev/stderr" }'
  else
  awk -v kv="$kv_gib" -v cg="$cache_gib" -v av="$avail_gib" -v w="$w_gib" -v pp="$KV_PP" -v k8="${HALOGEN_KV8:-}" 'BEGIN{ if (av != "?" && kv+cg+w+16 > av)
    printf "halogen: WARNING: that budget is close to or over what this host has free (the engine refuses the last pin under 16 GiB of MemAvailable).\n  If startup ends in \"checkpoint: refusing to pin\" or \"HIP ... out of memory\", lower HALOGEN_MAX_TOK to 16384 (the working memory, about 4 GiB back on the default checkpoint and 1.6 on w4b, for about 9%% of prefill speed)\n  or HALOGEN_KV_POOL_POSITIONS (the pool, ~%.1f KiB a position); a %s-position pool fits only with HALOGEN_MAX_TOK=16384.\n", pp / 1024, (k8 == "1") ? "2,097,152" : "1,048,576" > "/dev/stderr" }'
  fi

  local npu_b=0 npu_gib fl
  command -v npu_host_bytes >/dev/null 2>&1 && npu_b=$(npu_host_bytes)
  if [ "${npu_b:-0}" -gt 0 ]; then
    npu_gib=$(awk -v b="$npu_b" 'BEGIN{printf "%.1f", b / 1073741824}')
    fl="${HALOGEN_NPU_HOST_FLOOR_GIB:-4}"

    echo "halogen: NPU models: up to about ${npu_gib} GiB of host memory (the size of their files, pinned), on top of the budget above. Part of it is taken at start, before any request (a speech model takes most of its share then), and the rest as the models are used; only leaving a model out of HALOGEN_NPU_MODELS avoids its share."
    awk -v kv="$kv_gib" -v cg="$cache_gib" -v av="$avail_gib" -v w="$w_gib" -v npu="$npu_gib" -v fl="$fl" 'BEGIN{ if (av != "?" && kv+cg+w+npu+fl > av)
      printf "halogen: WARNING: with these NPU models the host does not have room for everything once it is in use: %.1f GiB for the Flash model (weights, pool, prompt cache) and %.1f for the NPU models against %.1f GiB available now.\n  Pinned memory cannot be swapped, so the host runs out of memory. Name fewer models in HALOGEN_NPU_MODELS, or lower HALOGEN_KV_POOL_POSITIONS.\n%s", kv+cg+w, npu, av,
        (fl + 0 > 0) ? sprintf("  The NPU engine answers 503 instead of taking a new buffer while MemAvailable is under %s GiB (HALOGEN_NPU_HOST_FLOOR_GIB).\n", fl) : "" > "/dev/stderr" }'
  fi
}

gguf_file_type() {
  "${_hg_tools:-${ENGINE_TOOLS:-/usr/local/bin/halogen-tools}}" gguf-type "$1" 2>/dev/null || true
}

gguf_header() {
  local f="$2" first
  first=$(printf '%s' "$f" | sed 's/-[0-9]\{5\}-of-\([0-9]\{5\}\)\.gguf$/-00001-of-\1.gguf/')
  [ -f "$first" ] && f="$first"
  local tools="${_hg_tools:-${ENGINE_TOOLS:-/usr/local/bin/halogen-tools}}"

  if [ "$1" = gguf-geom ] && [ -x "${_hg_tools_geom:-/usr/local/bin/halogen-tools-qwen4a3}" ]; then tools="${_hg_tools_geom:-/usr/local/bin/halogen-tools-qwen4a3}"; fi
  "$tools" "$1" "$f" 2>/dev/null || true
}

gguf_flash_only() {
  local arch key got want
  arch=$(gguf_header gguf-arch "$1")
  if [ -n "$arch" ] && [ "$arch" != qwen4exp ]; then
    echo "halogen: $(basename "$1") is a GGUF of architecture '$arch'; this image reads GGUF files of Qwen3.8-Flash-Next (qwen4exp) only, so it is refused." >&2
    echo "  Qwen4-35B-A3B and Qwen3.8-27B are served only from their own .hgn checkpoints (docs/gguf.md)." >&2
    exit 1
  fi

  read -r key got want <<<"$(gguf_header gguf-geom "$1")"
  [ -n "$want" ] || return 0
  echo "halogen: $(basename "$1") is a GGUF with $key = $got, expected $want; this image reads GGUF files of Qwen3.8-Flash-Next only, so it is refused." >&2
  echo "  Qwen4-35B-A3B is served from its own .hgn checkpoint (docs/gguf.md; for a fine-tune, \`halogen quant\` makes one from BF16 safetensors)." >&2
  exit 1
}

gtt_note() {
  local KV_PP KV_ROWS SLOT_B; kv_rates
  local sys="${_hg_sys:-/sys}" f used="" total="" holders
  for f in "$sys"/class/drm/card*/device/mem_info_gtt_used; do
    [ -r "$f" ] || continue
    used=$(cat "$f" 2>/dev/null) || continue
    total=$(cat "${f%used}total" 2>/dev/null) || continue
    [ -n "$used" ] && [ -n "$total" ] && break
  done
  if [ -z "$used" ] || [ -z "$total" ]; then
    echo "halogen: GTT in use before this start: unknown (no amdgpu sysfs node is readable from this container)"
    return 0
  fi

  local need_gib arena_gib
  arena_gib=$(work_split | awk '{print $1}')
  need_gib=$(awk -v s="$ENG_SLOTS" -v c="$ENG_CTX" -v p="$ENG_POOL" -v pool="${HALOGEN_KV_POOL:-1}" -v a="$arena_gib" \
    -v pp="$KV_PP" -v rr="$KV_ROWS" -v sb="$SLOT_B" 'BEGIN{printf "%.1f", (pool=="0"?s*c*rr:p*pp+s*sb)/1073741824 + a}')
  local used_gib total_gib free_gib
  used_gib=$(awk -v u="$used" 'BEGIN{printf "%.1f", u/1073741824}')
  total_gib=$(awk -v t="$total" 'BEGIN{printf "%.1f", t/1073741824}')
  free_gib=$(awk -v u="$used" -v t="$total" 'BEGIN{printf "%.1f", (t-u)/1073741824}')
  holders="?"
  if [ -d "$sys/class/kfd/kfd/proc" ] && [ -r "$sys/class/kfd/kfd/proc" ]; then
    holders=$(ls "$sys/class/kfd/kfd/proc" 2>/dev/null | wc -l | tr -d ' ')
  fi
  echo "halogen: GTT in use before this start: ${used_gib} GiB of ${total_gib} (${free_gib} free; this start puts about ${need_gib} GiB there)"
  if awk -v u="$used" 'BEGIN{exit !(u >= 2147483648)}'; then
    if [ "$holders" = "0" ]; then
      echo "halogen: WARNING ${used_gib} GiB of GTT is in use and no process holds the GPU, as far as this container can see (/sys/class/kfd/kfd/proc is empty)." >&2
      echo "  That is memory a previous engine's exit did not give back: the driver kept it (issue #79; four hosts, each after a GPU process ended while the driver had work in flight)." >&2
      echo "  Removing and restarting containers does not release it. Check on the host: cat /sys/class/drm/card*/device/mem_info_gtt_used, and fuser -v /dev/kfd." >&2
      echo "  If nothing holds /dev/kfd and the figure does not fall, reboot the host before starting this server; a start on top of it can hang at \"reserving the KV pool\" with the process unkillable." >&2
    elif [ "$holders" != "?" ]; then
      echo "halogen: NOTE ${used_gib} GiB of GTT is held by ${holders} process(es) on this host before this start (another model, or a previous engine still exiting). This server starts on what is left, and shares the GPU with them."
    else
      echo "halogen: NOTE ${used_gib} GiB of GTT is in use before this start (another model on this host, or a previous engine's memory the driver kept; /sys/class/kfd/kfd/proc is not readable here to tell which)."
    fi
  fi
  if awk -v f="$free_gib" -v n="$need_gib" 'BEGIN{exit !(f < n)}'; then
    echo "halogen: refusing to start: ${free_gib} GiB of GTT is free and this configuration needs about ${need_gib} GiB there." >&2
    echo "  A start that cannot place its pool does not fail, it blocks inside the driver (issue #79). Free the GTT first (stop the other GPU workloads, or reboot if nothing holds it), or lower HALOGEN_KV_POOL_POSITIONS / HALOGEN_MAX_TOK to fit ${free_gib} GiB." >&2

    local carve_b=0 carve_gib=0 memtotal_gib=0
    for f in /sys/class/drm/card*/device/mem_info_vram_total; do
      [ -r "$f" ] || continue
      local v; v=$(cat "$f" 2>/dev/null || echo 0)
      [ "${v:-0}" -gt "$carve_b" ] && carve_b=$v
    done
    carve_gib=$(awk -v b="$carve_b" 'BEGIN{printf "%.1f", b/1073741824}')

    [ -n "${HALOGEN_UMA_CARVEOUT_GIB:-}" ] && carve_gib=$HALOGEN_UMA_CARVEOUT_GIB
    memtotal_gib=$(awk '/MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || echo 0)
    if awk -v c="$carve_gib" 'BEGIN{exit !(c >= 8.0)}'; then
      echo "  LIKELY CAUSE: ${carve_gib} GiB of this machine's RAM is carved out for the iGPU in firmware, and the OS reports only ${memtotal_gib} GiB as a result. GTT is sized from that smaller total, which is why only ${total_gib} GiB of it exists." >&2
      echo "  This server does not want a carve-out at all: it drives the GPU through GTT and allocates from the same unified memory whichever way the BIOS option is left, so a large one buys it nothing and costs it the file cache the model's lookup table is read through." >&2
      echo "  Set the UMA frame buffer size (or dedicated graphics memory) to its explicit MINIMUM rather than Auto, and start again. Measured: on a GMKtec EVO-X2, Auto took 64 GiB of a 128 GB machine and the weights could not load until it was changed." >&2
    else

      local w=68 hint_gib rest_gib
      ckpt_facts && w=$CK_RES_GIB
      rest_gib=$(work_split | awk '{print $2}')
      hint_gib=$(awk -v w="$w" -v n="$need_gib" -v r="$rest_gib" 'BEGIN{printf "%.0f", w + n + r + 16}')
      echo "  This host reports ${memtotal_gib} GiB of RAM in total. This server needs about ${hint_gib} GiB of addressable unified memory for the checkpoint, so if that figure is far below what is physically installed, check the BIOS for an iGPU memory carve-out: it is taken before Linux boots and nothing on the host reports the memory as missing." >&2
    fi
    exit 1
  fi
}

host_preflight() {
  local sys="${_hg_sys:-/sys}" dev="${_hg_dev:-/dev}" bad=0 p v gpus="" found=0
  if [ ! -e "$dev/kfd" ]; then
    if [ -e "$dev/dxg" ]; then
      echo "halogen: this looks like WSL2: /dev/dxg is here and /dev/kfd is not. WSL2 is not a supported host for this server; run it on Linux on the machine itself." >&2
    else
      echo "halogen: there is no /dev/kfd in this container, so the GPU was not passed in." >&2
      echo "  Add  --device /dev/kfd --device /dev/dri  and, with podman, --group-add keep-groups (with docker: --group-add video --group-add render)." >&2
    fi
    bad=1
  elif [ ! -r "$dev/kfd" ] || [ ! -w "$dev/kfd" ]; then
    echo "halogen: WARNING /dev/kfd is here but this user may not be able to open it. If the engine cannot find the GPU, check the group mapping: --group-add keep-groups with podman, --group-add video --group-add render with docker." >&2
  fi
  if [ "$bad" = 0 ] && ! ls "$dev"/dri/renderD* >/dev/null 2>&1; then
    echo "halogen: WARNING there is no render node under /dev/dri in this container; pass --device /dev/dri as well as /dev/kfd." >&2
  fi
  for p in "$sys"/class/kfd/kfd/topology/nodes/*/properties; do
    [ -r "$p" ] || continue
    v=$(awk '$1 == "gfx_target_version" {print $2; exit}' "$p" 2>/dev/null)
    case "$v" in ""|0) continue ;; esac
    gpus="$gpus $v"
    [ "$v" = "110501" ] && found=1
  done
  if [ -n "$gpus" ] && [ "$found" = 0 ]; then
    echo "halogen: the GPU here is not a Strix Halo (gfx1151): the kernel reports gfx_target_version$gpus, and this server is built for gfx1151 (110501) only." >&2
    bad=1
  fi
  return "$bad"
}

download_room_check() {
  local need_k free_k have_k
  need_k=$(( (${2:-0} + 1023) / 1024 ))
  [ "$need_k" -gt 0 ] || return 0
  free_k=$(df -Pk "$1" 2>/dev/null | awk 'NR == 2 {print $4}')
  [ -n "$free_k" ] || return 0
  have_k=$(du -sk "$1"/.cache/huggingface 2>/dev/null | awk '{s += $1} END {print s + 0}')
  if [ $((free_k + have_k)) -lt "$need_k" ]; then
    echo "halogen: $1 has $(awk -v k="$free_k" 'BEGIN{printf "%.1f", k/1048576}') GiB free and the download needs about $(awk -v k="$((need_k - have_k))" 'BEGIN{printf "%.1f", k/1048576}') GiB more. Nothing was downloaded." >&2
    echo "  Free space on the models volume, or mount a larger one, and start again." >&2
    return 1
  fi
  return 0
}

hub_list() {
  local to=""; command -v timeout > /dev/null 2>&1 && to="timeout 60"
  HF_HUB_OFFLINE=0 HF_HUB_DISABLE_TELEMETRY=1 $to python3 - "$1" 2>/dev/null <<'PY' || true
import sys
try:
    from huggingface_hub import HfApi
    for f in HfApi().list_repo_tree(sys.argv[1], recursive=True):
        size = getattr(f, "size", None)
        if size is not None:
            print(f.path, size)
except Exception:
    pass
PY
}

tokenizer_present() {
  [ -f "$(dirname "$HALOGEN_CHECKPOINT")/tokenizer/tokenizer.json" ] || [ -f "${HALOGEN_TOKENIZER:-/tokenizer}/tokenizer.json" ]
}

companions_missing() {
  local dir base; dir="$(dirname "$HALOGEN_CHECKPOINT")"; base="$(basename "$HALOGEN_CHECKPOINT")"
  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ]; then
    :
  elif [ "$base" = "qwen38-flash-next-w4b.hgn" ]; then
    [ -f "$dir/${base%.hgn}.overlay.hgn" ] || echo "${base%.hgn}.overlay.hgn"
  elif [ -z "${HALOGEN_NGRAM_TABLE:-}" ] && ckpt_facts && [ "$CK_HAS_TABLE" = "0" ]; then
    [ -f "$dir/$NGRAM_TABLE_NAME" ] || [ -f "$dir/${base%.hgn}-ngram.hgn" ] || echo "$NGRAM_TABLE_NAME"
  fi
  return 0
}

download_plan() {
  local base side listing="$1"
  base="$(basename "$HALOGEN_CHECKPOINT")"
  side="${base%.hgn}.overlay.hgn"
  echo "$base"
  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ]; then
    if [ -n "$listing" ]; then printf '%s\n' "$listing" | awk -v v="$(vision_name)" '$1 == v {print $1}'
    else vision_name; fi
    return 0
  fi
  if [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ]; then
    if [ -z "${HALOGEN_NGRAM_TABLE:-}" ]; then
      if [ -n "$listing" ]; then printf '%s\n' "$listing" | awk -v t="$NGRAM_TABLE_NAME" '$1 == t {print $1}'
      else echo "$NGRAM_TABLE_NAME"; fi
    fi
    if [ -n "$listing" ]; then printf '%s\n' "$listing" | awk -v v="$(vision_name)" '$1 == v {print $1}'
    else vision_name; fi
    return 0
  fi
  if [ -n "$listing" ]; then
    printf '%s\n' "$listing" | awk -v s="$side" '$1 == s {print $1}'
    [ "$base" = "qwen38-flash-next-w4b.hgn" ] || [ -n "${HALOGEN_NGRAM_TABLE:-}" ] \
      || printf '%s\n' "$listing" | awk -v t="$NGRAM_TABLE_NAME" '$1 == t {print $1}'
    printf '%s\n' "$listing" | awk '$1 == "qwen38-flash-next-vision.hgn" {print $1}'
  else
    if [ "$base" = "qwen38-flash-next-w4b.hgn" ]; then echo "$side"
    elif [ -z "${HALOGEN_NGRAM_TABLE:-}" ]; then echo "$NGRAM_TABLE_NAME"; fi
    echo "qwen38-flash-next-vision.hgn"
  fi
}

download_plan_bytes() {
  printf '%s\n' "$1" | awk -v dir="$2" -v plan="$(printf '%s ' $3)" -v tok="${4:-1}" '
    BEGIN { n = split(plan, p, " "); for (i = 1; i <= n; i++) want[p[i]] = 1 }
    ($1 in want) || (tok == 1 && $1 ~ /^tokenizer\//) {
      f = dir "/" $1; have = -1
      cmd = "stat -c %s \"" f "\" 2>/dev/null || stat -f %z \"" f "\" 2>/dev/null"
      if ((cmd | getline have) <= 0) have = -1
      close(cmd)
      if (have + 0 != $2 + 0) s += $2
    }
    END { printf "%.0f\n", s + 0 }'
}

maybe_download() {
  [ -n "${HALOGEN_DOWNLOAD:-}" ] || return 0

  local dir base files="" tok=0 fresh=0
  dir="$(dirname "$HALOGEN_CHECKPOINT")"; base="$(basename "$HALOGEN_CHECKPOINT")"
  if [ -f "$HALOGEN_CHECKPOINT" ]; then
    is_gguf && return 0
    files=$(companions_missing)
    tokenizer_present || tok=1
    { [ -n "$files" ] || [ "$tok" = 1 ]; } && [ -w "$dir" ] || return 0
  else

    if is_gguf_path; then
      echo "halogen: $HALOGEN_CHECKPOINT is a GGUF and is not there; GGUF files are not downloaded by this image." >&2
      echo "  Put the file (every shard of a split) in the models volume and point HALOGEN_CHECKPOINT at any shard." >&2
      exit 1
    fi
    if [ ! -w "$dir" ]; then
      echo "halogen: HALOGEN_DOWNLOAD is set but $dir is not writable." >&2
      echo "  The models volume must be read-WRITE to download into it." >&2
      echo "  Mount it as -v <path>:/models  (drop the :ro)." >&2
      exit 1
    fi
    fresh=1
    tokenizer_present || tok=1
  fi
  local listing plan f need=""
  listing=$("${_hg_hub_list:-hub_list}" "$HALOGEN_DOWNLOAD") || listing=""
  if [ "$fresh" = 1 ]; then
    if [ -n "$listing" ] && ! printf '%s\n' "$listing" | awk -v b="$base" '$1 == b {f = 1} END {exit !f}'; then
      echo "halogen: $HALOGEN_DOWNLOAD has no $base. The checkpoints it holds:" >&2
      printf '%s\n' "$listing" | awk '$1 ~ /\.hgn$/ && $1 !~ /overlay|vision|mtp|ngram/ {printf "  /models/%s\n", $1}' >&2
      echo "  Point HALOGEN_CHECKPOINT at one of them." >&2
      exit 1
    fi

    for f in $(download_plan "$listing"); do [ -e "$dir/$f" ] || files="$files $f"; done
  fi
  plan=$(printf '%s\n' $files)
  if [ -n "$listing" ]; then
    need=$(download_plan_bytes "$listing" "$dir" "$plan" "$tok")
    case "$need" in
      ""|*[!0-9]*)
        echo "halogen: WARNING: could not size this download, so the free space on $dir is not checked first." >&2
        need="" ;;
      *) download_room_check "$dir" "$need" || exit 1 ;;
    esac
  else
    echo "halogen: the Hub did not list $HALOGEN_DOWNLOAD's files, so the free space on $dir is not checked first." >&2
  fi

  echo "halogen: downloading from $HALOGEN_DOWNLOAD into $dir:$(printf ' %s' $plan)$([ "$tok" = 1 ] && echo ' and the tokenizer')${need:+ ($(awk -v b="$need" 'BEGIN{printf "%.1f", b/1073741824}') GiB to fetch)}"
  [ "$fresh" = 1 ] && echo "         this is tens of GB and will take a while; it resumes if interrupted."

  local t0 b0 rep
  t0=$(date +%s); b0=$(du -sb "$dir" 2>/dev/null | cut -f1) || b0=0; b0=${b0:-0}

  ( s=""; trap '[ -n "$s" ] && kill "$s" 2>/dev/null; exit 0' TERM
    while :; do
      sleep 30 & s=$!; wait "$s"
      local b now
      b=$(du -sb "$dir" 2>/dev/null | cut -f1) || b=0; b=${b:-0}; now=$(date +%s)
      printf 'halogen: downloaded %.1f GB so far (%.0f MB/s average over %d s)\n' \
        "$(( b - b0 ))e-9" "$(( (b - b0) / (now - t0 + 1) ))e-6" "$(( now - t0 ))" 2>/dev/null || true
    done ) &
  rep=$!

  if ! { { [ -z "$plan" ] || HF_HUB_OFFLINE=0 HF_HUB_DISABLE_PROGRESS_BARS=1 HF_HUB_DISABLE_TELEMETRY=1 \
             "${_hg_hf:-hf}" download "$HALOGEN_DOWNLOAD" $plan --local-dir "$dir"; } \
         && { [ "$tok" != 1 ] || HF_HUB_OFFLINE=0 HF_HUB_DISABLE_PROGRESS_BARS=1 HF_HUB_DISABLE_TELEMETRY=1 \
             "${_hg_hf:-hf}" download "$HALOGEN_DOWNLOAD" --include "tokenizer/*" --local-dir "$dir"; }; } \
       2> >(grep --line-buffered -vE 'hf update|hf skills|HF_TOKEN|gitignore\.lock|A new version of' >&2); then
    kill "$rep" 2>/dev/null || true; wait "$rep" 2>/dev/null || true
    if [ "$fresh" = 1 ]; then
      echo "halogen: download FAILED. Nothing was started." >&2
      echo "  Re-run to resume, or fetch it yourself and mount it." >&2
      exit 1
    fi
    echo "halogen: fetching$(printf ' %s' $plan) did not complete; starting on what the volume holds (re-run to resume)." >&2
    return 0
  fi
  kill "$rep" 2>/dev/null || true; wait "$rep" 2>/dev/null || true

  if [ ! -f "$HALOGEN_CHECKPOINT" ]; then
    echo "halogen: download finished but $HALOGEN_CHECKPOINT is still missing." >&2
    echo "  The repo layout may not match HALOGEN_CHECKPOINT. Contents:" >&2
    ls -la "$dir" >&2
    exit 1
  fi
  [ "$fresh" = 1 ] && echo "halogen: download complete ($(du -h "$HALOGEN_CHECKPOINT" | cut -f1))"
  return 0
}

sidecar_is_current() {
  grep -aq "mtp.fc_hidden.weight" <(head -c 262144 "$1")
}
update_sidecar() {
  local side="$1"
  sidecar_is_current "$side" && return 0
  local dir; dir="$(dirname "$side")"
  if [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$dir" ]; then
    echo "halogen: the quality sidecar predates 0.6.0 (the draft head's 8-bit projections are absent)."
    echo "halogen: fetching the current $(basename "$side") from $HALOGEN_DOWNLOAD (2.4 GiB)"
    if HF_HUB_OFFLINE=0 hf download "$HALOGEN_DOWNLOAD" "$(basename "$side")" --local-dir "$dir" \
       && sidecar_is_current "$side"; then
      echo "halogen: sidecar updated ($(du -h "$side" | cut -f1))"
      return 0
    fi
    echo "halogen: the sidecar on disk is unchanged (the fetch failed or the repo still carries the older file); starting on it." >&2
  fi
  echo "halogen: NOTE: the quality sidecar predates 0.6.0, so the draft head runs at 4 bits" >&2
  echo "  (about 4% of decode on prose; answers are unaffected). To update it, fetch" >&2
  echo "  $(basename "$side") from the weights repo into the models volume, or start" >&2
  echo "  once with HALOGEN_DOWNLOAD set and the volume mounted read-write." >&2
}

tuning_plan_copy() {
  local baked=/opt/halogen/flash-tune.plan
  [ "${HALOGEN_MATMUL_TUNING_FILE:-}" = "$baked" ] || return 0

  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ] && [ -r /opt/halogen/dense27-tune.plan ]; then baked=/opt/halogen/dense27-tune.plan; fi

  if [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ]; then
    if [ -r /opt/halogen/qwen4a3-tune.plan ]; then baked=/opt/halogen/qwen4a3-tune.plan
    else unset HALOGEN_MATMUL_TUNING_FILE; return 0; fi
  fi
  [ -r "$baked" ] || return 0
  if cp -p "$baked" /tmp/halogen-tune.plan 2>/dev/null; then
    export HALOGEN_MATMUL_TUNING_FILE=/tmp/halogen-tune.plan
  else
    echo "halogen: could not copy the tuning plan to /tmp; the engine reads the baked file and may rewrite it at exit" >&2
  fi
}

CK_RES_GIB="" CK_HAS_TABLE="" CK_OWN_PREC="" CK_GATHER="" CK_KEPT="" CK_FOR=""
ckpt_facts() {
  if [ "${CK_FOR:-}" = "${HALOGEN_CHECKPOINT:-}" ]; then
    [ -n "${CK_RES_GIB:-}" ]
    return
  fi
  CK_FOR="${HALOGEN_CHECKPOINT:-}"; CK_RES_GIB=""; CK_HAS_TABLE=""; CK_OWN_PREC=""; CK_GATHER=""; CK_KEPT=""
  [ -f "${HALOGEN_CHECKPOINT:-}" ] || return 1
  is_gguf && return 1
  local out line
  out=$("${_hg_flash_serve:-${ENGINE_BIN:-/usr/local/bin/flash_serve}}" --resident-gib "$HALOGEN_CHECKPOINT" 2>/dev/null) || return 1

  line=$(echo "$out" | grep -E '^[0-9]+\.[0-9] [01]( [01]){0,2}( [0-9]+\.[0-9])?$' | tail -n 1)
  [ -n "$line" ] || return 1
  CK_RES_GIB=$(echo "$line" | awk '{print $1}')
  CK_HAS_TABLE=$(echo "$line" | awk '{print $2}')
  CK_OWN_PREC=$(echo "$line" | awk '{print ($3 == "" ? 0 : $3)}')
  CK_GATHER=$(echo "$line" | awk '{print ($4 == "" ? 1 : $4)}')
  CK_KEPT=$(echo "$line" | awk '{print ($5 == "" ? 0 : $5)}')
  return 0
}

work_split() {
  local g=1 k=0
  ckpt_facts && { g=${CK_GATHER:-1}; k=${CK_KEPT:-0}; }

  if [ "$g" = "0" ]; then
    awk -v mt="$ENG_MAX_TOK" -v k="$k" 'BEGIN{printf "%.1f %.1f\n", 8.8 * mt / 32768, 3.8 + k}'
  else
    awk -v mt="$ENG_MAX_TOK" -v k="$k" 'BEGIN{printf "%.1f %.1f\n", 6.0 + 3.1 * mt / 32768, 3.5 + k}'
  fi
}

NGRAM_TABLE_NAME="${NGRAM_TABLE_NAME:-qwen38-flash-next-ngram.hgn}"

DRAFTER_NAME="qwen38-flash-next-drafter-r2-ht4.hgn"
DRAFTER_BYTES=1488500000
DRAFTER_PREV="qwen38-flash-next-drafter-r2.hgn"
DRAFTER_REPO="peonist-ai/halogen-qwen3.8-flash-next"

Q4_DRAFTER_NAME="qwen4-35b-a3b-drafter-v2.hgn"
Q4_DRAFTER_BYTES=510166272
Q4_DRAFTER_PREV="qwen4-35b-a3b-drafter-v1.hgn"
Q4_DRAFTER_REPO="peonist-ai/halogen-qwen4-35b-a3b-ht4"

Q4_DF2_NAME="qwen4-35b-a3b-dflash2-ht5-mixed.hgn"
Q4_DF2_PREV="qwen4-35b-a3b-dflash2-mixed.hgn"
Q4_DF2_BYTES=304629120
check_ngram_table() {
  [ "${ENGINE_GEOM:-flash_next}" = dense27 ] && return 0
  ckpt_facts || return 0
  [ "$CK_HAS_TABLE" = "0" ] || return 0
  if [ -n "${HALOGEN_NGRAM_TABLE:-}" ]; then
    [ -f "$HALOGEN_NGRAM_TABLE" ] && return 0
    echo "halogen: HALOGEN_NGRAM_TABLE=$HALOGEN_NGRAM_TABLE is not there." >&2
    exit 1
  fi
  local t dir; dir="$(dirname "$HALOGEN_CHECKPOINT")"; t="$dir/$NGRAM_TABLE_NAME"

  local own="${HALOGEN_CHECKPOINT%.hgn}-ngram.hgn"
  if [ "$own" != "$HALOGEN_CHECKPOINT" ] && [ -f "$own" ]; then t="$own"; fi

  local tried=""
  if [ ! -f "$t" ] && [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$dir" ]; then
    local listing sz
    listing=$("${_hg_hub_list:-hub_list}" "$HALOGEN_DOWNLOAD") || listing=""
    sz=$(printf '%s\n' "$listing" | awk -v t="$NGRAM_TABLE_NAME" '$1 == t {print $2}')
    echo "halogen: fetching the lookup table $NGRAM_TABLE_NAME from $HALOGEN_DOWNLOAD ($(if [ -n "$sz" ]; then awk -v b="$sz" 'BEGIN{printf "%.1f GiB", b/1073741824}'; else echo "about $([ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] && echo 19 || echo 48) GiB; the free space is not checked first"; fi); it resumes if interrupted)"
    [ -z "$sz" ] || download_room_check "$dir" "$sz" || exit 1
    HF_HUB_OFFLINE=0 HF_HUB_DISABLE_PROGRESS_BARS=1 HF_HUB_DISABLE_TELEMETRY=1 \
      "${_hg_hf:-hf}" download "$HALOGEN_DOWNLOAD" "$NGRAM_TABLE_NAME" --local-dir "$dir" \
      2> >(grep --line-buffered -vE 'hf update|hf skills|HF_TOKEN|gitignore\.lock|A new version of' >&2) || true
    tried=1
  fi
  if [ -f "$t" ]; then
    export HALOGEN_NGRAM_TABLE="$t"
    echo "halogen: the checkpoint's lookup table is its own file: $t"
    return 0
  fi
  if [ -n "$tried" ]; then
    echo "halogen: fetching $NGRAM_TABLE_NAME from $HALOGEN_DOWNLOAD did not complete, and $HALOGEN_CHECKPOINT does not carry the table." >&2
    echo "  Start again to resume it, or put the file in the models volume beside the checkpoint." >&2
    exit 1
  fi
  echo "halogen: $HALOGEN_CHECKPOINT does not carry the model's lookup table, and $NGRAM_TABLE_NAME is not beside it." >&2
  echo "  Put the table file in the models volume beside the checkpoint, point HALOGEN_NGRAM_TABLE at it," >&2
  echo "  or start once with HALOGEN_DOWNLOAD set and the volume read-write." >&2
  exit 1
}

conc_mode_file_refuse() {
  echo "halogen: HALOGEN_CONC_MODE=1 needs a checkpoint in this server's current format (the default, qwen38-flash-next-v2.hgn, is one), and this start serves $1." >&2
  echo "  With that file the concurrency mode would serve no more requests together than the default mode does." >&2
  echo "  Unset HALOGEN_CONC_MODE, or point HALOGEN_CHECKPOINT at a current file. Not starting." >&2
  exit 2
}

Q4_DRAFTER=""
q4_drafter_check() {
  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] || return 0
  local mode
  mode="$(printf '%s' "${HALOGEN_DRAFTER:-}" | tr 'A-Z' 'a-z')"
  case "$mode" in
    "")
      case "${HALOGEN_DF2_FILE:-}" in
        ""|none|0) mode=mtp ;;
        *) mode=block ;;
      esac ;;
    mtp) ;;
    block|df*) mode=block ;;
    *)
      echo "halogen: HALOGEN_DRAFTER=${HALOGEN_DRAFTER} is not a Qwen4-35B-A3B drafter mode: use mtp (the default on the 4-bit checkpoint) or block (the default on the 5-bit one)." >&2
      exit 1 ;;
  esac
  Q4_DRAFTER="$mode"
  if [ "$Q4_DRAFTER" = block ]; then
    export HALOGEN_MTP=0
  fi
  return 0
}

conc_mode_auto() {
  local why=""
  if [ -n "${HALOGEN_HT_TG_DEC:-}" ] && [ "${HALOGEN_HT_TG_DEC}" != 1 ]; then why="HALOGEN_HT_TG_DEC=${HALOGEN_HT_TG_DEC} is set"; fi
  if [ -z "$why" ] && [ -n "${HALOGEN_TICK_TG:-}" ] && [ "${HALOGEN_TICK_TG}" != 1 ]; then why="HALOGEN_TICK_TG=${HALOGEN_TICK_TG} is set"; fi
  if [ -z "$why" ]; then
    if [ "${Q4_DRAFTER:-}" != block ]; then
      case "${HALOGEN_MTP:-1}" in 0*) why="HALOGEN_MTP=${HALOGEN_MTP} turns drafting off" ;; esac
    fi
  fi
  if [ -z "$why" ]; then case "${HALOGEN_CHECKPOINT:-}" in
    *.gguf|*/qwen38-flash-next-w4b.hgn) why="$(basename "$HALOGEN_CHECKPOINT") is not in this server's current format" ;; esac; fi

  if [ -z "$why" ]; then case "${HALOGEN_IMAGE_GEOM:-flash_next}" in flash_next|qwen4a3) ;; *)
    why="the mode has not been measured on this model (the ${HALOGEN_IMAGE_GEOM} engine)" ;; esac; fi
  CONC_AUTO=1
  if [ -n "$why" ]; then
    export HALOGEN_CONC_MODE=0
    echo "halogen: the concurrency mode is off for this start: ${why} (HALOGEN_CONC_MODE=0 says so explicitly)." >&2
  else
    export HALOGEN_CONC_MODE=1
  fi
  return 0
}
conc_mode_check() {
  case "${HALOGEN_CONC_MODE:-}" in
    "") conc_mode_auto; return 0 ;;
    0) return 0 ;;
    1) ;;
    *) echo "halogen: HALOGEN_CONC_MODE=${HALOGEN_CONC_MODE} is not a setting: use 1 for the concurrency mode, or leave it unset" >&2
       exit 1 ;;
  esac
  local bad=""
  if [ -n "${HALOGEN_HT_TG_DEC:-}" ] && [ "${HALOGEN_HT_TG_DEC}" != 1 ]; then bad="$bad HALOGEN_HT_TG_DEC=${HALOGEN_HT_TG_DEC}"; fi
  if [ -n "${HALOGEN_TICK_TG:-}" ] && [ "${HALOGEN_TICK_TG}" != 1 ]; then bad="$bad HALOGEN_TICK_TG=${HALOGEN_TICK_TG}"; fi
  if [ -n "$bad" ]; then
    echo "halogen: HALOGEN_CONC_MODE=1 cannot be combined with${bad}." >&2
    echo "  The concurrency mode decides that itself and the engine would ignore the value given." >&2
    echo "  Unset it, or unset HALOGEN_CONC_MODE to keep it. Not starting." >&2
    exit 2
  fi
  if [ "${Q4_DRAFTER:-}" != block ]; then
    case "${HALOGEN_MTP:-1}" in 0*)
      echo "halogen: HALOGEN_CONC_MODE=1 cannot be combined with HALOGEN_MTP=${HALOGEN_MTP}." >&2
      echo "  The concurrency mode is requests drafting together, and HALOGEN_MTP=${HALOGEN_MTP} turns drafting off: the server would" >&2
      echo "  draft nothing, run one request alone slower than the default mode does, and gain only from 9 requests at once." >&2
      echo "  Unset HALOGEN_MTP, or unset HALOGEN_CONC_MODE. Not starting." >&2
      exit 2 ;;
    esac
  fi
  case "${HALOGEN_CHECKPOINT:-}" in
    *.gguf|*/qwen38-flash-next-w4b.hgn) conc_mode_file_refuse "$HALOGEN_CHECKPOINT" ;;
  esac
  return 0
}
conc_mode_note() {
  case "${HALOGEN_CONC_MODE:-}" in 1) ;; *) conc_mode_defaults; return 0 ;; esac
  local off=""
  if is_gguf 2>/dev/null; then off=1; elif ckpt_facts && [ "$CK_OWN_PREC" != "1" ]; then off=1; fi
  if [ -n "$off" ]; then
    if [ "${CONC_AUTO:-0}" = 1 ]; then
      export HALOGEN_CONC_MODE=0
      echo "halogen: the concurrency mode is off for this start: $(basename "$HALOGEN_CHECKPOINT") is not in this server's current format (HALOGEN_CONC_MODE=0 says so explicitly)." >&2
      conc_mode_defaults
      return 0
    fi
    conc_mode_file_refuse "$HALOGEN_CHECKPOINT"
  fi
  local slots="this start has ${ENG_SLOTS} slots (HALOGEN_KV_SLOTS: how many requests are served at once)"
  local bounds="up to 8 requests at a time are served with drafting, 9 to 16 together without it"

  if [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ]; then
    local wd="${HALOGEN_WD_SERVE:-64}"
    case "$wd" in ""|*[!0-9]*) wd=8 ;; esac
    wd=$((10#$wd)); [ "$wd" -lt 8 ] && wd=8; [ "$wd" -gt 64 ] && wd=64
    if [ "$wd" -gt 8 ]; then bounds="up to $wd requests at a time are served with drafting"
    else bounds="up to 8 requests at a time are served with drafting, more together without it"; fi
  fi
  echo "halogen: concurrency mode ON ($([ "${CONC_AUTO:-0}" = 1 ] && echo "the default; HALOGEN_CONC_MODE=0 turns it off" || echo "HALOGEN_CONC_MODE=1")): ${bounds}; ${slots}." \
       "A reply can differ from the reply of a start with HALOGEN_CONC_MODE=0."
  conc_mode_defaults
  return 0
}

model_sampling_defaults() {
  if [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ]; then
    local set=""
    [ -n "${HALOGEN_TEMPERATURE:-}" ] || { export HALOGEN_TEMPERATURE=1.0; set=1; }
    [ -n "${HALOGEN_TOP_P:-}" ] || export HALOGEN_TOP_P=0.95
    [ -n "${HALOGEN_TOP_K:-}" ] || export HALOGEN_TOP_K=20
    [ -n "$set" ] && echo "halogen: Qwen4-35B-A3B samples with its card's settings when a request sends none (temperature 1.0, top_p 0.95, top_k 20); a request that sends temperature 0 decodes greedy; HALOGEN_TEMPERATURE=0 restores greedy as the default."
  elif [ -n "${HALOGEN_THINK_PRESENCE_PENALTY:-}" ]; then
    echo "halogen: HALOGEN_THINK_PRESENCE_PENALTY applies to Qwen4-35B-A3B only for now; it is not applied to this model." >&2
    unset HALOGEN_THINK_PRESENCE_PENALTY
  fi
  return 0
}

q4_prefill_defaults() {
  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] || return 0
  export HALOGEN_ATTN_QS_UNION_V2="${HALOGEN_ATTN_QS_UNION_V2:-5}" \
         HALOGEN_ATTN_QS_UNION_V2_MIN_KV="${HALOGEN_ATTN_QS_UNION_V2_MIN_KV:-32769}" \
         HALOGEN_IX_RADIX="${HALOGEN_IX_RADIX:-1}" HALOGEN_IX_TM_MIN_BLK="${HALOGEN_IX_TM_MIN_BLK:-16384}" \
         HALOGEN_LAST_LAYER_PRUNE="${HALOGEN_LAST_LAYER_PRUNE:-2}" HALOGEN_MATMUL_NEAR="${HALOGEN_MATMUL_NEAR:-1}" \
         HALOGEN_THIN_MIXED_PAD="${HALOGEN_THIN_MIXED_PAD:-128}" HALOGEN_THIN_GATED_PAD="${HALOGEN_THIN_GATED_PAD:-128}" \
         HALOGEN_HT_DOUT_Q8="${HALOGEN_HT_DOUT_Q8:-1}" HALOGEN_HC_NO_HN="${HALOGEN_HC_NO_HN:-1}"

  [ "${HALOGEN_PREFILL_KEEP_TRUNK:-}" = 1 ] || export HALOGEN_HT_TRUNK_GEMM="${HALOGEN_HT_TRUNK_GEMM:-640}"
  return 0
}
conc_mode_defaults() {

  local cur=1
  if is_gguf 2>/dev/null; then cur=0; elif ckpt_facts && [ "$CK_OWN_PREC" != "1" ]; then cur=0; fi
  case "${HALOGEN_CHECKPOINT:-}" in *.gguf|*/qwen38-flash-next-w4b.hgn) cur=0 ;; esac

  if [ "$cur" = 1 ]; then
    if [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ]; then

      local swap_segs=8
      case "${ENG_SLOTS:-}" in ''|*[!0-9]*) ;; *) [ "$ENG_SLOTS" -gt 8 ] && swap_segs=$ENG_SLOTS; [ "$swap_segs" -gt 32 ] && swap_segs=32 ;; esac
      export HALOGEN_NGRAM_DEC_EARLY="${HALOGEN_NGRAM_DEC_EARLY:-5}" \
             HALOGEN_HT_INT="${HALOGEN_HT_INT:-3}" HALOGEN_HT_TG_RING="${HALOGEN_HT_TG_RING:-1}" \
             HALOGEN_WIDE_PASS="${HALOGEN_WIDE_PASS:-1307967}" HALOGEN_HT_WIDE_TILE="${HALOGEN_HT_WIDE_TILE:-2}" \
             HALOGEN_HT_DN889="${HALOGEN_HT_DN889:-7}" HALOGEN_HC_SN_DEC="${HALOGEN_HC_SN_DEC:-2}" \
             HALOGEN_WP_TM4_ROWS="${HALOGEN_WP_TM4_ROWS:-17}" HALOGEN_HT_W917="${HALOGEN_HT_W917:-4047}" \
             HALOGEN_HT_GU917="${HALOGEN_HT_GU917:-1}" HALOGEN_DN_SWAP_SEGS="${HALOGEN_DN_SWAP_SEGS:-$swap_segs}" \
             HALOGEN_WP_TM8_ROWS="${HALOGEN_WP_TM8_ROWS:-32}" HALOGEN_HC_KS="${HALOGEN_HC_KS:-4}" \
             HALOGEN_HT_MOE_WMMA="${HALOGEN_HT_MOE_WMMA:-4}" HALOGEN_WP_ROUTE_WMMA="${HALOGEN_WP_ROUTE_WMMA:-2}" \
             HALOGEN_HC_MU="${HALOGEN_HC_MU:-11}" HALOGEN_ATTN_W917="${HALOGEN_ATTN_W917:-4}" \
             HALOGEN_DN_REPLAY_BATCH="${HALOGEN_DN_REPLAY_BATCH:-1}" HALOGEN_FORCED_SPEC="${HALOGEN_FORCED_SPEC:-1}" \
             HALOGEN_SAMPLED_GUMBEL="${HALOGEN_SAMPLED_GUMBEL:-1}" HALOGEN_PLD_SAMPLED="${HALOGEN_PLD_SAMPLED:-1}"
    else
      export HALOGEN_NGRAM_DEC_EARLY="${HALOGEN_NGRAM_DEC_EARLY:-1}"
    fi
  fi
  case "${HALOGEN_CONC_MODE:-}" in 1) ;; *) return 0 ;; esac

  local int=3 t1=3
  case "${HALOGEN_IMAGE_GEOM:-flash_next}" in flash_next|qwen4a3) ;; *) int=0 ;; esac

  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] && t1=7
  export HALOGEN_CONC_HEADS="${HALOGEN_CONC_HEADS:-1}" HALOGEN_TICK_ONE="${HALOGEN_TICK_ONE:-$t1}" \
         HALOGEN_HT_TG_RING="${HALOGEN_HT_TG_RING:-1}" HALOGEN_CONC_SHAPE="${HALOGEN_CONC_SHAPE:-mode}" \
         HALOGEN_JHEAD_LAST_ROW="${HALOGEN_JHEAD_LAST_ROW:-1}" HALOGEN_HT_INT="${HALOGEN_HT_INT:-$int}"

  if [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ]; then
    export HALOGEN_WIDE_DRAFT="${HALOGEN_WIDE_DRAFT:-127}" \
           HALOGEN_WD_HEADS="${HALOGEN_WD_HEADS:-56832}" \
           HALOGEN_WD_MAXLEN="${HALOGEN_WD_MAXLEN:-4}" \
           HALOGEN_CONC_PROD="${HALOGEN_CONC_PROD:-0.10}" \
           HALOGEN_WD_SERVE="${HALOGEN_WD_SERVE:-64}"
  fi

  case "${ENGINE_GEOM:-flash_next}" in flash_next|qwen4a3) export HALOGEN_PLD_SAMPLED="${HALOGEN_PLD_SAMPLED:-1}" ;; esac
  return 0
}

adapters_setup() {
  local dir
  dir="$(dirname "$HALOGEN_CHECKPOINT")/adapters"
  [ -d "$dir" ] || return 0
  is_gguf 2>/dev/null && return 0
  case "${HALOGEN_IMAGE_GEOM:-flash_next}" in flash_next|qwen4a3)
    echo "halogen: adapters are served on Qwen3.8-27B and on Loom packages; $dir is not read on this model" >&2
    return 0 ;;
  esac
  local bad=""
  [ "${HALOGEN_CONC_MODE:-}" = 1 ] && bad="HALOGEN_CONC_MODE=1"
  case "${HALOGEN_HT_INT:-0}" in ""|0) ;; *) bad="${bad:+$bad and }HALOGEN_HT_INT=${HALOGEN_HT_INT}" ;; esac
  [ "${HALOGEN_COMPOSABLE_CONTEXT:-}" = 1 ] && bad="${bad:+$bad and }HALOGEN_COMPOSABLE_CONTEXT=1"
  [ -n "${HALOGEN_LORA:-}" ] && bad="${bad:+$bad and }HALOGEN_LORA"
  if [ -n "$bad" ]; then
    echo "halogen: $dir holds adapters, and they cannot be served together with $bad." >&2
    echo "  Unset $bad (HALOGEN_CONC_MODE=0 keeps the default mode), or move the adapters/ folder away. Not starting." >&2
    exit 1
  fi
  local cache="$dir/.halogen" out lst
  mkdir -p "$cache" 2>/dev/null && [ -w "$cache" ] || cache=/tmp/halogen-adapters
  rm -f /tmp/halogen-adapters.json
  if out=$("${_hg_python:-python3}" -I /halogen/tools/lora_to_hgn.py --scan "$dir" --base "$HALOGEN_CHECKPOINT" \
        --cache "$cache" --max 8 --json /tmp/halogen-adapters.json 2>&1); then

    lst=$("${_hg_python:-python3}" -I -c 'import json,sys
j=json.load(open(sys.argv[1])); print(";".join("%s=%s" % (a["name"], a["file"]) for a in j["loaded"]))' \
      /tmp/halogen-adapters.json 2>/dev/null) || lst=""
    printf '%s\n' "$out" | L="$lst" awk 'ENVIRON["L"] == "" || $0 != ENVIRON["L"]' >&2
    [ -n "$lst" ] && export HALOGEN_ADAPTERS="$lst"
    export HALOGEN_ADAPTERS_INFO=/tmp/halogen-adapters.json
    local summ
    summ=$("${_hg_python:-python3}" -I -c 'import json,sys
j=json.load(open(sys.argv[1])); l=[a["name"] for a in j["loaded"]]
print("%s: %d loaded (%s), %d refused" % (j["dir"], len(l), ", ".join(l), len(j["refused"])))' /tmp/halogen-adapters.json 2>/dev/null) \
      || summ="$dir: scan finished"
    echo "halogen: adapters: $summ" >&2
  else
    printf '%s\n' "$out" | tail -n 5 >&2
    echo "halogen: the adapters/ scan failed; starting without adapters (see above)" >&2
  fi
  return 0
}

dense_stack_defaults() {
  [ "${ENGINE_GEOM:-flash_next}" = dense27 ] || return 0

  local int=3
  [ -n "${HALOGEN_ADAPTERS:-}" ] && int=0
  export HALOGEN_HT_INT="${HALOGEN_HT_INT:-$int}" HALOGEN_MATMUL_NEAR="${HALOGEN_MATMUL_NEAR:-1}" \
         HALOGEN_HT_TRUNK_GEMM="${HALOGEN_HT_TRUNK_GEMM:-3072}" HALOGEN_HT_DOWN_DIRECT="${HALOGEN_HT_DOWN_DIRECT:-1}" \
         HALOGEN_ATTN_FA="${HALOGEN_ATTN_FA:-32}"
  return 0
}

head_trunk_defaults() {
  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ]; then
    dense_stack_defaults
  else

    local mode="${HALOGEN_CONC_MODE:-}"
    [ -n "$mode" ] || mode="$(conc_mode_auto > /dev/null 2>&1; echo "${HALOGEN_CONC_MODE:-}")"
    if [ "$mode" = 1 ] && ! is_gguf 2>/dev/null && ckpt_facts && [ "$CK_OWN_PREC" = 1 ]; then
      export HALOGEN_HT_INT="${HALOGEN_HT_INT:-3}"
    fi
  fi
  echo "halogen head: the server's trunk for $(basename "$HALOGEN_CHECKPOINT"): HALOGEN_HT_INT=${HALOGEN_HT_INT:-0}" >&2
  return 0
}

head_dump() { exec "${_hg_tools:-$ENGINE_TOOLS}" head-dump "$HALOGEN_CHECKPOINT" "$@"; }
head_rounds() { exec "${_hg_tools:-$ENGINE_TOOLS}" head-rounds "$HALOGEN_CHECKPOINT" --depth 7 --gen 512 "$@"; }

DELTA_BASE=""
delta_check_line() {

  DC_RC=0
  DC_OUT=$("${_hg_flash_serve:-${ENGINE_BIN:-/usr/local/bin/flash_serve}}" --delta-check "$HALOGEN_CHECKPOINT" 2>&1) || DC_RC=$?
}
delta_setup() {
  [ -f "$HALOGEN_CHECKPOINT" ] || return 0
  is_gguf && return 0
  local name dir why bytes
  delta_check_line
  [ "$DC_RC" = 1 ] && return 0
  name=$(printf '%s\n' "$DC_OUT" | awk '$1 == "delta" {print $2; exit}')
  bytes=$(printf '%s\n' "$DC_OUT" | awk '$1 == "delta" {print $3; exit}')
  [ -n "$name" ] || return 0
  dir="$(dirname "$HALOGEN_CHECKPOINT")"
  if [ "$DC_RC" = 2 ] && [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$dir" ] && [ -n "$name" ]; then
    echo "halogen: $(basename "$HALOGEN_CHECKPOINT") is a fine-tune's changes over $name; fetching $name from $HALOGEN_DOWNLOAD ($(awk -v b="$bytes" 'BEGIN{printf "%.1f GiB", b/1073741824}'); it resumes if interrupted)"
    download_room_check "$dir" "$bytes" || exit 1
    HF_HUB_OFFLINE=0 HF_HUB_DISABLE_PROGRESS_BARS=1 HF_HUB_DISABLE_TELEMETRY=1 \
      "${_hg_hf:-hf}" download "$HALOGEN_DOWNLOAD" "$name" --local-dir "$dir" \
      2> >(grep --line-buffered -vE 'hf update|hf skills|HF_TOKEN|gitignore\.lock|A new version of' >&2) || true
    delta_check_line
  fi
  why=$(printf '%s\n' "$DC_OUT" | grep -v '^delta ' | head -3 || true)
  case "$DC_RC" in
    0) DELTA_BASE="$dir/$name"
       CK_FOR=""
       echo "halogen: $(basename "$HALOGEN_CHECKPOINT") is a fine-tune's changed tensors over $name (beside it, its identity verified)" ;;
    2) echo "halogen: $(basename "$HALOGEN_CHECKPOINT") is a fine-tune's changed tensors over $name, which is not in $dir." >&2
       echo "  Put the published $name beside it, or start once with HALOGEN_DOWNLOAD set and the volume read-write." >&2
       exit 1 ;;
    3) echo "halogen: $(basename "$HALOGEN_CHECKPOINT") was made over a different $name than the one in $dir: $why" >&2
       echo "  Use the $name it was made against, or make the delta again over this one." >&2
       exit 1 ;;
    *) echo "halogen: $(basename "$HALOGEN_CHECKPOINT") cannot be read as a delta: $why" >&2
       exit 1 ;;
  esac
}

loom_package() { [ -d "${HALOGEN_CHECKPOINT:-}" ] && [ -f "$HALOGEN_CHECKPOINT/model.json" ]; }
loom_package_service_kind() {
  loom_package || return 1
  "${_hg_python:-python3}" -I -c '
import json, os, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
svcs = doc.get("services") or {}
presets = doc.get("presets") or {}
preset = (sys.argv[2] or "").strip()
svc_name = None
if preset and isinstance(presets.get(preset), dict):
    svc_name = presets[preset].get("service")
elif isinstance(presets.get("default"), dict):
    svc_name = presets["default"].get("service")
if svc_name and isinstance(svcs.get(svc_name), dict) and svcs[svc_name].get("kind"):
    print(str(svcs[svc_name]["kind"]).strip().lower())
    raise SystemExit(0)
kinds = {str(v.get("kind")).strip().lower() for v in svcs.values() if isinstance(v, dict) and v.get("kind")}
if len(kinds) == 1:
    print(next(iter(kinds)))
elif "text" in kinds:
    print("text")
' "$HALOGEN_CHECKPOINT/model.json" "${HALOGEN_LOOM_PRESET:-}" 2>/dev/null || true
}
engine_bin() {
  if loom_package; then echo "${_hg_flash_serve:-/usr/local/bin/flash_serve-loom}"; else echo "${_hg_flash_serve:-$ENGINE_BIN}"; fi
}
engine_argv() {
  if loom_package; then

    ENGINE_ARGV=("--package=$HALOGEN_CHECKPOINT/model.json")

    if [ -n "${HALOGEN_KV_SLOTS:-}" ]; then
      case "$HALOGEN_KV_SLOTS" in
        ''|*[!0-9]*|0*)
          echo "halogen: HALOGEN_KV_SLOTS=$HALOGEN_KV_SLOTS is not a positive whole number (on a Loom program it is the most requests served at once)" >&2
          exit 1 ;;
      esac
      ENGINE_ARGV+=("--max-sessions=$HALOGEN_KV_SLOTS")
    fi
    [ -n "${HALOGEN_CTX:-}" ] && [ "$HALOGEN_CTX" != 262144 ] && ENGINE_ARGV+=("--ctx=$HALOGEN_CTX")
    [ -n "${HALOGEN_LOOM_PRESET:-}" ] && ENGINE_ARGV+=("--preset=$HALOGEN_LOOM_PRESET")

    local mt; mt=$(awk '/^MemTotal:/ {printf "%.0f", $2 * 1024 * 0.85}' /proc/meminfo 2>/dev/null)
    case "$mt" in ''|*[!0-9]*) mt=110000000000 ;; esac
    [ "$mt" -gt 110000000000 ] && mt=110000000000
    ENGINE_ARGV+=("--device=amdgpu://?completion_spin_ns=4294967295" --pool_backing=elastic "--memory_bytes=$mt"
                  "--sampler=${HALOGEN_LOOM_SAMPLER:-1}")

    [ "${HALOGEN_LOOM_LOGPROBS:-0}" = 1 ] && ENGINE_ARGV+=("--logprobs=1")

    [ -d "$HALOGEN_CHECKPOINT/adapters" ] && ENGINE_ARGV+=("--adapters=$HALOGEN_CHECKPOINT/adapters")
    ENGINE_ARGV+=("--host=$1" "--port=$ENG_PORT")
  else
    ENGINE_ARGV=(--ck "$HALOGEN_CHECKPOINT" --port "$ENG_PORT" --bind "$1"
      --slots "$ENG_SLOTS" --ctx "$ENG_CTX" --max-tok "$ENG_MAX_TOK" --kv-pool "$ENG_POOL")
  fi
}
loom_need() {
  host_preflight || {
    echo "halogen: this container cannot run the server as started; nothing was downloaded or loaded." >&2
    exit 1; }
  echo "halogen: serving the Loom program $HALOGEN_CHECKPOINT/model.json (flash_serve-loom); the package brings its own weights, context and drafting"

  if [ -z "${HALOGEN_MODEL_ID:-}" ]; then
    _hg_lid=$("${_hg_python:-python3}" -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["model"]["id"])' \
      "$HALOGEN_CHECKPOINT/model.json" 2>/dev/null) || _hg_lid=
    case "$_hg_lid" in
      ''|*[!A-Za-z0-9._:/@+-]*)
        echo "halogen: $HALOGEN_CHECKPOINT/model.json names no usable model.id; set HALOGEN_MODEL_ID to the id this server should answer as" >&2
        exit 1 ;;
    esac
    export HALOGEN_MODEL_ID="$_hg_lid"
  fi
  echo "halogen: served model id $HALOGEN_MODEL_ID"
}

need_ckpt() {
  if loom_package; then loom_need; return 0; fi
  host_preflight || {
    echo "halogen: this container cannot run the server as started; nothing was downloaded or loaded." >&2
    exit 1; }
  q4_drafter_check
  conc_mode_check
  maybe_download
  engine_for_checkpoint "$HALOGEN_CHECKPOINT"
  delta_setup

  [ "${ENGINE_GEOM:-flash_next}" = dense27 ] && export HALOGEN_FORK_GIB="${HALOGEN_FORK_GIB:-3}"
  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ] && [ "${HALOGEN_COMPOSABLE_CONTEXT:-}" = 1 ]; then
    echo "halogen: HALOGEN_COMPOSABLE_CONTEXT=1 is not available on Qwen3.8-27B in this release; unset it (the prompt cache works as usual)." >&2
    exit 1
  fi
  tuning_plan_copy
  [ -f "$HALOGEN_CHECKPOINT" ] || {
    echo "halogen: no checkpoint at $HALOGEN_CHECKPOINT" >&2
    echo "  mount it:  -v /path/to/models:/models:ro" >&2
    echo "  or point:  -e HALOGEN_CHECKPOINT=/models/<file>.hgn (or any shard of a GGUF)" >&2
    exit 1; }
  is_gguf || q4_drafter_default
  is_gguf || drafter_head
  is_gguf || df2_drafter
  if is_gguf; then check_gguf; else check_sidecar; fi
  legacy_note
  check_ngram_table
  check_vision
  conc_mode_note
  model_sampling_defaults
  q4_prefill_defaults
  adapters_setup
  dense_stack_defaults
  kv_budget_note
  gtt_note
}

is_gguf_path() { case "$HALOGEN_CHECKPOINT" in *.gguf) return 0;; esac; return 1; }
is_gguf() {
  [ -f "$HALOGEN_CHECKPOINT" ] && [ "$(head -c 4 "$HALOGEN_CHECKPOINT" 2>/dev/null)" = "GGUF" ]
}

need_head() {
  local dir="$1"
  local head="${HALOGEN_MTP_HEAD:-$dir/qwen38-flash-next-mtp.hgn}"
  if [ ! -f "$head" ]; then
    if [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$dir" ]; then
      echo "halogen: fetching the draft head $(basename "$head") from $HALOGEN_DOWNLOAD (1.4 GiB)"
      HF_HUB_OFFLINE=0 hf download "$HALOGEN_DOWNLOAD" "$(basename "$head")" --local-dir "$dir" || true
    fi
    [ -f "$head" ] || {
      echo "halogen: no draft head at $head" >&2
      echo "  A GGUF trunk needs the engine's MTP head file, qwen38-flash-next-mtp.hgn (1.4 GiB)," >&2
      echo "  from the weights repo. Put it beside the GGUF, point HALOGEN_MTP_HEAD at it, or start" >&2
      echo "  once with HALOGEN_DOWNLOAD set and the models volume mounted read-write." >&2
      exit 1; }
  fi

  if [ "$(head -c 4 "$head" 2>/dev/null)" != "HGN1" ]; then
    echo "halogen: HALOGEN_MTP_HEAD=$head is not the engine's draft head file (its first bytes are not HGN1)." >&2
    echo "  A GGUF draft head (…-MTP-draft.gguf, llama.cpp's) is not read by this engine. The head it runs is" >&2
    echo "  its own qwen38-flash-next-mtp.hgn (1.4 GiB) from the weights repo: put it beside the GGUF, point" >&2
    echo "  HALOGEN_MTP_HEAD at it, or start once with HALOGEN_DOWNLOAD set and the models volume read-write." >&2
    exit 1
  fi
  export HALOGEN_MTP_HEAD="$head"
  echo "halogen: draft head $head ($(du -h "$head" | cut -f1))"
}
check_gguf() {
  local dir; dir="$(dirname "$HALOGEN_CHECKPOINT")"
  gguf_flash_only "$HALOGEN_CHECKPOINT"
  echo "halogen: $HALOGEN_CHECKPOINT is a GGUF: it is repacked into RAM at startup, losslessly (every start, unless"
  echo "         HALOGEN_GGUF_CACHE is set: then the repack is written once and read on later starts)"
  echo "         (about 20 s from a cold NVMe disk on the reference machine, 9 s warm; with HALOGEN_GGUF_CACHE a"
  echo "         warm restart is about 1 s; \`convert\` writes it as a standalone .hgn)"
  echo "         and served with the engine's own draft head. The quality sidecar does not apply to a GGUF trunk."
  need_head "$dir"
  case "${HALOGEN_GGUF_CACHE:-}" in
    ""|0) : ;;
    1) echo "halogen: HALOGEN_GGUF_CACHE=1: the repack is written once beside the GGUF (about 70 GiB for an 8-bit trunk) and read on later starts" ;;
    *) [ -d "$HALOGEN_GGUF_CACHE" ] && [ -w "$HALOGEN_GGUF_CACHE" ] || {
         echo "halogen: HALOGEN_GGUF_CACHE=$HALOGEN_GGUF_CACHE is not a writable directory" >&2; exit 1; }
       echo "halogen: HALOGEN_GGUF_CACHE: the repack is written once to $HALOGEN_GGUF_CACHE (about 70 GiB for an 8-bit trunk) and read on later starts" ;;
  esac

  if [ ! -f "$HALOGEN_TOKENIZER/tokenizer.json" ] && [ ! -f "$dir/tokenizer/tokenizer.json" ] \
     && [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$dir" ]; then
    echo "halogen: fetching the tokenizer from $HALOGEN_DOWNLOAD"
    HF_HUB_OFFLINE=0 hf download "$HALOGEN_DOWNLOAD" --include "tokenizer/*" --local-dir "$dir" || true
  fi
}

text_only_mode() {
  if [ -n "${HALOGEN_VISION_TOWER:-}" ]; then
    echo "halogen $1: HALOGEN_VISION_TOWER is ignored in this mode (text only)" >&2
    unset HALOGEN_VISION_TOWER
  fi
}

vision_name() {
  case "${ENGINE_GEOM:-flash_next}" in
    dense27) echo qwen38-27b-vision.hgn ;;
    qwen4a3) echo qwen4-35b-a3b-vision.hgn ;;
    *) echo qwen38-flash-next-vision.hgn ;;
  esac
}
check_vision() {
  local side="$(dirname "$HALOGEN_CHECKPOINT")/$(vision_name)"

  case "${HALOGEN_VISION_TOWER:-}" in
    "")
      if [ -f "$side" ]; then
        echo "halogen: a vision sidecar is present but NOT loaded: $side"
        echo "         set HALOGEN_VISION_TOWER=$side to accept images."
      fi
      return 0 ;;
    0|no|false|off)

      echo "halogen: vision OFF (HALOGEN_VISION_TOWER=${HALOGEN_VISION_TOWER})"
      unset HALOGEN_VISION_TOWER
      return 0 ;;
    1|auto|yes|true)

      [ -f "$side" ] || {
        echo "halogen: HALOGEN_VISION_TOWER=${HALOGEN_VISION_TOWER} but there is no sidecar at $side" >&2
        echo "  give the full path, or fetch the file ($(vision_name), under 1 GiB) beside the checkpoint" >&2
        exit 1; }
      export HALOGEN_VISION_TOWER="$side"
      echo "halogen: vision ON, tower $side (resolved from HALOGEN_VISION_TOWER=1)" ;;
    *)
      [ -f "$HALOGEN_VISION_TOWER" ] || {
        echo "halogen: HALOGEN_VISION_TOWER=$HALOGEN_VISION_TOWER does not exist." >&2
        echo "  It is the vision sidecar ($(vision_name), under 1 GiB), converted by tools/convert_vision.py" >&2
        echo "  and normally mounted beside the checkpoint." >&2
        exit 1; }
      echo "halogen: vision ON, tower $HALOGEN_VISION_TOWER ($(du -h "$HALOGEN_VISION_TOWER" | cut -f1))" ;;
  esac

  echo "         an image costs ~1,000 tokens at 1280x800 and ~2,040 at 1080p;"
  echo "         HALOGEN_VISION_MAX_PIXELS caps it (default 2560x1440; larger is downscaled)."
}

legacy_note() {
  [ "${LEGACY_W4B:-0}" = 1 ] || return 0
  echo "halogen: this volume holds qwen38-flash-next-w4b.hgn and not the newer default,"
  echo "  qwen38-flash-next-v2.hgn (higher quality, less memory). w4b is served and nothing is downloaded."
  if [ -n "${HALOGEN_DOWNLOAD:-}" ]; then
    echo "  To switch, start with -e HALOGEN_CHECKPOINT=/models/qwen38-flash-next-v2.hgn. That start"
    echo "  downloads v2 and its lookup table (about 110 GiB). Once v2 runs, the w4b files can be removed."
  else
    echo "  To switch, put qwen38-flash-next-v2.hgn and qwen38-flash-next-ngram.hgn in this volume, then"
    echo "  start with -e HALOGEN_CHECKPOINT=/models/qwen38-flash-next-v2.hgn. Once v2 runs, the w4b files"
    echo "  can be removed."
  fi
}

head_file_with_table() {
  "${_hg_tools:-${ENGINE_TOOLS:-/usr/local/bin/halogen-tools}}" head-file "$1" --with-table > /dev/null 2>&1
}

drafter_head() {
  if [ -n "${HALOGEN_CK_OVERLAY:-}" ]; then

    case "$HALOGEN_CK_OVERLAY" in none|0) return 0 ;; esac

    if [ "${HALOGEN_MTP:-1}" != "0" ] && [ -f "$HALOGEN_CK_OVERLAY" ] && head_file_with_table "$HALOGEN_CK_OVERLAY"; then
      export HALOGEN_MTP_GATE_RULE="${HALOGEN_MTP_GATE_RULE:-cost}"
      export HALOGEN_SAMPLED_GATE="${HALOGEN_SAMPLED_GATE:-cost}"
      echo "halogen: draft head $(basename "$HALOGEN_CK_OVERLAY") (HALOGEN_CK_OVERLAY) with its own calibration"
    fi
    return 0
  fi
  [ "${ENGINE_GEOM:-flash_next}" = dense27 ] && return 0
  [ "${HALOGEN_MTP:-1}" = "0" ] && return 0

  local dir f name why ck id tools fit
  ck="$(basename "${DELTA_BASE:-$HALOGEN_CHECKPOINT}")"; id="$(hgn_model_id "${DELTA_BASE:-$HALOGEN_CHECKPOINT}")"

  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] && { DRAFTER_NAME="$Q4_DRAFTER_NAME"; DRAFTER_BYTES="$Q4_DRAFTER_BYTES"; DRAFTER_PREV="$Q4_DRAFTER_PREV"; DRAFTER_REPO="$Q4_DRAFTER_REPO"; }
  case "$id" in
    qwen3.8-flash-next) return 0 ;;
    qwen4-35b-a3b*) ;;

    qwen3.8-flash-next-gguf) case "$ck" in qwen38-flash-next-*.hgn) ;; *) return 0 ;; esac ;;
    qwen3.8-flash-next-*) ;;
    "") case "$ck" in qwen38-flash-next-w4b.hgn) return 0 ;; qwen38-flash-next-*.hgn|qwen4-35b-a3b-*.hgn) ;; *) return 0 ;; esac ;;
    *) return 0 ;;
  esac
  tools="${_hg_tools:-${ENGINE_TOOLS:-/usr/local/bin/halogen-tools}}"
  dir="$(dirname "$HALOGEN_CHECKPOINT")"; name="$DRAFTER_NAME"; f="$dir/$name"
  if [ ! -f "$f" ] && [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$dir" ]; then
    if download_room_check "$dir" "$DRAFTER_BYTES"; then
      echo "halogen: fetching the draft head $DRAFTER_NAME from $HALOGEN_DOWNLOAD ($(awk -v b="$DRAFTER_BYTES" 'BEGIN{printf "%.1f GiB", b/1073741824}'))"
      HF_HUB_OFFLINE=0 "${_hg_hf:-hf}" download "$HALOGEN_DOWNLOAD" "$DRAFTER_NAME" --local-dir "$dir" > /dev/null 2>&1 \
        || { if [ -f "$dir/$DRAFTER_PREV" ]; then why="; $DRAFTER_PREV beside the checkpoint drafts"; else why="; the checkpoint's own head drafts"; fi
             case "$ck" in qwen38-flash-next-*) ;; *) [ -n "$DRAFTER_REPO" ] && why="$why (it is in $DRAFTER_REPO)" ;; esac
             echo "halogen: the draft head was not fetched$why." >&2; }
    fi
  fi

  if [ ! -f "$f" ] && [ -f "$dir/$DRAFTER_PREV" ]; then name="$DRAFTER_PREV"; f="$dir/$name"; fi
  if [ -f "$f" ] && [ "$(head -c 4 "$f" 2>/dev/null)" = "HGN1" ]; then
    if ! fit="$("$tools" head-file "$f" --base "${DELTA_BASE:-$HALOGEN_CHECKPOINT}" 2>&1 > /dev/null)"; then
      echo "halogen: draft head: the checkpoint's own ($name does not fit $ck's head: ${fit:-the check did not run})" >&2
      return 0
    fi
    export HALOGEN_CK_OVERLAY="$f"
    export HALOGEN_MTP_GATE_RULE="${HALOGEN_MTP_GATE_RULE:-cost}"
    export HALOGEN_SAMPLED_GATE="${HALOGEN_SAMPLED_GATE:-cost}"
    case "$ck" in
      qwen38-flash-next-*) echo "halogen: draft head $name (HALOGEN_CK_OVERLAY=none for the checkpoint's own)" ;;
      *) echo "halogen: draft head $name: the shipped head, which fits $ck ($id) (HALOGEN_CK_OVERLAY=none for the checkpoint's own)" ;;
    esac
  elif [ -f "$f" ]; then
    echo "halogen: $f is not a draft head file (its first bytes are not HGN1); the checkpoint's own head drafts." >&2
  else
    case "$ck" in
      qwen38-flash-next-*) echo "halogen: draft head: the checkpoint's own ($DRAFTER_NAME is not in $dir$([ -n "${HALOGEN_DOWNLOAD:-}" ] || echo '; HALOGEN_DOWNLOAD fetches it'))" ;;
      *) echo "halogen: draft head: the checkpoint's own ($DRAFTER_NAME, the shipped head, is not in $dir: put it there${DRAFTER_REPO:+ from $DRAFTER_REPO} to draft with it)" ;;
    esac
  fi
}

df2_defaults() {
  export HALOGEN_DF2_SWEEP16="${HALOGEN_DF2_SWEEP16:-1}" \
         HALOGEN_DF2_SHORTLIST="${HALOGEN_DF2_SHORTLIST:-auto}" \
         HALOGEN_DF2_OOV_CD="${HALOGEN_DF2_OOV_CD:-0}" \
         HALOGEN_DF2_FAST_Q4="${HALOGEN_DF2_FAST_Q4:-1}" \
         HALOGEN_DF2_SWEEP16_OPT="${HALOGEN_DF2_SWEEP16_OPT:-1}" \
         HALOGEN_DN_RR_FORM="${HALOGEN_DN_RR_FORM:-3}" \
         HALOGEN_HT_GRP4_ROWS="${HALOGEN_HT_GRP4_ROWS:-6}" \
         HALOGEN_WD_MAXLEN="${HALOGEN_WD_MAXLEN:-8}"
}

Q4_DF2_FOUND=""
q4_df2_find() {
  local dir f; dir="$(dirname "$HALOGEN_CHECKPOINT")"; f="$dir/$Q4_DF2_NAME"
  if [ ! -f "$f" ] && [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$dir" ] && download_room_check "$dir" "$Q4_DF2_BYTES"; then
    echo "halogen: fetching the block drafter $Q4_DF2_NAME from $HALOGEN_DOWNLOAD ($(awk -v b="$Q4_DF2_BYTES" 'BEGIN{printf "%.1f GiB", b/1073741824}'))"
    HF_HUB_OFFLINE=0 "${_hg_hf:-hf}" download "$HALOGEN_DOWNLOAD" "$Q4_DF2_NAME" --local-dir "$dir" > /dev/null 2>&1 \
      || echo "halogen: the block drafter $Q4_DF2_NAME was not fetched." >&2
  fi
  if [ ! -f "$f" ] && [ -f "$dir/$Q4_DF2_PREV" ]; then f="$dir/$Q4_DF2_PREV"; fi
  Q4_DF2_FOUND="$f"
}

q4_drafter_default() {
  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] || return 0
  [ -z "${HALOGEN_DRAFTER:-}${HALOGEN_DF2_FILE:-}${HALOGEN_CK_OVERLAY:-}" ] || return 0
  case "${HALOGEN_MTP:-1}" in 0*) return 0 ;; esac
  case "$(hgn_model_id "${DELTA_BASE:-$HALOGEN_CHECKPOINT}")" in qwen4-35b-a3b-ht5*) ;; *) return 0 ;; esac
  q4_df2_find
  if [ "$(basename "$Q4_DF2_FOUND")" = "$Q4_DF2_NAME" ] && [ "$(head -c 4 "$Q4_DF2_FOUND" 2>/dev/null)" = "HGN1" ]; then
    export HALOGEN_DRAFTER=block; q4_drafter_check
  else
    echo "halogen: this checkpoint drafts with the block drafter by default, and $Q4_DF2_NAME is not beside it: the draft head drafts instead." >&2
  fi
  return 0
}

df2_drafter() {
  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] || return 0
  q4_drafter_check
  if [ "$Q4_DRAFTER" != block ]; then
    case "${HALOGEN_DF2_FILE:-}" in
      ""|none|0) unset HALOGEN_DF2_FILE ;;
      *) echo "halogen: HALOGEN_DRAFTER=mtp: ignoring HALOGEN_DF2_FILE=${HALOGEN_DF2_FILE}" >&2
         unset HALOGEN_DF2_FILE ;;
    esac
    return 0
  fi
  case "${HALOGEN_DF2_FILE:-}" in
    none|0)
      echo "halogen: HALOGEN_DRAFTER=block cannot be combined with HALOGEN_DF2_FILE=${HALOGEN_DF2_FILE}." >&2
      exit 1 ;;
    "") ;;
    *) [ -f "$HALOGEN_DF2_FILE" ] || { echo "halogen: HALOGEN_DF2_FILE=$HALOGEN_DF2_FILE does not exist." >&2; exit 1; }
       df2_defaults
       echo "halogen: drafter block (HALOGEN_MTP=0): block drafter $(basename "$HALOGEN_DF2_FILE") (HALOGEN_DF2_FILE)"; return 0 ;;
  esac
  case "$(hgn_model_id "${DELTA_BASE:-$HALOGEN_CHECKPOINT}")" in qwen4-35b-a3b*) ;; *)
    echo "halogen: HALOGEN_DRAFTER=block applies to Qwen4-35B-A3B checkpoints only." >&2
    exit 1 ;;
  esac
  local dir f; q4_df2_find; dir="$(dirname "$HALOGEN_CHECKPOINT")"; f="$Q4_DF2_FOUND"
  if [ -f "$f" ] && [ "$(head -c 4 "$f" 2>/dev/null)" = "HGN1" ]; then
    export HALOGEN_DF2_FILE="$f"; df2_defaults
    echo "halogen: drafter block (HALOGEN_MTP=0): block drafter $(basename "$f") (HALOGEN_DRAFTER=mtp drafts with the draft head instead)"
  else
    echo "halogen: HALOGEN_DRAFTER=block requested, but $Q4_DF2_NAME is not in $dir (put it there from $Q4_DRAFTER_REPO, or set HALOGEN_DF2_FILE=/path/to/file)." >&2
    exit 1
  fi
}

check_sidecar() {
  case "${HALOGEN_CK_OVERLAY:-}" in
    none|0)

      if ckpt_facts && [ "$CK_OWN_PREC" = "1" ]; then
        echo "halogen: HALOGEN_CK_OVERLAY=${HALOGEN_CK_OVERLAY} has no effect: $HALOGEN_CHECKPOINT carries its own precision and takes no sidecar."
      else
        echo "halogen: HALOGEN_CK_OVERLAY=${HALOGEN_CK_OVERLAY}, so the BARE checkpoint runs."
        echo "         That is the measurement control, not the shipped precision."
      fi
      return 0 ;;
    "") : ;;
    *)  [ -f "$HALOGEN_CK_OVERLAY" ] || {
          echo "halogen: HALOGEN_CK_OVERLAY=$HALOGEN_CK_OVERLAY does not exist." >&2
          exit 1; }
        echo "halogen: overlay $HALOGEN_CK_OVERLAY"
        return 0 ;;
  esac
  local side="${HALOGEN_CHECKPOINT%.hgn}.overlay.hgn"

  if ckpt_facts && [ "$CK_OWN_PREC" = "1" ] && [ ! -f "$side" ]; then
    echo "halogen: $HALOGEN_CHECKPOINT carries its own precision choices: no quality sidecar applies and none is looked for"
    return 0
  fi

  local mid; mid="$(head -c 104 "$HALOGEN_CHECKPOINT" 2>/dev/null | tail -c 64 | tr -d '\0')"
  case "$mid" in *gguf*)
    echo "halogen: $HALOGEN_CHECKPOINT is a converted GGUF trunk (model id $mid): the quality sidecar does not apply and none is looked for"
    return 0 ;;
  esac
  if [ -f "$side" ]; then
    echo "halogen: quality sidecar present ($(du -h "$side" | cut -f1)) at $side"
    update_sidecar "$side"
  else
    echo "halogen: WARNING: no sidecar at $side" >&2
    echo "  The engine will run the BARE 4-bit checkpoint: about 6-9% worse" >&2
    echo "  perplexity than the shipped precision, for about" >&2
    echo "  2% faster decode. If that is not what you meant, fetch the sidecar" >&2
    echo "  alongside the checkpoint; it is 2.31 GiB." >&2
  fi
}

need_tokenizer() {

  if [ ! -f "$HALOGEN_TOKENIZER/tokenizer.json" ] && loom_package; then
    local _lkind
    _lkind=$(loom_package_service_kind)
    case "$_lkind" in
      image|recognition|speech|mesh)
        HALOGEN_TOKENIZER="$HALOGEN_CHECKPOINT"
        echo "halogen: Loom $_lkind package handles its own tokenization ($HALOGEN_TOKENIZER)"
        return 0 ;;
    esac
  fi
  if [ ! -f "$HALOGEN_TOKENIZER/tokenizer.json" ] && [ "$HALOGEN_TOKENIZER" = /tokenizer ] && loom_package &&
     [ -f "$HALOGEN_CHECKPOINT/tokenizer.json" ]; then
    HALOGEN_TOKENIZER="$HALOGEN_CHECKPOINT"
    echo "halogen: no /tokenizer mount, using the Loom program's own tokenizer in $HALOGEN_TOKENIZER"
  fi
  if [ ! -f "$HALOGEN_TOKENIZER/tokenizer.json" ] &&
     [ "$HALOGEN_TOKENIZER" = /tokenizer ] &&
     [ -f "$(dirname "$HALOGEN_CHECKPOINT")/tokenizer/tokenizer.json" ]; then
    HALOGEN_TOKENIZER="$(dirname "$HALOGEN_CHECKPOINT")/tokenizer"
    echo "halogen: no /tokenizer mount, using $HALOGEN_TOKENIZER from the models volume"
  fi
  [ -f "$HALOGEN_TOKENIZER/tokenizer.json" ] || {
    echo "halogen: no tokenizer.json in $HALOGEN_TOKENIZER" >&2
    echo "  mount the weights directory at /models (it contains tokenizer/)," >&2
    echo "  or point HALOGEN_TOKENIZER at a FLAT tokenizer dir" >&2
    echo "  (cp -L out of an HF snapshot; symlinks dangle in a container)" >&2
    exit 1; }

  local tj="$HALOGEN_TOKENIZER/chat_template.jinja" fam=""
  if [ -z "${HALOGEN_CHAT_TEMPLATE:-}" ] && [ -f "$tj" ] && [ -f "${HALOGEN_CHECKPOINT:-}" ]; then
    if grep -q '<|im_start|>tool' "$tj"; then fam=qwen4; elif grep -q '<tool_response>' "$tj"; then fam=qwen3; fi
    case "${ENGINE_GEOM:-flash_next}:$fam" in
      qwen4a3:qwen3)
        echo "halogen: the tokenizer in $HALOGEN_TOKENIZER is Qwen 3.x's, and $(basename "$HALOGEN_CHECKPOINT") is Qwen4-35B-A3B: its chat format differs." >&2
        echo "  Point HALOGEN_TOKENIZER at Qwen4-35B-A3B's tokenizer folder (the one its weights repo ships). Not starting." >&2
        exit 1 ;;
      qwen4a3:*)

        [ -f "$HALOGEN_TOKENIZER/generation_config.json" ] || \
          echo "halogen: NOTE no generation_config.json in $HALOGEN_TOKENIZER: put the model's own there (it declares the model's second end-of-turn id)." >&2 ;;
      *:qwen4)
        echo "halogen: the tokenizer in $HALOGEN_TOKENIZER is Qwen4's, and $(basename "$HALOGEN_CHECKPOINT") is not a Qwen4 model: its chat format differs." >&2
        echo "  Point HALOGEN_TOKENIZER at this model's own tokenizer folder. Not starting." >&2
        exit 1 ;;
    esac
  fi
}

wait_for_engine() {
  local port="$1" pid="$2" log="${3:-}"
  local limit="${HALOGEN_ENGINE_WAIT_S:-0}" t=0 beat=0
  while :; do

    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      echo "halogen: engine listening after ${t}s"
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "halogen: the engine exited after ${t}s without listening." >&2
      [ -n "$log" ] && [ -f "$log" ] && tail -30 "$log" >&2
      return 1
    fi
    if [ "$limit" -gt 0 ] && [ "$t" -ge "$limit" ]; then
      echo "halogen: HALOGEN_ENGINE_WAIT_S=${limit} expired after ${t}s and the engine is STILL LOADING (pid $pid is alive)." >&2
      echo "  Nothing is wrong with it yet. Raise or unset HALOGEN_ENGINE_WAIT_S to keep waiting;" >&2
      echo "  0 or unset means wait as long as the load takes." >&2
      [ -n "$log" ] && [ -f "$log" ] && tail -30 "$log" >&2
      return 1
    fi
    sleep 2; t=$((t + 2)); beat=$((beat + 2))
    if [ "$beat" -ge 60 ]; then
      beat=0
      echo "halogen: still loading, ${t}s elapsed (the engine is alive, state $(wd_state "$pid"); GTT in use $(wd_gtt_gib) GiB; the startup lines above name the step)"
    fi
  done
}

wd_stat_state() {

  local s=""
  { read -r s < "$1" || [ -n "$s" ]; } 2>/dev/null || { echo ""; return 0; }
  s=${s##*) }
  echo "${s%% *}"
}
wd_sleep() {

  local _x rc=0
  2>/dev/null read -rt "$1" _x <> <(:) || rc=$?
  [ "$rc" -gt 128 ] || sleep "$1"
}
wd_state() {

  local proc="${_hg_proc:-/proc}" pid="$1" f st main="?"
  for f in "$proc/$pid/task/"*/stat; do
    [ -r "$f" ] || continue
    st=$(wd_stat_state "$f")
    [ "$st" = "D" ] && { echo D; return 0; }
    [ "${f%/stat}" = "$proc/$pid/task/$pid" ] && main="$st"
  done
  echo "$main"
}
wd_compact() {
  local proc="${_hg_proc:-/proc}" k v _r
  { while read -r k v _r; do
      [ "$k" = compact_stall ] && { echo "$v"; return 0; }
    done < "$proc/vmstat"; } 2>/dev/null || true
}

wd_gtt_tenths() {
  local sys="${_hg_sys:-/sys}" f u q r
  for f in "$sys"/class/drm/card*/device/mem_info_gtt_used; do
    [ -r "$f" ] || continue
    u=""; { read -r u < "$f"; } 2>/dev/null
    case "$u" in ''|*[!0-9]*) u=0 ;; esac
    q=$(( u * 10 / 1073741824 )); r=$(( u * 10 % 1073741824 ))
    if [ "$r" -gt 536870912 ] || { [ "$r" -eq 536870912 ] && [ $((q % 2)) -eq 1 ]; }; then
      q=$((q + 1))
    fi
    echo "$q"
    return 0
  done
  echo "?"
}
wd_gtt_gib() {
  local q; q=$(wd_gtt_tenths)
  case "$q" in "?") echo "?" ;; *) echo "$((q / 10)).$((q % 10))" ;; esac
}

wd_main_state() {
  local f="${_hg_proc:-/proc}/$1/task/$1/stat" st
  [ -r "$f" ] || { echo "?"; return 0; }
  st=$(wd_stat_state "$f")
  echo "${st:-?}"
}
wd_alive() { [ -d "${_hg_proc:-/proc}/$1" ] && [ "$(wd_main_state "$1")" != "Z" ]; }

wd_gtt_after_exit() {
  local t=0 q="?"
  while [ $t -lt 6 ]; do
    q=$(wd_gtt_tenths)
    case "$q" in "?") break;; esac
    [ "$q" -lt 10 ] && break
    wd_sleep 1; t=$((t + 1))
  done
  local g="?"
  [ "$q" != "?" ] && g="$((q / 10)).$((q % 10))"
  echo "halogen: GTT in use after the engine exited: ${g} GiB (${t}s after)" >&2
  if [ "$q" != "?" ] && [ "$q" -ge 20 ]; then
    echo "halogen: WARNING the driver has not released this engine's device memory. If the figure does not fall (cat /sys/class/drm/card*/device/mem_info_gtt_used on the host), the next start will hang at \"reserving the KV pool\"; reboot the host first (issue #79)." >&2
  fi
}
stop_engine() {
  local pid="$1" t=0 st rc=0
  kill -TERM "$pid" 2>/dev/null || true
  while wd_alive "$pid" && [ $t -lt 30 ]; do wd_sleep 1; t=$((t + 1)); done
  if wd_alive "$pid"; then
    st=$(wd_state "$pid")
    echo "halogen: the engine did not exit on SIGTERM within ${t}s (state ${st}); sending SIGKILL" >&2
    kill -KILL "$pid" 2>/dev/null || true
    t=0
    while wd_alive "$pid" && [ $t -lt 30 ]; do wd_sleep 1; t=$((t + 1)); done
  fi
  if wd_alive "$pid"; then
    echo "halogen: the engine is still alive ${t}s after SIGKILL (state $(wd_state "$pid")): it is inside the kernel and nothing in this container can end it. GTT in use now: $(wd_gtt_gib) GiB. The host needs a reboot before the next start (issue #79)." >&2
    return 137
  fi
  wait "$pid" 2>/dev/null || rc=$?
  return "$rc"
}

all_stop_trap() {
  HG_STOP=1; NPU_STOP=1

  kill -TERM "$ENGINE_PID" $NPU_PID 2>/dev/null || true
}
stop_clean() {
  local r
  [ "${HG_STOP:-0}" = 1 ] || return 1
  for r in "$@"; do case "$r" in 0|143) ;; *) return 1 ;; esac; done
  return 0
}
all_takedown() {
  local wrc="$1" rc=0 nrc=0
  if [ "${HG_STOP:-0}" = 1 ]; then
    echo "halogen: stop requested; shutting down" >&2
  elif [ -n "$NPU_PID" ] && ! kill -0 "$NPU_PID" 2>/dev/null; then
    echo "halogen npu: the NPU engine exited (rc=$wrc); shutting down" >&2
  else
    echo "halogen: a component exited (rc=$wrc); shutting down" >&2
  fi
  kill -TERM "$API_PID" $NPU_PID 2>/dev/null || true

  [ -n "$WATCHDOG_PID" ] && kill -9 "$WATCHDOG_PID" 2>/dev/null || true

  [ -n "$WATCHDOG_PID" ] && wait "$WATCHDOG_PID" 2>/dev/null || true
  [ -n "${NPU_STALL_PID:-}" ] && { kill "$NPU_STALL_PID" 2>/dev/null; wait "$NPU_STALL_PID" 2>/dev/null; } || true
  stop_engine "$ENGINE_PID" || rc=$?
  wait "$API_PID" 2>/dev/null || true
  [ -n "$NPU_PID" ] && { wait "$NPU_PID" 2>/dev/null || nrc=$?; }
  npu_fclk_release

  wd_gtt_after_exit
  stop_clean "$rc" "$nrc" && exit 0
  exit 1
}
engine_pong() {
  ( exec 3<>"/dev/tcp/127.0.0.1/${1}" || exit 1
    printf 'PING\n' >&3 || exit 1
    read -r -t "${HALOGEN_ENGINE_PING_S:-30}" reply <&3 || exit 1
    [ "$reply" = "PONG" ] ) 2>/dev/null
}

engine_watchdog() {
  local port="$1" pid="$2"

  local limit="${HALOGEN_ENGINE_WATCHDOG_S:-180}" step=15 silent=0
  if [ "$limit" -le 0 ]; then
    echo "halogen: engine watchdog OFF (HALOGEN_ENGINE_WATCHDOG_S=$limit)"
    return 0
  fi
  echo "halogen: engine watchdog on, ${limit}s of silence takes the container down"

  local last_ok st cs_prev cs_now deferred=0 grace_from="" defer_max="${HALOGEN_ENGINE_WATCHDOG_DEFER_S:-900}" now
  last_ok=$(date +%s)
  cs_prev=$(wd_compact)
  while kill -0 "$pid" 2>/dev/null; do
    sleep "$step"
    if engine_pong "$port"; then
      now=$(date +%s)
      if [ "$deferred" -gt 0 ]; then
        echo "halogen: the engine answered PING again after $(( now - last_ok ))s of silence (${deferred}s of it deferred: a thread inside the kernel, or the kernel compacting memory); not a wedge, nothing was taken down" >&2
        deferred=0
      fi
      grace_from=""
      last_ok="$now"
      cs_prev=$(wd_compact)
      continue
    fi
    st=$(wd_state "$pid")
    cs_now=$(wd_compact)
    now=$(date +%s)
    if [ "$st" = "D" ] || { [ -n "$cs_now" ] && [ -n "$cs_prev" ] && [ "$cs_now" -gt "$cs_prev" ]; }; then
      grace_from=""
      deferred=$(( now - last_ok ))
      if [ "$st" = "D" ]; then
        echo "halogen: the engine has not answered PING for ${deferred}s: a thread is in uninterruptible sleep (state D, inside the kernel). Not counted as a wedge; this is the host short of memory, and killing the engine here is what leaves the driver holding its memory (issue #79)." >&2
      elif [ "$defer_max" -gt 0 ] && [ "$deferred" -ge "$defer_max" ]; then
        echo "halogen: the engine has answered nothing for ${deferred}s while the kernel's compaction counter kept climbing (compact_stall +$(( cs_now - cs_prev )) since the last probe), past HALOGEN_ENGINE_WATCHDOG_DEFER_S=${defer_max}." >&2
        echo "  That counter is host-wide and says nothing about this engine; its threads are running (state ${st}), not inside the kernel, so this is a wedge under memory pressure, not a stall that will clear (issue #85). GTT in use now: $(wd_gtt_gib) GiB." >&2
        echo "  Shutting the container down so a restart policy can recover it. Free host memory, or give this server a machine of its own; if the next start hangs at 'reserving the KV pool', read its 'GTT in use before this start' line (issue #79)." >&2
        return 1
      else
        echo "halogen: the engine has not answered PING for ${deferred}s: the kernel is compacting host memory (compact_stall +$(( cs_now - cs_prev )) since the last probe). Not counted as a wedge yet; it clears when the compaction does, and past ${defer_max}s of this it is taken down (HALOGEN_ENGINE_WATCHDOG_DEFER_S). Free host memory, or give this server a machine of its own." >&2
      fi
      cs_prev="$cs_now"
      continue
    fi
    cs_prev="$cs_now"
    if [ "$deferred" -gt 0 ] && [ -z "$grace_from" ]; then
      grace_from="$now"
      echo "halogen: the compaction stopped after ${deferred}s of deferred silence and the engine has not answered; counting from here (${limit}s to the takedown)" >&2
      continue
    fi
    silent=$(( now - ${grace_from:-$last_ok} ))
    echo "halogen: the engine has not answered PING for ${silent}s (engine state ${st}, no compaction in progress)" >&2
    if [ "$silent" -ge "$limit" ]; then
      echo "halogen: the engine process is alive and has answered nothing for ${silent}s." >&2
      echo "  PING is answered between decode rounds, between the layers of a prefill, and" >&2
      if [ "${ENGINE_GEOM:-flash_next}" = dense27 ]; then echo "  and while the weights load. Its threads are not inside the kernel" >&2
      else echo "  while the lookup table is being read. Its threads are not inside the kernel" >&2; fi
      echo "  and the kernel is not compacting memory for it, so this is a wedge, not a" >&2
      echo "  stall. GTT in use now: $(wd_gtt_gib) GiB." >&2
      echo "  Shutting the container down so a restart policy can recover it. If the next" >&2
      echo "  start hangs at 'reserving the KV pool', read its 'GTT in use before this" >&2
      echo "  start' line: memory the driver kept after this kill needs a host reboot" >&2
      echo "  (issue #79). Please report it with this log." >&2
      return 1
    fi
  done
  return 0
}

memlock_note() {
  [ "${HALOGEN_WEIGHTS_LOCK:-0}" = "1" ] || return 0
  local hard; hard=$(ulimit -H -l 2>/dev/null || echo "?")
  case "$hard" in unlimited|"?") return 0 ;; esac

  local w_gib=68 need_k=75000000
  [ "${ENGINE_GEOM:-flash_next}" = qwen4a3 ] && { w_gib=19; need_k=22020096; case "$HALOGEN_CHECKPOINT" in *-ht5.hgn) w_gib=23; need_k=26214400 ;; esac; }
  if ckpt_facts; then
    w_gib=$CK_RES_GIB
    need_k=$(awk -v r="$CK_RES_GIB" 'BEGIN{printf "%.0f", (r + 2) * 1048576}')
  fi
  if [ "$hard" -lt "$need_k" ] 2>/dev/null; then
    echo "halogen: WARNING HALOGEN_WEIGHTS_LOCK=1 asks the engine to mlock about ${w_gib} GiB of weights, but this container's hard memlock limit is ${hard} KiB." >&2
    echo "  A rootless container cannot exceed the host user's hard limit, so --ulimit memlock=-1:-1 did not take effect. On the host: ulimit -H -l; if it is not unlimited, add" >&2
    echo "    <user> hard memlock unlimited" >&2
    echo "    <user> soft memlock unlimited" >&2
    echo "  to /etc/security/limits.conf (or a file under /etc/security/limits.d/), log in again, and start the container from that login. The engine will start, unlocked." >&2
  fi
}

[ -n "${HALOGEN_FORK+x}" ] || export HALOGEN_FORK=1

FE_ONLY_FLAGS="HALOGEN_API_KEY HALOGEN_API_KEY_FILE HALOGEN_CLIENT_MARKERS HALOGEN_ENABLE_THINKING HALOGEN_ENGINE_PING_S HALOGEN_ENGINE_PROBE_S \
HALOGEN_FREQUENCY_PENALTY HALOGEN_KEEPALIVE_TIMEOUT HALOGEN_MAX_THINKING_TOKENS \
HALOGEN_MAX_TOKENS_DEFAULT HALOGEN_MIN_P HALOGEN_MODEL_ID HALOGEN_NEXT_TOKEN_S HALOGEN_PRESENCE_PENALTY HALOGEN_THINK_PRESENCE_PENALTY \
HALOGEN_REASONING_EFFORT HALOGEN_RECORD_DAYS HALOGEN_RECORD_DIR HALOGEN_RECORD_GIB \
HALOGEN_RECORD_IDS HALOGEN_RECORD_TEXT HALOGEN_REPETITION_PENALTY HALOGEN_RETRY_GRACE_S HALOGEN_SSE_KEEPALIVE_S \
HALOGEN_TEMPERATURE HALOGEN_TEMPLATE_CHECK HALOGEN_TEMPLATE_UNCHECKED HALOGEN_THINKING_ANSWER_ROOM \
HALOGEN_CHAT_TEMPLATE HALOGEN_STRICT_TOOLS HALOGEN_TOKENIZE_REUSE HALOGEN_TOP_K HALOGEN_TOP_P \
HALOGEN_CACHE_LEAD HALOGEN_TOOL_DEFER HALOGEN_RENDER_ONCE HALOGEN_TOKENIZE_SPLIT HALOGEN_TOOL_NONE_MASK HALOGEN_TOKENIZER_NATIVE"

FE_ONLY_FLAGS="$FE_ONLY_FLAGS HALOGEN_FORK_AUTO_END_ONLY HALOGEN_FORK_AUTO_KEEPS HALOGEN_FORK_HANDLES HALOGEN_FORK_MAP HALOGEN_FORK_UNMATCHED_RELEASE"

FE_ONLY_FLAGS="$FE_ONLY_FLAGS HALOGEN_AGENT_GUARD"
FE_ONLY_FLAGS="$FE_ONLY_FLAGS HALOGEN_MODEL_NAME_CHECK"
FE_ONLY_FLAGS="$FE_ONLY_FLAGS HALOGEN_REPLY_IDS"
FE_ONLY_FLAGS="$FE_ONLY_FLAGS HALOGEN_CORS_ALLOW_ORIGINS HALOGEN_CORS_ALLOW_HEADERS"

FE_ONLY_FLAGS="$FE_ONLY_FLAGS HALOGEN_NGRAM_PREWARM"
ENGINE_ENV_U=()
for _v in $FE_ONLY_FLAGS; do ENGINE_ENV_U+=(-u "$_v"); done
unset _v

ngram_prewarm() {
  [ -z "${NGRAM_PREWARM_DONE:-}" ] || return 0
  NGRAM_PREWARM_DONE=1
  local t="${HALOGEN_NGRAM_TABLE:-}"
  [ "${HALOGEN_NGRAM_PREWARM:-}" = 1 ] || return 0
  if [ -z "$t" ]; then
    echo "halogen: HALOGEN_NGRAM_PREWARM=1 skipped: this model has no separate lookup table file (it is inside the checkpoint, which is already loaded, or the model has none)."
    return 0
  fi
  if [ ! -f "$t" ]; then
    echo "halogen: HALOGEN_NGRAM_PREWARM=1 skipped: $t is not a file."
    return 0
  fi
  local size avail_k budget mib
  size=$(wc -c < "$t" 2>/dev/null | tr -d ' ')
  avail_k=$(awk '/^MemAvailable/{a=$2} /^CmaFree/{c=$2} /^CmaTotal/{ct=$2; hc=1} END{if (hc && c > ct) c = ct; if (a != "") printf "%d", a-c}' "${_hg_proc:-/proc}/meminfo" 2>/dev/null)
  if [ -z "$size" ] || [ "$size" -le 0 ] 2>/dev/null || [ -z "$avail_k" ]; then
    echo "halogen: HALOGEN_NGRAM_PREWARM=1 skipped: could not read the table's size or the host's free memory."
    return 0
  fi
  budget=$(( avail_k * 1024 - 4 * 1073741824 ))
  [ "$budget" -gt "$size" ] && budget=$size
  mib=$(( budget / 1048576 ))
  if [ "$mib" -lt 1024 ]; then
    echo "halogen: HALOGEN_NGRAM_PREWARM=1 skipped: only $(awk -v k="$avail_k" 'BEGIN{printf "%.1f", k/1048576}') GiB of host memory is available, no room beside the 4 GiB margin."
    return 0
  fi
  local lead=""
  command -v nice >/dev/null 2>&1 && lead="nice -n 19"
  command -v ionice >/dev/null 2>&1 && lead="$lead ionice -c3"
  echo "halogen: warming the lookup table in the background: $t, $(awk -v m="$mib" -v s="$size" 'BEGIN{printf "%.1f of %.1f GiB", m/1024, s/1073741824}') (HALOGEN_NGRAM_PREWARM=1)"
  (
    t0=$SECONDS

    $lead dd if="$t" of=/dev/null bs=1M count="$mib" 2>/dev/null
    echo "halogen: the lookup table warm read ended after $((SECONDS - t0)) s"
  ) &
  NGRAM_PREWARM_PID=$!
  return 0
}

start_engine() {
  need_ckpt
  memlock_note

  engine_argv "$BIND"
  env "${ENGINE_ENV_U[@]}" "$(engine_bin)" "${ENGINE_ARGV[@]}" &
  ENGINE_PID=$!
  HG_STOP=0
  trap 'HG_STOP=1; kill -TERM "$ENGINE_PID" 2>/dev/null || true' TERM INT
  if ! wait_for_engine "$ENG_PORT" "$ENGINE_PID"; then
    kill -TERM "$ENGINE_PID" 2>/dev/null || true
    wait "$ENGINE_PID" 2>/dev/null || true
    exit 1
  fi
  ngram_prewarm

  WATCHDOG_PID=""
  if [ "${HALOGEN_ENGINE_WATCHDOG_S:-180}" -gt 0 ]; then
    engine_watchdog "$ENG_PORT" "$ENGINE_PID" &
    WATCHDOG_PID=$!
  else
    echo "halogen: engine watchdog OFF (HALOGEN_ENGINE_WATCHDOG_S=0)"
  fi

  set +e

  WRC=0; wait -n "$ENGINE_PID" $WATCHDOG_PID 2>/dev/null || WRC=$?

  [ -n "$WATCHDOG_PID" ] && kill -9 "$WATCHDOG_PID" 2>/dev/null || true

  [ -n "$WATCHDOG_PID" ] && wait "$WATCHDOG_PID" 2>/dev/null || true
  RC=0; stop_engine "$ENGINE_PID" || RC=$?
  if [ "$HG_STOP" = 1 ]; then
    echo "halogen: stop requested; engine exited (rc=$RC)" >&2
  else
    echo "halogen: engine exited (rc=$RC, the component that ended this: $WRC); shutting down" >&2
  fi
  wd_gtt_after_exit

  stop_clean "$RC" && exit 0
  [ "$RC" -ne 0 ] && exit "$RC"
  exit "$WRC"
}

check_defaults() {
  if ! python3 /halogen/tools/serve_api.py --tokenizer "$HALOGEN_TOKENIZER" \
       --max-tokens-cap "${HALOGEN_MAX_TOKENS_CAP:-65536}" --check-defaults; then
    echo "halogen: a HALOGEN_* request default is invalid (see above); not starting" >&2
    exit 1
  fi
}

start_api() {
  need_tokenizer
  check_defaults

  exec python3 /halogen/tools/serve_api.py \
    --tokenizer "$HALOGEN_TOKENIZER" \
    --engine "${HALOGEN_ENGINE:-127.0.0.1:$ENG_PORT}" \
    --host :: --port "$API_PORT" \
    --max-tokens-cap "${HALOGEN_MAX_TOKENS_CAP:-65536}" \
    --context "$ENG_CTX" \
    --queue-timeout "${HALOGEN_QUEUE_TIMEOUT:-3600}"
}

NPU_PINS="${_hg_npu_pins:-/opt/halogen/npu/models.txt}"
NPU_DIR="${_hg_npu_dir:-/models/npu}"

npu_pin_ids() { awk '$1 == "model" {print $2}' "$NPU_PINS" 2>/dev/null || true; }

npu_pin_get() {
  awk -v id="$1" -v k="$2" '$1 == "model" && $2 == id {
    for (i = 3; i <= NF; i++) if (index($i, k "=") == 1) { print substr($i, length(k) + 2); exit } }' "$NPU_PINS" 2>/dev/null || true
}

npu_pin_files() { awk -v id="$1" '$1 == "file" && $2 == id {print $3, $4, $5}' "$NPU_PINS" 2>/dev/null || true; }

npu_host_bytes() {
  local ids p s b=0
  ids=$(printf '%s' "${HALOGEN_NPU_MODELS:-}" | tr ',' ' ')
  for p in $ids; do
    case "$p" in /*) s=$(du -sk "$p" 2>/dev/null | awk '{print $1 * 1024}'); b=$((b + ${s:-0})) ;; esac
  done
  s=$(awk -v ids=" $ids " '
    $1 == "model" { for (i = 3; i <= NF; i++) if (index($i, "devices=") == 1) dv[$2] = substr($i, 9) }
    $1 == "file"  { n++; fid[n] = $2; pth[n] = $3; sz[n] = $4 }
    END {
      for (m in dv) if (index(ids, " " m " ")) base[dv[m]] = 1
      for (k = 1; k <= n; k++)
        if (index(ids, " " fid[k] " ")) t += sz[k]
        else if ((fid[k] in base) && index(pth[k], "devices/") == 1) t += sz[k]
      printf "%.0f", t
    }' "${NPU_PINS:-${_hg_npu_pins:-/opt/halogen/npu/models.txt}}" 2>/dev/null) || s=0
  echo $((b + ${s:-0}))
}

npu_devices_of() {
  local o
  o=$(npu_pin_get "$1" devices)
  echo "${o:-$1}"
}

npu_stat() { stat -c '%A %U:%G' "$1" 2>/dev/null || ls -ld "$1" 2>/dev/null | awk '{print $1, $3 ":" $4}'; }

npu_soc_gpu() {
  local r="$1" p v minor dom loc want addr d real
  for p in "$r"/sys/class/kfd/kfd/topology/nodes/*/properties; do
    [ -r "$p" ] || continue
    v=$(awk '$1 == "gfx_target_version" {print $2; exit}' "$p" 2>/dev/null)
    case "$v" in 1105[0-9][0-9]) ;; *) continue ;; esac
    minor=$(awk '$1 == "drm_render_minor" {print $2; exit}' "$p" 2>/dev/null)
    dom=$(awk '$1 == "domain" {print $2; exit}' "$p" 2>/dev/null)
    loc=$(awk '$1 == "location_id" {print $2; exit}' "$p" 2>/dev/null)
    want=""; addr=""
    case "$minor" in ''|*[!0-9]*) ;; *) [ -e "$r/sys/class/drm/renderD$minor/device" ] && want=$(readlink -f "$r/sys/class/drm/renderD$minor/device" 2>/dev/null) ;; esac
    case "$dom:$loc" in *[!0-9:]*|:*|*:) ;; *) addr=$(printf '%04x:%02x:%02x.%x' "$dom" $((loc >> 8)) $(((loc >> 3) & 31)) $((loc & 7))) ;; esac
    for d in "$r"/sys/class/drm/card*/device; do
      [ -e "$d" ] || continue
      real=$(readlink -f "$d" 2>/dev/null)
      if { [ -n "$want" ] && [ "$real" = "$want" ]; } || { [ -n "$addr" ] && [ "${real##*/}" = "$addr" ]; }; then
        echo "${d#"$r"}"; return 0
      fi
    done
  done
  return 0
}

npu_fclk_state() {
  local d="$1" perf fclk top
  perf=$(cat "$d/power_dpm_force_performance_level" 2>/dev/null)
  fclk=$(cat "$d/pp_dpm_fclk" 2>/dev/null)
  [ -n "$perf" ] && [ -n "$fclk" ] || return 0
  top=$(printf '%s\n' "$fclk" | grep . | tail -n 1)
  if [ "$perf" = high ] || { [ "$perf" = manual ] && [ "$(printf '%s\n' "$fclk" | grep -c '\*')" = 1 ] && [ "${top%\*}" != "$top" ]; }; then
    echo "held $(printf '%s\n' "$top" | awk '{print $2}')"
  else
    echo "free ${top%%:*}"
  fi
}

npu_fclk() {
  local r="$1" soc d s held="" advice=""
  soc=$(npu_soc_gpu "$r")
  if [ -n "$soc" ]; then
    s=$(npu_fclk_state "$r$soc")
    case "$s" in
      held*) echo "$s" ;;
      free*) echo "$soc ${s#free }" ;;
    esac
    return 0
  fi
  for d in "$r"/sys/class/drm/card*/device; do
    s=$(npu_fclk_state "$d")
    case "$s" in
      held*) [ -n "$held" ] || held="$s" ;;
      free*) [ -n "$advice" ] || advice="${d#"$r"} ${s#free }" ;;
    esac
  done
  if [ -n "$advice" ]; then echo "$advice"; elif [ -n "$held" ]; then echo "$held"; fi
  return 0
}

npu_fclk_unknown() {

  local r="$1" d out=""
  [ -z "$(npu_soc_gpu "$r")" ] || return 0
  for d in "$r"/sys/class/drm/card*/device; do
    [ -e "$d/pp_dpm_fclk" ] && [ -e "$d/power_dpm_force_performance_level" ] || continue
    [ -n "$(npu_fclk_state "$d")" ] || out="$out ${d#"$r"}"
  done
  echo "$out"
}

npu_sysfs_write() { { echo "$2" > "$1"; } 2>/dev/null; }
NPU_FCLK_HELD=""
npu_fclk_hold() {
  local r="$1" soc d s perf lvl written="" n=0 t=0 ok
  soc=$(npu_soc_gpu "$r")
  if [ -n "$soc" ]; then set -- "$r$soc"
  else set -- "$r"/sys/class/drm/card*/device; fi
  for d in "$@"; do

    s=$(npu_fclk_state "$d")
    case "$s" in
      held*) continue ;;
      free*) ;;
      *) [ -z "$soc" ] && continue; return 1 ;;
    esac
    if [ ! -w "$d/pp_dpm_fclk" ] || [ ! -w "$d/power_dpm_force_performance_level" ]; then
      [ -z "$soc" ] && continue; return 1
    fi
    lvl=${s#free }
    perf=$(cat "$d/power_dpm_force_performance_level" 2>/dev/null)
    if npu_sysfs_write "$d/power_dpm_force_performance_level" manual && npu_sysfs_write "$d/pp_dpm_fclk" "$lvl"; then
      NPU_FCLK_HELD="$NPU_FCLK_HELD $d:$perf"; written="$written $d"; n=$((n + 1))
    else
      npu_sysfs_write "$d/power_dpm_force_performance_level" "$perf"
      [ -z "$soc" ] || { npu_fclk_release > /dev/null; return 1; }
    fi
  done
  [ "$n" -gt 0 ] || return 1

  echo "halogen npu: holding the GPU's fabric clock (the driver takes a few seconds)"
  while [ "$t" -lt 300 ]; do
    ok=1
    for d in $written; do case "$(npu_fclk_state "$d")" in held*) ;; *) ok=0 ;; esac; done
    if [ "$ok" = 1 ]; then
      case "$(npu_fclk "$r")" in held*) trap npu_fclk_release EXIT; return 0 ;; esac
      break
    fi
    sleep 0.1; t=$((t + 1))
  done
  npu_fclk_release > /dev/null
  return 1
}
npu_fclk_release() {
  local e
  for e in $NPU_FCLK_HELD; do npu_sysfs_write "${e%:*}/power_dpm_force_performance_level" "${e##*:}"; done
  [ -n "$NPU_FCLK_HELD" ] && echo "halogen npu: the GPU's fabric clock given back to the driver (${NPU_FCLK_HELD##*:})"
  NPU_FCLK_HELD=""
}

npu_retired() {
  local v bad=0
  for v in HALOGEN_NPU_DOWNLOAD HALOGEN_NPU_REPO HALOGEN_NPU_DIR; do
    [ -n "${!v:-}" ] || continue
    case "$v" in
      HALOGEN_NPU_DOWNLOAD) echo "halogen npu: HALOGEN_NPU_DOWNLOAD is gone: HALOGEN_DOWNLOAD fetches the NPU models too (the same switch as the main model). Unset it." >&2 ;;
      HALOGEN_NPU_REPO) echo "halogen npu: HALOGEN_NPU_REPO is gone: our NPU models come from where this image's record says; your own model is a path in HALOGEN_NPU_MODELS (/models/<dir>). Unset it." >&2 ;;
      HALOGEN_NPU_DIR) echo "halogen npu: HALOGEN_NPU_DIR is gone: our NPU models live under /models/npu/<id>/, your own at the path HALOGEN_NPU_MODELS names. Unset it." >&2 ;;
    esac
    bad=1
  done
  return "$bad"
}

npu_fetch() {
  local id="$1" d="$2" repo rev need=0 p sz
  shift 2
  repo=$(npu_pin_get "$id" repo); rev=$(npu_pin_get "$id" revision)
  if [ -z "$repo" ]; then
    echo "halogen npu: HALOGEN_DOWNLOAD is set, but this image names no download source for $id yet; put its files under $d." >&2
    return 1
  fi
  if ! mkdir -p "$d" 2>/dev/null || [ ! -w "$d" ]; then
    echo "halogen npu: HALOGEN_DOWNLOAD is set but $d is not writable. Mount the models volume read-write (drop the :ro)." >&2
    return 1
  fi
  for p in "$@"; do
    sz=$(npu_pin_files "$id" | awk -v p="$p" '$1 == p {print $2}')
    need=$((need + ${sz:-0}))
  done
  download_room_check "$d" "$need" || return 1
  echo "halogen npu: fetching $id from $repo${rev:+ at $rev}:$(printf ' %s' "$@")"

  if ! HF_HUB_OFFLINE=0 HF_HUB_DISABLE_PROGRESS_BARS=1 HF_HUB_DISABLE_TELEMETRY=1 "${_hg_hf:-hf}" download "$repo" "$@" ${rev:+--revision "$rev"} --local-dir "$d" > /dev/null \
       2> >(grep --line-buffered -vE 'hf update|hf skills|HF_TOKEN|gitignore\.lock|A new version of' >&2); then
    echo "halogen npu: fetching $id from $repo failed (see above); nothing was started" >&2
    return 1
  fi
}

npu_model_ready() {
  local id="$1" d="$2/$1" part="${3:-all}" pins paths p sz want got missing="" verify="${HALOGEN_NPU_VERIFY:-1}" known own dk
  case "$id" in ''|*/*|.*) echo "halogen npu: '$id' is not a model id" >&2; return 1 ;; esac
  pins=$(npu_pin_files "$id")
  [ "$part" = devices ] && pins=$(printf '%s\n' "$pins" | awk '$1 ~ /^(devices|vis|aud)\//')

  [ "$part" = vis ] && pins=$(printf '%s\n' "$pins" | awk '$1 ~ /^vis\//')

  [ "$part" = aud ] && pins=$(printf '%s\n' "$pins" | awk '$1 ~ /^aud\//')
  if [ "$verify" != 0 ] && [ -z "$pins" ] && [ "$part" != devices ] && npu_pin_ids | grep -qxF -- "$id"; then

    echo "halogen npu: $id is in this image's record, but its files are not recorded yet, so this image cannot check them." >&2
    echo "  Name another model in HALOGEN_NPU_MODELS." >&2
    return 1
  fi
  if [ "$verify" != 0 ] && [ -z "$pins" ]; then
    known=$(npu_pin_ids | tr '\n' ' ' | sed 's/ *$//')
    [ -n "$known" ] && known="it knows: $known" || known="its table lists none"
    echo "halogen npu: $id is not a model this image has a record of ($known)." >&2
    echo "  Name one it knows in HALOGEN_NPU_MODELS, a path for your own fine-tune (/models/<dir>), or set HALOGEN_NPU_VERIFY=0 to run files it has no record of." >&2
    return 1
  fi

  if [ -n "$pins" ] && { [ "$verify" != 0 ] || [ -n "${HALOGEN_DOWNLOAD:-}" ]; }; then
    paths=$(printf '%s\n' "$pins" | awk '{print $1}')
  elif [ "$part" = vis ]; then paths="vis/devices.hnpm"
  elif [ "$part" = aud ]; then paths="aud/devices.hnpm"
  elif [ "$part" = devices ]; then paths="devices/devices.hnpm"
  elif [ "$(npu_devices_of "$id")" != "$id" ]; then paths="$id.hnpw tokenizer/tokenizer.json"
  else paths="devices/devices.hnpm $id.hnpw tokenizer/tokenizer.json"; fi
  for p in $paths; do [ -f "$d/$p" ] || missing="$missing $p"; done
  if [ -n "$missing" ] && [ -n "${HALOGEN_DOWNLOAD:-}" ]; then

    npu_fetch "$id" "$d" $missing || return 1
    missing=""
    for p in $paths; do [ -f "$d/$p" ] || missing="$missing $p"; done
  fi
  if [ -n "$missing" ]; then
    echo "halogen npu: $id is missing$missing under $d." >&2
    echo "  Start once with HALOGEN_DOWNLOAD set and the models volume mounted read-write, or put the files there." >&2
    return 1
  fi

  own=$(npu_devices_of "$id")
  if [ "$part" = vis ]; then
    if ! ls "$d/vis/"*.elf > /dev/null 2>&1; then
      echo "halogen npu: $id: $d/vis/ holds no .elf file (the NPU's program for the model's vision tower)" >&2
      return 1
    fi
  elif [ "$part" = aud ]; then
    if ! ls "$d/aud/"*.elf > /dev/null 2>&1; then
      echo "halogen npu: $id: $d/aud/ holds no .elf file (the NPU's program for the model's audio encoder)" >&2
      return 1
    fi
  elif { [ "$part" = devices ] || [ "$own" = "$id" ]; } && ! ls "$d/devices/"*.elf > /dev/null 2>&1; then
    echo "halogen npu: $id: $d/devices/ holds no .elf file (the NPU's program for the model)" >&2
    return 1
  fi
  if [ "$verify" != 0 ]; then

    local stale="" pass
    for pass in check recheck; do
      while read -r p sz want; do
        [ -n "$p" ] || continue
        [ "$pass" = check ] || case " $stale " in *" $p "*) ;; *) continue ;; esac
        got=$(wc -c < "$d/$p" | tr -d ' ')
        if [ "$got" != "$sz" ]; then
          if [ "$pass" = check ] && [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$d" ]; then stale="$stale $p"; continue; fi
          echo "halogen npu: $id: $d/$p is $got bytes and this image's record says $sz (an interrupted download?). Remove it and fetch it again (HALOGEN_DOWNLOAD)." >&2
          return 1
        fi
        got=$(${_hg_sha256:-sha256sum} "$d/$p" | awk '{print $1}')
        if [ "$got" != "$want" ]; then
          if [ "$pass" = check ] && [ -n "${HALOGEN_DOWNLOAD:-}" ] && [ -w "$d" ]; then stale="$stale $p"; continue; fi
          echo "halogen npu: $id: $d/$p is not the file this image has a record of (sha256 ${got:0:16}, expected ${want:0:16}). Remove it and fetch it again (HALOGEN_DOWNLOAD)." >&2
          return 1
        fi
      done <<PINS
$pins
PINS
      [ -n "$stale" ] || break
      if [ "$pass" = check ]; then
        echo "halogen npu: $id:$stale not the files this image has a record of (another release's?); fetching them again"
        for p in $stale; do rm -f "$d/$p"; done

        npu_fetch "$id" "$d" $stale || return 1
        for p in $stale; do [ -f "$d/$p" ] || { echo "halogen npu: $id: the fetch left $d/$p missing" >&2; return 1; }; done
      fi
    done
    echo "halogen npu: $id: $(printf '%s\n' "$pins" | grep -c .) files checked against this image's record"
  else
    echo "halogen npu: $id: HALOGEN_NPU_VERIFY=0, so the files under $d are not checked against this image's record"
  fi
  if [ "$part" = vis ]; then
    NPU_NEED_K=$(( ${NPU_NEED_K:-0} + $(du -sk "$d/vis" | awk '{print $1}') ))
    return 0
  fi
  [ "$part" = devices ] && sz=0 || sz=$(wc -c < "$d/$id.hnpw" | tr -d ' ')
  dk=0
  { [ "$part" = devices ] || [ "$own" = "$id" ]; } && dk=$(du -sk "$d/devices" | awk '{print $1}')

  [ "$part" != devices ] && [ -d "$d/enc" ] && dk=$(( dk + $(du -sk "$d/enc" | awk '{print $1}') ))

  [ "$part" != devices ] && [ -d "$d/vis" ] && dk=$(( dk + $(du -sk "$d/vis" | awk '{print $1}') ))
  NPU_NEED_K=$(( ${NPU_NEED_K:-0} + sz / 1024 + dk ))
}

npu_finetune_ready() {
  local p="$1" fast=0 qad=0 form="" bin="${_hg_npu_bin:-/usr/local/bin/halogen-npu}" info rc=0 task base name out f own vb ab
  case "$p" in
    *:fast) fast=1; p="${p%:fast}" ;;
    *:qad) qad=1; p="${p%:qad}"; form=qad ;;
  esac
  p="${p%/}"
  if [ ! -d "$p" ]; then
    echo "halogen npu: $p is not a directory. A path in HALOGEN_NPU_MODELS is your own model: a directory on the models volume holding config.json, model.safetensors and tokenizer.json." >&2
    return 1
  fi
  name=$(basename "$p")
  case "$name" in *[!A-Za-z0-9._-]*|.*) echo "halogen npu: $p: its directory's name ($name) is the id it is served under, so it must be letters, digits, '.', '_' or '-'" >&2; return 1 ;; esac
  if [ "$name" = "${HALOGEN_MODEL_ID:-halogen-qwen3.8-flash-next}" ] || [ -n "$(npu_pin_get "$name" task)" ]; then
    echo "halogen npu: $p: its directory's name ($name) is the id it is served under, and that id is already one of this image's models; rename the directory" >&2
    return 1
  fi
  for f in config.json tokenizer.json; do
    [ -f "$p/$f" ] || { echo "halogen npu: $p has no $f (a Hugging Face checkpoint holds config.json, model.safetensors and tokenizer.json)" >&2; return 1; }
  done
  info=$("$bin" probe "$p" ${form:+--form "$form"}) || rc=$?
  [ "$rc" = 0 ] || return 1
  task=$(printf '%s\n' "$info" | tr ' ' '\n' | awk -F= '$1 == "task" {print $2}')
  base=$(printf '%s\n' "$info" | tr ' ' '\n' | awk -F= '$1 == "base" {print $2}')
  if [ "$fast" = 1 ]; then
    if [ -z "$(npu_pin_get "$base-fast" task)" ]; then
      echo "halogen npu: $p:fast: this image has no faster format for $base (drop ':fast')" >&2
      return 1
    fi
    base="$base-fast"; name="$name-fast"
  fi

  case "$base" in
    *-qad)
      if [ -z "$(npu_pin_get "$base" task)" ]; then
        echo "halogen npu: $1: this image has no program for the QAD-Q4_0 file of ${base%-qad}$([ "$qad" = 1 ] && echo " (drop ':qad')")" >&2
        return 1
      fi
      [ "$qad" = 1 ] && name="$name-qad" ;;
  esac
  own=$(npu_devices_of "$base")
  npu_model_ready "$own" "$NPU_DIR" devices || return 1

  NPU_FT_VIS=""
  vb=$(npu_pin_get "$base" vis)
  [ -z "$vb" ] && [ "$own" != "$base" ] && npu_pin_files "$base" | awk '{print $1}' | grep -q '^vis/' && vb="$base"
  if [ -n "$vb" ]; then
    npu_model_ready "$vb" "$NPU_DIR" vis || return 1
    NPU_FT_VIS="$NPU_DIR/$vb/vis"
  elif [ -f "$NPU_DIR/$own/vis/devices.hnpm" ]; then NPU_FT_VIS="$NPU_DIR/$own/vis"
  fi

  NPU_FT_AUD=""
  ab=$(npu_pin_get "$base" aud)
  if [ -n "$ab" ]; then
    npu_model_ready "$ab" "$NPU_DIR" aud || return 1
    NPU_FT_AUD="$NPU_DIR/$ab/aud"
  fi
  if [ -w "$p" ]; then out="$p/halogen-npu$([ "$fast" = 1 ] && echo -fast)$([ "$qad" = 1 ] && echo -qad).hnpw"
  else
    out="/tmp/halogen-npu/$name.hnpw"; mkdir -p /tmp/halogen-npu
    echo "halogen npu: $p is read-only, so $name is converted into the container at every start; mount the models volume read-write once to keep the result beside it"
  fi
  case "$task" in decision) task=decisions ;; embedding) task=embeddings ;; score) task=rerank ;; classify) task=moderation ;; seqcls) task=classification ;; generate) task="chat completions" ;; image) task=images ;; esac
  echo "halogen npu: $name ($p): a fine-tune of $base, served for $task"
  "$bin" convert "$p" "$NPU_DIR/$own/devices" "$out" --name "$name" --source "$p" --if-stale ${form:+--form "$form"} ${NPU_FT_VIS:+--vis "$NPU_FT_VIS"} ${NPU_FT_AUD:+--aud "$NPU_FT_AUD"} || {
    echo "halogen npu: converting $p for the NPU failed (above); nothing was started" >&2; return 1; }
  NPU_FT_NAME="$name"; NPU_FT_DEV="$NPU_DIR/$own/devices"; NPU_FT_W="$out"
  NPU_NEED_K=$(( ${NPU_NEED_K:-0} + $(wc -c < "$out" | tr -d ' ') / 1024 + $(du -sk "$NPU_FT_DEV" | awk '{print $1}') ))
}

npu_xrt_own() {
  local r="${_hg_root:-}" n=0 f want got
  [ -f "$r/opt/halogen/npu/xrt.sha256" ] || { echo 0; return 0; }
  for f in libxrt_coreutil.so.2 libxrt_core.so.2 libxrt_driver_xdna.so.2; do
    want=$(awk -v f="$f" '$2 == f {print $1}' "$r/opt/halogen/npu/xrt.sha256")
    got=$(${_hg_sha256:-sha256sum} "$r/opt/xilinx/xrt/lib/$f" 2>/dev/null | awk '{print $1}')
    [ -n "$want" ] && [ "$want" = "$got" ] && n=$((n + 1))
  done
  echo "$n"
}

npu_preflight() {
  local r="${_hg_root:-}" gpu="${1:-0}" node x xv drv out rc=0 own ownv
  node="$r/dev/accel/accel0"; x="$r/opt/xilinx/xrt/lib"
  if [ ! -e "$node" ]; then
    echo "halogen npu: this container has no NPU device (/dev/accel/accel0)." >&2
    if [ ! -d "$r/sys/module/amdxdna" ]; then
      echo "  The host has not loaded the NPU driver (amdxdna). Install AMD's NPU driver on the host (or use a kernel that carries it); ls /dev/accel on the host must show accel0." >&2
    elif grep -qE '(^| )(amd_iommu|iommu)=off( |$)' "$r/proc/cmdline" 2>/dev/null || [ -z "$(ls -A "$r/sys/kernel/iommu_groups" 2>/dev/null)" ]; then
      echo "  The host's IOMMU is off (amd_iommu=off or iommu=off on the kernel command line), and the NPU driver needs it. iommu=pt keeps it on." >&2
    else
      echo "  Pass it in: --device /dev/accel/accel0" >&2
    fi
    return 1
  fi
  if [ ! -r "$node" ] || [ ! -w "$node" ]; then
    echo "halogen npu: /dev/accel/accel0 is here, but this process cannot open it ($(npu_stat "$node"))." >&2
    echo "  Podman: add --group-add keep-groups (the user starting the container must be in the device's group on the host)." >&2
    echo "  Docker with --user: add --group-add with the device's group id as a number (stat -c %g /dev/accel/accel0 on the host)." >&2
    return 1
  fi

  local f t="" bad=""
  own=$(npu_xrt_own); ownv=$(cat "$r/opt/halogen/npu/xrt.version" 2>/dev/null || true)
  NPU_XRT_OWN=0; [ "$own" = 3 ] && NPU_XRT_OWN=1
  if [ "$own" = 1 ] || [ "$own" = 2 ]; then
    echo "halogen npu: /opt/xilinx/xrt/lib mixes a host's XRT libraries with this image's XRT $ownv. Mount all three of them, or none: with no mount the image uses its own." >&2
    return 1
  fi
  for f in libxrt_coreutil.so.2 libxrt_core.so.2 libxrt_driver_xdna.so.2; do
    if [ -L "$x/$f" ] && [ ! -e "$x/$f" ]; then bad="$f"; t=$(readlink "$x/$f"); break; fi
  done
  if [ -n "$bad" ]; then
    echo "halogen npu: /opt/xilinx/xrt/lib/$bad is a link to $t, which is not in this container: the mount carries the host's links, not the files they point at." >&2
    case "$t" in
      /*) local td="${t%/*}"
          echo "  The host's XRT is in $td. Mount its three files instead of /opt/xilinx/xrt, each twice, at /opt/xilinx/xrt/lib/ and at $td/, since they load each other from there:" >&2
          for f in libxrt_coreutil.so.2 libxrt_core.so.2 libxrt_driver_xdna.so.2; do
            echo "    -v $td/$f:/opt/xilinx/xrt/lib/$f:ro -v $td/$f:$td/$f:ro" >&2
          done
          echo "  libxrt_driver_xdna.so.2 is the NPU plugin (Arch and CachyOS: xrt-plugin-amdxdna; Ubuntu: libxrt-npu2): ls -l $td/libxrt_driver_xdna.so.2 on the host must show it." >&2 ;;
      *) echo "  Mount the directory that holds what the link names, or mount the files themselves (ls -lL /opt/xilinx/xrt/lib on the host)." >&2 ;;
    esac
    return 1
  fi
  if [ ! -e "$x/libxrt_coreutil.so.2" ]; then
    echo "halogen npu: no XRT in this container (/opt/xilinx/xrt/lib/libxrt_coreutil.so.2): what is mounted at that path holds none." >&2
    echo "  Remove the mount and the image uses its own XRT. Or mount a host's: -v /opt/xilinx/xrt:/opt/xilinx/xrt:ro, where AMD's XRT with its NPU plugin is installed there." >&2
    echo "  A distribution's XRT lives in the system library directory instead (Ubuntu: /usr/lib/x86_64-linux-gnu; Arch and CachyOS: /usr/lib): mount libxrt_coreutil.so.2, libxrt_core.so.2 and libxrt_driver_xdna.so.2 each twice, at /opt/xilinx/xrt/lib/ and at that same path, since they load each other from there." >&2
    return 1
  fi
  if [ ! -e "$x/libxrt_driver_xdna.so.2" ]; then
    echo "halogen npu: the host's XRT mounted here has no NPU plugin (/opt/xilinx/xrt/lib/libxrt_driver_xdna.so.2). Remove the mount and the image uses its own XRT. Or install the plugin AMD's NPU driver ships (or your distribution's: Ubuntu libxrt-npu2, Arch and CachyOS xrt-plugin-amdxdna), on the host." >&2
    return 1
  fi
  xv=$(basename "$(readlink -f "$x/libxrt_coreutil.so.2" 2>/dev/null || echo "$x/libxrt_coreutil.so.2")")
  xv="${xv#libxrt_coreutil.so.}"
  case "$xv" in *.*) xv="XRT $xv (the host's)" ;; *) xv="the host's XRT (its version is not in the mounted file's name)" ;; esac
  [ "$NPU_XRT_OWN" = 1 ] && xv="XRT $ownv (this image's)"
  NPU_XRT_V="$xv"
  drv=$(cat "$r/sys/module/amdxdna/version" 2>/dev/null || true)
  [ -n "$drv" ] || drv="(the kernel's own)"
  NPU_XRT_DRV="$drv"
  out=$("${_hg_npu_bin:-/usr/local/bin/halogen-npu}" 2>&1) || rc=$?
  if [ "$rc" != 1 ] || ! printf '%s\n' "$out" | grep -q '^usage: halogen-npu'; then
    echo "halogen npu: the NPU engine does not load against $xv (exit $rc):" >&2
    printf '%s\n' "$out" | head -3 | sed 's/^/    /' >&2
    echo "  The host's XRT is older than this image needs, or was built for a newer C++ runtime than the image carries (glibc 2.41, GLIBCXX_3.4.33). Tested: AMD's XRT 2.25 and Ubuntu 26.04's XRT 2.21." >&2
    return 1
  fi

  local kp="$r/sys/class/kfd/kfd/proc" gp="" fc why soc u o c
  if [ "${HALOGEN_NPU_WITH_GPU:-0}" != 1 ]; then
    if [ "$gpu" = 1 ]; then why="the Flash engine runs on the GPU beside it"
    elif [ -d "$kp" ]; then gp=$(ls "$kp" 2>/dev/null | tr '\n' ' '); why="a GPU compute process is running on this machine (process ${gp% })"
    fi
    if [ "$gpu" = 1 ] || [ -n "$gp" ]; then
      fc=$(npu_fclk "$r")
      if [ "$gpu" = 1 ] && [ "${fc%% *}" != held ]; then
        local hr
        for hr in "$r/host" "$r"; do
          if npu_fclk_hold "$hr"; then
            fc=$(npu_fclk "$hr")
            echo "halogen npu: the GPU's fabric clock was not held, and this container may hold it: held at its top speed (${fc#held }) while the server runs"
            break
          fi
        done
      fi
      case "$fc" in
        held*) echo "halogen npu: $why; the GPU's fabric clock is held at its top speed (${fc#held }), so the NPU starts beside it" ;;
        *) echo "halogen npu: $why, and the GPU's fabric clock is not held at its top speed. On this chip the GPU and the NPU at once can hang the machine and corrupt the NPU's results while that clock changes speed." >&2
           soc=$(npu_soc_gpu "$r")
           if [ -n "$fc" ]; then
             echo "  Hold it once per boot, as root on the host: echo manual > ${fc%% *}/power_dpm_force_performance_level; echo ${fc##* } > ${fc%% *}/pp_dpm_fclk" >&2
             echo "  (or install the host unit, halogen-fabric-clock.service, which does it at every boot; undo: echo auto > ${fc%% *}/power_dpm_force_performance_level)." >&2
             echo "  Or run this container as root (docker run, sudo podman run) with -v /sys:/host/sys: it then holds the clock itself while it runs." >&2
           elif [ -n "$soc" ]; then
             echo "  This container cannot read the GPU's clock controls ($soc, this chip's own GPU), so it cannot tell." >&2
           else
             echo "  This container cannot read the GPU's clock controls (/sys/class/drm/card*/device/pp_dpm_fclk), so it cannot tell." >&2
           fi
           if [ -n "$soc" ]; then

             o=""
             for c in "$r"/sys/class/drm/card*/device; do
               [ -e "$c/pp_dpm_fclk" ] && [ "${c#"$r"}" != "$soc" ] && o="$o ${c#"$r"}"
             done
             [ -n "$o" ] && echo "  Only this chip's own GPU ($soc) counts: the NPU shares its fabric, not another card's. Not counted:$o" >&2
           else

             u=$(npu_fclk_unknown "$r")
             [ -n "$u" ] && echo "  Not counted, their clock controls could not be read (a suspended amdgpu device answers EBUSY):$u" >&2
           fi
           echo "  Or start without HALOGEN_NPU_MODELS. HALOGEN_NPU_WITH_GPU=1 starts anyway, at that risk." >&2
           return 1 ;;
      esac
    fi
  fi
  echo "halogen npu: device /dev/accel/accel0 ($(npu_stat "$node")), driver amdxdna $drv, $xv with its NPU plugin"
}

npu_memlock() {
  local l
  l=$(ulimit -l 2>/dev/null || echo unlimited)
  [ -n "${_hg_memlock:-}" ] && l="$_hg_memlock"
  [ "$l" = unlimited ] && return 0
  [ "$l" -ge "$1" ] 2>/dev/null && return 0
  echo "halogen npu: this container may lock $l KiB of memory, and the NPU needs about $1 KiB for these models." >&2
  echo "  Add --ulimit memlock=-1:-1. A rootless container cannot go past the host user's own limit: on the host, ulimit -H -l; if it is not unlimited, add" >&2
  echo "    <user> hard memlock unlimited" >&2
  echo "    <user> soft memlock unlimited" >&2
  echo "  to /etc/security/limits.conf (or a file under /etc/security/limits.d/), log in again, and start the container from that login." >&2
  return 1
}

start_npu_engine() {
  local gpu="$1" port="${HALOGEN_NPU_PORT:-8740}" ids id n=0 first=1 rc dev w tokd own enc vis
  local bin="${_hg_npu_bin:-/usr/local/bin/halogen-npu}"
  local -a nargs
  npu_retired || exit 1
  ids=$(printf '%s' "${HALOGEN_NPU_MODELS:-}" | tr ',' ' ')
  for id in $ids; do n=$((n + 1)); done
  if [ "$n" = 0 ]; then echo "halogen npu: HALOGEN_NPU_MODELS names no model" >&2; exit 1; fi
  case "$port" in ''|*[!0-9]*) echo "halogen npu: HALOGEN_NPU_PORT=$port is not a port number" >&2; exit 1 ;; esac
  npu_preflight "$gpu" || exit 1
  NPU_NEED_K=524288
  NPU_API_ARGS=(--npu "127.0.0.1:$port")
  nargs=(listen)
  for id in $ids; do
    enc=""; vis=""; aud=""
    case "$id" in
      /*) npu_finetune_ready "$id" || exit 1
          dev="$NPU_FT_DEV"; w="$NPU_FT_W"; tokd="${id%:fast}"; tokd="${tokd%:qad}"; tokd="${tokd%/}"

          vis="$NPU_FT_VIS"; aud="$NPU_FT_AUD" ;;
      *) if { [ -n "$(npu_pin_files "$id")" ] || [ -n "$(npu_pin_get "$id" vis)" ]; } && ! npu_pin_files "$id" | awk '{print $1}' | grep -qxF -- "$id.hnpw"; then

           echo "halogen npu: $id is the NPU's program for your own checkpoint; put the checkpoint under /models/<dir> and name that path in HALOGEN_NPU_MODELS" >&2
           exit 1
         fi
         npu_model_ready "$id" "$NPU_DIR" || exit 1
         own=$(npu_devices_of "$id")
         if [ "$own" != "$id" ]; then npu_model_ready "$own" "$NPU_DIR" devices || exit 1; fi
         dev="$NPU_DIR/$own/devices"; w="$NPU_DIR/$id/$id.hnpw"; tokd="$NPU_DIR/$id/tokenizer"

         [ -f "$NPU_DIR/$id/enc/devices.hnpm" ] && enc="$NPU_DIR/$id/enc"

         [ -f "$NPU_DIR/$id/vis/devices.hnpm" ] && vis="$NPU_DIR/$id/vis" ;;
    esac
    if [ "$first" = 1 ]; then nargs+=("$dev" "$w" "127.0.0.1:$port"); NPU_TOK1="$tokd"; first=0
    else nargs+=(--model "$dev" "$w"); fi
    [ -n "$enc" ] && nargs+=(--model "$enc" "$enc/weights.hnpw")

    [ -n "$vis" ] && nargs+=(--model "$vis" "$([ -f "$vis/weights.hnpw" ] && echo "$vis/weights.hnpw" || echo "$w")")

    [ -n "$aud" ] && nargs+=(--model "$aud" "$([ -f "$aud/weights.hnpw" ] && echo "$aud/weights.hnpw" || echo "$w")")
    NPU_API_ARGS+=(--npu-tokenizer "$tokd")
  done
  npu_memlock "$NPU_NEED_K" || exit 1
  case "${HALOGEN_NPU_RESTARTS:-3}" in
    ''|*[!0-9]*) echo "halogen npu: HALOGEN_NPU_RESTARTS=${HALOGEN_NPU_RESTARTS} is not a count" >&2; exit 1 ;;
  esac
  case "${HALOGEN_NPU_KILL_S:-1800}" in
    ''|*[!0-9]*) echo "halogen npu: HALOGEN_NPU_KILL_S=${HALOGEN_NPU_KILL_S} is not a number of seconds (0 = off)" >&2; exit 1 ;;
  esac
  NPU_OUT="${_hg_npu_out:-/tmp/halogen-npu.out}"
  NPU_BIN="$bin"; NPU_ARGS=("${nargs[@]}"); NPU_RESTARTS=0
  NPU_STOP=0
  trap 'NPU_STOP=1; kill -TERM "$NPU_PID" 2>/dev/null || true' TERM INT
  rc=0; npu_launch || rc=$?
  case "$rc" in
    1) echo "halogen npu: the NPU engine exited before it was ready (rc=$NPU_RC; its own lines are above)" >&2
       if [ "${NPU_XRT_OWN:-0}" = 1 ]; then
         echo "  It ran on $NPU_XRT_V against the host's kernel $(uname -r), driver amdxdna $NPU_XRT_DRV. If that driver is what refused it, use the host's XRT: -v /opt/xilinx/xrt:/opt/xilinx/xrt:ro, or for a distribution's packages the mounts in the NPU page's host section." >&2
       fi
       exit 1 ;;
    2) exit 0 ;;
  esac
  npu_stall_watchdog "$port" &
  NPU_STALL_PID=$!
}

api_key_count() {
  local raw=""
  if [ -n "${HALOGEN_API_KEY_FILE:-}" ]; then
    raw=$(head -c 65536 "$HALOGEN_API_KEY_FILE" 2>/dev/null) || raw=""
  else
    raw="${HALOGEN_API_KEY:-}"
  fi
  printf '%s\n' "$raw" | tr ',' '\n' | tr -d ' \t\r' | grep -v '^$' | sort -u | grep -c . || true
}

npu_launch() {
  local t0=$SECONDS last=$SECONDS
  local npu_env=()

  if [ "$(api_key_count)" -ge 2 ]; then
    npu_env=(HALOGEN_NPU_LGEN_PREFIX_MIB=0)
    [ -n "${_hg_npu_tenant_said:-}" ] || echo "halogen npu: several API keys: the LFM3 generation prefix store is off (it is shared by every key)" >&2
    _hg_npu_tenant_said=1
  fi
  : > "$NPU_OUT"
  env ${npu_env[@]+"${npu_env[@]}"} "$NPU_BIN" "${NPU_ARGS[@]}" > >(tee -a "$NPU_OUT") &
  NPU_PID=$!
  NPU_UP=$SECONDS
  echo "$NPU_PID" > "${_hg_npu_pidfile:-/tmp/halogen-npu.pid}" 2>/dev/null || true

  until grep -q '^READY' "$NPU_OUT" 2>/dev/null; do
    if ! kill -0 "$NPU_PID" 2>/dev/null; then
      NPU_RC=0; wait "$NPU_PID" 2>/dev/null || NPU_RC=$?
      return 1
    fi
    [ "$NPU_STOP" = 1 ] && return 2
    if [ $((SECONDS - last)) -ge 30 ]; then
      echo "halogen npu: still loading the NPU models ($((SECONDS - t0)) s)"
      last=$SECONDS
    fi
    sleep 0.2
  done
  return 0
}

npu_exited_alone() {
  [ "${HG_STOP:-0}" != 1 ] && [ -n "$NPU_PID" ] && ! kill -0 "$NPU_PID" 2>/dev/null &&
    kill -0 "$ENGINE_PID" 2>/dev/null && kill -0 "$API_PID" 2>/dev/null &&
    { [ -z "$WATCHDOG_PID" ] || kill -0 "$WATCHDOG_PID" 2>/dev/null; }
}

npu_running_ms() {
  local line
  line=$( { exec 9<>"/dev/tcp/127.0.0.1/$1" || exit 0; printf 'INFO 0\n' >&9; read -r -t 5 line <&9; printf '%s' "$line"; } 2>/dev/null )
  case "$line" in *'"running_ms":'*) ;; *) return 0 ;; esac
  line="${line#*\"running_ms\":}"
  line="${line%%[!0-9]*}"
  echo "$line"
}
npu_stall_watchdog() {
  local port="$1" limit="${HALOGEN_NPU_KILL_S:-1800}" step="${_hg_npu_poll:-10}" parent=$$
  local pf="${_hg_npu_pidfile:-/tmp/halogen-npu.pid}" pid="" ms s killed="" dlast=0 now t
  if [ "$limit" -le 0 ]; then
    echo "halogen npu: stall watchdog OFF (HALOGEN_NPU_KILL_S=$limit)"
    return 0
  fi
  echo "halogen npu: stall watchdog on: one job holding the NPU for ${limit} s takes the NPU engine down and starts it again (HALOGEN_NPU_KILL_S)"
  while kill -0 "$parent" 2>/dev/null; do
    wd_sleep "$step"
    pid=""; { read -r pid < "$pf"; } 2>/dev/null || true
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    wd_alive "$pid" || continue
    [ "$pid" = "$killed" ] && continue
    ms=$(npu_running_ms "$port")
    case "$ms" in ''|*[!0-9]*) continue ;; esac
    s=$((ms / 1000))
    [ "$s" -ge "$limit" ] || continue
    if [ "$(wd_state "$pid")" = D ]; then
      now=$SECONDS
      if [ $((now - dlast)) -ge 60 ] || [ "$dlast" = 0 ]; then
        dlast=$now
        echo "halogen npu: one job has held the NPU for ${s} s (HALOGEN_NPU_KILL_S=${limit}) and a thread of the NPU engine is in uninterruptible sleep (state D, inside the kernel). Not taken down: SIGKILL does not reach it and killing the engine there is what leaves the driver holding its memory (issue #79). Deferred; checked again in ${step} s." >&2
      fi
      continue
    fi
    echo "halogen npu: one job has held the NPU for ${s} s (HALOGEN_NPU_KILL_S=${limit}); the device is not coming back. Stopping the NPU engine; it is started again (HALOGEN_NPU_RESTARTS) and the Flash engine serves on. Requests waiting for the NPU are answered 503." >&2
    kill -TERM "$pid" 2>/dev/null || true
    t=0
    while wd_alive "$pid" && [ "$t" -lt "${_hg_npu_term_s:-10}" ]; do wd_sleep 1; t=$((t + 1)); done
    if wd_alive "$pid"; then
      if [ "$(wd_state "$pid")" = D ]; then
        echo "halogen npu: the NPU engine did not exit on SIGTERM and a thread of it is now in uninterruptible sleep (state D); SIGKILL deferred (issue #79)." >&2
      else
        echo "halogen npu: the NPU engine did not exit on SIGTERM within ${t} s; sending SIGKILL" >&2
        kill -KILL "$pid" 2>/dev/null || true
      fi
    fi
    killed="$pid"
  done
}

npu_again() {
  local wrc="$1" max="${HALOGEN_NPU_RESTARTS:-3}" step="${_hg_npu_backoff:-5}" up rc
  local paused="${NPU_PAUSED:-0}"
  NPU_PAUSED=0
  if [ "$paused" = 0 ]; then
    up=$((SECONDS - NPU_UP))
    [ "$up" -ge 600 ] && NPU_RESTARTS=0
    echo "halogen npu: the NPU engine exited (rc=$wrc) after ${up} s; the Flash engine serves on" >&2
  fi
  while [ "$NPU_RESTARTS" -lt "$max" ]; do
    NPU_RESTARTS=$((NPU_RESTARTS + 1))
    if [ "$paused" = 1 ]; then
      paused=0
    else
      echo "halogen npu: starting the NPU engine again in $((step * NPU_RESTARTS)) s (restart $NPU_RESTARTS of $max, HALOGEN_NPU_RESTARTS)" >&2
      wd_sleep $((step * NPU_RESTARTS))
    fi
    [ "${HG_STOP:-0}" = 1 ] && return 1
    rc=0; npu_launch || rc=$?
    case "$rc" in
      0) NPU_ROOM_S=0; echo "halogen npu: the NPU engine is serving again"; return 0 ;;
      2) return 1 ;;
    esac
    if [ "$NPU_RC" = 76 ]; then
      NPU_RESTARTS=$((NPU_RESTARTS - 1))
      NPU_ROOM_S=$(( ${NPU_ROOM_S:-0} > 0 ? NPU_ROOM_S * 2 : ${_hg_npu_room_s:-30} ))
      [ "$NPU_ROOM_S" -gt 300 ] && NPU_ROOM_S=300
      echo "halogen npu: the host is under the NPU engine's memory floor (HALOGEN_NPU_HOST_FLOOR_GIB; its line is above): trying again in ${NPU_ROOM_S} s, until there is room. Its routes answer 503 until then and the Flash engine serves on" >&2
      ( wd_sleep "$NPU_ROOM_S" ) &
      NPU_PID=$!
      NPU_PAUSED=1
      return 0
    fi
    echo "halogen npu: the NPU engine exited before it was ready (rc=$NPU_RC; its own lines are above)" >&2
  done
  NPU_PID=""
  : > "${_hg_npu_pidfile:-/tmp/halogen-npu.pid}" 2>/dev/null || true
  echo "halogen npu: the NPU engine stays down after $max restarts (HALOGEN_NPU_RESTARTS): its routes answer 503 until the container restarts; the Flash engine serves on. The device's side is in the host's kernel log (sudo dmesg | grep -i amdxdna)." >&2
  return 0
}

start_npu_alone() {
  local who rc nrc=0 arc=0
  start_npu_engine 0
  API_PID=""
  trap 'NPU_STOP=1; kill -TERM "$NPU_PID" $API_PID 2>/dev/null || true' TERM INT
  "${_hg_python:-python3}" /halogen/tools/serve_api.py \
    --engine none --tokenizer "$NPU_TOK1" "${NPU_API_ARGS[@]}" \
    --host :: --port "$API_PORT" --queue-timeout "${HALOGEN_QUEUE_TIMEOUT:-3600}" &
  API_PID=$!

  set +e
  rc=0; wait -n "$NPU_PID" "$API_PID" 2>/dev/null || rc=$?
  if [ "$NPU_STOP" = 1 ]; then who="stop signal"
  elif ! kill -0 "$NPU_PID" 2>/dev/null; then who="NPU engine"
  else who="front end"; fi
  kill -TERM "$NPU_PID" "$API_PID" 2>/dev/null || true
  [ -n "${NPU_STALL_PID:-}" ] && { kill "$NPU_STALL_PID" 2>/dev/null; wait "$NPU_STALL_PID" 2>/dev/null; } || true
  wait "$NPU_PID" 2>/dev/null || nrc=$?
  wait "$API_PID" 2>/dev/null || arc=$?
  if [ "$NPU_STOP" = 1 ]; then
    echo "halogen npu: stopped (NPU engine rc=$nrc, front end rc=$arc)" >&2
    [ "$nrc" = 0 ] && exit 0
    exit "$nrc"
  fi
  echo "halogen npu: the $who exited (rc=$rc); shutting down" >&2
  [ "$rc" = 0 ] && rc=1
  exit "$rc"
}

case "${1:-all}" in
  inspect|verify|ppl|niah|head|profile|front-door|halogen) echo "halogen: halogen-flash-server ${HALOGEN_IMAGE_VERSION:-unknown}, mode $1" >&2 ;;
  *) echo "halogen: halogen-flash-server ${HALOGEN_IMAGE_VERSION:-unknown}, mode ${1:-all}" ;;
esac

case "${1:-all}" in
engine) start_engine ;;
api)    start_api ;;
all)
  [ "${_hg_npu_alone:-0}" = 1 ] && [ -n "${HALOGEN_NPU_MODELS:-}" ] && start_npu_alone
  need_ckpt; need_tokenizer; check_defaults

  NPU_PID=""; NPU_API_ARGS=()
  [ -n "${HALOGEN_NPU_MODELS:-}" ] && start_npu_engine 1
  engine_argv 127.0.0.1
  env "${ENGINE_ENV_U[@]}" "$(engine_bin)" "${ENGINE_ARGV[@]}" &
  ENGINE_PID=$!
  HG_STOP=0
  trap all_stop_trap TERM INT

  echo "halogen: waiting for engine on $ENG_PORT (cold load can take minutes)"
  if ! wait_for_engine "$ENG_PORT" "$ENGINE_PID"; then
    kill -TERM "$ENGINE_PID" $NPU_PID 2>/dev/null || true
    wait "$ENGINE_PID" 2>/dev/null || true
    npu_fclk_release
    exit 1
  fi
  ngram_prewarm

  "${_hg_python:-python3}" /halogen/tools/serve_api.py \
    --tokenizer "$HALOGEN_TOKENIZER" \
    --engine "127.0.0.1:$ENG_PORT" \
    --host :: --port "$API_PORT" \
    --max-tokens-cap "${HALOGEN_MAX_TOKENS_CAP:-65536}" \
    --context "$ENG_CTX" \
    --queue-timeout "${HALOGEN_QUEUE_TIMEOUT:-3600}" "${NPU_API_ARGS[@]}" &
  API_PID=$!

  WATCHDOG_PID=""
  if [ "${HALOGEN_ENGINE_WATCHDOG_S:-180}" -gt 0 ]; then
    engine_watchdog "$ENG_PORT" "$ENGINE_PID" &
    WATCHDOG_PID=$!
  else
    echo "halogen: engine watchdog OFF (HALOGEN_ENGINE_WATCHDOG_S=0)"
  fi

  set +e

  while :; do

    WRC=0; wait -n "$ENGINE_PID" "$API_PID" $WATCHDOG_PID $NPU_PID || WRC=$?
    npu_exited_alone && npu_again "$WRC" && continue
    all_takedown "$WRC"
  done
  ;;
bench|sweep)
  MODE="$1"
  shift || true
  text_only_mode "$MODE"
  need_ckpt; need_tokenizer; check_defaults
  BENCH_LOG=/tmp/halogen-api.log
  : > "$BENCH_LOG"

  engine_argv 127.0.0.1
  env "${ENGINE_ENV_U[@]}" "$(engine_bin)" "${ENGINE_ARGV[@]}" \
      > /tmp/halogen-engine.log 2>&1 &
  ENGINE_PID=$!
  trap 'kill -TERM "$ENGINE_PID" 2>/dev/null || true' TERM INT EXIT

  echo "halogen bench: loading model (cold load can take minutes)"
  wait_for_engine "$ENG_PORT" "$ENGINE_PID" /tmp/halogen-engine.log || exit 1

  env -u HALOGEN_API_KEY -u HALOGEN_API_KEY_FILE python3 /halogen/tools/serve_api.py \
    --tokenizer "$HALOGEN_TOKENIZER" \
    --engine "127.0.0.1:$ENG_PORT" \
    --host 127.0.0.1 --port "$API_PORT" \
    --max-tokens-cap "${HALOGEN_MAX_TOKENS_CAP:-65536}" \
    --context "$ENG_CTX" \
    --queue-timeout "${HALOGEN_QUEUE_TIMEOUT:-3600}" 2>&1 | tee "$BENCH_LOG" &
  API_PID=$!

  API_UP=0
  for _ in $(seq 1 150); do
    HALOGEN_API_PORT="$API_PORT" HALOGEN_ENGINE_PING_S=3 "${_hg_healthcheck:-/usr/local/bin/halogen-healthcheck}" api \
      && { API_UP=1; break; }
    kill -0 "$API_PID" 2>/dev/null || break
    sleep 2
  done

  if [ "$API_UP" -eq 0 ]; then
    echo "halogen bench: the front-end never answered /health on $API_PORT after 300s." >&2
    tail -30 "$BENCH_LOG" >&2 || true
    kill -TERM "$API_PID" "$ENGINE_PID" 2>/dev/null || true
    exit 1
  fi

  if [ "$MODE" = sweep ]; then
    python3 /halogen/tools/halogen-bench.py \
      --api "http://127.0.0.1:$API_PORT" "$@"
  else
    HALOGEN_API="http://127.0.0.1:$API_PORT" HALOGEN_API_LOG="$BENCH_LOG" \
      python3 /halogen/tools/bench-serving.py \
        "${1:-serial,mtp}" "${2:-256}" "${3:-low}" "${4:-1}"
  fi
  RC=$?
  kill -TERM "$API_PID" "$ENGINE_PID" 2>/dev/null || true
  exit $RC
  ;;
convert)

  IN="${2:-}"; OUT="${3:-}"
  if [ -z "$IN" ] || [ -z "$OUT" ]; then
    echo "usage: entrypoint.sh convert IN.gguf OUT.hgn" >&2
    echo "  IN: any shard of a llama.cpp GGUF of Qwen3.8-Flash-Next (unsloth's, bartowski's, your own llama-quantize)." >&2
    echo "  OUT: the .hgn to write (about 105 GiB for an IQ4_XS build; the table and the draft head are folded in)." >&2
    exit 2
  fi
  [ -f "$IN" ] || { echo "halogen convert: $IN is not there (mount the models volume and name a file inside it)" >&2; exit 1; }
  [ "$(head -c 4 "$IN" 2>/dev/null)" = "GGUF" ] || { echo "halogen convert: $IN is not a GGUF (its first bytes are not GGUF)" >&2; exit 1; }
  gguf_flash_only "$IN"
  OUTDIR="$(dirname "$OUT")"
  [ -d "$OUTDIR" ] && [ -w "$OUTDIR" ] || { echo "halogen convert: cannot write into $OUTDIR (is the volume mounted read-write?)" >&2; exit 1; }
  need_head "$(dirname "$IN")"
  echo "halogen convert: $IN -> $OUT (the table and the draft head folded in; a few minutes to ten on an NVMe disk)"
  /usr/local/bin/flash_serve --repack "$IN" --out "$OUT" --with-table --head "$HALOGEN_MTP_HEAD"
  RC=$?
  if [ "$RC" -eq 0 ]; then
    echo "halogen convert: done. Start the image with HALOGEN_CHECKPOINT=$OUT (no GGUF is needed beside it;"
    echo "  the quality sidecar does not apply to a converted trunk, and none is looked for)."
  else
    echo "halogen convert: the repack failed (rc=$RC); $OUT is not usable and can be removed" >&2
  fi
  exit $RC
  ;;
inspect|verify|ppl|niah)

  MODE="$1"
  shift || true
  text_only_mode "$MODE"
  FILE=""
  if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then FILE="$1"; shift; fi
  [ -n "$FILE" ] || FILE="$HALOGEN_CHECKPOINT"
  [ -f "$FILE" ] || { echo "halogen $MODE: $FILE is not there (mount the models volume and name a file inside it, or set HALOGEN_CHECKPOINT)" >&2; exit 1; }

  _hg_eng="$FILE"
  [ "$MODE" = verify ] && _hg_eng="$(verify_engine_file "$FILE" "$@")"
  ENGINE_COMPANION_OK=1 engine_for_checkpoint "$_hg_eng"
  if [ "$MODE" = verify ]; then

    case " $* " in *" --measure "*)
      echo "halogen verify: --measure runs from the host: \`halogen verify $(basename "$FILE") --measure\` (this image checks the file; the measurement is the toolkit's)" >&2
      exit 2 ;; esac
    set -- --served "$HALOGEN_CHECKPOINT" "$@"
  fi
  if [ "$MODE" = ppl ] || [ "$MODE" = niah ]; then
    tuning_plan_copy
    if [ "$(head -c 4 "$FILE" 2>/dev/null)" = "GGUF" ]; then need_head "$(dirname "$FILE")"
    else HALOGEN_CHECKPOINT="$FILE" check_ngram_table >&2
    fi
    echo "halogen $MODE: $FILE under this image's engine environment (tuning plan: ${HALOGEN_MATMUL_TUNING_FILE:-none}; quality sidecar: ${HALOGEN_CK_OVERLAY:-beside the checkpoint, if any}; trunk pinned: ${HALOGEN_FLASH_PIN_TRUNK:-1})" >&2

    need_tokenizer
    exec python3 /halogen/tools/halogen_tools.py "$MODE" "$FILE" --tokenizer "$HALOGEN_TOKENIZER" "$@"
  fi
  exec "$ENGINE_TOOLS" "$MODE" "$FILE" "$@"
  ;;
halogen)

  shift
  exec /opt/halogen/bin/halogen "$@"
  ;;
front-door)

  exec cat "${_hg_front_door:-/opt/halogen/bin/halogen}"
  ;;
head)

  shift || true
  verb="${1:-}"
  case "$verb" in
    dump|rounds|pick) shift ;;
    *) echo "halogen head${verb:+ $verb}: this step runs in the halogen-studio image (the kit); this image runs only the engine's steps: head dump, head rounds, head pick" >&2
       exit 2 ;;
  esac
  text_only_mode head
  FILE="$HALOGEN_CHECKPOINT"
  [ -f "$FILE" ] || { echo "halogen head: $FILE is not there (mount the models volume and set HALOGEN_CHECKPOINT)" >&2; exit 1; }

  [ "$verb" = pick ] && unset HALOGEN_DOWNLOAD
  delta_setup >&2
  if [ "$verb" = pick ]; then
    engine_for_checkpoint "$FILE"
    unset HALOGEN_DOWNLOAD
    is_gguf || drafter_head >&2
    case "${HALOGEN_CK_OVERLAY:-}" in ""|none|0) echo none ;; *) echo "$HALOGEN_CK_OVERLAY" ;; esac
    exit 0
  fi

  if [ "$(head -c 4 "$FILE" 2>/dev/null)" = "GGUF" ]; then
    echo "halogen head: $(basename "$FILE") is a GGUF; the head kit reads an HGN checkpoint: convert it first (\`convert IN.gguf OUT.hgn\`) and name the .hgn" >&2
    exit 1
  fi
  ENGINE_COMPANION_OK=1 engine_for_checkpoint "$FILE"
  tuning_plan_copy
  HALOGEN_CHECKPOINT="$FILE" check_ngram_table >&2
  HALOGEN_CHECKPOINT="$FILE" head_trunk_defaults
  if [ "$verb" = dump ]; then HALOGEN_CHECKPOINT="$FILE" head_dump "$@"; else HALOGEN_CHECKPOINT="$FILE" head_rounds "$@"; fi
  exit $?
  ;;
profile)

  shift || true
  verb="${1:-}"
  case "$verb" in
    count|check) shift ;;
    *) echo "halogen profile${verb:+ $verb}: this image runs only the engine's steps, profile check and profile count; the rest is the kit's (run \`halogen profile\`)" >&2
       exit 2 ;;
  esac
  text_only_mode profile
  FILE="$HALOGEN_CHECKPOINT"
  [ -f "$FILE" ] || { echo "halogen profile: $FILE is not there (mount the models volume and set HALOGEN_CHECKPOINT)" >&2; exit 1; }
  delta_setup >&2
  if [ "$(head -c 4 "$FILE" 2>/dev/null)" = "GGUF" ]; then
    echo "halogen profile: $(basename "$FILE") is a GGUF; profile an HGN checkpoint: convert it first (\`convert IN.gguf OUT.hgn\`) and name the .hgn" >&2
    exit 1
  fi
  ENGINE_COMPANION_OK=1 engine_for_checkpoint "$FILE"
  if [ "${ENGINE_GEOM:-flash_next}" = dense27 ]; then
    echo "halogen profile: $(basename "$FILE") is a dense model: it has no routed experts to profile" >&2
    exit 3
  fi

  [ "$verb" = check ] && { echo "halogen profile: $(basename "$FILE"): routed experts to count"; exit 0; }
  tuning_plan_copy
  HALOGEN_CHECKPOINT="$FILE" check_ngram_table >&2
  HALOGEN_CHECKPOINT="$FILE" head_trunk_defaults
  exec "${_hg_tools:-$ENGINE_TOOLS}" route-count "$FILE" "$@"
  ;;
*) [ "${1:-}" = npu ] && echo "halogen: there is no npu mode any more: the NPU's models run in the default mode beside the Flash model; set HALOGEN_NPU_MODELS (and drop the npu argument)." >&2
   echo "usage: entrypoint.sh [all|engine|api|halogen COMMAND ...|bench|sweep|convert IN.gguf OUT.hgn|inspect|verify|ppl|niah [FILE] ...|head SUBCOMMAND ...|profile count ...|front-door]" >&2; exit 2 ;;
esac
