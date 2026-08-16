@echo off
cd /d "%~dp0"
if not exist ".venv\" (
    echo First run - setting up...
    python -m venv .venv || goto :nopython
    call .venv\Scripts\activate.bat
    python -m pip install --upgrade pip
    python -m pip install -r requirements.txt
) else (
    call .venv\Scripts\activate.bat
)
python server.py %*
pause
exit /b

:nopython
echo Python was not found. Install it from https://python.org and tick
echo "Add python.exe to PATH" during setup, then run this file again.
pause
