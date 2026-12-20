#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
set -euo pipefail

# Dev/test-only pseudo-locale and English geometry fit check for solstone-garmin.
# Runs the real VoiceFace.mc and SunArc.mc drawing code inside the Connect IQ simulator
# with a Spy Dc wrapper without modifying production resources/, source/, or release builds.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CIQ_WRAPPER="${CIQ_WRAPPER:-}"
DEV_KEY="${DEV_KEY:-${ROOT}/bin/.ephemeral_dev_key.der}"
DEVICES="fenix8solar47mm fenix8solar51mm venu441mm fenix843mm fr970 venux1"
OUT_DIR="${ROOT}/bin/pseudo-locale-out"
STRICT=0
CAPTURE_SHOTS=0

usage() {
  cat <<'EOF'
Usage: scripts/pseudo-locale.sh [options]

Options:
  --strict           Fail on unexpected unbracketed runs (en-XA), missing string
                     coverage, or plain-English clipping/overflow/dropped words.
                     Pseudo-locale expansion overflow is reported as diagnostics.
  --devices "LIST"   Space-separated Connect IQ device IDs
                     (default: "fenix8solar47mm fenix8solar51mm venu441mm fenix843mm fr970 venux1").
  --output DIR       Output directory for logs, report.json, and optional shots
                     (default: bin/pseudo-locale-out).
  --shots            Also capture raw Xvfb .xwd framebuffers under DIR/shots
                     (only when running under a script-managed Xvfb display).
  --help             Show this help.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --strict)
      STRICT=1
      shift
      ;;
    --devices)
      DEVICES="$2"
      shift 2
      ;;
    --output|-o)
      OUT_DIR="$2"
      shift 2
      ;;
    --shots)
      CAPTURE_SHOTS=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

run_ciq() {
  if [[ -n "$CIQ_WRAPPER" ]]; then
    $CIQ_WRAPPER "$@"
  else
    "$@"
  fi
}

mkdir -p "$OUT_DIR" "${ROOT}/bin"
if [[ ! -f "$DEV_KEY" ]]; then
  command -v openssl >/dev/null || { echo "error: openssl required to generate local dev signing key" >&2; exit 1; }
  openssl genrsa 4096 2>/dev/null | openssl pkcs8 -topk8 -inform PEM -outform DER -nocrypt -out "$DEV_KEY"
fi

rm -rf "${ROOT}"/bin/pseudo-locale-stage-*
STAGE_ROOT="$(mktemp -d "${ROOT}/bin/pseudo-locale-stage-XXXXXX")"
trap 'rm -rf "$STAGE_ROOT"' EXIT INT TERM

for mode in en en-XA; do
  stage="${STAGE_ROOT}/${mode}"
  mkdir -p "${stage}/source" "${stage}/resources/strings" "${stage}/resources/drawables"
  cp "${ROOT}/scripts/pseudo_locale/manifest.xml" "${stage}/manifest.xml"
  cp "${ROOT}/scripts/pseudo_locale/monkey.jungle" "${stage}/monkey.jungle"
  cp "${ROOT}/scripts/pseudo_locale/source/HarnessProto.mc.tmpl" "${stage}/source/HarnessProto.mc"
  cp "${ROOT}/scripts/pseudo_locale/source/PseudoHarnessApp.mc.tmpl" "${stage}/source/PseudoHarnessApp.mc"
  cp "${ROOT}/source/VoiceFace.mc" "${stage}/source/VoiceFace.mc"
  cp "${ROOT}/source/SunArc.mc" "${stage}/source/SunArc.mc"
  cp "${ROOT}/resources/drawables/"* "${stage}/resources/drawables/"
  if [[ "$mode" == "en" ]]; then
    cp "${ROOT}/resources/strings/strings.xml" "${stage}/resources/strings/strings.xml"
  else
    python3 "${ROOT}/scripts/pseudo_locale/check.py" transform \
      "${ROOT}/resources/strings/strings.xml" \
      "${stage}/resources/strings/strings.xml"
  fi
done

