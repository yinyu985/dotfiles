#!/bin/zsh
set -eu
cd "$HOME/Library/Application Support/Redmi27U/hdmi"
rm -f enabled
if [[ -f owned ]]; then
    ./bridge restore
fi
echo 'HDMI 音频隐藏已关闭。如设备没有重新出现，请重新连接 HDMI。'
