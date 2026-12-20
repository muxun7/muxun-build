#!/usr/bin/env bash
# 木寻整合固件 CI v8：overlay 地址由 ci/overlay.env 管理；失败抽取 error 摘要；
# 成功后输出符号表，并按 ci/symbols.txt 解析真机崩溃地址（不改变固件产物）
set -Eeuo pipefail
git config --global --add safe.directory '*' 2>/dev/null || true

COMMIT="8b51b123bcbc4bd7877f5fcab326fb774bff4f78"
WS="${GITHUB_WORKSPACE:-$PWD}"
XZ="$WS/xiaozhi"
LOG="$WS/build.log"
OUT="$WS/out"
mkdir -p "$OUT"; : > "$LOG"
exec > >(tee -a "$LOG") 2>&1

[ -f "$WS/ci/overlay.env" ] && . "$WS/ci/overlay.env"
URL="${OVERLAY_URL:-https://aka.doubaocdn.com/s/w3SFR6pqN9}"
SHA="${OVERLAY_SHA:-edea69f5c997f28f2acce83248f9a0ac18539b122eb66ae27ce9a79df55f374b}"

write_json() {
  python3 - "$WS" "$1" "$2" <<'PY'
import json,sys,os
ws,st,ph=sys.argv[1:4]
d={"status":st,"phase":ph}
try:
    d['log_tail']=open(os.path.join(ws,'build.log'),'rb').read()[-14000:].decode('utf-8','replace')
except Exception: pass
json.dump(d,open(os.path.join(ws,'result.json'),'w'),ensure_ascii=False)
PY
}
fail() {
  local w="$1"
  echo "FAIL at $w (line $LINENO)"
  {
    echo "===== ERROR SUMMARY ====="
    grep -nE "FAILED:|fatal error:| error: |undefined reference|ld\.lld:|overflowed|will not fit|region .* full" "$LOG" | head -80 || true
    echo "===== ERROR CONTEXT ====="
    grep -n -A5 -B2 -E "fatal error:| error: |undefined reference|overflowed|will not fit" "$LOG" | tail -c 13000 || true
    echo; echo "===== END SUMMARY ====="
  } >> "$LOG" 2>&1 || true
  write_json fail "$w"
  exit 1
}
trap 'fail "$BASH_COMMAND"' ERR
phase(){ echo "=== $1 ==="; write_json running "$1"; }

phase 0-env
. "${IDF_PATH:-/opt/esp/idf}/export.sh" >/dev/null 2>&1 || true
idf.py --version; nproc; df -h "$WS" | tail -1

phase 1-clone
rm -rf "$XZ"; git init -q "$XZ"; cd "$XZ"
git remote add origin https://github.com/78/xiaozhi-esp32.git
git fetch --depth 1 origin "$COMMIT" || fail fetch
git checkout -q FETCH_HEAD || fail checkout

phase 2-overlay
ok=0
for i in 1 2 3 4 5; do
  echo "overlay try $i"; rm -f /tmp/ov.tgz
  curl -fL --retry 2 --connect-timeout 20 --max-time 300 "$URL" -o /tmp/ov.tgz \
    && echo "$SHA  /tmp/ov.tgz" | sha256sum -c - && ok=1 && break
  sleep 3
done
[ "$ok" = 1 ] || fail overlay-download
rm -rf /tmp/ov; mkdir -p /tmp/ov; tar xzf /tmp/ov.tgz -C /tmp/ov || fail untar
cp -a /tmp/ov/components/. "$XZ/components/" || fail copy-components
cp /tmp/ov/balance.defaults "$XZ/balance.defaults" || fail copy-defaults
git apply -p1 --verbose /tmp/ov/muxun.patch || fail apply-patch

phase 3-configure
cd "$XZ"; mkdir -p build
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
  -DBOARD_NAME=esp32-s3-touch-lcd-1.46 reconfigure || fail configure
# esp-wifi-connect 在 reconfigure 阶段才会拉取，因此热点兼容补丁必须在此后应用。
if [ -f /tmp/ov/wifi_ap_fix.patch ]; then
  git apply -p1 --verbose /tmp/ov/wifi_ap_fix.patch || fail wifi-ap-patch
fi

phase 4-build
ninja -C build -k 0 || fail ninja

phase 5-merge
idf.py merge-bin || fail merge
[ -f build/merged-binary.bin ] || fail no-bin
cp build/merged-binary.bin "$OUT/muxun_integrated_v8_merged.bin"
cp "$LOG" "$OUT/build.log" 2>/dev/null || true
BIN="$OUT/muxun_integrated_v8_merged.bin"
SHA256=$(sha256sum "$BIN" | cut -d' ' -f1); SIZE=$(stat -c%s "$BIN")
# 防止旧构建/诊断构建被误交付：最终整合包不得含 LCD 直刷诊断标记。
if grep -aq 'MUXUN_LCD_TEST' "$BIN"; then
  echo "REFUSE_TO_PUBLISH: LCD diagnostic marker found in $BIN"
  fail diagnostic-marker-present
fi

# ---- 诊断信息：符号表 + 崩溃地址解析（ci/symbols.txt 每行一个 0x 地址）----
if [ -f build/xiaozhi.elf ]; then
  xtensa-esp32s3-elf-nm -n --defined-only build/xiaozhi.elf 2>/dev/null \
    | awk 'NF>=3{print $1" "$2" "$3}' > "$WS/symbols.txt" || true
  if [ -f "$WS/ci/disasm.txt" ]; then
    {
      echo "===== DISASM ====="
      while read -r s e; do
        [ -n "$s" ] || continue
        echo "--- $s .. $e ---"
        xtensa-esp32s3-elf-objdump -d -C --start-address="$s" --stop-address="$e" build/xiaozhi.elf 2>/dev/null
      done < "$WS/ci/disasm.txt"
      echo "===== END DISASM ====="
    } > "$WS/disasm_out.txt" 2>&1 || true
    cat "$WS/disasm_out.txt"
  fi
  if [ -f "$WS/ci/symbols.txt" ]; then
    {
      echo "===== ADDRLINES ====="
      for a in $(grep -oE "0x[0-9a-fA-F]{8}" "$WS/ci/symbols.txt" | sort -u); do
        fn=$(xtensa-esp32s3-elf-addr2line -e build/xiaozhi.elf -f -C "$a" 2>/dev/null | head -1)
        loc=$(xtensa-esp32s3-elf-addr2line -e build/xiaozhi.elf -C "$a" 2>/dev/null | tail -1)
        echo "$a  $fn  @ $loc"
      done
      echo "===== END ADDRLINES ====="
    } > "$WS/addr2line.txt" 2>&1 || true
    cat "$WS/addr2line.txt"
  fi
fi

U1=$(curl -sS --max-time 300 -F "reqtype=fileupload" -F "fileToUpload=@$BIN" https://catbox.moe/user/api.php || true)
U2=$(curl -sS --max-time 300 -F "file=@$BIN" https://tmpfiles.org/api/v1/upload || true)
python3 - "$WS" "$SHA256" "$SIZE" "$U1" "$U2" "$SHA" <<'PY'
import json,sys,os
ws,sha,size,u1,u2,overlay_sha=sys.argv[1:7]
json.dump({"status":"ok","sha256":sha,"size":int(size),"overlay_sha":overlay_sha,"catbox":u1.strip(),"tmpfiles":u2.strip()},
          open(os.path.join(ws,'result.json'),'w'),ensure_ascii=False,indent=2)
PY
echo "BUILD_OK $SHA256 $SIZE"
