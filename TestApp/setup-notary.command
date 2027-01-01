#!/bin/bash
# 2027-01-01. The password prompt and Keychain write belong to Apple's notarytool.
set -euo pipefail
set +x
readonly PROFILE=onepercent-notary
[[ -t 0 && -t 1 && $# = 0 ]] || { echo "Run interactively without arguments."; exit 2; }
if MESSAGE=$(LC_ALL=C /usr/bin/xcrun notarytool history --keychain-profile "$PROFILE" 2>&1 >/dev/null); then
  echo "OnePercent 공증 프로필이 이미 등록되어 있고 정상 동작해."
  exit 0
elif [[ $MESSAGE != *"No Keychain"* ]]; then
  echo "기존 프로필 상태를 확인할 수 없어. 네트워크와 키체인을 확인한 뒤 다시 시도해 줘."
  exit 1
fi
unset MESSAGE
TEAM=$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/sed -nE 's/.*"Developer ID Application: .* \(([A-Z0-9]{10})\)".*/\1/p' | /usr/bin/sort -u)
[[ $TEAM =~ ^[A-Z0-9]{10}$ ]] || { echo "Expected a single Developer ID Application team."; exit 1; }
echo "OnePercent 전용 공증 프로필을 등록할게."
echo "account.apple.com → 로그인 및 보안 → 앱 암호에서 OnePercent용 암호를 새로 만들어 줘."
echo "평소 로그인 암호는 입력하지 마. 취소하려면 Ctrl+C를 눌러."
IFS= read -r -p "개발자 Apple 계정 이메일: " ACCOUNT
[[ $ACCOUNT == ?*@?* && $ACCOUNT != -* ]] || { echo "Invalid Apple account."; exit 2; }
echo "다음 Apple 입력란에 새 앱 암호를 붙여넣고 Enter를 눌러. 화면에는 표시되지 않아."
/usr/bin/xcrun notarytool store-credentials "$PROFILE" --apple-id "$ACCOUNT" --team-id "$TEAM" --validate
/usr/bin/xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null
echo "OnePercent 전용 키체인 프로필 등록과 Apple 인증 확인이 끝났어."
