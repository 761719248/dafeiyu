@ECHO off
set DSH_HOME=E:\dsh-home\.dsh
set TMP=E:\dsh-home\tmp
set TEMP=E:\dsh-home\tmp
set TMPDIR=E:\dsh-home\tmp
set LOCALAPPDATA=E:\dsh-home\electron-cache
cd /d E:\dsh-home
set "NODE_EXE=C:\Users\Administrator\.workbuddy\binaries\node\versions\22.23.4-6\node.exe"
if not exist "%NODE_EXE%" set "NODE_EXE=node"
start "" "%NODE_EXE%" "E:\dsh-home\.dsh\profiles\web\node_modules\dsh-pet\lib\standalone.js"
exit