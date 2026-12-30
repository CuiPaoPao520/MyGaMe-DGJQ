#!/usr/bin/env bash
# 🏯 大国崛起 · 新机一键换机（V18.81）
#   自包含：只依赖 python3 + 标准库，不依赖项目里任何模块。
#   在新 Termux / 云手机上放这一个文件即可：
#       bash 一键换机.sh
#   自动做：抓 projectbackup/latest.json → 找最近一次「项目整机备份」包
#          → 流式下载 + sha256/size/结构校验 → 解压到 ~/rise_new
#          → chmod 600 bot.env → 直接 exec bash run.sh 开服。
#
#   常用：
#       RISE_BOOT_DIR=/path bash 一键换机.sh     换解压目录
#       RISE_BOOT_NO_RUN=1 bash 一键换机.sh      只解压不启动
#       RISE_BOOT_FORCE=1 bash 一键换机.sh       目录已有旧项目时先备份再覆盖
#       RISE_GH_TOKEN=xxx bash 一键换机.sh       走 API 通道（避开 raw CDN 缓存）
#       bash 一键换机.sh --dir ~/rise_new --no-run --force --repo Owner/Repo
set -u
PY="$(command -v python3 || command -v python || true)"
if [ -z "$PY" ]; then
  echo "❌ 没找到 python3。Termux 先执行：pkg install python"
  exit 1
fi
exec "$PY" - "$@" <<'PYEOF'
# -*- coding: utf-8 -*-
"""新机一键换机引导：抓最近项目整机备份 → 校验 → 解压 → 运行（纯标准库）"""
import base64
import hashlib
import json
import os
import re
import secrets
import shutil
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path, PurePosixPath

REPO = os.getenv("RISE_BOOT_REPO", "CuiPaoPao520/MyGaMe-DGJQ").strip()
BRANCH = os.getenv("RISE_BOOT_BRANCH", "main").strip()
INDEX = os.getenv("RISE_BOOT_INDEX", "projectbackup/latest.json").strip()
TOKEN = os.getenv("RISE_GH_TOKEN", "").strip()
BASE = os.getenv("RISE_BOOT_BASE", "").strip().rstrip("/")   # 本地桩 / 自建镜像
API = "https://api.github.com"
MAX_BYTES = 50 * 1024 * 1024
CHUNK = 64 * 1024
PACK_RE = re.compile(r"^项目备份_(V\d+(?:\.\d+)*)_\d{8}_\d{6}_[0-9a-f]{6}\.zip$")
HEX64 = re.compile(r"^[0-9a-f]{64}$")


def say(tag, msg):
    print("  %-4s %s" % (tag, msg), flush=True)


def die(msg, code=1):
    print("\n❌ " + msg, flush=True)
    sys.exit(code)


def parse_args(argv):
    o = {"dir": os.getenv("RISE_BOOT_DIR", ""),
         "no_run": os.getenv("RISE_BOOT_NO_RUN", "") == "1",
         "force": os.getenv("RISE_BOOT_FORCE", "") == "1"}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("--no-run", "-n"):
            o["no_run"] = True
        elif a in ("--force", "-f"):
            o["force"] = True
        elif a in ("--dir", "-d") and i + 1 < len(argv):
            i += 1
            o["dir"] = argv[i]
        elif a in ("--repo", "-r") and i + 1 < len(argv):
            i += 1
            global REPO
            REPO = argv[i].strip()
        elif a in ("--help", "-h"):
            print(__doc__ or "一键换机")
            sys.exit(0)
        i += 1
    if not o["dir"]:
        o["dir"] = str(Path.home() / "rise_new")
    o["dir"] = str(Path(os.path.expanduser(o["dir"])).resolve())
    return o


