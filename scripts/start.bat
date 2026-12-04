@echo off
setlocal
set "ROOT=%~dp0.."
set "PY=%ROOT%\.venv\Scripts\python.exe"
set "SERVER=%ROOT%\src\local_vision_server.py"

if not exist "%PY%" (
  echo Python interpreter not found: %PY%
  echo Create the venv and install requirements.txt first.
  exit /b 1
)
if not exist "%SERVER%" (
  echo Server entry not found: %SERVER%
  exit /b 1
)

"%PY%" "%SERVER%" --host 127.0.0.1 --port 9090 %*
exit /b %ERRORLEVEL%
