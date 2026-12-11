# Configuração do Eyezard

O código já está pronto. O que falta são as contas e chaves, que só você pode criar. A ordem abaixo é a mais rápida.

Resumo do que você vai juntar:

| Onde | O que | Vira |
| --- | --- | --- |
| Apple Developer | Team ID | secret `APPLE_TEAM_ID` |
| App Store Connect | API key (.p8, Key ID, Issuer ID) | secrets `APP_STORE_CONNECT_*` |
| OpenAI **ou** Azure OpenAI | API key | só no Web App da Azure |
| Você gera | segredo do app | Azure (`EYEZARD_APP_SECRET`) e secret `EYEZARD_APP_SECRET` |
| Azure | publish profile e domínio | secrets `AZURE_WEBAPP_PUBLISH_PROFILE`, `EYEZARD_BACKEND_HOST` |
| Meta (opcional) | App ID e Client Token | secrets `META_APP_ID`, `META_CLIENT_TOKEN` |

---

## 1. Apple

### 1.1 Team ID
[developer.apple.com/account](https://developer.apple.com/account) > **Membership details** > **Team ID** (10 caracteres).

### 1.2 Bundle ID
O padrão do projeto é `dev.tmdevlab.eyezard`. Se quiser outro, crie a variável `EYEZARD_BUNDLE_ID` no GitHub (passo 5).

Em **Certificates, Identifiers & Profiles** > **Identifiers** > **+** > **App IDs** > **App**:
- Bundle ID explícito: `dev.tmdevlab.eyezard`
- Capabilities: marque **Hotspot** e **Access Wi-Fi Information** (o SDK da Meta usa o Wi-Fi dos óculos para mandar a foto).

O build também tenta registrar isso sozinho, mas criar antes evita erro de provisioning no primeiro build.

### 1.3 App no App Store Connect
[appstoreconnect.apple.com](https://appstoreconnect.apple.com) > **Apps** > **+** > **Novo app**:
- Plataforma: iOS
- Nome: `Eyezard` (se já existir na loja, use `Eyezard POC`; o nome não aparece para ninguém no TestFlight interno)
- Idioma principal: Português (Brasil)
- Bundle ID: o do passo 1.2
- SKU: `eyezard`

### 1.4 API key do App Store Connect
**Usuários e acesso** > **Integrações** > **App Store Connect API** > **Chaves da equipe** > **+**:
- Nome: `GitHub Actions`
- Acesso: **Admin**. Precisa ser Admin porque o build usa a assinatura gerenciada na nuvem da Apple, que cria o certificado de distribuição sem Mac.
- Baixe o `.p8` (só dá para baixar uma vez). Anote o **Key ID** e o **Issuer ID** (no topo da página).

Se o Turbaloo já usa uma chave Admin, pode reaproveitar a mesma.

### 1.5 TestFlight
Depois do primeiro upload: **TestFlight** > **Testes internos** > crie um grupo e adicione você. Builds com o SDK da Meta só podem ir para teste interno (o workflow já marca isso).

---

## 2. OpenAI

[platform.openai.com/api-keys](https://platform.openai.com/api-keys) > **Create new secret key** (de preferência num projeto só para o Eyezard, para acompanhar o gasto). Ela vai **só** na Azure, no passo 3.3. Nunca no GitHub nem no app.

### 2.1 Alternativa: rodar o modelo na Azure (usa seus créditos)

Os mesmos modelos (`gpt-realtime-2.1-mini` e `gpt-realtime-2.1`) existem no Azure OpenAI, dentro do Microsoft Foundry, com a mesma API WebRTC. O código já suporta os dois: é só trocar a configuração do backend. Nesse caso você não precisa da chave da OpenAI.

1. [ai.azure.com](https://ai.azure.com) > crie um recurso Foundry (ou Azure OpenAI) numa região que tenha os modelos realtime em **Global Standard**. **East US 2** e **Sweden Central** são as que a Microsoft costuma citar. Pode ficar em grupo de recursos `eyezard-rg`.
2. Em **Modelos** > **Implantar modelo**, implante `gpt-realtime-2.1-mini` como **Global Standard**, com o nome de implantação igual ao do modelo. Se quiser o modelo maior também, implante `gpt-realtime-2.1`.
3. Na página do recurso, copie o **endpoint** (`https://<nome>.openai.azure.com`) e uma das **chaves**.
4. No passo 3.3, em vez de `OPENAI_API_KEY`, use:

| Nome | Valor |
| --- | --- |
| `REALTIME_PROVIDER` | `azure` |
| `AZURE_OPENAI_ENDPOINT` | o endpoint do recurso |
| `AZURE_OPENAI_API_KEY` | a chave do recurso |
| `AZURE_DEPLOYMENT_MINI` | opcional, se a implantação do mini tiver outro nome |
| `AZURE_DEPLOYMENT_FULL` | opcional, se a implantação do 2.1 tiver outro nome |

Nada muda no app nem no GitHub: o backend devolve para o app o endereço certo da conexão.

Diferenças:
- A transcrição do que você fala (o texto que aparece na tela) fica desligada na Azure, porque exige outra implantação. A conversa por voz não depende dela.
- Confira em **Cost Management** se o seu tipo de crédito cobre modelos do Foundry. Alguns créditos de assinatura têm restrições.
- O realtime tem cota própria na Azure. Se a implantação reclamar de cota, peça aumento na própria tela de implantação.

---

## 3. Azure

### 3.1 Segredo do app
Gere um valor aleatório (no terminal, ou em qualquer gerador de senha):

```bash
openssl rand -hex 32
```

Esse mesmo valor vai na Azure (3.3) e no GitHub (5). É ele que impede que qualquer pessoa use o seu backend.

### 3.2 Criar o Web App
Se a assinatura não tiver cota para um App Service novo, há dois caminhos: escolher o **plano que você já tem** (se for Linux, não pede cota nova) ou usar o **Container Apps** do passo 3.5 no lugar dos passos 3.2 a 3.4.

Portal da Azure > **Criar um recurso** > **Aplicativo Web**:
- Grupo de recursos: novo, `eyezard-rg`
- Nome: por exemplo `eyezard-api` (vira a variável `AZURE_WEBAPP_NAME`)
- Publicar: **Código**
- Pilha de runtime: **Node 22 LTS**
- Sistema operacional: **Linux**
- Região: **Brazil South**
- Plano: **Free F1** serve para a POC (B1 se quiser sem cold start)
- Aba **Implantação**: em **Autenticação básica**, deixe **Habilitar**. Sem isso não dá para baixar o publish profile.

### 3.3 Variáveis de ambiente
No Web App > **Configurações** > **Variáveis de ambiente** > **Configurações do aplicativo**:

| Nome | Valor |
| --- | --- |
| `OPENAI_API_KEY` | a chave do passo 2 (ou as variáveis do 2.1, se for usar a Azure) |
| `EYEZARD_APP_SECRET` | o valor do passo 3.1 |
| `DEFAULT_MODEL` | opcional: `gpt-realtime-2.1-mini` (padrão) ou `gpt-realtime-2.1` |

Salve. Em **Configurações** > **Configuração**, deixe **Somente HTTPS** ligado.

### 3.4 Credencial de deploy e domínio
- **Visão geral** > **Baixar perfil de publicação**. O conteúdo do arquivo inteiro vira o secret `AZURE_WEBAPP_PUBLISH_PROFILE`.
- **Visão geral** > **Domínio padrão** (algo como `eyezard-api-xxxx.brazilsouth-01.azurewebsites.net`). Ele vira o secret `EYEZARD_BACKEND_HOST` e a variável `AZURE_WEBAPP_HOST`.

### 3.5 Alternativa: Azure Container Apps
Roda o mesmo backend como contêiner, no plano de consumo, que desliga quando ninguém usa. A imagem é publicada pelo próprio GitHub em `ghcr.io/thiagomendes/eyezard-backend`.

1. **Publicar a imagem:** no GitHub, **Actions** > **Backend** > **Run workflow**. O job **image** publica a imagem.
2. **Deixar a imagem pública:** no seu perfil do GitHub > **Packages** > `eyezard-backend` > **Package settings** > **Change visibility** > **Public**. Ela só tem o código, que já é público. Nenhuma chave vai na imagem.
3. **Criar o app:** Portal da Azure > **Criar um recurso** > **Aplicativo de Contêiner**:
   - Grupo de recursos `eyezard-rg`, nome `eyezard-api`, região Brazil South, ambiente novo no plano **Consumo**.
   - Aba **Contêiner**: desmarque a imagem de início rápido. Origem: **Docker Hub ou outros registros**, tipo **Público**, servidor `ghcr.io`, imagem `thiagomendes/eyezard-backend:latest`. CPU 0,25 e memória 0,5 Gi bastam.
   - Na mesma aba, em **Variáveis de ambiente**, coloque as do passo 3.3 (ou do 2.1, se o modelo roda na Azure).
   - Aba **Entrada**: habilitada, tráfego de qualquer lugar, porta de destino **8080**.
4. **Endereço:** **Visão geral** > **URL do aplicativo**, sem o `https://`, vira o secret `EYEZARD_BACKEND_HOST`.

Com escala mínima 0, a primeira chamada depois de um tempo parado leva alguns segundos a mais.

Deploy automático (opcional): sem ele, para atualizar o backend você cria uma revisão nova em **Revisões**, que puxa a imagem `latest`. Para o GitHub fazer isso sozinho, rode no **Cloud Shell** do portal:

```bash
az ad sp create-for-rbac --name eyezard-github --role contributor \
  --scopes $(az group show -n eyezard-rg --query id -o tsv) --json-auth
```

O JSON que sair vira o secret `AZURE_CREDENTIALS`. Ele dá acesso só ao grupo `eyezard-rg`. Depois crie as variáveis `AZURE_CONTAINERAPP_NAME` (`eyezard-api`) e `AZURE_RESOURCE_GROUP` (`eyezard-rg`) no passo 5.

Nesse caminho, ignore `AZURE_WEBAPP_PUBLISH_PROFILE`, `AZURE_WEBAPP_NAME` e `AZURE_WEBAPP_HOST`.

---

## 4. Meta

Há dois caminhos. Para a POC, o primeiro basta.

### 4.1 Modo desenvolvedor (mais rápido)
Desde 9/12/2026 a Meta exige conta de desenvolvedor verificada para liberar o modo desenvolvedor.

1. Crie a conta no [Wearables Developer Center](https://wearables.developer.meta.com/) e faça a verificação de identidade (documento com foto e selfie).
2. Em **Team** > **Members**, toque em **Connect** na sua linha, informe o e-mail da conta Meta que você usa no app Meta AI, gere o link e aceite entrando com essa conta.
3. No app **Meta AI**: **Configurações** > **Informações do app**, toque **cinco vezes** no número da versão. Ligue **Modo de desenvolvedor** e confirme.

Deixe `META_APP_ID` e `META_CLIENT_TOKEN` vazios. O SDK pula a verificação do app. Se a chave desligar depois de uma atualização dos óculos, ligue de novo.

### 4.2 Registro oficial (opcional)
No [Wearables Developer Center](https://wearables.developer.meta.com/): crie o projeto do app iOS com o mesmo Bundle ID e Team ID, peça a permissão de **câmera** e copie o **App ID** e o **Client Token** para os secrets `META_APP_ID` e `META_CLIENT_TOKEN`. Nesse modo você também precisa estar num release channel do app como testador.

---

## 5. GitHub

No repo: **Settings** > **Secrets and variables** > **Actions**.

**Secrets** (aba Secrets):

| Nome | Valor | Obrigatório para |
| --- | --- | --- |
| `APPLE_TEAM_ID` | Team ID (1.1) | TestFlight |
| `APP_STORE_CONNECT_KEY_ID` | Key ID (1.4) | TestFlight |
| `APP_STORE_CONNECT_ISSUER_ID` | Issuer ID (1.4) | TestFlight |
| `APP_STORE_CONNECT_KEY_P8` | conteúdo do `.p8`, inteiro, com as linhas `BEGIN`/`END` | TestFlight |
| `EYEZARD_BACKEND_HOST` | domínio padrão do App Service (3.4) ou URL do Container App (3.5), sem `https://` | app já vir configurado |
| `EYEZARD_APP_SECRET` | o valor do 3.1 | app já vir configurado |
| `AZURE_WEBAPP_PUBLISH_PROFILE` | conteúdo do perfil de publicação (3.4) | deploy no App Service |
| `AZURE_CREDENTIALS` | JSON do `az ad sp create-for-rbac` (3.5) | deploy automático no Container Apps |
| `META_APP_ID` | opcional (4.2) | |
| `META_CLIENT_TOKEN` | opcional (4.2) | |

**Variables** (aba Variables):

| Nome | Valor |
| --- | --- |
| `AZURE_WEBAPP_NAME` | nome do Web App (3.2), se usar App Service |
| `AZURE_WEBAPP_HOST` | domínio padrão (3.4), usado no health check |
| `AZURE_CONTAINERAPP_NAME` | nome do Container App (3.5), se usar Container Apps |
| `AZURE_RESOURCE_GROUP` | `eyezard-rg` (3.5) |
| `EYEZARD_BUNDLE_ID` | só se não usar `dev.tmdevlab.eyezard` |

Se preferir não embutir o segredo no build, deixe `EYEZARD_APP_SECRET` e `EYEZARD_BACKEND_HOST` fora do GitHub e digite os dois em **Ajustes** dentro do app (o segredo fica no Keychain).

Sobre o repo ser público: os secrets não aparecem nos logs (o GitHub mascara) e não são entregues a pull requests de forks. Nada de chave fica no código.

---

## 6. Primeiro build

1. **Actions** > **Backend** > **Run workflow**. No fim, o health check deve responder `{"ok":true,"configured":true}`.
2. **Actions** > **iOS** > **Run workflow**. O job **TestFlight** arquiva, assina e envia. O processamento na Apple leva alguns minutos.
3. Instale pelo app TestFlight.

Daí em diante, cada push no `main` que mexe em `ios/` ou `backend/` publica sozinho.

## 7. Usando

1. Pareie os óculos com o iPhone pelo Meta AI, como sempre.
2. No Eyezard: **Conectar** (abre o Meta AI para autorizar) e depois **Câmera** (libera a foto).
3. **Conversar**. Fale normalmente.
   - Um toque no touchpad dos óculos pausa; outro retoma.
   - Fechar as hastes encerra.
   - "O que eu tô vendo?" tira uma foto e o modelo descreve.

## 8. Problemas comuns

| Sintoma | Causa provável |
| --- | --- |
| Job TestFlight "skipped" com aviso de secrets | falta algum secret do passo 5 |
| `No profiles for ... were found` ou erro de certificado | chave da API sem acesso Admin, ou Bundle ID sem as capabilities do 1.2 |
| Upload recusado com bundle id desconhecido | o app do passo 1.3 não existe ou usa outro Bundle ID |
| App mostra "O backend recusou o segredo do app" | `EYEZARD_APP_SECRET` diferente entre Azure e app |
| App mostra "backend está sem a chave da OpenAI ou da Azure" | faltou `OPENAI_API_KEY`, ou `AZURE_OPENAI_ENDPOINT`/`AZURE_OPENAI_API_KEY` com `REALTIME_PROVIDER=azure` |
| "O serviço de voz recusou a conexão" com `OperationNotSupported` | a implantação não é de um modelo realtime, ou o nome não bate com `AZURE_DEPLOYMENT_*` |
| Áudio sai pelo iPhone e não pelos óculos | os óculos não estão conectados como fone Bluetooth; confira em Ajustes > Bluetooth |
| "Olhar" diz que a câmera não foi liberada | toque em **Câmera** no app para autorizar pelo Meta AI |
| Logs do backend | App Service: **Fluxo de log**. Container Apps: **Monitoramento** > **Fluxo de log** |
| Container App não sobe com erro de imagem | a imagem no GitHub ainda está privada (3.5, item 2) |
