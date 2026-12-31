#!/bin/sh
# render-watchdog-plist.sh — 按 bundle id / 可执行名渲染进程守护 LaunchAgent plist。
#
# 用法：
#   Scripts/render-watchdog-plist.sh \
#       --bundle-id io.github.example.MyApp \
#       --executable MyApp \
#       --output Config/io.github.example.MyApp.watchdog.plist \
#       [--label io.github.example.MyApp.watchdog] \
#       [--env-key MYAPP_WATCHDOG_AGENT] \
#       [--env-value 1] \
#       [--throttle 10]
#
# 默认值与 AppWatchdog 的 WatchdogConfiguration 完全一致：
#   label            = <bundle-id>.watchdog
#   executable        = Contents/MacOS/<executable>（plist 的 BundleProgram）
#   env key           = bundle id 最后一段大写（非字母数字 → _）+ _WATCHDOG_AGENT
#   env value         = 1
#   ThrottleInterval  = 10
#   LimitLoadToSessionType = Aqua，ProcessType = Background，RunAtLoad = true，KeepAlive = true
#
# 宿主打完 plist 后把它拷进 <App>.app/Contents/Library/LaunchAgents/<label>.plist（在 codesign 之前）。
# 只依赖 POSIX sh + sed，兼容 macOS 自带 /bin/sh（bash 3.2 / dash / zsh 的 sh 模式）。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
template="${script_dir}/../Templates/watchdog.plist.template"

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

bundle_id=""
executable=""
output=""
label=""
env_key=""
env_value="1"
throttle="10"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --bundle-id) bundle_id="$2"; shift 2 ;;
        --executable) executable="$2"; shift 2 ;;
        --output) output="$2"; shift 2 ;;
        --label) label="$2"; shift 2 ;;
        --env-key) env_key="$2"; shift 2 ;;
        --env-value) env_value="$2"; shift 2 ;;
        --throttle) throttle="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *)
            echo "render-watchdog-plist.sh: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

fail() {
    echo "render-watchdog-plist.sh: $1" >&2
    exit 1
}

[ -n "$bundle_id" ] || fail "--bundle-id is required"
[ -n "$executable" ] || fail "--executable is required"
[ -n "$output" ] || fail "--output is required"
[ -f "$template" ] || fail "template not found: $template"

derive_env_key() {
    last="${1##*.}"
    printf '%s' "$last" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Za-z0-9]/_/g'
}

if [ -z "$label" ]; then
    label="${bundle_id}.watchdog"
fi
if [ -z "$env_key" ]; then
    derived=$(derive_env_key "$bundle_id")
    if [ -z "$derived" ] || [ "$(printf '%s' "$derived" | tr -d '_')" = "" ]; then
        derived="APPWATCHDOG"
    fi
    env_key="${derived}_WATCHDOG_AGENT"
fi

case "$throttle" in
    ''|*[!0-9]*) fail "--throttle must be a non-negative integer" ;;
esac
case "$env_value" in
    '') fail "--env-value must not be empty" ;;
esac

out_dir=$(dirname -- "$output")
mkdir -p "$out_dir"

# 占位符替换（用 | 作分隔符；值里不允许出现 | 与换行）。
sed \
    -e "s|@@LABEL@@|${label}|g" \
    -e "s|@@BUNDLE_PROGRAM@@|Contents/MacOS/${executable}|g" \
    -e "s|@@AGENT_ENV_KEY@@|${env_key}|g" \
    -e "s|@@AGENT_ENV_VALUE@@|${env_value}|g" \
    -e "s|@@THROTTLE_INTERVAL@@|${throttle}|g" \
    "$template" > "$output"

if grep -q '@@' "$output"; then
    fail "unsubstituted placeholder left in $output"
fi

echo "$output"
