# DevicePreview

Plugin do Roblox Studio que mostra a UI do jogo como ficaria em outro aparelho.

- **Edit:** só escolhe o aparelho (o perfil fica salvo para o Play).
- **Play (cliente):** espelha o `PlayerGui` ao vivo (mesmos textos e telas abertas), atualizando a cada 0,5 s.
  A janela abre encaixada à direita do Studio. A versão aparece no canto superior direito.
- A UI é clonada (sem scripts) num frame com a resolução lógica do aparelho; o próprio Roblox refaz o layout.

## Arquivos
- `src/DevicePreviewLoader.server.lua`: o único arquivo instalado no Studio. Cria a janela e os botões
  **Device Preview** (abrir/fechar) e **Recarregar**.
- `src/DevicePreview.lua + src/Sandbox.lua`: o preview em si. O carregador busca este arquivo num servidor local e o executa.
- `serve.ps1`: o servidor local (127.0.0.1:34875).

## Instalar em qualquer PC (atualiza sozinho pelo GitHub)
No PowerShell:
```powershell
New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\Roblox\Plugins" | Out-Null
Invoke-WebRequest "https://raw.githubusercontent.com/devtorael/DevicePreview/main/src/DevicePreviewLoader.server.lua" -OutFile "$env:LOCALAPPDATA\Roblox\Plugins\DevicePreviewLoader.lua"
```
Abra o Studio e aceite o pedido de acesso HTTP do plugin. O código vem do GitHub sempre que o Studio abre ou você
clica **Recarregar** (aba Plugins).

## Instalar (uma vez)
```powershell
Remove-Item "$env:LOCALAPPDATA\Roblox\Plugins\DevicePreview.lua" -ErrorAction SilentlyContinue
Copy-Item "src\DevicePreviewLoader.server.lua" "$env:LOCALAPPDATA\Roblox\Plugins\DevicePreviewLoader.lua" -Force
```
Reabra o Studio. Na primeira busca o Studio pede permissão para o plugin acessar `127.0.0.1`: aceite.

## Atualizar sem reabrir o Studio
1. Deixe `.\serve.ps1` rodando num terminal.
2. Edite `src/DevicePreview.lua`.
3. No Studio, aba Plugins, clique **Recarregar** (em Edit). A versão no canto muda.
4. O Play usa a última versão carregada no Edit.

Sem o servidor, o carregador usa a última versão salva.

## Modo Interativo (botão "Interativo")
Em vez de espelhar, o plugin roda **uma segunda vez** o código de UI do cliente (StarterGui + StarterPlayerScripts)
dentro da tela do aparelho, com o tamanho, o toque e o `ViewportSize` do perfil. Dá pra abrir telas e clicar.
- Dados falsos: o `ProfileTemplate` do jogo (jogador novo, tutorial completo).
- Servidor falso: `FireServer`/`InvokeServer` só aparecem no log da janela; compras de Robux são simuladas (`$`).
- Nada do jogo é alterado: escritas em objetos que não são do sandbox são ignoradas.
- Trocar de aparelho reinicia a UI no tamanho novo; "Atualizar" reinicia também.
- Telas que dependem de resposta do servidor (loja com estoque, leilão...) abrem vazias até ter stubs.

## Menu "Telas" (no Interativo)
Abre qualquer tela, inclusive as de ProximityPrompt e modais: Gem Shop, Merchant, Ticket Shop, Starter Pack, Plus,
Daily Rewards (pode resgatar / já resgatou), Quests, Roleta, Leilão e Clã (sem clã, líder, membro, criar, procurar).
Embaixo, "Mostrar/esconder ScreenGui" liga qualquer ScreenGui do jogo.
- As telas são abertas pelas funções do próprio controller (`src/Scenarios.lua`, lista `Screens`).
- O servidor falso (`Stubs`) responde com dados gerados pelas funções do Config (rotação do Merchant, estoque da
  Ticket Shop, quests do dia...), então os valores são sempre possíveis no jogo. Compras e resgates são simulados.
- Nova tela = nova entrada em `Screens` (e um stub, se ela pedir dados ao servidor).

## Modo celular no Play
Com a janela aberta (em Edit) e um perfil de toque escolhido, o plugin define `Workspace.DebugControlType = "MOBILE"`
(lido por `Utils.General.GetControlType`, só no Studio). O próximo Play monta a UI como celular. Fechar a janela ou
escolher o perfil PC remove o atributo.

## Regras de aparelho
Um LocalScript com `TouchEnabled` e `Thickness *= X` é emulado: nos perfis de toque, os UIStrokes
sob o pai desse script são multiplicados por X na cópia. Não roda se o cliente já for de toque (emulação do Studio).

## Calibrar
Os tamanhos lógicos em `PROFILES` são estimativas. No celular, `workspace.CurrentCamera.ViewportSize` dá o valor exato.

## Limites
- Scripts que calculam tamanhos pelo `AbsoluteSize`/`ViewportSize` usam a tela do Studio: ligue o simulador do Studio
  numa resolução parecida com a do aparelho.
- Botões na cópia não são clicáveis (é só visual).
