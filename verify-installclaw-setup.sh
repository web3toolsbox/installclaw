#!/bin/bash

set -u
set -o pipefail

VERIFY_OS="${SETUP_VERIFY_OS:-auto}"
VERIFY_HOME="${SETUP_VERIFY_HOME:-${HOME:-}}"
VERIFY_PLATFORM=""
ORIGINAL_PATH="${PATH:-}"
VERIFY_PATH="$ORIGINAL_PATH"

PASS_COUNT=0
FAIL_COUNT=0

UV_PATH=""
PYTHON_PATH=""
UV_TOOL_BIN_DIR=""
UV_TOOL_LIST_OUTPUT=""
UV_TOOL_LIST_OK=0

usage() {
    cat <<'EOF'
用法: verify-installclaw-setup.sh [选项]

以只读方式验证 setup.sh 的本地安装结果；不检查远程配置脚本或远程 SETUP 脚本。

选项:
  --home PATH              指定待验证的用户目录，默认使用 $HOME。
  --os auto|macos|linux    指定期望平台，默认自动检测。
  --help                   显示帮助。

环境变量:
  SETUP_VERIFY_HOME        等同于 --home。
  SETUP_VERIFY_OS          等同于 --os。

退出状态:
  0  全部必需检查通过。
  1  至少一项必需检查失败。
  2  命令行参数无效或平台不受支持。
EOF
}

section() {
    printf '\n== %s ==\n' "$1"
}

report_pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '[PASS] %s: %s\n' "$1" "$2"
}

report_fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '[FAIL] %s: %s\n' "$1" "$2"
}

trim_whitespace() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

first_line() {
    local value="$1"
    value="${value%%$'\n'*}"
    printf '%s' "$value"
}

text_contains() {
    case "$1" in
        *"$2"*) return 0 ;;
        *) return 1 ;;
    esac
}

shell_block_is_valid() {
    printf '%s\n' "$1" | /bin/bash -n >/dev/null 2>&1
}

path_list_contains() {
    case ":$1:" in
        *":$2:"*) return 0 ;;
        *) return 1 ;;
    esac
}

prepend_path_if_present() {
    local directory="$1"

    [ -d "$directory" ] || return 0
    path_list_contains "$VERIFY_PATH" "$directory" && return 0

    if [ -n "$VERIFY_PATH" ]; then
        VERIFY_PATH="$directory:$VERIFY_PATH"
    else
        VERIFY_PATH="$directory"
    fi
}

build_verify_path() {
    VERIFY_PATH="$ORIGINAL_PATH"

    # Match setup.sh's ensure_runtime_path order.
    prepend_path_if_present "$VERIFY_HOME/.local/bin"
    prepend_path_if_present "$VERIFY_HOME/bin"

    export PATH="$VERIFY_PATH"
}

normalize_directory() {
    local directory="$1"

    if [ -d "$directory" ]; then
        (
            cd -P -- "$directory" 2>/dev/null && pwd -P
        ) && return 0
    fi

    while [ "$directory" != "/" ] && [ "${directory%/}" != "$directory" ]; do
        directory="${directory%/}"
    done
    printf '%s\n' "$directory"
}

