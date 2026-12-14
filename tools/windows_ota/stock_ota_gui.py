#!/usr/bin/env python3
"""Daikin T3 Pro 原厂免拆机 OTA 一体化刷机工具（Windows / macOS / Linux GUI）。

仅依赖 Python 3 标准库（Tkinter + socket），可使用 PyInstaller 打包为单文件 exe：
  pyinstaller --onefile --windowed --name DaikinT3Pro-OTA stock_ota_gui.py
"""
import hashlib
import queue
import re
import socket
import struct
import sys
import threading
import time
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, scrolledtext, ttk


def app_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


def recv_exact(sock: socket.socket, count: int) -> bytes:
    buf = bytearray()
    while len(buf) < count:
        part = sock.recv(count - len(buf))
        if not part:
            raise RuntimeError("设备提前断开了连接")
        buf.extend(part)
    return bytes(buf)


def check_image(path: Path) -> tuple[bytes, str]:
    data = path.read_bytes()
    if not (24 <= len(data) <= 0x180000 and data[0] == 0xE9 and data[12:14] == b"\x00\x00"):
        raise ValueError("不是有效的经典 ESP32 应用镜像（需 0xE9 头且 ≤ 1.5 MiB，非 factory.bin）")
    if data[-3:] == b"End" and len(data) % 1024 == 3:
        raise ValueError("镜像末尾与协议结束符冲突，请重新编译")
    return data, hashlib.sha256(data).hexdigest()


