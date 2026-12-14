#!/usr/bin/env python3
"""Windows / macOS / Linux 一键原厂 OTA 刷机助手（仅依赖 Python 3 标准库）。

自动完成：
  1. 计算固件 SHA256 并离线校验镜像格式；
  2. 分段无损探测设备可接受的版本标签；
  3. 调用 daikin_stock_ota.py 完成上传。
"""
import hashlib
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent
SENDER = HERE / "daikin_stock_ota.py"
DEFAULT_BIN = HERE / "t3pro_adv.bin"


def run_sender(args, capture=False):
    cmd = [sys.executable, str(SENDER)] + args
    if capture:
        p = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    p = subprocess.run(cmd)
    return p.returncode, ""


def probe_accepted_label(ranges):
    for first, last in ranges:
        print(f"\n=== 正在探测版本标签范围 SV.02.00.01.{first:02d} ~ {last:02d}（仅握手，不刷机）===", flush=True)
        code, out = run_sender(["--probe-versions", f"SV.02.00.01.{first:02d}", f"SV.02.00.01.{last:02d}"], capture=True)
        print(out, flush=True)
        m = re.search(r"首个接受标签：(SV\.\d{2}\.\d{2}\.\d{2}\.\d{2})", out)
        if m:
            return m.group(1)
        if "通信异常" in out:
            return None
    return None


def main():
    if not SENDER.exists():
        sys.exit(f"错误：未找到 {SENDER}")

    bin_path = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else DEFAULT_BIN
    if not bin_path.exists():
        sys.exit(f"错误：未找到固件 {bin_path}，请将 t3pro_adv.bin 放到本目录或通过参数指定路径。")

    image = bin_path.read_bytes()
    sha256 = hashlib.sha256(image).hexdigest()
    print(f"固件文件：{bin_path.name} ({len(image)} 字节)")
    print(f"SHA256  ：{sha256}")

    code, _ = run_sender([str(bin_path), "--sha256", sha256, "--check-only"])
    if code != 0:
        sys.exit("固件离线校验失败，已终止。")
    print("固件离线校验通过！")

    print("\n请确认：")
    print("  1. 设备已通电，并已按背面 RESET「按住 3 秒 → 松 0.5 秒，连续 3 次」开启 OTA 热点；")
    print("  2. 本机 Wi-Fi 已连接 daikin!xxxxxxxx（密码 12345678）。")
    try:
        input("确认就绪后按回车开始探测并刷机（Ctrl+C 取消）...")
    except KeyboardInterrupt:
        sys.exit("\n已取消。")

    label = probe_accepted_label([(10, 40), (41, 80)])
    if not label:
        sys.exit("\n未能探测到可接受标签。若提示通信异常/超时，请重新按 RESET 三连按开启热点后重试。")

    print(f"\n>>> 探测到可接受版本标签：{label}，开始上传固件（约 30~60 秒，请勿断电）...\n", flush=True)
    code, _ = run_sender([str(bin_path), "--sha256", sha256, "--version", label])
    if code != 0:
        sys.exit("\n刷写未完成，请查看上方日志。")
    print("\n=== 刷写成功！设备将自动重启进入新固件。===")


if __name__ == "__main__":
    main()
