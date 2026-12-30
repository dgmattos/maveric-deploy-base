#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

falhar() { printf '[deploy] %s\n' "$*" >&2; exit 1; }
exigir() { command -v "$1" >/dev/null || falhar "Comando necessário não encontrado: $1"; }

ajuda() {
  cat <<'FIM'
Uso: ./deploy.sh [-b BRANCH | -t TAG] [--check]
Execute na raiz do projeto. Sem -b ou -t, usa o código atual, inclusive
alterações sem commit. A configuração vem do ambiente ou do .env local.
  -b NOME  Usa a branch local ou, se ausente, a cópia local de origin/NOME.
  -t NOME  Usa a tag disponível localmente.
  --check  Monta e valida o pacote sem acessar o servidor.
  --help   Exibe esta ajuda.
FIM
}

ler_opcoes() {
  referencia=""
  somente_validar=false
  while (( $# )); do
    case "$1" in
      -b|-t)
        [[ -z "$referencia" ]] || falhar "Informe apenas uma branch (-b) ou uma tag (-t)"
        [[ -n "${2:-}" && "${2:-}" != -* ]] || falhar "Informe um nome após $1"
        if [[ "$1" == -b ]]; then
          referencia="refs/heads/$2"
        else
          referencia="refs/tags/$2"
        fi
        shift 2 ;;
      --check) somente_validar=true; shift ;;
      --help|-h) ajuda; exit 0 ;;
      *) falhar "Opção desconhecida. Consulte ./deploy.sh --help" ;;
    esac
  done
}

