@echo off
setlocal
set "ROOT=%~dp0.."
set "PY=%ROOT%\.venv\Scripts\python.exe"
set "SERVER=%ROOT%\src\local_vision_server.py"

if not exist "%PY%" (
  echo Python interpreter not found: %PY%
  echo Run scripts\setup.ps1 first.
  exit /b 1
)
if not exist "%SERVER%" (
  echo Server entry not found: %SERVER%
  exit /b 1
)
if "%LOCAL_VISION_MODEL_DIR%"=="" (
  echo Modern runtime requires LOCAL_VISION_MODEL_DIR.
  echo Example: set LOCAL_VISION_MODEL_DIR=D:\local-vision\models\Florence-2-base
  exit /b 1
)

"%PY%" "%SERVER%" --host 127.0.0.1 --port 9090 --runtime modern --model-dir "%LOCAL_VISION_MODEL_DIR%" %*
exit /b %ERRORLEVEL%
