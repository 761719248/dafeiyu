@ECHO off
set DSH_HOME=E:\dsh-home\.dsh
set TMP=E:\dsh-home\tmp
set TEMP=E:\dsh-home\tmp
set TMPDIR=E:\dsh-home\tmp
set LOCALAPPDATA=E:\dsh-home\electron-cache
cd /d E:\dsh-home
start "" "C:\Users\Administrator\.workbuddy\binaries\node\versions\22.23.4-6\node.exe" "E:\dsh-home\.dsh\profiles\web\node_modules\dsh-pet\lib\standalone.js"
exit
