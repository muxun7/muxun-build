#!/usr/bin/env bash
# 木寻整合固件 CI v4：修复 patch 工作目录；overlay 多次重试；日志/状态全量回传
set -Eeuo pipefail

git config --global --add safe.directory '*' 2>/dev/null || true

OVERLAY_URL="https://aka.doubaocdn.com/s/yeVnkskqjV"
OVERLAY_SHA="c18dd887ea1304c85fff2a44ed8b1c98d4215932cb28b410d4a1399fc569d700"
XZ_COMMIT="8b51b123bcbc4bd7877f5fcab326fb774bff4f78"

WS="${GITHUB_WORKSPACE:-$PWD}"
XZ="$WS/xiaozhi"
LOG="$WS/build.log"
OUT="$WS/out"
mkdir -p "$OUT"
: > "$LOG"

log(){ echo "$@" | tee -a "$LOG"; }

cfg_git() {
  git -C "$WS" config user.name "muxun-ci" >/dev/null 2>&1 || true
  git -C "$WS" config user.email "ci@users.noreply.github.com" >/dev/null 2>&1 || true
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    git -C "$WS" remote set-url origin "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git" >/dev/null 2>&1 || true
  fi
}

push_status() {
  set +e
  cd "$WS" || return 0
  mkdir -p ci-status
  [ -f result.json ] || echo '{"status":"running"}' > result.json
  cp -f result.json ci-status/result.json 2>/dev/null || true
  tail -c 30000 "$LOG" > ci-status/build_tail.txt 2>/dev/null || true
  cfg_git
  git add -f ci-status >/dev/null 2>&1
  git commit -m "ci ${PHASE:-status} ${GITHUB_RUN_NUMBER:-0}" >/dev/null 2>&1 || true
  if git push origin HEAD:refs/heads/ci-status --force >/tmp/push.log 2>&1; then
    echo "status pushed: ${PHASE:-}"
  else
    echo "PUSH_STATUS_FAILED"; tail -5 /tmp/push.log
  fi
}

summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  {
    echo "### muxun ci ${PHASE:-}"
    echo '```'
    tail -c 10000 "$LOG" 2>/dev/null
    echo '```'
  } >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
}

fail() {
  set +e
  local where="$1"
  PHASE="FAIL"
  log "FAIL at $where"
  tail -c 14000 "$LOG" || true
  python3 - "$WS" "$where" <<'PY'
import json,sys,os
ws,where=sys.argv[1:3]
try:
    tail=open(os.path.join(ws,'build.log'),'rb').read()[-14000:].decode('utf-8','replace')
except Exception:
    tail=''
json.dump({"status":"fail","phase":where,"log_tail":tail},
          open(os.path.join(ws,'result.json'),'w'), ensure_ascii=False)
PY
  summary
  push_status
  exit 1
}
trap 'fail "line $LINENO: ${BASH_COMMAND}"' ERR

phase() {
  PHASE="$1"
  log "=== $PHASE ==="
  python3 - "$WS" "$PHASE" <<'PY'
import json,sys,os
ws,p=sys.argv[1:3]
json.dump({"status":"running","phase":p}, open(os.path.join(ws,"result.json"),"w"))
PY
  push_status
}

phase "0-env"
cfg_git
{
  echo "date: $(date -u)"
  echo "pwd: $PWD"
  nproc
  free -m | head -2
  df -h "$WS" | tail -1
  # shellcheck disable=SC1091
  . "${IDF_PATH:-/opt/esp/idf}/export.sh" >/dev/null 2>&1 || true
  idf.py --version || true
  python3 --version || true
  cmake --version | head -1 || true
  ninja --version || true
} >>"$LOG" 2>&1

phase "1-clone"
rm -rf "$XZ"
git init -q "$XZ"
cd "$XZ"
git remote add origin https://github.com/78/xiaozhi-esp32.git
git fetch --depth 1 origin "$XZ_COMMIT" >>"$LOG" 2>&1 || fail "fetch xiaozhi"
git checkout -q FETCH_HEAD >>"$LOG" 2>&1 || fail "checkout xiaozhi"