def gh_urls(path):
    """小文件/包的多通道；带令牌优先 API（无 CDN 缓存），否则 raw 优先。"""
    q = urllib.parse.quote(path, safe="/")
    api = "%s/repos/%s/contents/%s?ref=%s" % (API, REPO, q, BRANCH)
    raw1 = "https://github.com/%s/raw/refs/heads/%s/%s" % (REPO, BRANCH, q)
    raw2 = "https://raw.githubusercontent.com/%s/%s/%s" % (REPO, BRANCH, q)
    if BASE:
        return [BASE + "/" + urllib.parse.quote(path, safe="/")]
    return ([api, raw1, raw2] if TOKEN else [raw1, raw2, api])


def http(url, timeout=20, want="bytes"):
    req = urllib.request.Request(url, headers={
        "User-Agent": "rise-bootstrap/1",
        "Accept": "application/vnd.github+json" if url.startswith(API) else "*/*"})
    if url.startswith(API) and TOKEN:
        req.add_header("Authorization", "Bearer " + TOKEN)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        data = r.read()
    if want == "json":
        return json.loads(data.decode("utf-8", "ignore"))
    return data


def from_api(obj):
    """contents API 响应 → 原始字节；大文件走 download_url。"""
    if not isinstance(obj, dict):
        raise ValueError("API 响应不是对象")
    if obj.get("content"):
        return base64.b64decode("".join(obj["content"].split()))
    u = str(obj.get("download_url") or "")
    if u.startswith("https://raw.githubusercontent.com/"):
        return http(u, timeout=60)
    raise ValueError("API 无 content / download_url")


def fetch_small(urls, timeout=12):
    last = ""
    for u in urls:
        try:
            d = http(u, timeout=timeout, want="json" if u.startswith(API) else "bytes")
            if u.startswith(API):
                d = from_api(d)
            return u, d
        except Exception as e:
            last = "%s → %s" % (u.split("?")[0][-58:], str(e)[:70])
            say("·", "通道不通：" + last)
    raise RuntimeError("全部通道失败，最后：" + last)


def check_index(idx):
    if not isinstance(idx, dict):
        raise ValueError("索引不是 JSON 对象")
    p = str(idx.get("path") or "").strip()
    name = str(idx.get("pack") or Path(p).name or "").strip()
    sha = str(idx.get("sha256") or "").strip().lower()
    if not p.startswith("projectbackup/") or ".." in p or p.startswith("/"):
        raise ValueError("索引 path 越界：" + p[:70])
    if not PACK_RE.match(name):
        raise ValueError("包名不符合项目备份口径：" + name[:70])
    if Path(p).name != name:
        raise ValueError("索引 pack 与 path 不一致")
    if not HEX64.match(sha):
        raise ValueError("sha256 不是 64 位十六进制")
    size = idx.get("size")
    if not isinstance(size, int) or size <= 0 or size > MAX_BYTES:
        raise ValueError("size 不合法或超过 50MB：%r" % (size,))
    return idx


