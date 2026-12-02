#!/bin/bash
# Reinício diário dos processos do PM2.
# `pm2 restart all` desiste do processo que não encerra em 1,6s e não executa
# o start. Este script espera mais e só termina se o backend voltar a escutar.

if [ -d /usr/local/n/versions/node/20.19.4/bin ]; then
  export PATH=/usr/local/n/versions/node/20.19.4/bin:/usr/bin:/usr/local/bin:$PATH
elif [ -f /usr/bin/node ]; then
  export PATH=/usr/bin:/usr/local/bin:$PATH
else
  NODE_DIR=$(find /usr -type f -name node 2>/dev/null | head -1 | xargs dirname 2>/dev/null)
  if [ -n "$NODE_DIR" ]; then
    export PATH="$NODE_DIR:/usr/bin:$PATH"
  fi
fi

if ! command -v pm2 >/dev/null 2>&1; then
  echo "pm2 não encontrado no PATH"
  exit 1
fi

backend_no_ar() {
  local name="$1"
  local i pid port code
  for i in $(seq 1 15); do
    pid=$(pm2 pid "$name" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 0 ]; then
      port=$(ss -lptn 2>/dev/null | sed -n "s/.*:\([0-9][0-9]*\)[[:space:]].*pid=${pid},.*/\1/p" | head -1)
      if [ -n "$port" ]; then
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${port}/api/health" || true)
        if [ "$code" = "200" ] || [ "$code" = "503" ]; then
          echo "${name} no ar (pid ${pid}, porta ${port}, HTTP ${code})"
          return 0
        fi
      fi
    fi
    sleep 2
  done
  return 1
}

mapfile -t apps < <(pm2 jlist | python3 -c 'import json,sys
try:
    data=json.load(sys.stdin)
except Exception:
    data=[]
for p in data:
    name=p.get("name")
    if name:
        print(name)
')

if [ "${#apps[@]}" -eq 0 ]; then
  echo "nenhum processo no PM2"
  exit 1
fi

outros=()
backends=()
for name in "${apps[@]}"; do
  if [[ "$name" == *-backend ]]; then
    backends+=("$name")
  else
    outros+=("$name")
  fi
done

falhou=0
for name in "${outros[@]}"; do
  pm2 restart "$name" --kill-timeout 8000 || falhou=1
done

for name in "${backends[@]}"; do
  pm2 restart "$name" --kill-timeout 20000 || true
  if ! backend_no_ar "$name"; then
    echo "${name} não voltou a escutar; forçando start"
    pm2 start "$name" --kill-timeout 20000 || falhou=1
    backend_no_ar "$name" || falhou=1
  fi
done

exit "$falhou"
