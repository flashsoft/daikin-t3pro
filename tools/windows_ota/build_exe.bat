@echo off
chcp 65001 >nul
title 打包 DaikinT3Pro-OTA.exe
cd /d "%~dp0"

where py >nul 2>nul
if %errorlevel%==0 (set "PY=py -3") else (set "PY=python")

echo [1/3] 安装 PyInstaller...
%PY% -m pip install -U pyinstaller
if %errorlevel% neq 0 (
    echo PyInstaller 安装失败，请检查网络或 Python 环境。
    pause
    exit /b 1
)

echo [2/3] 打包单文件 EXE...
%PY% -m PyInstaller --noconfirm --clean --onefile --windowed ^
    --name DaikinT3Pro-OTA ^
    --add-data "t3pro_adv.bin;." ^
    stock_ota_gui.py

echo [3/3] 复制固件到输出目录...
copy /y t3pro_adv.bin dist\t3pro_adv.bin >nul

echo.
echo 打包完成！可执行文件位于：dist\DaikinT3Pro-OTA.exe
pause
