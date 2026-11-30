#!/usr/bin/env bash
# MediaTek NPU AOT 一笔跑通版：tflite → 含 MediaTek 子图的 tflite
#
# 用法:
#   aot_mtk_onecmd.sh <input.tflite> <output.tflite> [soc] [np_version]
#   soc 默认 mt6897（本机 X6877 是 mt6899，插件枚举里没有，用最近的替代）
#   np_version 默认 version8；可用环境变量 MTK_CMD=apply|compile|partition
#
# 原理（踩过的坑，别再踩）:
#   MTK 编译器插件内部写死了相对路径 external/neuro_pilot/<v8|v9>_latest/host/lib/libneuron_adapter.so
#   → 必须在「当前工作目录」里铺出这棵树，插件才会把 NeuronAdapter 加载起来（否则报
#     `Failed to load NeuronAdapter shared library` 并把编译器搞崩）。
set -uo pipefail

IN="${1:?input tflite required}"
OUT="${2:?output tflite required}"
SOC="${3:-mt6897}"
NPV="${4:-version8}"
CMD="${MTK_CMD:-apply}"
LOG="${MTK_AOT_LOG:-${OUT}.log}"

case "$NPV" in
  version9) SDKV=v9_0_3; LATEST=v9_latest ;;
  *)        SDKV=v8_0_10; LATEST=v8_latest ;;
esac

PYLIB=$(python3 -c "import sysconfig; print(sysconfig.get_paths()['purelib'])")
SDK="$PYLIB/ai_edge_litert_sdk_mediatek/data"
PLUGIN_DIR="$PYLIB/ai_edge_litert/vendors/mediatek/compiler"
TOOL="$PYLIB/ai_edge_litert/tools/apply_plugin_main"

for p in "$SDK" "$PLUGIN_DIR" "$TOOL"; do
  [ -e "$p" ] || { echo "[aot][FAIL] 缺少 $p（先 pip install ai-edge-litert ai-edge-litert-sdk-mediatek）" >&2; exit 2; }
done

CWD="${MTK_AOT_CWD:-/opt/mtk_aot}"
LIBDIR="$CWD/external/neuro_pilot/$LATEST/host/lib"
mkdir -p "$LIBDIR" 2>/dev/null || { echo "[aot][FAIL] 无法创建 $LIBDIR" >&2; exit 2; }
cp -f "$SDK/$SDKV/host/lib/libneuron_adapter.so" "$LIBDIR/"
cp -f "$SDK/$SDKV/host/lib/libc++.so.1" "$LIBDIR/" 2>/dev/null || true
# 让裸 soname 也能在别的进程里解析
export LD_LIBRARY_PATH="$LIBDIR:${LD_LIBRARY_PATH:-}"

# 注意：必须在 cd 之前把输入/输出解析成绝对路径。
# 之前写在 cd 之后，CI 传相对文件名时会解析成 $CWD/<name>，文件不存在 →
# 工具立刻报 "Failed to load model from file"（0.03 s 就返回，就是这个原因）。
MODEL_ABS=$(readlink -f "$IN" 2>/dev/null || echo "$IN")
OUT_ABS=$(readlink -f "$(dirname "$OUT")")/$(basename "$OUT")
[ -f "$MODEL_ABS" ] || { echo "[aot][FAIL] 输入模型不存在: $MODEL_ABS（原始参数: $IN）" >&2; exit 2; }

cd "$CWD" || exit 2
echo "[aot] input=$MODEL_ABS soc=$SOC np=$NPV sdk=$SDKV cmd=$CMD cwd=$CWD"
echo "[aot] plugin=$PLUGIN_DIR/libLiteRtCompilerPlugin_MediaTek.so"
echo "[aot] log=$LOG"

set +e
"$TOOL" --model="$MODEL_ABS" --o="$OUT_ABS" --libs="$PLUGIN_DIR" --cmd="$CMD" \
  --soc_manufacturer=MediaTek --soc_model="$SOC" --err=- \
  --mediatek_sdk_version_type="$NPV" >"$LOG" 2>&1
rc=$?
set -e

grep -E "NeuronAdapter|Compiling|Compiled|Unlegalized|ERROR: \[|APPLY\]|PARTITION|COMPILE|delegat|Segmentation" "$LOG" \
  | tail -20 || true
echo "[aot] tool rc=$rc"

if [ ! -s "${OUT_ABS:-$OUT}" ]; then
  echo "[aot][FAIL] 没有产出有效模型（rc=$rc），日志尾部：" >&2
  tail -12 "$LOG" >&2 || true
  exit 1
fi

stat -c '[aot] OK %s bytes  %n' "$OUT_ABS"
echo -n "[aot] MediaTek 痕迹: "
n_med=$(strings "$OUT_ABS" 2>/dev/null | grep -c -i mediatek || true)
if [ "${n_med:-0}" -gt 0 ]; then echo "yes（$n_med 处）"; else echo "no（可能是分区模式，未真正编译）"; fi
[ "$rc" -eq 0 ] || { echo "[aot][WARN] tool 返回 $rc，但有产物" >&2; }
