#!/usr/bin/env bash
# =============================================================================
# 从 HeinPlayMPV 仓库同步 mpv 内核依赖到 hain_tv/third_party/
# =============================================================================
#
# 【为什么要有这个脚本】
#   mpv 内核（libmpv + 配套 FFmpeg）的**唯一真源**是独立仓库 HeinPlayMPV
#   （/workspace/code/HeinPlayMPV）。HeinPlay 主仓库不生产内核，只消费它。
#
#   但 third_party/ 在 .gitignore 里（体积大、不入库），所以本地必须有一份
#   副本才能构建。历史上这份副本是**手工拷进来的**，于是出现过：
#     · libmpv.so.2 是链接 FFmpeg 8（soname .62）的自编译版，
#     · 而 bundle 依赖策略却把 libav* 家族整个剔除、指望目标机系统提供，
#     · 掌机 Fedora 45 是 FFmpeg 9（soname .63）→ 找不到 .62 → dlopen 失败
#       → Flutter 插件不注册 → 点播/直播全不可播（2026-11-21 真机事故）。
#   根因不是难，而是**「用哪个内核」与「依赖怎么打包」两处知识不同步**。
#
#   ⇒ 本脚本把「同步」这件事固化：内核与它**匹配的 FFmpeg** 一起取，
#     版本对应关系写在 HeinPlayMPV 的 docs/heinplay-integration.md 里。
#
# 【用法】
#   bash scripts/sync_mpv_deps.sh                 # 从本地 HeinPlayMPV 同步
#   bash scripts/sync_mpv_deps.sh --check         # 只校验一致性，不改文件
#   MPV_REPO=/path/to/HeinPlayMPV bash scripts/sync_mpv_deps.sh
#   bash scripts/sync_mpv_deps.sh --release mpv-v1.4.1   # 从 Release 资产取
#
# 【同步内容】
#   <repo>/prebuilt/linux/x86_64/libmpv.so.2   → third_party/mpv-linux/libmpv.so.2
#   <repo>/prebuilt/linux/LICENSE.LGPL         → third_party/mpv-linux/LICENSE.LGPL
#   <repo>/prebuilt/include/mpv/*.h            → third_party/mpv-linux/include/mpv/
#   <repo>/prebuilt/ffmpeg-mini/lib/*          → third_party/ffmpeg-mini/lib/
#   <repo>/prebuilt/include/mpv/*.h            → third_party/include/mpv/   （CMake 用）
#
# 【关键约束】
#   libmpv.so.2 的 DT_NEEDED 里写死 FFmpeg 的 **soname**（如 libavcodec.so.62）。
#   必须与 ffmpeg-mini 的 soname **精确一致**，否则运行期 dlopen 失败。
#   本脚本同步完会**强制校验**这一点，不一致直接失败退出。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TP="$PROJECT_DIR/third_party"

MPV_REPO="${MPV_REPO:-/workspace/code/HeinPlayMPV}"
MODE="sync"
RELEASE_TAG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --check)   MODE="check"; shift ;;
    --release) MODE="release"; RELEASE_TAG="${2:?--release 需要 tag，如 mpv-v1.4.1}"; shift 2 ;;
    -h|--help) sed -n '2,40p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

say()  { printf '%s\n' "$*"; }
fail() { printf '错误：%s\n' "$*" >&2; exit 1; }

# -----------------------------------------------------------------------------
# ① 定位源
# -----------------------------------------------------------------------------
if [ "$MODE" = "release" ]; then
  SRC_MPV="$MPV_REPO/prebuilt/linux/x86_64/libmpv.so.2"
  [ -d "$MPV_REPO" ] || fail "找不到 HeinPlayMPV 仓库：$MPV_REPO（用 MPV_REPO= 指定）"
  say "==> 模式：Release 资产（tag=$RELEASE_TAG）"
  say "    注意：Release 模式需先 fetch_release.sh 取回，当前脚本按本地仓库布局读取"
else
  say "==> 模式：${MODE}"
  say "    源仓库：$MPV_REPO"
fi

SRC_LIBMPV="$MPV_REPO/prebuilt/linux/x86_64/libmpv.so.2"
SRC_LICENSE="$MPV_REPO/prebuilt/linux/LICENSE.LGPL"
SRC_INC="$MPV_REPO/prebuilt/include/mpv"
SRC_FFMPEG="$MPV_REPO/prebuilt/ffmpeg-mini/lib"

[ -f "$SRC_LIBMPV" ] || fail "找不到 $SRC_LIBMPV"
[ -d "$SRC_FFMPEG" ] || fail "找不到 $SRC_FFMPEG"

# -----------------------------------------------------------------------------
# ② 一致性校验：libmpv 的 FFmpeg soname 必须被 ffmpeg-mini 精确满足
# -----------------------------------------------------------------------------
# 这是 2026-11-21 掌机事故的**根防线**：只要这条校验通过，
# 「libmpv 要 .62、包里只有 .63/没有」这类错配就不可能流到交付。
say ""
say "==> 校验 libmpv 与 ffmpeg-mini 的 soname 匹配性"

command -v readelf >/dev/null 2>&1 || fail "需要 readelf（binutils）"

