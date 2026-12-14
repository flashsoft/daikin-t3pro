#!/usr/bin/env python3
"""Linux / 终端一键原厂免拆机刷机工具（无 GUI 依赖，自动嗅探、探测版本并刷机）。"""
import sys
from pathlib import Path

from ota_core import StockOTAClient, check_image


def main():
    here = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parent))
    default_bin = Path(__file__).resolve().parent / "t3pro_adv.bin"
    bin_path = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 and sys.argv[1] != "--cli" else (
        default_bin if default_bin.exists() else here / "t3pro_adv.bin"
    )
    host = "192.168.4.1"
    for i, arg in enumerate(sys.argv):
        if arg == "--host" and i + 1 < len(sys.argv):
            host = sys.argv[i + 1]

    if not bin_path.exists():
        sys.exit(f"错误：未找到固件 {bin_path}，请将 t3pro_adv.bin 放在程序同目录或通过参数指定。")

    image, sha = check_image(bin_path)
    print(f"固件：{bin_path.name} ({len(image)} 字节)")
    print(f"SHA256：{sha}")
    print("请确认已连接 daikin! 热点并按背面 RESET「3 秒按 / 0.5 秒松 × 3 次」开启 OTA 服务。")

    client = StockOTAClient(host)
    label = client.sniff()
    client.upload(image, label)


if __name__ == "__main__":
    main()
