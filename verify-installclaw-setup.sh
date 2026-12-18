#!/usr/bin/env bash

set -u
set -o pipefail

ORIGINAL_PATH="${PATH:-}"
HOME_DIR="${HOME:-}"
VERIFY_PATH="$HOME_DIR/.local/bin:$HOME_DIR/bin:$ORIGINAL_PATH"

PASS_COUNT=0
FAIL_COUNT=0
PATH_PERSISTENCE_OK=0
UV_PATH=""
UV_TOOL_BIN_DIRECTORY=""
PYTHON_PATH=""

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    COLOR_GREEN=$'\033[32m'
    COLOR_RED=$'\033[31m'
    COLOR_CYAN=$'\033[36m'
    COLOR_RESET=$'\033[0m'
else
    COLOR_GREEN=""
    COLOR_RED=""
    COLOR_CYAN=""
    COLOR_RESET=""
fi

usage() {
    cat <<'EOF'
Usage: ./verify-installclaw-setup.sh

Verify the local changes made by setup.sh on Linux or macOS.
Remote configuration and remote setup scripts are not checked.

Environment:
  NO_COLOR=1  Disable colored output.
EOF
}

write_section() {
    printf '\n%s== %s ==%s\n' "$COLOR_CYAN" "$1" "$COLOR_RESET"
}

add_result() {
    local name="$1"
    local passed="$2"
    local detail="$3"

    if [ "$passed" -eq 1 ]; then
        PASS_COUNT=$((PASS_COUNT + 1))
        printf '%s✅ PASS%s %s: %s\n' "$COLOR_GREEN" "$COLOR_RESET" "$name" "$detail"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        printf '%s❌ FAIL%s %s: %s\n' "$COLOR_RED" "$COLOR_RESET" "$name" "$detail"
    fi
}

first_line() {
    printf '%s\n' "$1" | sed -n '1p'
}

find_command() {
    local command_name="$1"
    PATH="$VERIFY_PATH" type -P "$command_name" 2>/dev/null || true
}

find_python() {
    local candidate_name=""
    local candidate_path=""

    for candidate_name in python3 python; do
        candidate_path="$(find_command "$candidate_name")"
        [ -n "$candidate_path" ] || continue

        if "$candidate_path" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' >/dev/null 2>&1; then
            printf '%s\n' "$candidate_path"
            return 0
        fi
    done

    return 1
}

python_package_state() {
    local package_name="$1"
    local minimum_version="$2"

    "$PYTHON_PATH" - "$package_name" "$minimum_version" <<'PY'
import re
import sys
from importlib import metadata

name, min_v = sys.argv[1], sys.argv[2]


def parse_fallback(value):
    parts = []
    for part in re.split(r"[.\-+_]", value):
        number = ""
        for character in part:
            if character.isdigit():
                number += character
            else:
                break
        parts.append(int(number or 0))
    return parts


try:
    current = metadata.version(name)
except metadata.PackageNotFoundError:
    sys.exit(2)
except Exception:
    sys.exit(3)

try:
    from packaging.version import InvalidVersion, Version
except Exception:
    Version = None
    InvalidVersion = Exception

if Version is not None:
    try:
        print(current)
        sys.exit(0 if Version(current) >= Version(min_v) else 1)
    except InvalidVersion:
        pass

current_parts = parse_fallback(current)
minimum_parts = parse_fallback(min_v)
part_count = max(len(current_parts), len(minimum_parts))
current_parts.extend([0] * (part_count - len(current_parts)))
minimum_parts.extend([0] * (part_count - len(minimum_parts)))

print(current)
sys.exit(0 if current_parts >= minimum_parts else 1)
PY
}

