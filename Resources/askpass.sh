#!/bin/sh
helper="$(dirname "$0")/sms-keychain"
"$helper" get 2>/dev/null
result=$?
[ "$result" = 44 ] || exit "$result"
[ "${SMS_ALLOW_PASSWORD_PROMPT:-0}" = 1 ] || exit 1
password=$(/usr/bin/osascript -e 'text returned of (display dialog "Senha SSH do NAS (será guardada nas Chaves do macOS):" default answer "" with hidden answer buttons {"Cancelar", "Conectar"} default button "Conectar" cancel button "Cancelar")') || exit 1
[ -n "$password" ] || exit 1
printf '%s' "$password" | "$helper" save || exit 1
printf '%s\n' "$password"
unset password
