#!/usr/bin/env bash
set -euo pipefail

CONFIG_FILE="${1:?usage: verify_encoder_config.sh <config-components.h> <encoders> [components]}"
ENCODERS="${2:?Missing encoder list}"
COMPONENTS="${3:-}"

# FFmpeg 会静默禁用依赖不满足的编码器，在正式编译前检查完整白名单。
IFS=, read -r -a encoder_names <<< "$ENCODERS"
missing=0
for encoder in "${encoder_names[@]}"; do
  config_name="$(printf '%s' "$encoder" | LC_ALL=C tr '[:lower:]' '[:upper:]')"
  if ! grep -Fqx "#define CONFIG_${config_name}_ENCODER 1" "$CONFIG_FILE"; then
    echo "Required encoder was not enabled: $encoder" >&2
    missing=1
  fi
done
# 其余组件的完整名称可能写在 config.h 或 config_components.h。
IFS=, read -r -a component_names <<< "$COMPONENTS"
for component in ${component_names[@]:+"${component_names[@]}"}; do
  if ! grep -Fqx "#define CONFIG_$component 1" "$CONFIG_FILE" "$(dirname "$CONFIG_FILE")/config.h"; then
    echo "Required component was not enabled: $component" >&2
    missing=1
  fi
done
exit "$missing"
