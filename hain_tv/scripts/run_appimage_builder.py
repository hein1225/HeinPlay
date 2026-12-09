#!/usr/bin/env python3
# 运行 appimage-builder 并修复其对 stripped 二进制的架构检测缺陷。
#
# 问题：appimage-builder 的 AppRunV2 在 _find_embed_archs 阶段扫描 AppDir 里的
# 可执行 ELF，依赖 has_start_symbol（读 _start 符号）判定"这是可执行文件"。
# Flutter release 构建默认 strip 二进制，.symtab 被移除，_start 只存在于该表，
# 导致 hain_tv 不被识别为 BinaryExecutable，集合为空 -> 报
# "Unable to determine the bundle architecture"。
#
# 本垫片在运行时按属性 monkeypatch，不依赖源码文本匹配，对 appimage-builder
# 各版本都有效：
#   1) elf.has_start_symbol 对任一 ELF 可执行文件返回 True；
#   2) ExecutablesScanner.scan_file 兜底：若原扫描未产出 BinaryExecutable
#      且文件是 ELF，则补一个 BinaryExecutable(arch=x86_64)；
#   3) AppRunV2Setup._find_embed_archs 兜底：集合为空时默认 x86_64。
#   4) DesktopEntryGenerator._add_appimage_version 强制写入版本号（不是跳过 ——
#      详见下方第 4 段的完整说明）。
#
# 用法（由 build_linux_appimage.sh 调用）：
#   python3 run_appimage_builder.py --recipe AppImageBuilder.yml
import sys

import appimagebuilder.utils.elf as elf
from appimagebuilder.modules.setup.apprun_2.executables import BinaryExecutable
from appimagebuilder.modules.setup.apprun_2.executables_scanner import (
    ExecutablesScanner,
)
from appimagebuilder.modules.setup.apprun_2 import apprun2

# 1) 任一 ELF 可执行文件都视为可执行（绕过 stripped 后缺失 _start 的问题）。
_original_has_magic_bytes = elf.has_magic_bytes
elf.has_start_symbol = lambda path: bool(_original_has_magic_bytes(path))


# 2) 兜底扫描：确保 ELF 可执行文件被当成 BinaryExecutable。
_orig_scan_file = ExecutablesScanner.scan_file


def _patched_scan_file(self, path):
    results = _orig_scan_file(self, path)
    if not any(isinstance(e, BinaryExecutable) for e in results):
        if _original_has_magic_bytes(path):
            try:
                arch = elf.get_arch(path)
            except Exception:
                arch = "x86_64"
            results = results + [BinaryExecutable(path, arch)]
    return results


ExecutablesScanner.scan_file = _patched_scan_file


# 3) 兜底架构检测：集合为空时默认 x86_64，避免 RuntimeError。
def _patched_find_embed_archs(self, executables):
    embed_archs = set()
    for executable in executables:
        if isinstance(executable, BinaryExecutable):
            if executable.arch:
                embed_archs.add(executable.arch)
    if not embed_archs:
        embed_archs.add("x86_64")
    return embed_archs


apprun2.AppRunV2Setup._find_embed_archs = _patched_find_embed_archs

# 4) 强制写入 X-AppImage-Version（**不是**跳过它 —— 2026-10-23 实测纠正）。
#
#    Gear Lever 的真实命名逻辑（上游 src/providers/AppImageProvider.py, install_file()）：
#        候选名 = desktop 条目 Name= 小写 + ".appimage"          → "heinplay.appimage"
#        若目标目录 ~/.local/share/gearlever/ 里已存在同名文件，为避免覆盖而加后缀：
#            有版本号 → "heinplay.appimage_1_4_0.appimage"
#            无版本号 → "heinplay.appimage_0.appimage"（i=0 兜底，纯属无意义退化）
#        走内置更新(update_file)时则保留旧文件名 basename，不加任何后缀。
#
#    ⇒ 结论一：**去掉版本字段并不能消除后缀**，只会把 _1_4_0 变成 _0。
#      上一轮"跳过写入版本"的改动方向是错的（实测得到 heinplay.appimage_0.appimage）。
#    ⇒ 结论二：版本字段必须保留：
#      ① 冲突时的后缀带真实版本，可辨识；
#      ② Gear Lever 安装时会把该键写进系统 desktop 文件，其更新检测依赖它。
#
#    ⇒ 结论三："所有版本都装成 heinplay.appimage" 靠的是 desktop 条目的
#      Name=HeinPlay（决定集成后的**基础名**）—— 与交付文件名无关：
#      交付名带版本（heinplay-<ver>-linux-x86_64.AppImage）照样装成
#      heinplay.appimage。后缀只在目标目录已有同名文件时才出现，那是
#      Gear Lever「不覆盖已有安装」的既定策略，无法由 AppImage 内部消除；
#      要同名覆盖升级请走覆盖式安装路径（一键安装脚本 mv -f 覆盖，
#      或 Gear Lever 内置更新的 REPLACE 分支保留旧 basename）。
import os