class StockOTAClient:
    def __init__(self, host: str, log, progress):
        self.host = host
        self.log = log
        self.progress = progress

    def _connect(self) -> socket.socket:
        s = socket.create_connection((self.host, 8555), timeout=4)
        s.settimeout(15)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return s

    def probe_version(self, version: str) -> bool:
        with self._connect() as s:
            s.sendall(b"Kit2 Version Up")
            if recv_exact(s, 4) != b"Okey":
                raise RuntimeError("设备未返回 Okey（OTA 服务未就绪，请重新按 RESET 三连按）")
            s.sendall(version.encode("ascii"))
            reply = bytearray()
            while len(reply) < 4:
                part = s.recv(4 - len(reply))
                if not part:
                    if reply == b"No":
                        return False
                    raise RuntimeError(f"版本应答不完整: {bytes(reply)!r}")
                reply.extend(part)
                if reply == b"ToDo":
                    return True
                if not any(x.startswith(reply) for x in (b"No", b"ToDo")):
                    raise RuntimeError(f"未知版本应答: {bytes(reply)!r}")
            return False

    def sniff(self) -> str | None:
        self.log(f"正在嗅探 {self.host}:8555 ...")
        try:
            with self._connect():
                self.log("● TCP 8555 端口在线，开始无损探测版本标签（不发送固件）...")
        except Exception as e:
            raise RuntimeError(f"无法连接 {self.host}:8555（{e}）。请确认已连 daikin! 热点并按 RESET 三连按。")

        for start, end in ((10, 40), (41, 80)):
            for n in range(start, end + 1):
                ver = f"SV.02.00.01.{n:02d}"
                self.log(f"  测试 {ver} ...")
                if self.probe_version(ver):
                    self.log(f"● 设备接受标签：{ver}（推测当前版本低于此标签）")
                    return ver
                time.sleep(0.15)
        raise RuntimeError("未探测到可接受版本标签")

    def upload(self, image: bytes, version: str) -> None:
        self.log(f"开始刷写 {len(image)} 字节固件（标签 {version}），请勿断电...")
        with self._connect() as s:
            s.sendall(b"Kit2 Version Up")
            if recv_exact(s, 4) != b"Okey":
                raise RuntimeError("握手失败")
            s.sendall(version.encode("ascii"))
            if recv_exact(s, 4) != b"ToDo":
                raise RuntimeError("版本标签被拒绝")

            acked = 0
            for offset in range(0, len(image), 1024):
                chunk = image[offset:offset + 1024]
                s.sendall(chunk)
                got = 0
                while got < len(chunk):
                    length, = struct.unpack("<I", recv_exact(s, 4))
                    if not 0 < length <= len(chunk) - got:
                        raise RuntimeError(f"偏移 {offset} 处收到非法 ACK: {length}")
                    got += length
                acked += got
                self.progress(acked * 100 // len(image), f"已发送 {acked}/{len(image)} 字节")

            total = sum(image) & 0xFFFFFFFF
            while total > 255:
                total = (total & 255) + (total >> 8)
            checksum = (~total) & 255
            s.sendall(b"End")
            time.sleep(3)
            s.sendall(bytes([checksum]))
            reply = recv_exact(s, 2)
            if reply != b"OK":
                raise RuntimeError(f"设备拒绝刷写: {reply!r}")
        self.progress(100, "刷写成功！设备正在重启")
        self.log("✅ 刷写成功！设备正在重启进入新固件（MJWSD07MMC）。")


class App(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("大金 T3 Pro · 原厂免拆机刷机工具")
        self.geometry("760x540")
        self.minsize(680, 480)

        self.q: queue.Queue = queue.Queue()
        self.image_data: bytes | None = None
        self.image_sha = ""
        self.accepted_label: str | None = None
        self.busy = False

        self._build_ui()
        self._auto_load_default()
        self.after(80, self._poll_queue)

    def _build_ui(self):
        pad = {"padx": 12, "pady": 6}

        # 设备区
        dev = ttk.LabelFrame(self, text="1. 设备状态（请连接 daikin! 热点并按 RESET 三连按）")
        dev.pack(fill="x", **pad)
        ttk.Label(dev, text="设备 IP:").grid(row=0, column=0, sticky="w", padx=8, pady=8)
        self.host_var = tk.StringVar(value="192.168.4.1")
        ttk.Entry(dev, textvariable=self.host_var, width=16).grid(row=0, column=1, sticky="w")
        self.btn_sniff = ttk.Button(dev, text="嗅探 8555 / 探测版本", command=self.on_sniff)
        self.btn_sniff.grid(row=0, column=2, padx=10)
        self.lbl_dev = ttk.Label(dev, text="● 未检测", foreground="#888")
        self.lbl_dev.grid(row=0, column=3, sticky="w", padx=8)
        self.lbl_ver = ttk.Label(dev, text="可接受标签：--")
        self.lbl_ver.grid(row=1, column=0, columnspan=4, sticky="w", padx=8, pady=(0, 8))

        # 固件区
        fw = ttk.LabelFrame(self, text="2. 选择固件 (.bin)")
        fw.pack(fill="x", **pad)
        self.fw_var = tk.StringVar()
        ttk.Entry(fw, textvariable=self.fw_var).grid(row=0, column=0, sticky="ew", padx=8, pady=8)
        ttk.Button(fw, text="浏览…", command=self.on_browse).grid(row=0, column=1, padx=8)
        fw.columnconfigure(0, weight=1)
        self.lbl_fw = ttk.Label(fw, text="未加载固件", foreground="#666")
        self.lbl_fw.grid(row=1, column=0, columnspan=2, sticky="w", padx=8, pady=(0, 8))

        # 刷机区
        act = ttk.Frame(self)
        act.pack(fill="x", **pad)
        self.btn_flash = ttk.Button(act, text="开始刷机", command=self.on_flash)
        self.btn_flash.pack(side="left")
        self.progress = ttk.Progressbar(act, length=300, mode="determinate")
        self.progress.pack(side="left", padx=12, fill="x", expand=True)
        self.lbl_pct = ttk.Label(act, text="0%")
        self.lbl_pct.pack(side="left")

        # 日志区
        self.txt = scrolledtext.ScrolledText(self, state="disabled", font=("Menlo", 11))
        self.txt.pack(fill="both", expand=True, padx=12, pady=(0, 12))

    def _auto_load_default(self):
        # 优先使用可执行文件同目录的外置固件（便于用户替换），否则使用打包内置固件
        external = app_dir() / "t3pro_adv.bin"
        bundled = Path(getattr(sys, "_MEIPASS", app_dir())) / "t3pro_adv.bin"
        for candidate in (external, bundled):
            if candidate.exists():
                self.load_firmware(candidate)
                break

    def load_firmware(self, path: Path):
        try:
            data, sha = check_image(path)
            self.image_data, self.image_sha = data, sha
            self.fw_var.set(str(path))
            self.lbl_fw.config(text=f"大小 {len(data)} 字节 | SHA256 {sha[:16]}…", foreground="#2a7")
            self.log(f"已加载固件：{path.name}（{len(data)} 字节）")
        except Exception as e:
            self.image_data = None
            messagebox.showerror("固件无效", str(e))

    def on_browse(self):
        p = filedialog.askopenfilename(filetypes=[("ESP32 Firmware", "*.bin"), ("All files", "*.*")])
        if p:
            self.load_firmware(Path(p))

    def log(self, msg: str):
        self.q.put(("log", msg))

    def set_progress(self, pct: int, msg: str = ""):
        self.q.put(("progress", (pct, msg)))

    def _poll_queue(self):
        try:
            while True:
                kind, val = self.q.get_nowait()
                if kind == "log":
                    self.txt.config(state="normal")
                    self.txt.insert("end", val + "\n")
                    self.txt.see("end")
                    self.txt.config(state="disabled")
                elif kind == "progress":
                    pct, msg = val
                    self.progress["value"] = pct
                    self.lbl_pct.config(text=f"{pct}%")
                    if msg:
                        self.log(msg)
                elif kind == "sniff_done":
                    self.accepted_label = val
                    self.lbl_dev.config(text="● 8555 在线", foreground="#2a7")
                    self.lbl_ver.config(text=f"可接受标签：{val}" if val else "可接受标签：未找到")
                elif kind == "error":
                    messagebox.showerror("错误", val)
                elif kind == "idle":
                    self.busy = False
                    self.btn_sniff.config(state="normal")
                    self.btn_flash.config(state="normal")
        except queue.Empty:
            pass
        self.after(80, self._poll_queue)

    def on_sniff(self):
        if self.busy:
            return
        self.busy = True
        self.btn_sniff.config(state="disabled")
        self.btn_flash.config(state="disabled")
        host = self.host_var.get().strip()

        def work():
            try:
                client = StockOTAClient(host, self.log, self.set_progress)
                label = client.sniff()
                self.q.put(("sniff_done", label))
            except Exception as e:
                self.q.put(("sniff_done", None))
                self.q.put(("error", str(e)))
            finally:
                self.q.put(("idle", None))

        threading.Thread(target=work, daemon=True).start()

    def on_flash(self):
        if self.busy:
            return
        if not self.image_data:
            messagebox.showwarning("提示", "请先选择有效的固件文件")
            return
        if not messagebox.askyesno("确认刷机", "刷机期间请保持设备供电，约 30~60 秒。确定开始吗？"):
            return
        self.busy = True
        self.btn_sniff.config(state="disabled")
        self.btn_flash.config(state="disabled")
        self.progress["value"] = 0
        host = self.host_var.get().strip()
        image = self.image_data

        def work():
            try:
                client = StockOTAClient(host, self.log, self.set_progress)
                label = self.accepted_label
                if not label:
                    label = client.sniff()
                    self.q.put(("sniff_done", label))
                client.upload(image, label)
            except Exception as e:
                self.log(f"❌ 失败：{e}")
                self.q.put(("error", str(e)))
            finally:
                self.q.put(("idle", None))

        threading.Thread(target=work, daemon=True).start()


if __name__ == "__main__":
    App().mainloop()
