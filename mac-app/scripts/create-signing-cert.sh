#!/usr/bin/env bash
# 在登录钥匙串中创建自签名代码签名证书「Soket Local Dev」。
# 用固定证书签名后，重新编译「我的工具」不会丢失"屏幕录制"权限。
#
# 注意：此脚本会修改你的登录钥匙串。过程中 macOS 可能弹窗要求输入登录密码。
set -euo pipefail

NAME="Soket Local Dev"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"
DAYS=3650

if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "\"${NAME}\""; then
  echo "钥匙串里已经有「${NAME}」证书："
  security find-identity -p codesigning "$KEYCHAIN" | grep "\"${NAME}\"" || true
  echo "如需重建，请先在「钥匙串访问」中删除它。"
  exit 0
fi

# 优先使用系统自带的 LibreSSL（/usr/bin/openssl），它导出的 .p12 与 security import 兼容性最好
OPENSSL="/usr/bin/openssl"
[ -x "$OPENSSL" ] || OPENSSL="$(command -v openssl)"
P12_FLAGS=()
if "$OPENSSL" version | grep -q "^OpenSSL 3"; then
  # OpenSSL 3 默认使用 macOS 无法读取的 p12 加密算法
  P12_FLAGS=(-legacy)
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
P12_PASS="soket-$(date +%s)"

cat > "$TMP/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no

[ dn ]
CN = ${NAME}

[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

echo "==> 生成密钥与自签名证书（${OPENSSL}）"
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -sha256 -days "$DAYS" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cnf"

"$OPENSSL" pkcs12 -export ${P12_FLAGS[@]+"${P12_FLAGS[@]}"} \
  -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
  -out "$TMP/cert.p12" -passout "pass:${P12_PASS}"

echo "==> 导入登录钥匙串（允许 codesign 使用私钥）"
security import "$TMP/cert.p12" -k "$KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign -T /usr/bin/security

# 让 codesign 访问私钥时不再反复弹窗（需要登录密码；失败不影响后续步骤）
echo "==> 设置私钥访问权限（可能要求输入登录密码，可跳过）"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -D "$NAME" "$KEYCHAIN" >/dev/null 2>&1 || \
  echo "   （跳过：首次签名时 macOS 会弹窗询问，选择「始终允许」即可）"

echo "==> 尝试把证书设为「代码签名：始终信任」（用户级别，会弹出系统授权窗口）"
if security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"; then
  echo "   已信任。"
else
  cat <<MSG

   自动设置信任失败，请手动操作：
     1. 打开「钥匙串访问」App，左侧选择「登录」→「我的证书」（或「证书」）
     2. 双击「${NAME}」→ 展开「信任」
     3. 把「代码签名」设置为「始终信任」，关闭窗口并输入密码确认
MSG
fi

echo ""
echo "==> 检查结果："
if security find-identity -v -p codesigning | grep "\"${NAME}\""; then
  echo "证书可用。现在运行 scripts/build-app.sh 会自动使用它签名。"
else
  echo "证书已导入，但还不是「有效」签名身份（通常是信任还没设置好）。"
  echo "请按上面的手动步骤设置「代码签名：始终信任」，然后运行："
  echo "  security find-identity -v -p codesigning"
  echo "看到「${NAME}」后再运行 scripts/build-app.sh。"
fi
echo ""
echo "提示：换用新证书签名后，需要在「系统设置 → 隐私与安全性 → 录屏与系统录音」里重新授权一次「我的工具」，之后重新编译不再需要。"