from appimagebuilder.modules.setup import desktop_entry_generator as _deg


def _forced_appimage_version(self, version):
    """强制写入 X-AppImage-Version，并保证只有一行、值非空。"""
    ver = str(version or "").strip()
    if not ver:
        ver = os.environ.get("APP_VERSION", "").strip() or "1.4.2"
    # 先剔除可能已有的重复键，避免出现两行 X-AppImage-Version。
    self.contents = [
        line for line in self.contents if not line.startswith("X-AppImage-Version=")
    ]
    idx = self._get_desktop_entry_header_index()
    self.contents.insert(idx + 1, "X-AppImage-Version=%s\n" % ver)


_deg.DesktopEntryGenerator._add_appimage_version = _forced_appimage_version

# 5) AppRun 运行时资源本地缓存（**不要依赖 GitHub 直连**）。
#
#    appimage-builder 的 AppRunBinariesResolver 在打包阶段会从
#    https://github.com/AppImageCrafters/AppRun/releases/download/<ver>/<asset>
#    下载 AppRun-Release-x86_64 与 libapprun_hooks-Release-x86_64.so。
#    容器内 GitHub 直连被掐（RemoteDisconnected），打包必失败 —— 这是
#    「Linux 构建在打包最后一步挂掉」的真实原因，跟代码无关。
#
#    固化作法：两个二进制预先放在团队目录 /opt/team/tool-deps/appimage-runtime/，
#    解析器优先从那里拷（零网络）；缺失时才走镜像代理，最后才直连。
import shutil
import logging
from pathlib import Path
from urllib import request

from appimagebuilder.modules.setup import apprun_binaries_resolver as _abr

_LOCAL_APPRUN_DIR = Path(
    os.environ.get("HEIN_APPRUN_RUNTIME_DIR", "/opt/team/tool-deps/appimage-runtime")
)
_GH_MIRRORS = [
    "https://ghproxy.net/https://github.com",
    "https://gh-proxy.com/https://github.com",
    "https://github.com",
]


def _patched_download_release_asset(self, asset, path):
    """优先本地缓存 → 镜像代理 → 直连 GitHub。"""
    path = Path(path)
    local = _LOCAL_APPRUN_DIR / asset
    if local.is_file() and local.stat().st_size > 0:
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(local, path)
        logging.info("使用本地 AppRun 资源: %s -> %s", local, path)
        return

    rel = "AppImageCrafters/AppRun/releases/download/%s/%s" % (
        self.apprun_version,
        asset,
    )
    last_err = None
    for base in _GH_MIRRORS:
        url = "%s/%s" % (base.rstrip("/"), rel)
        try:
            logging.info("下载 AppRun 资源: %s", url)
            path.parent.mkdir(parents=True, exist_ok=True)
            request.urlretrieve(url, path)
            if path.is_file() and path.stat().st_size > 0:
                return
        except Exception as exc:  # noqa: BLE001
            last_err = exc
            logging.warning("下载失败（%s）：%s", url, exc)
    raise RuntimeError(
        "无法获取 AppRun 资源 %s；请把 %s 与 AppRun-Release-%s 放到 %s"
        % (asset, asset, "x86_64", _LOCAL_APPRUN_DIR)
    ) from last_err


_abr.AppRunBinariesResolver._download_release_asset = _patched_download_release_asset

# -----------------------------------------------------------------------------
# 6) AppImage **runtime** 本地缓存（第二个独立的下载点，2026-11-21 补上）
#
#    🔴 踩坑记录：上一轮只给 AppRunBinariesResolver 打了补丁，
#       但 appimage-builder 还有**另外两处**会从 GitHub 拉
#       `AppImage/AppImageKit/releases/download/continuous/runtime-<arch>`：
#         · modules/appimage.py :: AppImage._download_runtime_if_required
#         · modules/prime/appimage_primer.py :: _get_appimage_kit_runtime
#       两处都不看 AppRun 的缓存目录 → 打包最后一步仍会卡在 GitHub 直连
#       （容器内表现为进程长时间无输出、无报错、CPU 空闲）。
#
#    修法：同一个本地目录 /opt/team/tool-deps/appimage-runtime/ 里放
#          runtime-x86_64（944632 B，type2-runtime 8f39b89），
#          两处下载函数都改成「本地优先 → 镜像 → 直连」。
# -----------------------------------------------------------------------------
_LOCAL_RUNTIME_FILE = _LOCAL_APPRUN_DIR / "runtime-x86_64"