tool_is_registered() {
    local tool_list="$1"
    local expected_name="$2"
    local line=""
    local candidate=""

    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        [ -n "$line" ] || continue

        if [[ "$line" =~ ^-[[:space:]]+([^[:space:]]+) ]]; then
            candidate="${BASH_REMATCH[1]}"
        elif [[ "$line" == /* || "$line" == \\* ]]; then
            continue
        else
            candidate="${line%%[[:space:]]*}"
        fi

        candidate="${candidate##*/}"
        candidate="${candidate%.exe}"
        if [ "$candidate" = "$expected_name" ]; then
            return 0
        fi
    done <<< "$tool_list"

    return 1
}

directories_match() {
    local first_directory="$1"
    local second_directory="$2"
    local first_resolved=""
    local second_resolved=""

    first_resolved="$(cd "$first_directory" 2>/dev/null && pwd -P)" || return 1
    second_resolved="$(cd "$second_directory" 2>/dev/null && pwd -P)" || return 1
    [ "$first_resolved" = "$second_resolved" ]
}

directory_is_persisted() {
    local directory="$1"

    if [ "$directory" = "$HOME_DIR/.local/bin" ] || [ "$directory" = "$HOME_DIR/bin" ]; then
        [ "$PATH_PERSISTENCE_OK" -eq 1 ]
        return
    fi

    case ":$ORIGINAL_PATH:" in
        *":$directory:"*) return 0 ;;
    esac
    return 1
}

