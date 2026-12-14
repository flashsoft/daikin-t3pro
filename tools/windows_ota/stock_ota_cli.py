#!/usr/bin/env python3
"""Linux / 终端一键原厂免拆机刷机工具（支持 zipapp 单文件分发）。"""
import hashlib
from pathlib import Path
import sys
import zipfile

from ota_core import StockOTAClient, check_image


def load_firmware():
    # 1. 优先使用命令行指定的固件路径
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if args:
        p = Path(args[0]).resolve()
        return p.name, *check_image(p)

    # 2. 其次使用程序同目录的 t3pro_adv.bin
    external = Path(sys.argv[0]).resolve().parent / "t3pro_adv.bin"
    if external.exists():
        return external.name, *check_image(external)

    # 3. 最后从 zipapp 单文件内部读取内置固件
    if zipfile.is_zipfile(sys.argv[0]):
        with zipfile.ZipFile(sys.argv[0]) as zf:
            data = zf.read("t3pro_adv.bin")
        tmp = Path(sys.argv[0]).resolve().parent / ".t3pro_adv_embedded.bin"
        tmp.write_bytes(data)
        try:
            return "t3pro_adv.bin (内置)", *check_image(tmp)
        finally:
            tmp.unlink(missing_ok=True)

    sys.exit("错误：未找到固件 t3pro_adv.bin，请将固件放在程序同目录或通过参数指定。")


def main():
    name, image, sha = load_firmware()
    host = "192.168.4.1"
    for i, arg in enumerate(sys.argv):
        if arg == "--host" and i + 1 < len(sys.argv):
            host = sys.argv[i + 1]

    print(f"固件：{name} ({len(image)} 字节)")
    print(f"SHA256：{sha}")
    print("请确认已连接 daikin! 热点并按背面 RESET「3 秒按 / 0.5 秒松 × 3 次」开启 OTA 服务。")

    client = StockOTAClient(host)
    label = client.sniff()
    client.upload(image, label)


if __name__ == "__main__":
    main()