# Só aceita as chaves conhecidas. O conteúdo do .env nunca é executado.
ler_configuracao() {
  local linha chave valor
  [[ -f .env ]] || return 0
  [[ -r .env ]] || falhar "Sem permissão para ler .env"
  while IFS= read -r linha || [[ -n "$linha" ]]; do
    linha="${linha%$'\r'}"
    [[ "$linha" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=(.*)$ ]] || continue
    chave="${BASH_REMATCH[1]}"
    valor="${BASH_REMATCH[2]}"
    case "$chave" in
      SSH_HOST|SSH_PORT|SSH_USER|SSH_PASSWORD|DEPLOY_PROJECT|DEPLOY_DIR|DEPLOY_VERSION|\
      DEPLOY_WAIT_TIMEOUT|DEPLOY_COMPOSE_FILE|DEPLOY_FILES|DEPLOY_APP_ENV) ;;
      *) continue ;;
    esac
    # Uma variável externa vazia também prevalece, inclusive SSH_PASSWORD.
    [[ -z "${!chave+x}" ]] || continue
    valor="${valor#"${valor%%[![:space:]]*}"}"
    valor="${valor%"${valor##*[![:space:]]}"}"
    if [[ "$valor" == \"*\" || "$valor" == \'*\' ]]; then
      valor="${valor:1:${#valor}-2}"
    fi
    printf -v "$chave" '%s' "$valor"
  done < .env
}

validar_destino() {
  local chave
  for chave in SSH_HOST SSH_USER SSH_PORT DEPLOY_PROJECT DEPLOY_DIR DEPLOY_VERSION DEPLOY_WAIT_TIMEOUT DEPLOY_COMPOSE_FILE; do
    [[ -n "${!chave:-}" ]] || falhar "Variável obrigatória ausente: $chave"
  done
  validar_ssh
  [[ "$DEPLOY_WAIT_TIMEOUT" =~ ^[0-9]{1,4}$ ]] && (( 10#$DEPLOY_WAIT_TIMEOUT >= 1 && 10#$DEPLOY_WAIT_TIMEOUT <= 3600 )) || falhar "DEPLOY_WAIT_TIMEOUT deve estar entre 1 e 3600"
  [[ "$DEPLOY_PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || falhar "DEPLOY_PROJECT inválido"
  [[ "$DEPLOY_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$ ]] || falhar "DEPLOY_VERSION inválida"
  [[ "$DEPLOY_DIR" =~ ^(~)?/[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$ ]] || falhar "Use uma pasta exclusiva em /caminho ou ~/caminho para DEPLOY_DIR"
  [[ "$DEPLOY_DIR/" != *'/../'* && "$DEPLOY_DIR/" != *'/./'* ]] || falhar "DEPLOY_DIR não admite . ou .."
}

validar_ssh() {
  [[ "$SSH_HOST" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || falhar "SSH_HOST inválido"
  [[ "$SSH_USER" =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] || falhar "SSH_USER inválido"
  [[ "$SSH_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$SSH_PORT >= 1 && 10#$SSH_PORT <= 65535 )) || falhar "SSH_PORT deve estar entre 1 e 65535"
  [[ "${SSH_PASSWORD:-}" != *$'\n'* && "${SSH_PASSWORD:-}" != *$'\r'* ]] || falhar "SSH_PASSWORD deve ocupar uma linha"
}

validar_caminho() {
  local caminho="$1"
  [[ "$caminho" =~ ^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$ ]] || falhar "Caminho relativo inválido: $caminho"
  case "/$caminho/" in
    */../*|*/./*|*/.env*|*/.git/*|/release.env/) falhar "Caminho reservado ou inseguro: $caminho" ;;
  esac
}

validar_arquivo() {
  local caminho="$1"
  [[ -e "$caminho" && ! "$caminho" -ef .env ]] || falhar "Entrada ausente ou reservada: $caminho"
  while true; do
    [[ ! -L "$caminho" ]] || falhar "Link simbólico no caminho: $caminho"
    [[ "$caminho" == */* ]] || break
    caminho="${caminho%/*}"
  done
}

extrair_referencia() {
  local ref="$referencia" objeto commit
  exigir git
  git check-ref-format "$ref" || falhar "Nome de branch ou tag inválido: $ref"
  git rev-parse --show-toplevel >/dev/null || falhar "Execute em um repositório Git"
  if [[ "$ref" == refs/heads/* ]] && ! git show-ref --verify --quiet "$ref"; then
    ref="refs/remotes/origin/${ref#refs/heads/}"
  fi
  objeto="$(git show-ref --verify --hash "$ref" 2>/dev/null)" || falhar "Referência Git não encontrada: $referencia"
  commit="$(git rev-parse --verify --quiet "$objeto^{commit}")" || falhar "A referência não aponta para um commit: $ref"
  printf 'Usando %s no commit %s\n' "$ref" "$commit"
  mkdir "$temporario/origem"
  git archive --format=tar "$commit" -- "$@" | tar -xpf - -C "$temporario/origem"
}

copiar_arquivos() (
  local caminho
  for caminho in "$@"; do validar_caminho "$caminho"; done
  if [[ -n "$referencia" ]]; then
    extrair_referencia "$@"
    cd "$temporario/origem"
  fi
  for caminho in "$@"; do validar_arquivo "$caminho"; done
  [[ -f "$DEPLOY_COMPOSE_FILE" ]] || falhar "DEPLOY_COMPOSE_FILE deve ser um arquivo"
  tar "${opcoes_tar[@]}" --exclude='.git' --exclude='.env*' --exclude='.DS_Store' \
    --exclude='node_modules' --exclude='.venv' --exclude='__pycache__' --exclude='*.pyc' \
    -cf - -- "$@" | tar -xpf - -C "$projeto"
)

# O Compose local valida uma cópia isolada, sem acesso ao .env de deploy pelo pacote.
preparar_pacote() {
  local caminho
  local -a arquivos opcoes_tar
  if [[ -n "${DEPLOY_FILES:-}" ]]; then
    read -r -a arquivos <<< "$DEPLOY_FILES"
  fi
  arquivos+=("$DEPLOY_COMPOSE_FILE")
  mkdir "$projeto"
  opcoes_tar=(--no-xattrs --no-acls)
  if [[ "$(tar --version)" == *bsdtar* ]]; then
    opcoes_tar+=(--no-fflags --no-mac-metadata)
  fi
  export COPYFILE_DISABLE=1
  copiar_arquivos "${arquivos[@]}"
  for caminho in "${arquivos[@]}"; do
    [[ -e "$projeto/$caminho" ]] || falhar "Entrada excluída do pacote: $caminho"
  done
  preparar_ambiente
  (
    cd "$projeto"
    unset DEPLOY_VERSION RELEASE_ID
    docker compose --project-directory . --env-file .env --env-file release.env \
      -p "$DEPLOY_PROJECT" -f "$DEPLOY_COMPOSE_FILE" config --quiet
  )
  tar "${opcoes_tar[@]}" -czf "$temporario/pacote.tar.gz" -C "$projeto" .
}

preparar_ambiente() {
  if [[ -n "${DEPLOY_APP_ENV:-}" ]]; then
    [[ "$DEPLOY_APP_ENV" =~ ^\.env\.[a-zA-Z0-9_.-]+$ && -f "$DEPLOY_APP_ENV" && ! -L "$DEPLOY_APP_ENV" && ! "$DEPLOY_APP_ENV" -ef .env ]] \
      || falhar "DEPLOY_APP_ENV deve indicar um arquivo .env.* separado do .env de deploy"
    cp "$DEPLOY_APP_ENV" "$projeto/.env"
  else
    : > "$projeto/.env"
  fi
  chmod 600 "$projeto/.env"
  printf 'DEPLOY_VERSION=%s\nRELEASE_ID=%s\n' "$DEPLOY_VERSION" "$release_id" > "$projeto/release.env"
}

# O shell remoto recebe o programa por argumento e o pacote pela entrada padrão.
programa_remoto() {
  cat <<'REMOTO'
set -eu
umask 077
destino=$1
release=$2
projeto=$3
arquivo=$4
tempo=$5
case "$destino" in '~/'*) destino="$HOME/${destino#??}" ;; esac
for comando in docker tar flock; do
  command -v "$comando" >/dev/null || { echo "Comando ausente no servidor: $comando" >&2; exit 1; }
done
mkdir -p "$destino/releases"
exec 9>"$destino/.deploy.lock"
flock -n 9 || { echo "Já existe um deploy em andamento." >&2; exit 1; }
pasta="$destino/releases/$release"
mkdir "$pasta"
cd "$pasta"
tar -xzpf -
test -f "$arquivo" && test -f .env && test -f release.env || { echo "Pacote incompleto." >&2; exit 1; }

unset DEPLOY_VERSION RELEASE_ID
compose() {
  docker compose --project-directory . --env-file .env --env-file release.env -p "$projeto" -f "$arquivo" "$@"
}
compose config --quiet
compose pull --ignore-buildable
compose build --pull
if ! compose up -d --wait --wait-timeout "$tempo"; then
  compose ps --all || true
  echo "Falha ao iniciar os serviços. Confira $pasta. Não há rollback automático." >&2
  exit 1
fi
ln -s "releases/$release" "$destino/.current-$release"
mv -Tf "$destino/.current-$release" "$destino/current"
printf 'Versão ativa em %s/current\n' "$destino"
REMOTO
}

publicar() {
  local comando
  local -a conexao
  # Os argumentos são validados por listas restritas que não admitem aspas.
  comando="set -- '$DEPLOY_DIR' '$release_id' '$DEPLOY_PROJECT' '$DEPLOY_COMPOSE_FILE' '$DEPLOY_WAIT_TIMEOUT'
$(programa_remoto)"
  conexao=(ssh -T -o StrictHostKeyChecking=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -p "$SSH_PORT")
  if [[ -n "${SSH_PASSWORD:-}" ]]; then
    exigir sshpass
    sshpass -d 3 "${conexao[@]}" -o NumberOfPasswordPrompts=1 "$SSH_USER@$SSH_HOST" "$comando" \
      3<<< "$SSH_PASSWORD" < "$temporario/pacote.tar.gz"
  else
    "${conexao[@]}" -o BatchMode=yes "$SSH_USER@$SSH_HOST" "$comando" < "$temporario/pacote.tar.gz"
  fi
}

ler_opcoes "$@"
ler_configuracao
export -n SSH_PASSWORD
validar_destino
exigir docker
exigir tar
temporario="$(mktemp -d /tmp/deploy.XXXXXXXX)"
trap 'rm -rf -- "$temporario"' EXIT
projeto="$temporario/projeto"
release_id="$DEPLOY_VERSION-$(date -u +%Y%m%d%H%M%S)-${temporario##*.}"
printf 'Validando %s na versão %s...\n' "$DEPLOY_PROJECT" "$DEPLOY_VERSION"
preparar_pacote
if [[ "$somente_validar" == true ]]; then
  printf 'Pacote validado. Nenhuma conexão SSH foi realizada.\n'
  exit 0
fi
exigir ssh
printf 'Publicando em %s...\n' "$SSH_HOST"
publicar
