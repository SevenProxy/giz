# giz

Um explorador de arquivos de terminal (estilo yazi, bem minimalista) escrito em
Zig 0.16 para servir como laboratório de **alocação e lifetimes**.

## Uso

```sh
zig build
./zig-out/bin/giz          # abre o diretório atual
./zig-out/bin/giz /tmp     # abre um caminho específico
zig build run -- /tmp      # compila e roda
zig build test             # testes (com detecção de vazamento)
```

Teclas: `↑↓` navega, `Enter` entra no diretório, `Backspace` sobe, `PgUp/PgDn`
pula páginas, `q` ou `Ctrl-C` sai. O painel inferior mostra os primeiros bytes
do arquivo selecionado.

## Estrutura

| Arquivo | Papel |
| --- | --- |
| `src/filesystem.zig` | listagem, metadata, ordenação, formatação de tamanho |
| `src/app.zig` | estado da navegação e donos da memória |
| `src/terminal.zig` | modo raw, parser de teclas, tamanho da janela |
| `src/ui.zig` | desenho na tela, sem alocação por frame |
| `src/main.zig` | liga os módulos e controla o loop |

## Gerenciamento de memória: o ponto central

Em Rust o compilador te obriga a provar quem possui cada valor. Em Zig não
existe borrow checker nem GC: **quem aloca, libera**. A vantagem é que isso é
explícito e previsível; o custo é que você precisa desenhar os donos.

A regra que guiou o projeto: *junte coisas que morrem juntas no mesmo
allocator*.

| Recurso | Dono | Vida |
| --- | --- | --- |
| argumentos da CLI | `init.arena` | até o processo sair |
| nomes/metadados da listagem | `listing_arena` | até o próximo `reload` |
| path atual | `path_buf` (array fixo) | enquanto o `App` existe |
| status e preview | buffers fixos | enquanto o `App` existe |
| buffer de leitura do teclado | `Input.buffer` | enquanto o `Input` existe |
| buffer de escrita na tela | `out_buf` em `main` | enquanto o loop roda |

### Por que uma arena para a listagem

`filesystem.list` recebe um `Allocator` e coloca **tudo** nele: cada `name`
copiado (`arena.dupe`) e cada entrada do `ArrayList`. Isso funciona porque o
diretório inteiro é um lote com um único tempo de vida: quando você navega, o
lote antigo inteiro morre junto.

Dois detalhes importantes:

1. `Dir.Iterator.next()` devolve um `Entry.name` que é **empréstimo** do buffer
   interno do iterador e é invalidado no próximo `next()`. É o mesmo problema
   que um `&str` em Rust apontando para um buffer reutilizado. Copiar para a
   arena é o que transforma esse empréstimo em dado estável.
2. `App.reload` chama `arena.reset(.retain_capacity)`. Isso libera tudo de uma
   vez mas mantém o bloco grande alocado para reutilizar na próxima listagem —
   análogo a `Vec::clear()` mantendo `capacity`, só que para vários objetos ao
   mesmo tempo.

Repare que `list` devolve só `.items` (um slice) e descarta o `ArrayList`. Com
um allocator normal isso seria um vazamento de capacidade; com arena é
intencional: o free individual é um no-op, a arena é a única dona.

### Por que buffers fixos no resto

Path, status, preview e linhas da interface têm tamanho máximo conhecido.
`std.fmt.bufPrint` escreve nesses buffers e devolve uma fatia deles: zero
alocações por frame, zero fragmentação, zero chamadas de `free`. O `ui.render`
nunca chama `allocPrint`.

### Structs que apontam para si mesmas

`std.Io.File.Reader` e `std.Io.File.Writer` guardam um ponteiro para o próprio
buffer e a vtable usa `@fieldParentPtr` para voltar ao struct. Consequência:
**não copie esses structs depois de inicializados**. Por isso `Input.init` é um
método que recebe `*Input` e o chamador faz `var input: Input = undefined;
input.init(...)`. O mesmo vale para `var out = file.writer(...)` em `main`.

### Erros e limpeza

Zig não tem `Drop`. A limpeza é escrita com `defer`/`errdefer` ao lado da
aquisição: `defer dir.close(io)`, `defer app.deinit()`, `defer raw.exit()`.
`try` propaga o erro e os `defer` rodam na ordem inversa. Os testes usam
`std.testing.allocator`, que falha se qualquer byte alocado não for liberado.

### Comparando com o que você já sabe de Rust

- `[]const u8` em Zig é só `(ponteiro, tamanho)` — não carrega lifetime.
  Você tem que garantir que o dono viva mais que a fatia (foi o que o `dupe`
  resolveu).
- `ArenaAllocator` ≈ um arena crate/`bumpalo`: alocação barata, liberação em
  bloco, sem free individual.
- `Allocator` explícito ≈ trocar o allocator global do Rust por parâmetro em
  cada função que aloca.
- `error` sets são como `Result<T, E>` com o tipo `E` fixado na assinatura;
  `catch` é o `match`/`unwrap_or_else`.

### Exercícios para praticar

1. Troque `listing_arena` por `init.gpa` sem liberar as entradas e rode
   `zig build test`: o testing allocator acusa o vazamento.
2. Remova o `arena.dupe` em `filesystem.list` e navegue: os nomes ficam
   corrompidos porque o buffer do iterador foi reutilizado.
3. Troque `.retain_capacity` por `.free_all` no `reload` e observe o custo de
   syscall em navegações repetidas.
4. Troque um `bufPrint` do `ui` por `allocPrint` sem liberar: o teste de frame
   vai mostrar a diferença de alocação.
