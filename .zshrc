#!/usr/bin/env zsh
# =============================================================================
# Zsh 配置: antidote + powerlevel10k + fzf + zoxide
# =============================================================================

# ---------------------------------------------------------------------------
# p10k 即时提示符 (必须在最顶部)
# ---------------------------------------------------------------------------
if [[ -r "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh" ]]; then
  source "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh"
fi

# ---------------------------------------------------------------------------
# 基础环境变量
# ---------------------------------------------------------------------------
export LANG="en_US.UTF-8"
export LC_ALL="en_US.UTF-8"
export LESSHISTFILE=/dev/null
export HOMEBREW_NO_AUTO_UPDATE=true

# Homebrew (内联，避免每次启动调用 brew shellenv 子进程)
export HOMEBREW_PREFIX="/opt/homebrew"
export HOMEBREW_CELLAR="/opt/homebrew/Cellar"
export HOMEBREW_REPOSITORY="/opt/homebrew"
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$PATH"
fpath[1,0]="/opt/homebrew/share/zsh/site-functions"
[ -z "${MANPATH-}" ] || export MANPATH=":${MANPATH#:}"
export INFOPATH="/opt/homebrew/share/info:${INFOPATH:-}"

# ADB 服务端由 Hammerspoon（adb_server.lua）唯一持有，因为它有「本地网络」权限。
# 终端只连那个本机套接字，不自己起服务端，否则连不上局域网设备。
export ADB_SERVER_SOCKET="localfilesystem:$HOME/.android/adb-shared.sock"

# ---------------------------------------------------------------------------
# Zsh Completion
# ---------------------------------------------------------------------------
# 如果 compdef 未定义（Antidote 可能已加载），则初始化补全系统
if ! (( $+functions[compdef] )); then
  autoload -Uz compinit
  compinit -C  # -C 跳过过期检查，更快
fi

# Cloudflare CLI 补全（cf 自己生成，脚本首行是 #compdef，必须在 compinit 之后 source）
if [[ -r "$HOME/Library/Preferences/cloudflare/completions/cf.zsh" ]]; then
  source "$HOME/Library/Preferences/cloudflare/completions/cf.zsh"
fi

# ---------------------------------------------------------------------------
# Antidote 插件管理器（brew 安装：brew install antidote）
#   已装 → 直接用；没装但 brew 在 → 自动装一次（每个配置只试一次）；
#   连 brew 都没有 → 静默跳过，不提示、不干活。
# 插件清单 ~/.zsh_plugins.txt；静态加载脚本 ~/.zsh_plugins.zsh（已 gitignore，
# 清单改动后自动重新生成，正常启动不跑 antidote 逻辑）。
# ---------------------------------------------------------------------------
_zsh_antidote_load() {
  local f=/opt/homebrew/opt/antidote/share/antidote/antidote.zsh
  local tok=~/.cache/antidote-brew-install.tried
  [[ -r $f ]] && { source $f; return 0 }

  # 没装：只有「交互式 + 有 brew」才处理，否则静默返回
  [[ -o interactive ]] || return 1
  (( $+commands[brew] )) || return 1

  if [[ ! -f $tok ]]; then
    mkdir -p ${tok:h} && : >$tok
    print -u2 "antidote 未安装，正在执行 brew install antidote …"
    if brew install antidote >/dev/null 2>&1 && [[ -r $f ]]; then
      source $f
      print -u2 "antidote 安装完成"
      return 0
    fi
  fi
  print -u2 "antidote 未安装，p10k 主题与插件不会加载。手动安装: brew install antidote"
  return 1
}

if _zsh_antidote_load && [[ -f ~/.zsh_plugins.txt ]]; then
  if [[ ! -s ~/.zsh_plugins.zsh || ~/.zsh_plugins.txt -nt ~/.zsh_plugins.zsh ]]; then
    if antidote bundle <~/.zsh_plugins.txt >|~/.zsh_plugins.zsh.tmp 2>/dev/null; then
      mv -f ~/.zsh_plugins.zsh.tmp ~/.zsh_plugins.zsh
    else
      rm -f ~/.zsh_plugins.zsh.tmp
      print -u2 "antidote bundle 失败（多半是拉插件需要网络）：cd ~ && antidote bundle < ~/.zsh_plugins.txt > ~/.zsh_plugins.zsh"
    fi
  fi
  [[ -s ~/.zsh_plugins.zsh ]] && source ~/.zsh_plugins.zsh