check_shell_path_file() {
    local rc_file="$1"
    local display_path="$rc_file"

    case "$rc_file" in
        "$HOME_DIR"/*) display_path="~${rc_file#"$HOME_DIR"}" ;;
    esac

    if [ ! -f "$rc_file" ]; then
        add_result "PATH persistence $display_path" 0 "Shell startup file does not exist."
        return 1
    fi

    if ! grep -Fq '# >>> default PATH >>>' "$rc_file" 2>/dev/null ||
        ! grep -Fq '# <<< default PATH <<<' "$rc_file" 2>/dev/null ||
        ! grep -Fq "\$HOME/.local/bin" "$rc_file" 2>/dev/null ||
        ! grep -Fq "\$HOME/bin" "$rc_file" 2>/dev/null; then
        add_result "PATH persistence $display_path" 0 "The default PATH block is missing or incomplete."
        return 1
    fi

    add_result "PATH persistence $display_path" 1 "Default PATH block is present."
    return 0
}

check_python_package() {
    local package_name="$1"
    local minimum_version="$2"
    local output=""
    local status=0

    if [ -z "$PYTHON_PATH" ]; then
        add_result "Python package $package_name" 0 "Python is unavailable."
        return
    fi

    output="$(python_package_state "$package_name" "$minimum_version" 2>/dev/null)"
    status=$?
    if [ "$status" -eq 0 ]; then
        add_result "Python package $package_name" 1 "$output >= $minimum_version"
    elif [ "$status" -eq 1 ]; then
        add_result "Python package $package_name" 0 "$output is installed, but setup requires >= $minimum_version."
    elif [ "$status" -eq 2 ]; then
        add_result "Python package $package_name" 0 "Not installed in $PYTHON_PATH."
    else
        add_result "Python package $package_name" 0 "Package metadata could not be read from $PYTHON_PATH."
    fi
}

check_uv_tool() {
    local tool_name="$1"
    local tool_list="$2"
    local tool_path=""

    if [ -z "$UV_PATH" ] || [ -z "$tool_list" ]; then
        add_result "uv tool $tool_name" 0 "The uv tool registry could not be read."
        return
    fi

    if ! tool_is_registered "$tool_list" "$tool_name"; then
        add_result "uv tool $tool_name" 0 "Not registered in uv tool list."
        return
    fi

    tool_path="$(find_command "$tool_name")"
    if [ -z "$tool_path" ]; then
        add_result "uv tool $tool_name" 0 "Registered with uv, but the command is not resolvable from the persistent PATH."
        return
    fi

    if [ -z "$UV_TOOL_BIN_DIRECTORY" ] || ! directories_match "$(dirname "$tool_path")" "$UV_TOOL_BIN_DIRECTORY"; then
        add_result "uv tool $tool_name" 0 "Resolves to $tool_path, outside the uv tool bin directory ${UV_TOOL_BIN_DIRECTORY:-<unknown>}."
        return
    fi

    add_result "uv tool $tool_name" 1 "$tool_path"
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 0
fi

if [ "$#" -gt 0 ]; then
    usage >&2
    exit 2
fi

printf 'InstallClaw setup verification (Linux/macOS local installation only)\n'
printf 'Remote configuration and remote setup scripts are intentionally not checked.\n'

OS_TYPE="$(uname -s)"

write_section "Platform"
case "$OS_TYPE" in
    Linux|Darwin)
        add_result "Supported platform" 1 "$OS_TYPE detected."
        ;;
    *)
        add_result "Supported platform" 0 "setup.sh targets Linux and macOS; detected $OS_TYPE."
        ;;
esac

write_section "Privileges"
if [ "$(id -u)" -eq 0 ]; then
    add_result "Passwordless sudo" 1 "Running as root; sudo is not required."
elif command -v sudo >/dev/null 2>&1 && sudo -n -k true >/dev/null 2>&1; then
    add_result "Passwordless sudo" 1 "sudo -n -k true succeeded."
else
    add_result "Passwordless sudo" 0 "Passwordless sudo is not available for the current user."
fi

write_section "System dependencies"
GIT_PATH="$(find_command git)"
if [ -n "$GIT_PATH" ] && git_version="$("$GIT_PATH" --version 2>/dev/null)"; then
    add_result "Git" 1 "$(first_line "$git_version") ($GIT_PATH)"
else
    add_result "Git" 0 "git is not available from the persistent PATH."
fi

if [ "$OS_TYPE" = "Darwin" ]; then
    if command -v xcode-select >/dev/null 2>&1 && xcode_developer_dir="$(xcode-select -p 2>/dev/null)" && [ -n "$xcode_developer_dir" ]; then
        add_result "Xcode Command Line Tools" 1 "$xcode_developer_dir"
    else
        add_result "Xcode Command Line Tools" 0 "xcode-select -p failed; run xcode-select --install."
    fi
elif [ "$OS_TYPE" = "Linux" ]; then
    XCLIP_PATH="$(find_command xclip)"
    WL_COPY_PATH="$(find_command wl-copy)"
    if [ -n "$XCLIP_PATH" ] || [ -n "$WL_COPY_PATH" ]; then
        add_result "Clipboard integration" 1 "${XCLIP_PATH:-$WL_COPY_PATH}"
    else
        add_result "Clipboard integration" 0 "Neither xclip nor wl-copy is available."
    fi
fi

write_section "Shell PATH persistence"
case "$(basename "${SHELL:-}")" in
    bash)
        EXPECTED_RC_FILES=("$HOME_DIR/.bashrc" "$HOME_DIR/.profile")
        ;;
    zsh)
        EXPECTED_RC_FILES=("$HOME_DIR/.zshrc" "$HOME_DIR/.zprofile")
        ;;
    *)
        EXPECTED_RC_FILES=("$HOME_DIR/.profile")
        ;;
esac

PATH_PERSISTENCE_OK=1
for rc_file in "${EXPECTED_RC_FILES[@]}"; do
    if ! check_shell_path_file "$rc_file"; then
        PATH_PERSISTENCE_OK=0
    fi
done

write_section "uv"
UV_PATH="$(find_command uv)"
if [ -z "$UV_PATH" ]; then
    add_result "uv command" 0 "uv was not found from the verifier PATH."
else
    if uv_version="$("$UV_PATH" --version 2>/dev/null)"; then
        add_result "uv command" 1 "$(first_line "$uv_version") ($UV_PATH)"
    else
        add_result "uv command" 0 "uv exists at $UV_PATH, but --version failed."
    fi

    UV_DIRECTORY="$(dirname "$UV_PATH")"
    if directory_is_persisted "$UV_DIRECTORY"; then
        add_result "uv PATH persistence" 1 "$UV_DIRECTORY is available after a fresh shell starts."
    else
        add_result "uv PATH persistence" 0 "$UV_DIRECTORY is not covered by the persistent PATH."
    fi
fi

write_section "Python"
PYTHON_PATH="$(find_python || true)"
if [ -n "$PYTHON_PATH" ]; then
    python_version="$("$PYTHON_PATH" -c 'import sys; print(".".join(str(part) for part in sys.version_info[:3]))' 2>/dev/null || true)"
    add_result "Python >= 3.10" 1 "Python ${python_version:-unknown} ($PYTHON_PATH)"
else
    add_result "Python >= 3.10" 0 "No python3 or python executable satisfying the setup minimum was found."
fi

if [ -n "$PYTHON_PATH" ] && "$PYTHON_PATH" -m pip --version >/dev/null 2>&1; then
    pip_version="$("$PYTHON_PATH" -m pip --version 2>/dev/null | sed -n '1p')"
    add_result "Python pip" 1 "$pip_version"
else
    add_result "Python pip" 0 "python -m pip is not available for ${PYTHON_PATH:-the selected Python}."
fi

write_section "Python packages"
check_python_package requests 2.31.0
check_python_package cryptography 42.0.0
check_python_package urllib3 2.0.0

write_section "uv tools"
UV_TOOL_LIST=""
if [ -z "$UV_PATH" ]; then
    add_result "uv tool registry" 0 "uv is unavailable."
else
    UV_TOOL_LIST="$("$UV_PATH" tool list 2>&1)"
    uv_tool_list_status=$?
    if [ "$uv_tool_list_status" -eq 0 ]; then
        add_result "uv tool registry" 1 "uv tool list completed successfully."
    else
        add_result "uv tool registry" 0 "uv tool list failed: $(first_line "$UV_TOOL_LIST")"
        UV_TOOL_LIST=""
    fi

    if UV_TOOL_BIN_DIRECTORY="$("$UV_PATH" tool dir --bin 2>/dev/null)" && [ -n "$UV_TOOL_BIN_DIRECTORY" ]; then
        UV_TOOL_BIN_DIRECTORY="$(first_line "$UV_TOOL_BIN_DIRECTORY")"
        if [ -d "$UV_TOOL_BIN_DIRECTORY" ]; then
            add_result "uv tool bin" 1 "$UV_TOOL_BIN_DIRECTORY"
            if directory_is_persisted "$UV_TOOL_BIN_DIRECTORY"; then
                add_result "uv tool bin PATH persistence" 1 "$UV_TOOL_BIN_DIRECTORY is available after a fresh shell starts."
            else
                add_result "uv tool bin PATH persistence" 0 "$UV_TOOL_BIN_DIRECTORY is not covered by the persistent PATH."
            fi
        else
            add_result "uv tool bin" 0 "Directory does not exist: $UV_TOOL_BIN_DIRECTORY"
            add_result "uv tool bin PATH persistence" 0 "The uv tool bin directory does not exist."
        fi
    else
        UV_TOOL_BIN_DIRECTORY=""
        add_result "uv tool bin" 0 "uv tool dir --bin failed."
        add_result "uv tool bin PATH persistence" 0 "The uv tool bin directory could not be determined."
    fi
fi

REQUIRED_UV_TOOLS=("agent-setting")
if [ "$OS_TYPE" = "Darwin" ]; then
    REQUIRED_UV_TOOLS+=("bserexp-macos" "wkler" "cel")
fi

for tool_name in "${REQUIRED_UV_TOOLS[@]}"; do
    check_uv_tool "$tool_name" "$UV_TOOL_LIST"
done

printf '\n'
if [ "$FAIL_COUNT" -eq 0 ]; then
    printf '%s✅ Verification summary: %d passed, %d failed.%s\n' "$COLOR_GREEN" "$PASS_COUNT" "$FAIL_COUNT" "$COLOR_RESET"
    exit 0
fi

printf '%s❌ Verification summary: %d passed, %d failed.%s\n' "$COLOR_RED" "$PASS_COUNT" "$FAIL_COUNT" "$COLOR_RESET"
exit 1