for dev in $DEVICES; do
  for mode in en en-XA; do
    stage="${STAGE_ROOT}/${mode}"
    prg="${stage}/pseudo-${mode}-${dev}.prg"
    log="${OUT_DIR}/${dev}-${mode}.log"
    echo "--- Building pseudo-locale harness (${mode}) for ${dev} ---"
    # Compile at -l 0 so the SpyDc wrapper can intercept Graphics.Dc calls without modifying VoiceFace.mc.
    build_log="${stage}/build-${mode}-${dev}.log"
    if ! run_ciq monkeyc -d "$dev" -f "${stage}/monkey.jungle" -o "$prg" -y "$DEV_KEY" -l 0 >"$build_log" 2>&1; then
      cat "$build_log" >&2
      echo "error: failed to build ${prg}" >&2
      exit 1
    fi
    grep -v '^WARNING' "$build_log" || true

    echo "--- Running pseudo-locale harness (${mode}) on ${dev} ---"
    shots_dir="${OUT_DIR}/shots/${dev}-${mode}"
    if [[ "$CAPTURE_SHOTS" -eq 1 ]]; then
      mkdir -p "$shots_dir"
    fi

    run_ciq bash -c "
      set -u
      SDK=\$(dirname \"\$(command -v monkeyc)\")
      XP=''
      FB_DIR=''
      if [ -z \"\${DISPLAY:-}\" ] && command -v Xvfb >/dev/null 2>&1; then
        DISP_NUM=\$((70 + (RANDOM % 25)))
        if [ '${CAPTURE_SHOTS}' -eq 1 ]; then
          FB_DIR=\$(mktemp -d /tmp/ciq-fb-XXXXXX)
          Xvfb :\${DISP_NUM} -screen 0 1400x1100x24 -fbdir \"\${FB_DIR}\" >/tmp/xvfb-\${DISP_NUM}.log 2>&1 &
        else
          Xvfb :\${DISP_NUM} -screen 0 1400x1100x24 >/tmp/xvfb-\${DISP_NUM}.log 2>&1 &
        fi
        XP=\$!
        export DISPLAY=:\${DISP_NUM}
        sleep 2
      fi
      \"\$SDK/simulator\" >/tmp/sim-pl-${dev}-${mode}.log 2>&1 &
      SP=\$!
      sleep 10
      raw_log=\$(mktemp /tmp/ciq-md-XXXXXX.log)
      monkeydo \"$prg\" \"$dev\" >\"\$raw_log\" 2>&1 &
      MP=\$!
      seen=-1
      done_ok=0
      for t in \$(seq 1 600); do
        if grep -q 'PL_DONE' \"\$raw_log\" 2>/dev/null; then
          done_ok=1
          break
        fi
        if [ '${CAPTURE_SHOTS}' -eq 1 ] && [ -n \"\${FB_DIR}\" ]; then
          last=\$(grep -oE 'PL_STATE [0-9]+' \"\$raw_log\" 2>/dev/null | tail -1 | awk '{print \$2}' || true)
          if [ -n \"\$last\" ] && [ \"\$last\" != \"\$seen\" ]; then
            seen=\$last
            sleep 0.35
            cp \"\${FB_DIR}/Xvfb_screen0\" \"${shots_dir}/state-\${seen}.xwd\" 2>/dev/null || true
          fi
        fi
        if ! kill -0 \$MP 2>/dev/null; then
          sleep 0.5
          if grep -q 'PL_DONE' \"\$raw_log\" 2>/dev/null; then
            done_ok=1
          fi
          break
        fi
        sleep 0.2
      done
      kill \$MP 2>/dev/null || true
      kill \$SP 2>/dev/null || true
      [ -n \"\$XP\" ] && kill \$XP 2>/dev/null || true
      wait \$MP 2>/dev/null || true
      wait \$SP 2>/dev/null || true
      [ -n \"\$XP\" ] && wait \$XP 2>/dev/null || true
      [ -n \"\${FB_DIR}\" ] && rm -rf \"\${FB_DIR}\"
      cat \"\$raw_log\"
      rm -f \"\$raw_log\"
      [ \"\$done_ok\" -eq 1 ]
    " >"$log" 2>&1 || {
      echo "error: harness did not complete cleanly for ${dev} (${mode})" >&2
      tail -n 40 "$log" >&2
      exit 1
    }
  done
done

report_args=(
  analyze
  --strings "${ROOT}/resources/strings/strings.xml"
  --en-xa-strings "${STAGE_ROOT}/en-XA/resources/strings/strings.xml"
  --out-dir "$OUT_DIR"
  --devices "$DEVICES"
  --report "${OUT_DIR}/report.json"
)
if [[ "$STRICT" -eq 1 ]]; then
  report_args+=(--strict)
fi

python3 "${ROOT}/scripts/pseudo_locale/check.py" "${report_args[@]}"