fi
unfunction _zsh_antidote_load

# ---------------------------------------------------------------------------
# Powerlevel10k 配置 (在 antidote 加载之后)
# ---------------------------------------------------------------------------
[[ ! -f ~/.p10k.zsh ]] || source ~/.p10k.zsh

# ---------------------------------------------------------------------------
# Zsh 历史配置
# ---------------------------------------------------------------------------
HISTFILE=~/.zsh_history
HISTSIZE=100000
SAVEHIST=100000

setopt HIST_IGNORE_ALL_DUPS
setopt HIST_SAVE_NO_DUPS
setopt HIST_IGNORE_SPACE
setopt HIST_REDUCE_BLANKS
setopt SHARE_HISTORY
setopt INC_APPEND_HISTORY
setopt EXTENDED_HISTORY
setopt AUTO_CD
setopt CORRECT
setopt NO_BEEP

# ---------------------------------------------------------------------------
# Zsh 行为配置
# ---------------------------------------------------------------------------
WORDCHARS=${WORDCHARS//\//}    # 从 WORDCHARS 中移除 /，使 Ctrl+W 删除单词时在 / 处停止
export PROMPT_EOL_MARK=""       # 关闭 zsh 的自动 % 分割

bindkey -e

# 历史子串搜索按键绑定
zmodload -F zsh/terminfo +p:terminfo
bindkey '^[[1;5C' forward-word
bindkey '^[[1;5D' backward-word
bindkey '^[[A' history-substring-search-up
bindkey '^[[B' history-substring-search-down
bindkey '^P' history-substring-search-up
bindkey '^N' history-substring-search-down

# 自动建议颜色
ZSH_AUTOSUGGEST_HIGHLIGHT_STYLE='fg=242'

# ---------------------------------------------------------------------------
# Zoxide (智能目录跳转)
# ---------------------------------------------------------------------------
if command -v zoxide >/dev/null 2>&1; then
  eval "$(zoxide init zsh)"
fi

# ---------------------------------------------------------------------------
# FZF 配置
# ---------------------------------------------------------------------------
if command -v fzf >/dev/null 2>&1; then
  source <(fzf --zsh)
fi

export FZF_DEFAULT_OPTS="--height 40% --layout=reverse --border"

# ---------------------------------------------------------------------------
# 别名
# ---------------------------------------------------------------------------
alias rm='rm -i'
alias cp='cp -i'
alias mv='mv -i'
alias la='ls -alh'
alias l='ls -alh'
alias ll='ls -lh'
alias lh='ls -lh'
alias grep='grep --color=auto'
alias cl='clear && clear && clear'
alias vi='vim'
alias d='diff -u --color=auto'
alias python='python3'
alias p='pi'

# 终端看 Markdown：glow 会自动猜主题，用 -p 走 pager 以便上下翻页
# 用法：md README.md / md -s dark README.md（强制深色）
alias md='glow -p -w "$COLUMNS"'

# Git 别名
alias ga='git add'
alias gp='git push'
alias gl='git pull'
alias gs='git status'
alias gr='git restore'
alias gd='git diff --word-diff'
alias gb='git branch'
alias gbr='git branch -r'
alias gba='git branch -a --sort=-committerdate'
alias gco='git checkout'
alias gsh='git show'
alias gsn='git show --name-only'
alias gsd='git show -p'
alias gcb='git checkout -b'
alias glo='git log --oneline --decorate --graph | head -50'
alias gls='git log --stat | head -50'

# 浏览器别名
alias he='open -na "Helium" --args --ignore-certificate-errors --ignore-urlfetcher-cert-requests --remote-debugging-port=9222'

# ---------------------------------------------------------------------------
# 函数
# ---------------------------------------------------------------------------

# 历史查看
alias h='fc -l -t "%Y-%m-%d %H:%M:%S" -d'
hg() {
  fc -l -t "%Y-%m-%d %H:%M:%S" -d 0 \
    | grep -- "$@" \
    | sed 's/^[[:space:]]*[0-9]\+[[:space:]]*//' \
    | sed 's/\\n//g'  # 过滤掉回车转义符
}

# Base64 解码
j() {
  if [ -z "$1" ]; then
    echo "Usage: j <base64_string>"
    return 1
  fi
  echo "$1" | base64 --decode
}

# Git commit（无参数则交互输入）
gc() {
  if [ -z "$1" ]; then
    read -r "commit_msg?Please enter a commit message: "
    git commit -m "$commit_msg"
  else
    git commit -m "$1"
  fi
}

# 模糊查找文件（路径子串匹配，实时遍历，适合记得“路径片段”的场景）
# 用法: ff [目录] 关键词...   目录可省略，默认当前目录
# 多个关键词对整条路径做大小写不敏感的子串匹配（全部命中才输出）；无关键词则列出全部
# 依赖: fd（列文件，自动跳 .gitignore）+ rg（过滤）；默认跳过依赖/构建/系统缓存目录
ff() {
  local dir="$PWD"
  if [ $# -gt 0 ] && [ -d "$1" ]; then
    dir="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
    shift
  fi

  local -a ex=(--exclude node_modules --exclude .git --exclude Library
               --exclude .cache --exclude dist --exclude build
               --exclude .venv --exclude __pycache__ --exclude target)

  # 无关键词：只列文件，交给 fd 的忽略规则
  if [ $# -eq 0 ]; then
    fd -H -t f . "$dir" "${ex[@]}"
    return
  fi

  # 多关键词：每个关键词转义后拼成 .*a.*b.*，rg 一次过滤（全部命中才输出）
  local pat=""
  for kw in "$@"; do
    pat+="${kw//\//\\/}.*"
  done
  fd -H -t f . "$dir" "${ex[@]}" 2>/dev/null | rg -i -- "${pat%.*}"
}

# 快速查找：走 macOS Spotlight 索引，毫秒级，但只匹配“文件名”（不含路径）
# 用法: fff [-d 天数] [目录] 关键词   例: fff helium / fff -d 30 helium / fff ~/Documents 告警
# 需要索引已开启；查不到就先跑一次: sudo mdutil -i on /
fff() {
  local days="" within=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -d) days="$2"; shift 2 ;;
      *) break ;;
    esac
  done

  local dir=""
  if [ $# -gt 1 ] && [ -d "$1" ]; then
    dir="$1"; shift
  fi

  [ -n "$1" ] || { print -r -- "用法: fff [-d 天数] [目录] 关键词" >&2; return 1 }

  [ -n "$days" ] && within=" && kMDItemFSContentChangeDate >= \$time.today(-${days})"
  local q="kMDItemFSName == '*$1*'c${within}"

  if [ -n "$dir" ]; then
    mdfind -onlyin "$dir" "$q"
  else
    mdfind "$q"
  fi
}

# 把文件/文件夹加入「当前仓库」的 .gitignore（从仓库根精确匹配）
# 用法: ig path/to/file ...   必须在 git 仓库内
#
# 本函数只动当前仓库的 .gitignore，写入 /开头的仓库相对路径。
# 全局忽略在 ~/.config/git/ignore（软链接到 dotfiles/config/git/ignore），
# 其中的规则会作用于所有仓库，只应放确实需要全局忽略的类型。
ig() {
  if [ $# -eq 0 ]; then
    print -r -- "用法: ig <文件/文件夹> ..." >&2
    return 1
  fi

  # 定位当前仓库根（git rev-parse 从子目录也能找到）
  local root
  root="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    print -r -- "ig: 不在 git 仓库内" >&2
    return 1
  }
  root="$(cd "$root" && pwd -P)" || return 1
  local ignores="$root/.gitignore"
  local item abs rel pattern failed=0

  for item in "$@"; do
    # 转成相对仓库根的路径
    if [ -d "$item" ]; then
      abs="$(cd "$item" 2>/dev/null && pwd -P)"
    elif [ -e "$item" ] || [ -L "$item" ]; then
      abs="$(cd "$(dirname "$item")" 2>/dev/null && pwd -P)/$(basename "$item")"
    else
      print -r -- "ig: 不存在: $item" >&2
      failed=1
      continue
    fi
    case "$abs" in
      "$root"/*) rel="${abs#$root/}" ;;
      *) print -r -- "ig: 不属于当前仓库: $item" >&2; failed=1; continue ;;
    esac
    if [[ "$rel" == *$'\n'* ]]; then
      print -r -- "ig: 文件名含换行，无法写入 .gitignore: $item" >&2
      failed=1
      continue
    fi
    # / 锚定仓库根；文件名中的 glob 字符按字面匹配。
    pattern="/$(print -rn -- "$rel" | sed 's/[][?*\\]/\\&/g; s/ /\\ /g')"
    [ -f "$ignores" ] || touch "$ignores"

    if grep -qxF -- "$pattern" "$ignores"; then
      print -r -- "already ignored: $rel"
    else
      print -r -- "$pattern" >> "$ignores"
      print -r -- "ignored: $rel"
    fi
  done
  return "$failed"
}

# ---------------------------------------------------------------------------
# 开发环境
# ---------------------------------------------------------------------------

# Go（brew 装的官方工具链，不设 GOPATH/PATH，走默认配置）
# export GOPROXY=https://proxy.golang.org,direct
# export GOPATH=$HOME/go
# export PATH="$GOPATH/bin:$PATH"

# Python
export PATH="$HOME/Library/Python/3.9/bin:$PATH"

# Tailscale CLI
# 官方 App 里的可执行文件叫 Tailscale（大写 T）。APFS 大小写不敏感，小写也能解析，
# 但 zsh 的 correct 会按字面比对、提示“是否要改成 Tailscale”。加别名彻底消除提示。
if [[ -d /Applications/Tailscale.app/Contents/MacOS ]]; then
  export PATH="/Applications/Tailscale.app/Contents/MacOS:$PATH"
  alias tailscale='/Applications/Tailscale.app/Contents/MacOS/tailscale'
fi

# 其他 PATH
export PATH="$HOME/.local/bin:$PATH"

# ggcm (python 脚本)
alias ggcm='python3 /usr/local/bin/ggcm'

# ---------------------------------------------------------------------------
# VS Code Shell 集成
# ---------------------------------------------------------------------------
# VS Code shell integration 已禁用 — 它会拖慢 p10k 异步 VCS 重绘约 800ms+
# if [[ "$TERM_PROGRAM" == "vscode" ]]; then
#   . "/Applications/Visual Studio Code.app/.../shellIntegration-rc.zsh"
# fi

# ---------------------------------------------------------------------------
# 本地 web 服务统一管理（piweb = pi-web，amgr = agent-manager）
#   <name>           确保在跑并给出地址（幂等，只输出 URL → open $(piweb)）
#   <name> start     启动（可跟参数）
#   <name> stop|restart|status|logs
# 环境变量: PI_WEB_PORT(30141)、PI_WEB_HOSTNAME(默认 0.0.0.0 局域网可访问)、
#           PI_WEB_PASSWORD(密码存在 ~/.pi/pi-web.password，不入 git)
# 局域网访问 http://<本机 IP>:30141 ，会要求密码登录。(明文 HTTP，仅限可信局域网)
# ---------------------------------------------------------------------------
# 端口判活必须带 -sTCP:LISTEN，否则浏览器/客户端连上该端口的进程也会被匹配到
_ws_pid() { lsof -ti "tcp:$1" -sTCP:LISTEN 2>/dev/null | head -1 }
_ws_lan() { ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null }

# _wsvc <名字> <端口> <日志> <pid文件> [start|stop|restart|status|logs] <启动命令...>
_wsvc() {
  local n=$1 p=$2 l=$3 f=$4; shift 4
  local pid=$(_ws_pid $p)
  case ${1:-start} in
    status)  if [[ -n $pid ]]; then
               echo "$n 运行中 (pid $pid, http://127.0.0.1:$p)"
               local lan=$(_ws_lan)
               if [[ -n $lan ]] && lsof -nP -iTCP:$p -sTCP:LISTEN 2>/dev/null | grep -qF "*:$p"; then
                 echo "  局域网: http://$lan:$p"
               fi
             else echo "$n 未运行"; fi ;;
    logs)    tail -n 50 "$l" ;;
    stop)    if [[ -n $pid ]]; then
               echo "Stopping $n (pid $pid)..."; kill $pid 2>/dev/null
               for _ in {1..10}; do kill -0 $pid 2>/dev/null || break; sleep 0.3; done
               kill -9 $pid 2>/dev/null
             else echo "$n 本来就没在跑。"; fi
             rm -f "$f" ;;
    restart) shift; _wsvc "$n" "$p" "$l" "$f" stop && _wsvc "$n" "$p" "$l" "$f" start "$@" ;;
    *)       shift
             if [[ -n $pid ]]; then echo "http://127.0.0.1:$p"; return 0; fi
             mkdir -p "${l:h}" "${f:h}"
             # 子 shell + nohup 双重脱离：关终端窗口也不带跑
             ( nohup "$@" >"$l" 2>&1 & echo $! >"$f" )
             local child=$(cat "$f" 2>/dev/null)
             for _ in {1..40}; do
               pid=$(_ws_pid $p)
               if [[ -n $pid ]]; then echo "$pid" >"$f"; echo "http://127.0.0.1:$p"; return 0; fi
               kill -0 "$child" 2>/dev/null || break   # 子进程自己退了就别干等 20 秒
               sleep 0.5
             done
             echo "$n 启动失败，日志：$l" >&2; tail -20 "$l" >&2; return 1 ;;
  esac
}

# 只补缺失的 Pi Web HTTPS 入口，保留其他服务和已有的 443 配置。
_piweb_serve() {
  local target="http://127.0.0.1:$1" domain=$2 state
  state=$(tailscale serve status --json | python3 -c '
import json, sys
cfg = json.load(sys.stdin) or {}
host = sys.argv[1] + ":443"
web = (cfg.get("Web") or {}).get(host) or {}
root = (web.get("Handlers") or {}).get("/") or {}
tcp = (cfg.get("TCP") or {}).get("443")
if (cfg.get("AllowFunnel") or {}).get(host):
    print("conflict")
elif tcp and tcp.get("HTTPS") and root.get("Proxy") == sys.argv[2]:
    print("ready")
elif tcp or web:
    print("conflict")
else:
    print("missing")
' "$domain" "$target") || { echo "无法读取 Tailscale Serve 配置，已跳过。" >&2; return 1; }
  case $state in
    ready) return 0 ;;
    missing) tailscale serve --bg --https=443 "$target" >/dev/null ;;
    *) echo "Tailscale 443 已有其他配置，未覆盖。" >&2; return 1 ;;
  esac
}

# 日志/PID 一律放 ~/.pi（logs/ + run/），不往家目录拉屎
# 默认绑 0.0.0.0（局域网可访问），密码从 ~/.pi/pi-web.password 读，必须有。
# Tailscale Serve 的域名自动加入白名单；额外域名用 PI_WEB_ALLOWED_HOSTS 指定。
# 只给本机用: PI_WEB_HOSTNAME=127.0.0.1 piweb restart
piweb() { local p=${PI_WEB_PORT:-30141}
  local pw=${PI_WEB_PASSWORD:-$(cat ~/.pi/pi-web.password 2>/dev/null)}
  [[ -n $pw ]] || { echo "缺少密码：~/.pi/pi-web.password" >&2; return 1; }
  local hosts=${PI_WEB_ALLOWED_HOSTS:-} ts_host
  if command -v tailscale >/dev/null 2>&1; then
    ts_host=$(tailscale status --json 2>/dev/null | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("Self", {}).get("DNSName", "").rstrip("."))
except (ValueError, AttributeError):
    pass
' 2>/dev/null)
    [[ -n $ts_host ]] && hosts="${hosts:+$hosts,}$ts_host"
  fi
  _wsvc pi-web "$p" ~/.pi/logs/pi-web.log ~/.pi/run/pi-web.pid "${1:-start}" \
    env "PI_WEB_IDLE_TIMEOUT_MS=${PI_WEB_IDLE_TIMEOUT_MS:-0}" \
        "PI_WEB_HOSTNAME=${PI_WEB_HOSTNAME:-0.0.0.0}" \
        "PI_WEB_PASSWORD=$pw" \
        "PI_WEB_ALLOWED_HOSTS=$hosts" \
        pi-web --no-open "${@:2}" || return $?

  case ${1:-start} in
    start|restart|open)
      [[ ${PI_WEB_HOSTNAME:-0.0.0.0} == 0.0.0.0 ]] || return 0
      [[ -n $ts_host ]] || { echo "未获取到 Tailscale 域名，已跳过 HTTPS 配置。" >&2; return 0; }
      local pid=$(_ws_pid "$p")
      if [[ -n $pid && $pid == "$(cat ~/.pi/run/pi-web.pid 2>/dev/null)" ]]; then
        _piweb_serve "$p" "$ts_host" || echo "Pi Web 已启动，请检查 Tailscale HTTPS 入口。" >&2
      else
        echo "无法确认 $p 上的进程是 Pi Web，已跳过 HTTPS 配置。" >&2
      fi ;;
  esac
}

# agent-manager（~/Documents/agent-manager）：端口写死在 server.js，不能改
# 用法同 piweb：amgr / amgr open / stop / restart / status / logs
# 注意：若按项目 README 装了 launchd 自启，就别再用本函数（会和 KeepAlive 抢端口）
amgr() { local p=9876 d=${AGENT_MANAGER_DIR:-$HOME/Documents/agent-manager}
  [[ -f $d/server.js ]] || { echo "找不到 $d/server.js" >&2; return 1; }
  local l=~/.agent-manager/service.log f=~/.agent-manager/service.pid
  if [[ $1 == open ]]; then
    local url=$(_wsvc agent-manager "$p" "$l" "$f" start node "$d/server.js") || return
    open "$url"; return
  fi
  _wsvc agent-manager "$p" "$l" "$f" "${1:-start}" node "$d/server.js" }

# meeting-transcript（~/Documents/meeting-transcript）：会议转录，端口 8787
# 用法同 piweb：mt / mt open / stop / restart / status / logs
# 只给本机用：转写正文是私人对话，server.py 既没有登录认证也只绑 127.0.0.1，
# 不要改成 0.0.0.0 或做端口转发把历史记录暴露到局域网。
mt() { local p=${MEETING_TRANSCRIPT_PORT:-8787} d=${MEETING_TRANSCRIPT_DIR:-$HOME/Documents/meeting-transcript}
  [[ -f $d/server.py ]] || { echo "找不到 $d/server.py" >&2; return 1; }
  local l=~/.pi/logs/meeting-transcript.log f=~/.pi/run/meeting-transcript.pid
  if [[ $1 == open ]]; then
    local url=$(_wsvc meeting-transcript "$p" "$l" "$f" start python3 -u "$d/server.py" --port "$p") || return
    open "$url"; return
  fi
  _wsvc meeting-transcript "$p" "$l" "$f" "${1:-start}" python3 -u "$d/server.py" --port "$p" }

# >>> tmux 保活: AIC (Codex) / AIP (pi) >>>
# 会话不存在则新建，已存在则恢复，SSH 断开后进程继续运行。

# 普通模式
alias aic='tmux new-session -A -s codex codex --dangerously-bypass-approvals-and-sandbox'
alias aip='tmux new-session -A -s pi pi'

# Control Mode
alias aicc='tmux -CC new-session -A -s codex codex --dangerously-bypass-approvals-and-sandbox'
alias aipcc='tmux -CC new-session -A -s pi pi'

# <<< tmux 保活: AIC (Codex) / AIP (pi) <<<
