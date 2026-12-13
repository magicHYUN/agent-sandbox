@echo off
cd /d "%~dp0"
REM AS_TRUST_LOCAL=1 只用于本机自测：豁免 IP 封禁与每日注册名额。
REM 放到云上、或挂在 Nginx 反代后面时必须删掉这行，否则所有请求都来自 127.0.0.1，限流会失效。
set AS_TRUST_LOCAL=1
set AS_ADMIN_TOKEN=star-admin-2026
echo Starting StarField Agent Sandbox on http://127.0.0.1:8787
start "" http://127.0.0.1:8787/
python server.py
pause
