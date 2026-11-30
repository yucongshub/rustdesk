#!/usr/bin/env bash
# scdesk：给 macOS 的 RustDesk.app 重新签名（本 fork 自用，官方的 sign-macos-app.sh 保持不变）。
#
# 为什么需要：flutter build macos 给 App 打了临时签名，build.py 随后又把 service 拷进
# Contents/MacOS，原签名失效。从网上下载的 App 带隔离标记，系统检查到签名无效时提示
# “已损坏，无法打开”，只能 xattr + codesign 手动处理。
#
# - 设置了 SCDESK_MAC_P12_BASE64 / SCDESK_MAC_P12_PASSWORD 时，用这张固定的自签名证书签名。
#   每个版本的签名身份相同，系统把升级前后认作同一个 App，屏幕录制、辅助功能等权限保留。
# - 没有设置时用临时签名（ad-hoc）：不再“已损坏”，但每次编译身份不同，升级后权限仍需重新授权。
# - 不开启强化运行时（--options runtime）：它是公证才要求的；开启后，自签名或临时签名的 App
#   加载自带的框架时会被库校验拒绝（没有 Team ID）。
#
# 用法：scdesk-sign-macos.sh <RustDesk.app> <entitlements.plist>
set -euo pipefail

app_path=$1
entitlements=$2

identity="-"
if [[ -n "${SCDESK_MAC_P12_BASE64:-}" ]]; then
  keychain="$RUNNER_TEMP/scdesk-sign.keychain-db"
  keychain_password=$(uuidgen)
  p12="$RUNNER_TEMP/scdesk-sign.p12"
  echo "$SCDESK_MAC_P12_BASE64" | base64 --decode > "$p12"
  security create-keychain -p "$keychain_password" "$keychain"
  security set-keychain-settings -lut 21600 "$keychain"
  security unlock-keychain -p "$keychain_password" "$keychain"
  security import "$p12" -k "$keychain" -P "${SCDESK_MAC_P12_PASSWORD:-}" -T /usr/bin/codesign
  rm -f "$p12"
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" > /dev/null
  # 把临时钥匙串加入搜索列表，codesign 才能找到私钥
  existing=$(security list-keychains -d user | tr -d '"' | xargs)
  # shellcheck disable=SC2086
  security list-keychains -d user -s "$keychain" $existing
  # 自签名证书不受系统信任，find-identity 不加 -v 才会列出；用 SHA-1 指定，避免同名证书混淆
  identity=$(security find-identity -p codesigning "$keychain" | awk '/[0-9A-F]{40}/ {print $2; exit}')
  if [[ -z "$identity" ]]; then
    echo "在证书文件中没有找到代码签名身份" >&2
    security find-identity -p codesigning "$keychain" >&2 || true
    exit 1
  fi
  echo "使用自签名证书签名：$identity"
else
  echo "没有设置 SCDESK_MAC_P12_BASE64，使用临时签名（ad-hoc）"
fi

sign_args=(--force --sign "$identity")

# 由里到外签名：先签框架里的可执行文件和框架，再签 service，最后签 App 本身
frameworks_path="$app_path/Contents/Frameworks"
if [[ -d "$frameworks_path" ]]; then
  while IFS= read -r -d '' code; do
    if file -b "$code" | grep -q 'Mach-O'; then
      codesign "${sign_args[@]}" "$code"
    fi
  done < <(find "$frameworks_path" -type f -print0)

  while IFS= read -r -d '' framework; do
    codesign "${sign_args[@]}" "$framework"
  done < <(find "$frameworks_path" -depth -type d -name '*.framework' -print0)
fi

service_path="$app_path/Contents/MacOS/service"
if [[ -f "$service_path" ]]; then
  codesign "${sign_args[@]}" "$service_path"
fi

codesign "${sign_args[@]}" --generate-entitlement-der --entitlements "$entitlements" "$app_path"

codesign --verify --deep --strict --verbose=2 "$app_path"
codesign -dvv "$app_path" 2>&1 | grep -E '^(Identifier|Authority|Signature|CodeDirectory|TeamIdentifier)' || true
# 系统设置中的权限按“指定要求”识别 App：自签名时应包含证书的哈希（certificate leaf = H"…"），各版本相同
echo "Designated requirement:"
codesign -d -r- "$app_path" 2>&1 | grep designated || true
if codesign -dvv "$app_path" 2>&1 | grep -q 'flags=.*runtime'; then
  echo "签名带有强化运行时，自签名/临时签名的 App 会无法加载框架" >&2
  exit 1
fi
