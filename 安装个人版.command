#!/bin/zsh
set -u
cd "$(dirname "$0")" || exit 1

pause() {
  echo ""
  printf "按回车关闭窗口..."
  read -r
}

fail() {
  echo ""
  echo "✗ $1"
  pause
  exit 1
}

echo "== 声迹VoiceTrace 个人版安装 =="
echo ""

echo "1/3 运行离线测试（约2–5分钟）..."
./Next/test.command || fail "核心测试未通过，已停止安装。请把上面的错误发给我。"
./Next/test-workspace.command || fail "工作台测试未通过，已停止安装。请把上面的错误发给我。"

echo ""
echo "2/3 构建个人版..."
./Next/build.command personal || fail "构建失败，已停止安装。请把上面的错误发给我。"

appSource="outputs/VoiceTrace-0.14.0-personal/声迹VoiceTrace.app"
target="/Applications/声迹VoiceTrace.app"
[[ -d "$appSource" ]] || fail "没有找到构建产物：$appSource"

echo ""
echo "3/3 安装到 $target ..."
if pgrep -f "/Applications/声迹VoiceTrace.app/Contents/MacOS/VoiceTrace" >/dev/null 2>&1; then
  echo "正在退出已运行的个人版..."
  pkill -f "/Applications/声迹VoiceTrace.app/Contents/MacOS/VoiceTrace" || true
  sleep 1
fi

if [[ -w /Applications ]]; then
  rm -rf "$target" || fail "无法替换旧版本，请检查 /Applications 权限。"
  ditto --norsrc --noextattr "$appSource" "$target" || fail "复制应用失败，请检查磁盘空间和 /Applications 权限。"
else
  echo "需要管理员权限写入 /Applications，请输入当前 Mac 登录密码："
  sudo rm -rf "$target" || fail "无法替换旧版本。"
  sudo ditto --norsrc --noextattr "$appSource" "$target" || fail "复制应用失败。"
fi

xattr -cr "$target" >/dev/null 2>&1 || true
open "$target" || true

echo ""
echo "✓ 已安装并打开：$target"
echo "  会议资料库和 API Key 未改动。若系统再次询问麦克风权限，请允许。"
pause
