#!/bin/bash
# ============================================================
# K27_KDK_HEADERS 公开替代品（无 Apple Developer 账号方案）
#
# 依据（2026-12-07 源码核实）:
#   - build-kernel.py verify_tree() 只做「树内容 vs 自己声明的 SHA」自检，
#     不是 Apple 认证；PIN 由调用方提供。
#   - fakeroot.sh 把 KDKROOT 作为可选变量传给 XNU installhdrs
#     (${KDKROOT_DIR:+KDKROOT=$KDKROOT_DIR}) —— 不设也能跑。
#   - 原生 kext include 全集（IOKit/kern/libkern/pexpert/sys）都在公开
#     apple-oss-distributions/xnu 源树内（seed_headers.py 已验证 DriverKit
#     / TrustCache 头同样公开可取）。
#
# 用法（在 piano 仓库根目录的 macOS 上）:
#   bash kdk-substitute.sh <XNU_SOURCE_DIR> <OUT_DIR>
# 产物:
#   <OUT_DIR>/                       K27_KDK_HEADERS（KDK 风格布局）
#   <OUT_DIR>.sha256                 verify_tree 期望的树摘要（用仓库自带
#                                    k27-inputs.snapshot 计算，保证格式一致）
# 之后:
#   export K27_KDK_HEADERS=<OUT_DIR>
#   export K27_KDK_HEADERS_SHA256=$(cat <OUT_DIR>.sha256)
# ============================================================
set -euo pipefail
XNU=${1:?usage: kdk-substitute.sh XNU_SOURCE_DIR OUT_DIR}
OUT=${2:?usage: kdk-substitute.sh XNU_SOURCE_DIR OUT_DIR}
# REPO 优先用当前目录（CI 里脚本在 CI 仓、piano 在 $PWD），退回脚本相对路径
if [ -f tooling/repro/k27-inputs.py ]; then
  REPO=$(pwd)
else
  REPO=$(cd "$(dirname "$0")/.." && pwd)
fi
[ -d "$XNU" ] || { echo "xnu source not found: $XNU" >&2; exit 1; }
[ -e "$OUT" ] && { echo "$OUT exists" >&2; exit 1; }

# KDK payload 布局 = System/ + usr/。
PFX="$OUT/System/Library/Frameworks/Kernel.framework/Versions/A/PrivateHeaders"
mkdir -p "$PFX" "$OUT/usr/include"

copy_h() { # copy_h SRC DEST
  local src=$1 dest=$2
  [ -d "$src" ] || return 0
  ( cd "$src" && find . \( -name '*.h' -o -name '*.modulemap' -o -name '*.plist' \
        -o -name '*.defs' -o -name '*.exp' \) -print0 |
    while IFS= read -r -d '' f; do
      mkdir -p "$dest/$(dirname "$f")"; cp -p "$f" "$dest/$f"
    done )
}

# Kernel.framework PrivateHeaders：公开 xnu 源树的全部内核私有头
for d in osfmk bsd libkern pexpert san security iokit; do
  copy_h "$XNU/$d" "$PFX/$d"
done
copy_h "$XNU/EXTERNAL_HEADERS" "$PFX/EXTERNAL_HEADERS"
# usr/include 侧
copy_h "$XNU/libsyscall" "$OUT/usr/include/sys"

# CoreEntitlements V2 接口头：公开 xnu 只有扁平头，不包含 V2/ 目录（libkern/amfi/amfi.h 需要）。
# PureDarwin 提供了这两个公开 stub（转发到公开扁平头 + 声明 CEContext_t/CEKernelAPI_t）。
PD_COMMIT=49d75f3d63deb36e03f02fe5d6a63bf03fdad3d7
PD_BASE="https://raw.githubusercontent.com/PureDarwin/PureDarwin/$PD_COMMIT/src/Kernel/xnu/EXTERNAL_HEADERS/CoreEntitlements/V2"
mkdir -p "$PFX/CoreEntitlements/V2"
curl -sL --fail --max-time 60 -o "$PFX/CoreEntitlements/V2/API.h" "$PD_BASE/API.h" || { echo "CoreEntitlements V2/API.h download failed" >&2; exit 1; }
curl -sL --fail --max-time 60 -o "$PFX/CoreEntitlements/V2/Kernel.h" "$PD_BASE/Kernel.h" || { echo "CoreEntitlements V2/Kernel.h download failed" >&2; exit 1; }
# 让 <CoreEntitlements/...> 也能从私有头根解析（部分编译单元只加 PrivateHeaders 到 -I）
cp -R "$PFX/EXTERNAL_HEADERS/CoreEntitlements/." "$PFX/CoreEntitlements/" 2>/dev/null || true

# TrustCache 接口头：现行 xnu tag 已裁掉 EXTERNAL_HEADERS/TrustCache，但公开旧 tag
# xnu-8796.101.5 仍完整保留（build-kernel.py 的缓存键 'xnu-trustcache-8796.101.5' 即此）。
TC_TAG=xnu-8796.101.5
TC_BASE="https://raw.githubusercontent.com/apple-oss-distributions/xnu/$TC_TAG/EXTERNAL_HEADERS/TrustCache"
mkdir -p "$PFX/TrustCache" "$PFX/EXTERNAL_HEADERS/TrustCache"
for f in API.h RawTypes.h Return.h Types.h TypesConfig.h; do
  curl -sL --fail --max-time 60 -o "$PFX/TrustCache/$f" "$TC_BASE/$f" || { echo "TrustCache/$f download failed" >&2; exit 1; }
  cp -p "$PFX/TrustCache/$f" "$PFX/EXTERNAL_HEADERS/TrustCache/$f"
done

# 与官方 stage-kdk-headers.sh 一致：排除 Tightbeam
find "$OUT" -iname '*Tightbeam*' -prune -exec rm -rf {} + 2>/dev/null || true

# 用仓库自己的 k27-inputs.snapshot 计算摘要（与 build-kernel.py tree_digest 同构）
python3 - "$REPO" "$OUT" <<'PY'
import hashlib, importlib, json, sys
from pathlib import Path
repo, out = sys.argv[1], Path(sys.argv[2]).resolve()
sys.path.insert(0, str(Path(repo) / 'tooling' / 'repro'))
inputs = importlib.import_module('k27-inputs')
products = [p.name for p in sorted(out.iterdir()) if p.name != '.git']
entries = inputs.snapshot(out, products)
for name, entry in entries.items():
    if 'target' in entry:
        resolved = (out / name).resolve().relative_to(out).as_posix()
        if resolved not in entries:
            sys.exit(f'{out / name}: symlink target outside tree')
        entry['resolved'] = resolved
digest = hashlib.sha256(json.dumps(entries, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
Path(str(out) + '.sha256').write_text(digest + '\n')
n_files = sum(1 for e in entries.values() if 'sha256' in e)
print(f'K27_KDK_HEADERS={out}')
print(f'K27_KDK_HEADERS_SHA256={digest}')
print(f'files={n_files} dirs={len(entries)-n_files}')
PY
