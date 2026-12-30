# maveric-deploy-base

Publica projetos Docker Compose em um servidor Linux via SSH. O mesmo `deploy.sh` pode ser usado em vários projetos. Execute-o **na raiz da aplicação**. É nessa pasta que ele procura o `.env`, o arquivo Compose e os arquivos a enviar.

## Primeiro uso

Na máquina local, tenha Bash, GNU tar ou bsdtar, Docker Compose v2 e o cliente OpenSSH. Para usar senha, instale também o `sshpass`. No servidor, o usuário SSH precisa de um shell compatível com `sh`, `tar`, `flock`, GNU `mv`, permissão de escrita no destino e acesso direto ao Docker. Use um Compose com suporte a múltiplos `--env-file`, `pull --ignore-buildable` e `up --wait --wait-timeout`.

Em um projeto vizinho a este repositório, prepare a configuração local.

```bash
# Preserve o .env existente, se houver.
cp -n ../maveric-deploy-base/.env.exemple .env
chmod 600 .env
```

Edite o `.env` conforme a tabela abaixo. Se o projeto já usa `.env` para a aplicação, mantenha as variáveis de deploy separadas das que serão enviadas ao servidor. Você pode fornecer as opções de deploy pelo ambiente e criar um `.env.app` só com os dados da aplicação. Inclua `.env` e `.env.*` no `.gitignore` do projeto e preserve apenas modelos sem segredos.

```bash
# Valide o pacote localmente.
../maveric-deploy-base/deploy.sh --check

# Após conferir o destino e a chave do servidor, publique.
../maveric-deploy-base/deploy.sh

# Para sobrescrever apenas a versão em uma chamada
DEPLOY_VERSION=1.2.3 ../maveric-deploy-base/deploy.sh
```

Também é possível copiar `deploy.sh` para a raiz do projeto, executar `chmod +x deploy.sh` e usar `./deploy.sh`. Consulte `./deploy.sh --help` para ver as opções.

## Escolha do código

| Comando | Código enviado |
| --- | --- |
| `./deploy.sh` | Arquivos atuais da aplicação, inclusive alterações sem commit e arquivos novos nas pastas selecionadas. |
| `./deploy.sh -b feature/pagamentos` | Último commit da branch local `feature/pagamentos`. Se ela não existir, usa a cópia local de `origin/feature/pagamentos`. |
| `./deploy.sh -t v1.2.3` | Commit da tag local `v1.2.3`. |

Use apenas uma das opções `-b` e `-t` por vez. Ambas exigem Git e extraem os arquivos da referência em uma pasta temporária, sem trocar de branch nem alterar seus arquivos. O script não executa `git fetch`. Atualize as referências antes de publicar se precisar de mudanças do remoto.

O Compose e os caminhos de `DEPLOY_FILES` vêm do código selecionado. A configuração de deploy e o arquivo indicado em `DEPLOY_APP_ENV` continuam locais. A seleção de branch ou tag não altera `DEPLOY_VERSION`.

Para validar qualquer uma das três opções sem publicar, acrescente `--check`, por exemplo `./deploy.sh -t v1.2.3 --check`.

## Configuração

Use uma linha `CHAVE=valor` por opção. Variáveis do ambiente têm prioridade, inclusive quando vazias. Sem `.env`, forneça todas as opções obrigatórias pelo ambiente. O script aceita aspas externas simples ou duplas, lê os valores literalmente e ignora chaves desconhecidas. Coloque comentários em linhas separadas. Não use `export`, expansão de variáveis ou comandos no arquivo.

