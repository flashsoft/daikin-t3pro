#!/usr/bin/env python3
"""Daikin T3 Pro 原厂免拆机 OTA 一体化刷机工具（Windows / macOS GUI）。"""
import queue
import sys
import threading
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, scrolledtext, ttk

from ota_core import StockOTAClient, check_image


def app_dir() -> Path:
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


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
