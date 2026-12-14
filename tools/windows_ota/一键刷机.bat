@echo off
chcp 65001 >nul
title Daikin T3 Pro 原厂免拆机一键刷机
cd /d "%~dp0"

echo ============================================================
echo   大金空气传感器 (BRY88AB151K) - 原厂免拆机一键刷机工具
echo   仅依赖 Python 3 标准库，无需安装任何第三方库
echo ============================================================
echo.

REM 优先使用 Windows Python 启动器 py，其次使用 python
where py >nul 2>nul
if %errorlevel%==0 (
    set "PY=py -3"
) else (
    where python >nul 2>nul
    if %errorlevel%==0 (
        set "PY=python"
    ) else (
        echo [错误] 未检测到 Python 3！
        echo 请先安装 Python 3：https://www.python.org/downloads/windows/
        echo 安装时请勾选 "Add python.exe to PATH"。
        echo.
        pause
        exit /b 1
    )
)

if not exist "%~dp0t3pro_adv.bin" (
    echo [错误] 当前目录缺少固件文件 t3pro_adv.bin
    echo 请将编译好的 t3pro_adv.bin 放到本脚本同一目录后重试。
    echo.
    pause
    exit /b 1
)

%PY% "%~dp0auto_stock_ota.py" "%~dp0t3pro_adv.bin"
echo.
pause
