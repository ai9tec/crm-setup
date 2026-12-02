#!/bin/bash

GREEN='\033[1;32m'
BLUE='\033[1;34m'
WHITE='\033[1;37m'
RED='\033[1;31m'
YELLOW='\033[1;33m'

# Variaveis Padrão
ARCH=$(uname -m)
UBUNTU_VERSION=$(lsb_release -sr)
ARQUIVO_VARIAVEIS="VARIAVEIS_INSTALACAO"
ARQUIVO_ETAPAS="ETAPA_INSTALACAO"
FFMPEG="$(pwd)/ffmpeg.x"
FFMPEG_DIR="$(pwd)/ffmpeg"
ip_atual=$(curl -s http://checkip.amazonaws.com)
jwt_secret=$(openssl rand -base64 32)
jwt_refresh_secret=$(openssl rand -base64 32)

if [ "$EUID" -ne 0 ]; then
  echo
  printf "${WHITE} >> Este script precisa ser executado como root ${RED}ou com privilégios de superusuário${WHITE}.\n"
  echo
  sleep 2
  exit 1
fi

# Branch opcional por parâmetro (sobrescreve repo_branch do VARIAVEIS_INSTALACAO)
BRANCH_PARAM="$1"

# Função para manipular erros e encerrar o script
trata_erro() {
  printf "${RED}Erro encontrado na etapa $1. Encerrando o script.${WHITE}\n"
  exit 1
}

# O cron das 01:00 aponta para /home/deploy/reinicia_instancia.sh, gravado na
# instalação. Cada deploy recoloca a cópia do repositório, senão a VPS fica
# com o `pm2 restart all` que pode deixar o backend parado.
publica_reinicia_instancia() {
  local origem
  origem="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tools/reinicia_instancia.sh"
  if [ ! -f "${origem}" ]; then
    printf "${YELLOW} >> tools/reinicia_instancia.sh ausente; cron diário não foi atualizado.${WHITE}\n"
    return 0
  fi
  install -o deploy -g deploy -m 755 "${origem}" /home/deploy/reinicia_instancia.sh
  printf "${GREEN} >> Cron diário atualizado em /home/deploy/reinicia_instancia.sh${WHITE}\n"
}

# O unit do systemd só pode ser gravado como root. Na stable o SSH é ubuntu
# (sudo) e o usuário deploy não tem sudo; nas demais o SSH já é root. Este
# script exige root nos dois casos, então o startup fica fora de `su - deploy`.
configura_pm2_startup() {
  printf "${WHITE} >> Configurando inicialização do PM2 para o usuário deploy...\n"
  if [ -d /usr/local/n/versions/node/20.19.4/bin ]; then
    export PATH=/usr/local/n/versions/node/20.19.4/bin:/usr/bin:/usr/local/bin:$PATH
  else
    export PATH=/usr/bin:/usr/local/bin:$PATH
  fi
  if pm2 startup systemd -u deploy --hp /home/deploy; then
    printf "${GREEN} >> PM2 configurado para iniciar com o sistema.\n${WHITE}"
  else
    printf "${YELLOW} >> Aviso: não foi possível configurar o startup do PM2. O deploy segue.\n${WHITE}"
  fi
}

# O PM2 marca online mesmo quando o Nest falha no listen e não abre a porta
# (foi o 502 de 2026-10-21: Postgres desligando no boot, processo vivo sem :6000).
verificar_api_oficial_no_ar() {
  if [ "${instalar_api_oficial}" != "s" ] || [ ! -d "/home/deploy/${empresa}/api_oficial" ]; then
    return 0
  fi

  local env_file="/home/deploy/${empresa}/api_oficial/.env"
  local port codigo tentativa
  port=$(grep -E '^PORT=' "${env_file}" 2>/dev/null | head -1 | cut -d '=' -f2- | tr -d '\r" ')
  port=${port:-6000}

  printf "${WHITE} >> Aguardando a API Oficial responder em 127.0.0.1:${port}...\n"
  for ((tentativa=1; tentativa<=15; tentativa++)); do
    codigo=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${port}/" || true)
    if [ -n "${codigo}" ] && [ "${codigo}" != "000" ]; then
      printf "${GREEN} >> API Oficial no ar (HTTP ${codigo} na porta ${port}).\n${WHITE}"
      return 0
    fi
    sleep 3
  done

  printf "${RED} >> ERRO: API Oficial não abriu a porta ${port} após o restart do PM2.${WHITE}\n"
  printf "${RED} >> O processo pode constar online sem escutar. Deploy marcado como falha.${WHITE}\n"
  echo
  sudo -u deploy pm2 describe api_oficial || true
  echo
  sudo -u deploy pm2 logs api_oficial --lines 50 --nostream || true
  return 1
}

# Carregar variáveis
dummy_carregar_variaveis() {
  if [ -f $ARQUIVO_VARIAVEIS ]; then
    source $ARQUIVO_VARIAVEIS
  else
    empresa="multiflow"
    nome_titulo="MultiFlow"
  fi
}

# Funções de atualização
backup_app_atualizar() {

  dummy_carregar_variaveis
  source /home/deploy/${empresa}/backend/.env
  {
    printf "${WHITE} >> Fazendo backup do banco de dados da empresa ${empresa}...\n"
    # db_password=$(grep "DB_PASS=" /home/deploy/${empresa}/backend/.env | cut -d '=' -f2)
    # [ ! -d "/home/deploy/backups" ] && mkdir -p "/home/deploy/backups"
    # backup_file="/home/deploy/backups/${empresa}_$(date +%d-%m-%Y_%Hh).sql"
    # PGPASSWORD="${db_password}" pg_dump -U ${empresa} -h localhost ${empresa} >"${backup_file}"
    # printf "${GREEN} >> Backup do banco de dados ${empresa} concluído. Arquivo de backup: ${backup_file}\n"
    sleep 2
  } || trata_erro "backup_app_atualizar"
}

otimiza_banco_atualizar() {
  printf "${WHITE} >> Realizando Manutenção do Banco de Dados da empresa ${empresa}... \n"
  {
    db_password=$(grep "DB_PASS=" /home/deploy/${empresa}/backend/.env | cut -d '=' -f2)
    sudo su - root <<EOF
    PGPASSWORD="$db_password" vacuumdb -U "${empresa}" -h localhost -d "${empresa}" --full --analyze
    PGPASSWORD="$db_password" psql -U ${empresa} -h 127.0.0.1 -d ${empresa} -c "REINDEX DATABASE ${empresa};"
    PGPASSWORD="$db_password" psql -U ${empresa} -h 127.0.0.1 -d ${empresa} -c "ANALYZE;"
EOF
    sleep 2
  } || trata_erro "otimiza_banco_atualizar"
}

baixa_codigo_atualizar() {
  # Carrega variáveis da instalação (empresa, repo_branch, etc.)
  dummy_carregar_variaveis
  [ -n "$BRANCH_PARAM" ] && repo_branch="$BRANCH_PARAM"
  if [ -z "${empresa}" ]; then
    printf "${RED} >> ERRO: Variável 'empresa' não está definida! Verifique o arquivo VARIAVEIS_INSTALACAO.\n${WHITE}"
    exit 1
  fi

  printf "${WHITE} >> Recuperando Permissões da empresa ${empresa}... \n"
  sleep 2
  chown deploy -R /home/deploy/${empresa}
  chmod 775 -R /home/deploy/${empresa}

  sleep 2

  printf "${WHITE} >> Parando Instancias... \n"
  sleep 2
  sudo su - deploy <<EOF
  # pm2 stop all
EOF

  sleep 2

  otimiza_banco_atualizar

  printf "${WHITE} >> Atualizando a Aplicação da Empresa ${empresa}... \n"
  sleep 2

  # Lê apenas SERVER_PORT do .env (evita source: .env pode ter TOKEN etc. que quebram no shell)
  frontend_port=$(grep -E '^SERVER_PORT=' "/home/deploy/${empresa}/frontend/.env" 2>/dev/null | cut -d '=' -f2- | tr -d '\r"' || true)
  frontend_port=${frontend_port:-3000}
  sudo su - deploy <<EOF
printf "${WHITE} >> Atualizando Backend...\n"
echo
cd /home/deploy/${empresa}

# Usa a branch definida na instalação (VARIAVEIS_INSTALACAO -> repo_branch)
echo "Atualizando branch: ${repo_branch:-main}"
git fetch origin
git reset --hard origin/${repo_branch:-main}

cd /home/deploy/${empresa}/backend
# Modo FAST: NÃO reinstala node_modules e NÃO apaga package-lock.json.
# Use o atualizador standard quando houver mudança de dependências (ex.: bump Baileys).
# npm prune --force > /dev/null 2>&1
# export PUPPETEER_SKIP_DOWNLOAD=true
# rm -rf node_modules
# # NÃO apagar package-lock.json
# if [ -f package-lock.json ]; then
#   npm ci --legacy-peer-deps --no-audit --no-fund || npm install --legacy-peer-deps --no-audit --no-fund
# else
#   npm install --legacy-peer-deps --no-audit --no-fund
# fi
set -e
npm run build
test -f dist/server.js || { echo "ERRO: dist/server.js não gerado após o build"; exit 1; }
sleep 2
printf "${WHITE} >> Atualizando Banco da empresa ${empresa}...\n"
echo
sleep 2
npx sequelize db:migrate
sleep 2
printf "${WHITE} >> Atualizando Frontend da ${empresa}...\n"
echo
sleep 2
cd /home/deploy/${empresa}/frontend
# npm prune --force > /dev/null 2>&1
# npm install --legacy-peer-deps
sed -i 's/3000/'"$frontend_port"'/g' server.js
NODE_OPTIONS="--max-old-space-size=4096 --openssl-legacy-provider" npm run build
test -f build/index.html || { echo "ERRO: build/index.html não gerado após o build do frontend"; exit 1; }
sleep 2
if [ "${instalar_api_oficial}" = "s" ] && [ -d "/home/deploy/${empresa}/api_oficial" ]; then
 printf "${WHITE} >> Atualizando API Oficial (modo FAST: só build + migrate)...\n"
 set -e
 cd /home/deploy/${empresa}/api_oficial
 npx prisma generate
 npm run build
 npx prisma migrate deploy
 npx prisma generate client
 sleep 2
fi
pm2 flush
pm2 reset all
pm2 start all
pm2 save
EOF
  app_rc=$?
  if [ "${app_rc}" -ne 0 ]; then
    printf "${RED} >> Falha no build do backend ou do frontend (código ${app_rc}). Deploy interrompido.${WHITE}\n"
    exit "${app_rc}"
  fi

  configura_pm2_startup

  sudo su - root <<EOF
    if systemctl is-active --quiet nginx; then
      sudo systemctl restart nginx
    elif systemctl is-active --quiet traefik; then
      sudo systemctl restart traefik.service
    else
      printf "${GREEN}Nenhum serviço de proxy (Nginx ou Traefik) está em execução.${WHITE}"
    fi
EOF

  verificar_api_oficial_no_ar || exit 1

  echo
  printf "${WHITE} >> Atualização do ${nome_titulo} concluída...\n"
  echo
  sleep 5
}

# Execução automática do fluxo de atualização
publica_reinicia_instancia
backup_app_atualizar
baixa_codigo_atualizar