MISSING=0
MISMATCH=""
while IFS= read -r dep; do
  case "$dep" in
    libav*|libsw*|libpostproc*) ;;
    *) continue ;;
  esac
  # ffmpeg-mini 里是否有这个 soname（真实文件或同名链接）
  if [ -e "$SRC_FFMPEG/$dep" ]; then
    continue
  fi
  MISSING=$((MISSING + 1))
  MISMATCH="$MISMATCH
     缺 $dep"
done < <(readelf -d "$SRC_LIBMPV" 2>/dev/null \
         | sed -n 's/.*(NEEDED).*\[\([^]]*\)\].*/\1/p')

if [ "$MISSING" -gt 0 ]; then
  say "  ❌ libmpv 需要的 FFmpeg soname 在 ffmpeg-mini 里不存在：$MISMATCH"
  say ""
  say "     这意味着内核与 FFmpeg 不是同一次构建的产物。"
  say "     症状：目标机 dlopen(libmpv) 失败 → MissingPluginException"
  say "           → 应用能打开但点播/直播/回放全部不可播。"
  say ""
  say "     处理：在 HeinPlayMPV 里用同一套 FFmpeg 重编 libmpv，"
  say "           或补齐对应的 ffmpeg-mini 产物。"
  fail "soname 不匹配，拒绝同步"
fi
say "  ✅ libmpv 的 FFmpeg 依赖全部由 ffmpeg-mini 精确满足"

if [ "$MODE" = "check" ]; then
  say ""
  say "==> check 模式：仅校验，不修改文件"
  # 顺带比对 third_party 现有副本是否与源一致
  if [ -f "$TP/mpv-linux/libmpv.so.2" ]; then
    a="$(md5sum "$SRC_LIBMPV" | cut -d' ' -f1)"
    b="$(md5sum "$TP/mpv-linux/libmpv.so.2" | cut -d' ' -f1)"
    if [ "$a" = "$b" ]; then
      say "  ✅ third_party/mpv-linux/libmpv.so.2 与源一致"
    else
      say "  ⚠️  third_party/mpv-linux/libmpv.so.2 与源**不一致**（需重新同步）"
      say "      源: $a"
      say "      本地: $b"
    fi
  else
    say "  ⚠️  third_party/mpv-linux/libmpv.so.2 不存在（需同步）"
  fi
  exit 0
fi

# -----------------------------------------------------------------------------
# ③ 同步
# -----------------------------------------------------------------------------
say ""
say "==> 同步到 $TP"

mkdir -p "$TP/mpv-linux/include/mpv" "$TP/ffmpeg-mini/lib" "$TP/include/mpv"

cp -f "$SRC_LIBMPV" "$TP/mpv-linux/libmpv.so.2"
ln -sfn libmpv.so.2 "$TP/mpv-linux/libmpv.so"
[ -f "$SRC_LICENSE" ] && cp -f "$SRC_LICENSE" "$TP/mpv-linux/LICENSE.LGPL"
cp -f "$SRC_INC"/*.h "$TP/mpv-linux/include/mpv/"
cp -f "$SRC_INC"/*.h "$TP/include/mpv/"

# ffmpeg-mini：清掉旧的再整体拷，避免残留上一个大版本的 soname 造成误判
rm -f "$TP/ffmpeg-mini/lib"/*.so*
cp -a "$SRC_FFMPEG"/*.so* "$TP/ffmpeg-mini/lib/"

# mpv.pc：prefix 必须是**本工程的绝对路径**（pkg-config 供 CMake 使用）。
# 不能沿用 HeinPlayMPV 里的模板占位符，也不能写死工作区路径。
cat > "$TP/mpv-linux/mpv.pc" <<EOF
prefix=$TP/mpv-linux
exec_prefix=\${prefix}
libdir=\${prefix}
includedir=\${prefix}/include

Name: mpv
Description: mpv client library (HeinPlay 预编译分发)
Version: 2.6.0
Libs: -L\${libdir} -lmpv
Cflags: -I\${includedir}
EOF

say "  ✅ libmpv.so.2 + 头文件 + LICENSE"
say "  ✅ ffmpeg-mini $(ls "$TP/ffmpeg-mini/lib"/*.so 2>/dev/null | wc -l) 个库"
say "  ✅ mpv.pc（prefix=$TP/mpv-linux）"

# -----------------------------------------------------------------------------
# ④ 同步后复验（防止拷贝过程出错）
# -----------------------------------------------------------------------------
say ""
say "==> 同步后复验"
BAD=0
while IFS= read -r dep; do
  case "$dep" in libav*|libsw*|libpostproc*) ;; *) continue ;; esac
  if [ ! -e "$TP/ffmpeg-mini/lib/$dep" ]; then
    say "  ❌ 同步后仍缺 $dep"
    BAD=$((BAD + 1))
  fi
done < <(readelf -d "$TP/mpv-linux/libmpv.so.2" 2>/dev/null \
         | sed -n 's/.*(NEEDED).*\[\([^]]*\)\].*/\1/p')
[ "$BAD" -eq 0 ] || fail "同步后复验失败"
say "  ✅ 复验通过：ffmpeg-mini 覆盖 libmpv 全部 FFmpeg 依赖"

say ""
say "==> 完成。下一步：bash scripts/build_linux_appimage.sh"
say "    提示：bundle_lib_policy.txt 必须**保留** libav*/libsw* 随包自带"
say "          （它们已在第 ⑨ 组保护名单里，勿删）。"
