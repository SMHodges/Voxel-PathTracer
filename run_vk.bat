@echo off
cd /d "%~dp0"
if not exist "build\voxel_pt.exe" (
    powershell -ExecutionPolicy Bypass -File build.ps1
    if errorlevel 1 exit /b %errorlevel%
)
"build\voxel_pt.exe" --backend vk %*