def _local_runtime_or_download(target_path, arch):
    """把本地 runtime 拷到 target_path；本地没有才走网络。"""
    target_path = Path(target_path)
    target_path.parent.mkdir(parents=True, exist_ok=True)

    if _LOCAL_RUNTIME_FILE.is_file() and _LOCAL_RUNTIME_FILE.stat().st_size > 0:
        shutil.copy2(_LOCAL_RUNTIME_FILE, target_path)
        logging.info("使用本地 AppImage runtime: %s -> %s", _LOCAL_RUNTIME_FILE, target_path)
        return

    rel = "AppImage/AppImageKit/releases/download/continuous/runtime-%s" % arch
    last_err = None
    for base in _GH_MIRRORS:
        url = "%s/%s" % (base.rstrip("/"), rel)
        try:
            logging.info("下载 AppImage runtime: %s", url)
            request.urlretrieve(url, target_path)
            if target_path.is_file() and target_path.stat().st_size > 0:
                return
        except Exception as exc:  # noqa: BLE001
            last_err = exc
            logging.warning("下载失败（%s）：%s", url, exc)
    raise RuntimeError(
        "无法获取 AppImage runtime；请把 runtime-x86_64 放到 %s" % _LOCAL_APPRUN_DIR
    ) from last_err


from appimagebuilder.modules import appimage as _aib_appimage
from appimagebuilder.modules.prime import appimage_primer as _aib_primer


def _patched_aib_download_runtime(self, runtime_path, runtime_url):
    _local_runtime_or_download(runtime_path, self.target_arch)


_aib_appimage.AppImageCreator._download_runtime_if_required = _patched_aib_download_runtime


def _patched_primer_get_runtime(self):
    _local_runtime_or_download(self.carrier_path, self.bundle_main_arch)


_aib_primer.AppImagePrimer._get_appimage_kit_runtime = _patched_primer_get_runtime


# -----------------------------------------------------------------------------
# 7) squashfs 压缩算法：xz → zstd（2026-11-21，与上面的 runtime 配套）
#
#    🔴 appimage-builder 上游把 squashfs 写死 `-comp xz`，但它下载的
#       type2-runtime（8f39b89）**只支持 zlib 与 zstd**，不含 xz。
#       二者组合出的 AppImage 一执行就报：
#         "Squashfs image uses xz compression, this version supports only zlib, zstd."
#         "Failed to open squashfs image"
#       ⇒ 包能生成、能通过 md5，但**双击完全打不开**。
#
#    这个坑极隐蔽：构建退出码 0、产物大小正常、`--appimage-extract` 在
#    构建机上也失败但被自检跳过（"解包自检无法执行（跳过，不阻断构建）"）。
#    必须在**目标机或本机重新解包**才能发现。
#
#    修法：把 -comp xz 换成 -comp zstd -Xcompression-level 19。
#    zstd 19 级体积与 xz 接近（实测 32.5MB vs 32.6MB），解压更快。
# -----------------------------------------------------------------------------
_patched_primer_make_squashfs_orig = _aib_primer.AppImagePrimer._make_squashfs


def _patched_make_squashfs(self, appdir):
    import pathlib
    import subprocess

    payload_path = appdir.with_suffix(".squashfs")
    mksquashfs_bin = _aib_primer.shell.require_executable("mksquashfs")
    command = [
        mksquashfs_bin,
        str(appdir),
        str(payload_path),
        "-root-owned",
        "-noappend",
        "-reproducible",
        "-comp",
        "zstd",
        "-Xcompression-level",
        "19",
    ]
    self.logger.info("Creating squashfs from AppDir (zstd-19)")
    self.logger.debug(" ".join(command))
    subprocess.run(command, check=True)
    return payload_path


_aib_primer.AppImagePrimer._make_squashfs = _patched_make_squashfs

# 调用真正的 appimage-builder 入口。
from appimagebuilder.__main__ import __main__ as _aib_main

# 把脚本参数透传给 appimage-builder（argv[0] 改为占位名）。
sys.argv = ["appimage-builder"] + sys.argv[1:]
_aib_main()