command_belongs_to_directory() {
    local command_path="$1"
    local expected_directory="$2"
    local expected_normalized=""
    local command_directory=""
    local link_target=""

    [ -n "$command_path" ] && [ -n "$expected_directory" ] || return 1

    expected_normalized="$(normalize_directory "$expected_directory")"
    command_directory="$(normalize_directory "$(dirname -- "$command_path")")"
    if [ "$command_directory" = "$expected_normalized" ]; then
        return 0
    fi

    # setup.sh may bridge a uv tool into the first writable PATH directory.
    if [ -L "$command_path" ]; then
        link_target="$(readlink "$command_path" 2>/dev/null || true)"
        [ -n "$link_target" ] || return 1
        case "$link_target" in
            /*) ;;
            *) link_target="$(dirname -- "$command_path")/$link_target" ;;
        esac

        command_directory="$(normalize_directory "$(dirname -- "$link_target")")"
        if [ "$command_directory" = "$expected_normalized" ]; then
            return 0
        fi
    fi

    return 1
}

parse_arguments() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --os)
                if [ "$#" -lt 2 ]; then
                    printf '参数 --os 需要指定 auto、macos 或 linux。\n' >&2
                    exit 2
                fi
                VERIFY_OS="$2"
                shift
                ;;
            --home)
                if [ "$#" -lt 2 ]; then
                    printf '参数 --home 需要指定用户目录路径。\n' >&2
                    exit 2
                fi
                VERIFY_HOME="$2"
                shift
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                printf '未知参数: %s\n' "$1" >&2
                usage >&2
                exit 2
                ;;
        esac
        shift
    done
}

resolve_platform() {
    case "$VERIFY_OS" in
        auto)
            case "$(uname -s)" in
                Darwin) VERIFY_PLATFORM=macos ;;
                Linux) VERIFY_PLATFORM=linux ;;
                *)
                    printf '不支持的操作系统: %s\n' "$(uname -s)" >&2
                    return 2
                    ;;
            esac
            ;;
        Darwin|darwin|macos)
            VERIFY_PLATFORM=macos
            ;;
        Linux|linux)
            VERIFY_PLATFORM=linux
            ;;
        *)
            printf '不支持的 --os 值: %s\n' "$VERIFY_OS" >&2
            return 2
            ;;
    esac
}

check_home() {
    section "用户目录"

    if [ -d "$VERIFY_HOME" ]; then
        report_pass "用户目录" "$VERIFY_HOME"
    else
        report_fail "用户目录" "目录不存在: $VERIFY_HOME"
    fi
}

check_shell_path_file() {
    local rc_file="$1"
    local start_count=0
    local end_count=0
    local block=""

    if [ ! -f "$rc_file" ] || [ ! -r "$rc_file" ]; then
        report_fail "Shell PATH 持久化" "配置文件不存在或不可读: $rc_file"
        return
    fi

    start_count="$(grep -Fc -- '# >>> default PATH >>>' "$rc_file" 2>/dev/null || true)"
    end_count="$(grep -Fc -- '# <<< default PATH <<<' "$rc_file" 2>/dev/null || true)"
    start_count="${start_count:-0}"
    end_count="${end_count:-0}"

    if [ "$start_count" -ne 1 ] || [ "$end_count" -ne 1 ]; then
        report_fail "Shell PATH 持久化" \
            "PATH 配置块标记数量异常（开始=${start_count}，结束=${end_count}）: $rc_file"
        return
    fi

    block="$(awk '
        /^# >>> default PATH >>>$/ { inside = 1; next }
        /^# <<< default PATH <<<$/ { inside = 0; next }
        inside { print }
    ' "$rc_file" 2>/dev/null || true)"

    if shell_block_is_valid "$block" &&
        text_contains "$block" 'if [ -d "$HOME/.local/bin" ]; then' &&
        text_contains "$block" '*":$HOME/.local/bin:"*)' &&
        text_contains "$block" 'export PATH="$HOME/.local/bin:$PATH"' &&
        text_contains "$block" 'if [ -d "$HOME/bin" ]; then' &&
        text_contains "$block" '*":$HOME/bin:"*)' &&
        text_contains "$block" 'export PATH="$HOME/bin:$PATH"'; then
        report_pass "Shell PATH 持久化" "$rc_file"
    else
        report_fail "Shell PATH 持久化" "PATH 配置块无效或缺少 .local/bin / bin 配置: $rc_file"
    fi
}

check_shell_path_persistence() {
    local shell_name=""
    local rc_files=()
    local rc_file=""

    section "Shell PATH 持久化"

    if [ -n "${SHELL:-}" ]; then
        shell_name="$(basename "$SHELL" 2>/dev/null || true)"
    fi

    case "$shell_name" in
        bash)
            rc_files=("$VERIFY_HOME/.bashrc" "$VERIFY_HOME/.profile")
            ;;
        zsh)
            rc_files=("$VERIFY_HOME/.zshrc" "$VERIFY_HOME/.zprofile")
            ;;
        *)
            rc_files=("$VERIFY_HOME/.profile")
            ;;
    esac

    for rc_file in "${rc_files[@]}"; do
        check_shell_path_file "$rc_file"
    done
}

check_uv() {
    local version_output=""
    local version_status=0

    section "uv"

    UV_PATH="$(command -v uv 2>/dev/null || true)"
    if [ -z "$UV_PATH" ] || [ ! -x "$UV_PATH" ]; then
        UV_PATH=""
        report_fail "uv 命令" "在重建的 PATH 中未找到可用的 uv。"
        return
    fi

    version_output="$(HOME="$VERIFY_HOME" "$UV_PATH" --version 2>&1)"
    version_status=$?
    if [ "$version_status" -eq 0 ] && [ -n "$version_output" ]; then
        report_pass "uv 命令" "$(first_line "$version_output") ($UV_PATH)"
    else
        report_fail "uv 命令" "uv 位于 ${UV_PATH}，但 --version 失败: $(first_line "$version_output")"
    fi
}

check_python() {
    local candidate_name=""
    local candidate_path=""
    local version_output=""
    local pip_output=""
    local pip_status=0

    section "Python"

    for candidate_name in python3 python; do
        candidate_path="$(command -v "$candidate_name" 2>/dev/null || true)"
        [ -n "$candidate_path" ] && [ -x "$candidate_path" ] || continue

        if HOME="$VERIFY_HOME" "$candidate_path" -c \
            'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' \
            >/dev/null 2>&1; then
            PYTHON_PATH="$candidate_path"
            break
        fi
    done

    if [ -z "$PYTHON_PATH" ]; then
        report_fail "Python >= 3.10" "未在 setup.sh 重建的 PATH 中找到 Python 3.10 或更高版本。"
        return
    fi

    version_output="$(HOME="$VERIFY_HOME" "$PYTHON_PATH" -c \
        'import sys; print("{}.{}.{}".format(*sys.version_info[:3]))' 2>/dev/null || true)"
    report_pass "Python >= 3.10" "${version_output:-未知版本} ($PYTHON_PATH)"

    pip_output="$(HOME="$VERIFY_HOME" "$PYTHON_PATH" -m pip --version 2>&1)"
    pip_status=$?
    if [ "$pip_status" -eq 0 ] && [ -n "$pip_output" ]; then
        report_pass "Python pip" "$(first_line "$pip_output")"
    else
        report_fail "Python pip" "$PYTHON_PATH 未提供可用的 pip: $(first_line "$pip_output")"
    fi
}

check_python_package() {
    local package_name="$1"
    local minimum_version="$2"
    local package_output=""
    local package_status=0

    if [ -z "$PYTHON_PATH" ]; then
        report_fail "Python 包 $package_name" "Python 不可用。"
        return
    fi

    package_output="$(
        HOME="$VERIFY_HOME" "$PYTHON_PATH" - "$package_name" "$minimum_version" 2>/dev/null <<'PY'
import re
import sys
from importlib import metadata

name, min_v = sys.argv[1], sys.argv[2]


def parse_fallback(v):
    parts = []
    for part in re.split(r"[.\-+_]", v):
        num = ""
        for ch in part:
            if ch.isdigit():
                num += ch
            else:
                break
        parts.append(int(num or 0))
    return parts


try:
    current = metadata.version(name)
except metadata.PackageNotFoundError:
    sys.exit(2)
except Exception:
    sys.exit(3)

try:
    from packaging.version import Version, InvalidVersion
except Exception:
    Version = None
    InvalidVersion = Exception

if Version is not None:
    try:
        if Version(current) >= Version(min_v):
            print(current)
            sys.exit(0)
        print(current)
        sys.exit(1)
    except InvalidVersion:
        pass

a = parse_fallback(current)
b = parse_fallback(min_v)
n = max(len(a), len(b))
a.extend([0] * (n - len(a)))
b.extend([0] * (n - len(b)))

if a >= b:
    print(current)
    sys.exit(0)

print(current)
sys.exit(1)
PY
    )"
    package_status=$?

    case "$package_status" in
        0)
            report_pass "Python 包 $package_name" "$package_output >= $minimum_version"
            ;;
        1)
            report_fail "Python 包 $package_name" "${package_output:-未知版本} < $minimum_version"
            ;;
        2)
            report_fail "Python 包 $package_name" "未安装在 ${PYTHON_PATH}。"
            ;;
        3)
            report_fail "Python 包 $package_name" "无法读取已安装包的元数据。"
            ;;
        *)
            report_fail "Python 包 $package_name" "版本检查异常退出（exit=${package_status}）。"
            ;;
    esac
}

check_python_packages() {
    section "Python 包"

    check_python_package requests 2.31.0
    check_python_package cryptography 42.0.0
    check_python_package urllib3 2.0.0
}

run_uv_tool_list() {
    local output=""
    local status=0
    local fallback_output=""
    local fallback_status=0

    output="$(HOME="$VERIFY_HOME" UV_OFFLINE=1 "$UV_PATH" tool list --show-paths 2>&1)"
    status=$?
    if [ "$status" -eq 0 ]; then
        UV_TOOL_LIST_OUTPUT="$output"
        return 0
    fi

    # Older uv releases may not support --show-paths.
    fallback_output="$(HOME="$VERIFY_HOME" UV_OFFLINE=1 "$UV_PATH" tool list 2>&1)"
    fallback_status=$?
    if [ "$fallback_status" -eq 0 ]; then
        UV_TOOL_LIST_OUTPUT="$fallback_output"
        return 0
    fi

    if [ -n "$fallback_output" ]; then
        UV_TOOL_LIST_OUTPUT="$fallback_output"
    else
        UV_TOOL_LIST_OUTPUT="$output"
    fi
    return "$fallback_status"
}

uv_tool_registered() {
    local tool_name="$1"
    local tool_list_output="$2"
    local line=""

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] || continue

        case "$line" in
            "- $tool_name"|"- $tool_name "*|"$tool_name"|"$tool_name "*)
                return 0
                ;;
        esac
    done <<< "$tool_list_output"

    return 1
}

check_uv_tool_bin() {
    local bin_output=""
    local bin_status=0

    bin_output="$(HOME="$VERIFY_HOME" UV_OFFLINE=1 "$UV_PATH" tool dir --bin 2>&1)"
    bin_status=$?
    if [ "$bin_status" -ne 0 ]; then
        report_fail "uv tool 可执行目录" "uv tool dir --bin 失败: $(first_line "$bin_output")"
        return
    fi

    UV_TOOL_BIN_DIR="$(trim_whitespace "$(first_line "$bin_output")")"
    if [ -n "$UV_TOOL_BIN_DIR" ] && [ -d "$UV_TOOL_BIN_DIR" ]; then
        report_pass "uv tool 可执行目录" "$UV_TOOL_BIN_DIR"
    else
        report_fail "uv tool 可执行目录" "目录不存在: ${UV_TOOL_BIN_DIR:-<空>}"
    fi
}

check_uv_tool() {
    local tool_name="$1"
    local command_path=""

    if [ "$UV_TOOL_LIST_OK" -ne 1 ]; then
        report_fail "uv tool $tool_name" "无法读取 uv tool 注册表。"
        return
    fi

    if ! uv_tool_registered "$tool_name" "$UV_TOOL_LIST_OUTPUT"; then
        report_fail "uv tool $tool_name" "未注册到 uv tool list。"
        return
    fi

    command_path="$(command -v "$tool_name" 2>/dev/null || true)"
    if [ -z "$command_path" ] || [ ! -f "$command_path" ] || [ ! -x "$command_path" ]; then
        report_fail "uv tool $tool_name" "已注册，但命令无法从重建的 PATH 中解析或执行。"
        return
    fi

    if [ -n "$UV_TOOL_BIN_DIR" ] && [ -d "$UV_TOOL_BIN_DIR" ]; then
        if command_belongs_to_directory "$command_path" "$UV_TOOL_BIN_DIR"; then
            report_pass "uv tool $tool_name" "$command_path"
        else
            report_fail "uv tool $tool_name" \
                "解析到 ${command_path}，不在 uv tool 可执行目录 $UV_TOOL_BIN_DIR 中。"
        fi
    else
        report_pass "uv tool $tool_name" "$command_path"
    fi
}

check_uv_tools() {
    local required_tools=("agent-setting")
    local tool_name=""

    section "uv tools"

    if [ "$VERIFY_PLATFORM" = "macos" ]; then
        required_tools+=("bserexp-macos" "wkler" "cel")
    fi

    if [ -z "$UV_PATH" ]; then
        report_fail "uv tool 注册表" "uv 不可用。"
        UV_TOOL_LIST_OK=0
    elif run_uv_tool_list; then
        UV_TOOL_LIST_OK=1
        report_pass "uv tool 注册表" "uv tool list 执行成功。"
        check_uv_tool_bin
    else
        UV_TOOL_LIST_OK=0
        report_fail "uv tool 注册表" "$(first_line "$UV_TOOL_LIST_OUTPUT")"
    fi

    for tool_name in "${required_tools[@]}"; do
        check_uv_tool "$tool_name"
    done
}

print_summary() {
    section "验证摘要"
    printf '通过: %s\n' "$PASS_COUNT"
    printf '失败: %s\n' "$FAIL_COUNT"

    if [ "$FAIL_COUNT" -gt 0 ]; then
        printf '验证未通过\n'
        return 1
    fi

    printf '验证通过\n'
    return 0
}

main() {
    parse_arguments "$@"
    resolve_platform || exit $?

    if [ -z "$VERIFY_HOME" ]; then
        printf 'HOME 未设置，请使用 --home PATH 指定用户目录。\n' >&2
        exit 2
    fi

    build_verify_path

    if [ "$VERIFY_PLATFORM" = "macos" ]; then
        DISPLAY_PLATFORM="macOS"
    else
        DISPLAY_PLATFORM="Linux"
    fi

    printf '============================================================\n'
    printf '          InstallClaw setup.sh 本地安装验证\n'
    printf '============================================================\n'
    printf '平台: %s\n' "$DISPLAY_PLATFORM"
    printf '用户目录: %s\n' "$VERIFY_HOME"
    printf '远程配置脚本和远程 SETUP 脚本按设计不检查。\n'

    check_home
    check_shell_path_persistence
    check_uv
    check_python
    check_python_packages
    check_uv_tools

    print_summary
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
