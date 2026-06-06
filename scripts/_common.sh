# 公共：定位并加载 demo/config.env，并提供 require_var 失败即停。
DEMO_ROOT="$(cd "$(dirname "${BASH_SOURCE[1]}")/.." && pwd)"
CONFIG_FILE="${DEMO_ROOT}/config.env"
[[ -f "${CONFIG_FILE}" ]] || { echo "ERROR: 找不到配置 ${CONFIG_FILE}（先 cp config.env.example config.env）" >&2; exit 1; }
# shellcheck source=/dev/null
source "${CONFIG_FILE}"
require_var() { [[ -n "${!1:-}" ]] || { echo "ERROR: 必填配置 '$1' 未在 ${CONFIG_FILE} 设置" >&2; exit 1; }; }