def stream_pack(urls, idx, dest):
    """流式下载 + 边下边算哈希；成功返回 (来源, 耗时秒)。"""
    want_size, want_sha = idx["size"], str(idx["sha256"]).lower()
    part = Path(str(dest) + ".%d.part" % os.getpid())
    last = ""
    for u in urls:
        try:
            h = hashlib.sha256()
            n = 0
            t0 = time.perf_counter()
            req = urllib.request.Request(u, headers={"User-Agent": "rise-bootstrap/1"})
            if u.startswith(API) and TOKEN:
                req.add_header("Authorization", "Bearer " + TOKEN)
                req.add_header("Accept", "application/vnd.github+json")
            with urllib.request.urlopen(req, timeout=60) as r, open(part, "wb") as f:
                while True:
                    b = r.read(CHUNK)
                    if not b:
                        break
                    n += len(b)
                    if n > MAX_BYTES or n > want_size + 1:
                        raise ValueError("下载体超过上限/索引 size，中止")
                    h.update(b)
                    f.write(b)
            if u.startswith(API):
                # API 通道大文件返回 JSON（content 为空）→ 改走 download_url 流式
                obj = json.loads(part.read_bytes().decode("utf-8", "ignore"))
                du = str((obj or {}).get("download_url") or "")
                say("·", "API 大文件 → download_url")
                req2 = urllib.request.Request(du, headers={"User-Agent": "rise-bootstrap/1"})
                h = hashlib.sha256()
                n = 0
                with urllib.request.urlopen(req2, timeout=60) as r2, open(part, "wb") as f2:
                    while True:
                        b = r2.read(CHUNK)
                        if not b:
                            break
                        n += len(b)
                        if n > MAX_BYTES or n > want_size + 1:
                            raise ValueError("下载体超过上限/索引 size，中止")
                        h.update(b)
                        f2.write(b)
            got = h.hexdigest()
            if n != want_size:
                raise ValueError("size 不符：%d ≠ %d" % (n, want_size))
            if got != want_sha:
                raise ValueError("sha256 不符：%s… ≠ %s…" % (got[:12], want_sha[:12]))
            with open(part, "rb") as mf:
                magic = mf.read(4)
            if magic not in (b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08"):
                raise ValueError("不是 zip（PK 魔数缺失）")
            os.replace(str(part), str(dest))
            return u, time.perf_counter() - t0
        except Exception as e:
            last = str(e)[:100]
            say("·", "包通道失败：%s → %s" % (u.split("?")[0][-50:], last))
            try:
                part.unlink()
            except Exception:
                pass
    raise RuntimeError("包全部通道失败，最后：" + last)


def safe_names(zf):
    ns = zf.namelist()
    for n in ns:
        p = PurePosixPath(n)
        if n.startswith(("/", "\\")) or ".." in p.parts or "\\" in n or re.match(r"^[A-Za-z]:", n):
            raise ValueError("包内路径越界：" + n[:80])
        if any(x in p.parts for x in ("__pycache__", ".git")):
            raise ValueError("包内混入排除目录：" + n[:80])
    if "run.sh" not in ns:
        raise ValueError("包内缺 run.sh，不是完整项目包")
    return ns


def installed_mark(target, idx):
    """同版已装标记：二次运行直接跳过下载 + 解压，真正秒装。"""
    try:
        d = json.loads((target / ".rise_boot.json").read_text("utf-8", "ignore"))
        return (d.get("pack") == idx["pack"]
                and str(d.get("sha256") or "").lower() == str(idx["sha256"]).lower()
                and d.get("build") == idx.get("build"))
    except Exception:
        return False


def install(zpath, target, force, idx):
    target = Path(target)
    parent = target.parent
    parent.mkdir(parents=True, exist_ok=True)
    tmp = parent / (".rise_boot_%d_%s" % (os.getpid(), secrets.token_hex(3)))
    with zipfile.ZipFile(str(zpath)) as zf:
        ns = safe_names(zf)
        zf.extractall(str(tmp))
    if target.exists() and any(target.iterdir()):
        if not force:
            shutil.rmtree(str(tmp), ignore_errors=True)
            die("目标目录已有内容：%s\n   换机不覆盖旧机存档。确认要覆盖请加 --force"
                "（旧目录会先整体改名备份，可随时改回来）" % target)
        bak = parent / (target.name + ".换机前_%s" % time.strftime("%Y%m%d_%H%M%S"))
        os.replace(str(target), str(bak))
        say("♻", "旧目录已备份 → %s" % bak)
    os.replace(str(tmp), str(target))
    for n in ("run.sh", "gm.sh", "stop.sh", "一键换机.sh"):
        f = target / n
        if f.is_file():
            try:
                f.chmod(0o755)
            except Exception:
                pass
    env = target / "bot.env"
    if env.is_file():
        try:
            env.chmod(0o600)
        except Exception:
            pass
    try:
        (target / ".rise_boot.json").write_text(json.dumps(
            {"pack": idx["pack"], "sha256": str(idx["sha256"]).lower(),
             "build": idx.get("build"), "ts": int(time.time())},
            ensure_ascii=False, separators=(",", ":")), "utf-8")
    except Exception:
        pass
    return ns


def main():
    o = parse_args(sys.argv[1:])
    print("════════════════════════════════════════════", flush=True)
    print("  🏯 大国崛起 · 新机一键换机（V18.81）", flush=True)
    print("════════════════════════════════════════════", flush=True)
    say("仓库", "%s ｜ %s ｜ %s" % (REPO, BRANCH, INDEX))
    say("目标", o["dir"] + ("（只解压不启动）" if o["no_run"] else ""))
    if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", REPO):
        die("仓库名不合法：" + REPO)

    # ① 索引
    say("①", "读取最近备份索引…")
    try:
        iu, raw = fetch_small(gh_urls(INDEX))
        idx = check_index(json.loads(raw.decode("utf-8", "ignore")))
    except Exception as e:
        die("读索引失败：%s\n   仓库还没发过 `项目备份`？先在旧机超管私聊发一次 `项目备份`。" % str(e)[:200])
    say("✅", "最近备份 %s ｜ %s ｜ %.2f MB ｜ %s" %
        (idx.get("build") or "—", idx["pack"], idx["size"] / 1048576,
         time.strftime("%Y-%m-%d %H:%M", time.localtime(int(idx.get("ts") or time.time())))))
    say("·", "索引来源 " + iu.split("?")[0][-70:])

    # ② 包（本地已有且一致就跳过下载）
    dest = Path(o["dir"]).parent / idx["pack"]
    try:
        dest.parent.mkdir(parents=True, exist_ok=True)
    except Exception as e:
        die("建缓存目录失败：%s" % str(e)[:120])
    skip = False
    if dest.is_file():
        try:
            d = dest.read_bytes()
            skip = (len(d) == idx["size"] and
                    hashlib.sha256(d).hexdigest() == str(idx["sha256"]).lower())
        except Exception:
            pass
    if skip:
        say("②", "本地已有同包且 sha256 一致 → 跳过下载（秒装）")
    else:
        say("②", "流式下载完整项目包…")
        t0 = time.perf_counter()
        try:
            pu, cost = stream_pack(gh_urls(idx["path"]), idx, dest)
            say("✅", "下载完成 %.2fs ｜ sha256 一致 ｜ %s" %
                (cost, pu.split("?")[0][-60:]))
        except Exception as e:
            die("下载/校验失败：%s\n   本地残留已清理；可配 RISE_GH_TOKEN 走 API 通道重试。" % str(e)[:200])

    # ③ 解压（同版已装则跳过，真正秒装）
    if installed_mark(Path(o["dir"]), idx):
        say("③", "目标已是同一备份 → 跳过解压（秒装）")
    else:
        say("③", "解压（zip 根即项目根，防穿越 / 防绝对路径）…")
        try:
            ns = install(dest, o["dir"], o["force"], idx)
        except Exception as e:
            die("解压失败：" + str(e)[:200])
        say("✅", "%d 个文件 → %s" % (len(ns), o["dir"]))
    has_env = (Path(o["dir"]) / "bot.env").is_file()
    say("🔑", "凭证：" + ("bot.env 已就位（chmod 600，含 QQ/GitHub 密钥）"
                     if has_env else "包内无 bot.env，请手动补凭证"))
    if not has_env:
        say("⚠", "换设备后若提示缺 AppID/Secret，把旧机 bot.env 复制过来即可")

    # ④ 运行
    print("────────────────────────────────────────────", flush=True)
    if o["no_run"]:
        print("  ✅ 已就绪。手动启动：cd %s && bash run.sh" % o["dir"], flush=True)
        return
    say("④", "启动：cd %s && bash run.sh" % o["dir"])
    print("  ▸ 首次启动自检若失败会自动回退上一代码快照；Ctrl+C 停止", flush=True)
    print("════════════════════════════════════════════", flush=True)
    os.chdir(o["dir"])
    os.execvp("bash", ["bash", "run.sh"])


try:
    main()
except KeyboardInterrupt:
    print("\n已取消", flush=True)
    sys.exit(130)
PYEOF
