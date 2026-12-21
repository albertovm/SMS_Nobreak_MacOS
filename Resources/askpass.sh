#!/bin/sh
exec /usr/bin/osascript -e 'text returned of (display dialog "Senha SSH do NAS (não será salva pelo app):" default answer "" with hidden answer buttons {"Cancelar", "Conectar"} default button "Conectar" cancel button "Cancelar")'