phase "2-overlay"
OV=/tmp/ov.tgz
ok=0
for i in 1 2 3 4 5; do
  log "download overlay try $i"
  rm -f "$OV"
  if curl -fL --retry 2 --connect-timeout 20 --max-time 300 "$OVERLAY_URL" -o "$OV" >>"$LOG" 2>&1; then
    if echo "$OVERLAY_SHA  $OV" | sha256sum -c - >>"$LOG" 2>&1; then ok=1; break; fi
  fi
  sleep 3
done
[ "$ok" = 1 ] || fail "download/verify overlay"
mkdir -p /tmp/ov && rm -rf /tmp/ov/* && tar xzf "$OV" -C /tmp/ov || fail "untar overlay"
cp -a /tmp/ov/components/. "$XZ/components/" || fail "copy balance"
cp /tmp/ov/balance.defaults "$XZ/balance.defaults" || fail "copy defaults"
# 关键：必须在小智源码根目录应用补丁（main/... 相对路径）
cd "$XZ"
git apply -p1 --verbose /tmp/ov/muxun.patch >>"$LOG" 2>&1 || fail "apply patch"

phase "3-configure"
cd "$XZ"
mkdir -p build
cat > build/muxun.defaults <<'DEFAULTS'
CONFIG_BOARD_TYPE_WAVESHARE_ESP32_S3_TOUCH_LCD_1_46=y
CONFIG_LANGUAGE_ZH_CN=y
CONFIG_USE_CUSTOM_WAKE_WORD=y
CONFIG_SR_MN_CN_MULTINET7_QUANT=y
CONFIG_CUSTOM_WAKE_WORD="mu xun"
CONFIG_CUSTOM_WAKE_WORD_DISPLAY="木寻"
CONFIG_WAKE_WORD_DISPLAY_NAME="木寻"
CONFIG_CUSTOM_WAKE_WORD_THRESHOLD=20
DEFAULTS
idf.py -DIDF_TARGET=esp32s3 \
  -DSDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.defaults.esp32s3;build/muxun.defaults;balance.defaults" \
  -DBOARD_NAME=esp32-s3-touch-lcd-1.46 reconfigure >>"$LOG" 2>&1 || fail "idf reconfigure"

phase "4-build"
cd "$XZ"
idf.py build >>"$LOG" 2>&1 || fail "idf build"

phase "5-mergebin"
cd "$XZ"
idf.py merge-bin >>"$LOG" 2>&1 || fail "merge-bin"
[ -f build/merged-binary.bin ] || fail "merged bin missing"
cp build/merged-binary.bin "$OUT/muxun_integrated_v8_merged.bin"
cp "$LOG" "$OUT/build.log" 2>/dev/null || true

BIN="$OUT/muxun_integrated_v8_merged.bin"
SHA=$(sha256sum "$BIN" | cut -d' ' -f1)
SIZE=$(stat -c%s "$BIN")
U1=$(curl -sS --max-time 300 -F "reqtype=fileupload" -F "fileToUpload=@$BIN" https://catbox.moe/user/api.php || true)
U2=$(curl -sS --max-time 300 -F "file=@$BIN" https://tmpfiles.org/api/v1/upload || true)

cd "$WS"
python3 - "$WS" "$SHA" "$SIZE" "$U1" "$U2" <<'PY'
import json,sys,os
ws,sha,size,u1,u2=sys.argv[1:6]
json.dump({"status":"ok","sha256":sha,"size":int(size),
           "catbox":u1.strip(),"tmpfiles":u2.strip()},
          open(os.path.join(ws,"result.json"),"w"), ensure_ascii=False, indent=2)
PY
PHASE="done"
push_status
summary
log "BUILD_OK $SHA $SIZE"