| Variável | Como preencher |
| --- | --- |
| `SSH_HOST` | Nome do servidor ou IPv4, sem protocolo nem porta. |
| `SSH_PORT` | Porta SSH de 1 a 65535. |
| `SSH_USER` | Login no servidor. |
| `SSH_PASSWORD` | Opcional. Vazio usa chave ou agente SSH em modo não interativo. Com senha, o script a passa ao `sshpass` por um descritor de arquivo. |
| `DEPLOY_PROJECT` | Nome estável do projeto Compose. Use letras minúsculas, números, `_` e `-`. Comece com letra ou número. |
| `DEPLOY_DIR` | Pasta exclusiva no servidor, por exemplo `/srv/minha-app` ou `~/apps/minha-app`, sem barra final. |
| `DEPLOY_VERSION` | Versão explícita de até 64 caracteres. Comece com letra ou número e use apenas letras, números, `.`, `_` e `-`. |
| `DEPLOY_WAIT_TIMEOUT` | Tempo máximo de espera pelos serviços, em segundos, de 1 a 3600. |
| `DEPLOY_COMPOSE_FILE` | Caminho relativo do Compose, incluído automaticamente no pacote. |
| `DEPLOY_FILES` | Opcional. Arquivos e pastas adicionais separados por espaços, por exemplo `"Dockerfile .dockerignore src package.json package-lock.json"`. Deixe vazio se bastar o Compose. |
| `DEPLOY_APP_ENV` | Opcional. Nome de um arquivo `.env.*` na raiz, como `.env.app`. Será o `.env` da versão publicada, com permissão `600`. Se vazio, a versão recebe um `.env` vazio. |

Antes da primeira publicação, confira a impressão digital da chave SSH com o administrador e registre a chave em `known_hosts` para o host e a porta configurados. O script exige uma chave conhecida. Prefira autenticação por chave e use o gerenciador de segredos do CI para fornecer senhas.

## O que entra no pacote

Liste explicitamente os arquivos e contextos de build. Use caminhos relativos à raiz, sem espaços, curingas, `.`, `..` ou links simbólicos nas entradas. O script exclui `.git`, `.env*`, `node_modules`, `.venv`, `__pycache__`, `*.pyc` e `.DS_Store`. Revise as pastas incluídas, pois outros arquivos locais dentro delas também serão enviados.

O `.env` de deploy fica na máquina local. Mantenha credenciais SSH fora do arquivo da aplicação. Se a raiz for um contexto de build, inclua `.env*` e `release.env` no `.dockerignore` e envie esse arquivo em `DEPLOY_FILES`.

O script gera `release.env` com `DEPLOY_VERSION` e `RELEASE_ID`. O Compose lê primeiro o `.env` da aplicação e depois `release.env`. Para usar a versão na imagem e no contêiner, adapte este exemplo.

```yaml
services:
  app:
    image: "registry.example.com/minha-app:${DEPLOY_VERSION}"
    environment:
      APP_VERSION: "${DEPLOY_VERSION}"
```

## Como a publicação funciona

1. O script monta uma cópia temporária e executa `docker compose config --quiet`. Com `--check`, termina aqui, sem SSH, build ou verificação das credenciais.
2. Envia o pacote por SSH. O servidor usa `flock` para bloquear outro deploy no mesmo destino e extrai os arquivos em `DEPLOY_DIR/releases/<versão>-<data UTC>-<identificador>`.
3. Valida o Compose no servidor, baixa as imagens sem build local, executa `build --pull` e inicia os serviços com `up -d --wait`. Defina `healthcheck` nos serviços cuja prontidão precisa ser verificada.
4. Quando a inicialização termina com sucesso, atualiza o link `DEPLOY_DIR/current`. Cada versão mantém o próprio `.env`. As versões antigas e as tentativas com falha permanecem no servidor.

Use um `DEPLOY_PROJECT` exclusivo e constante para reutilizar os volumes nomeados. Para dados persistentes, evite caminhos relativos dentro da pasta de cada versão. Planeje a limpeza das versões antigas, que podem conter segredos da aplicação.

**Em caso de falha**, `current` não avança se o Compose falhar. Serviços ou migrações já podem ter sido alterados. Verifique o estado no servidor antes de republicar uma versão anterior. O script não executa rollback automático nem remove volumes.
