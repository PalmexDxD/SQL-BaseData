# NormalizarVendas (C#)

Le um ficheiro Excel (`.xlsx`) ou CSV desnormalizado (12 colunas) e popula
4 tabelas normalizadas a 3FN em PostgreSQL.

## Requisitos
- .NET 8 SDK
- PostgreSQL com o schema criado (`schema.sql`)

## Passo a passo
1. **Criar a base de dados e o schema:**
   ```bash
   createdb vendas
   psql -U postgres -d vendas -f schema.sql
   ```

2. **Restaurar pacotes e correr:**
   ```bash
   dotnet restore
   dotnet run -- --arquivo vendas_desnormalizada.xlsx \
       --host localhost --port 5432 \
       --dbname vendas --user postgres --password segredo
   ```

## Opcoes
| Opcao | Default |
|-------|---------|
| `--arquivo` | `vendas_desnormalizada.xlsx` |
| `--host` | `localhost` |
| `--port` | `5432` |
| `--dbname` | `vendas` |
| `--user` | `postgres` |
| `--password` | `postgres` |

## Notas
- Aceita `.xlsx` (via ClosedXML) ou `.csv` UTF-8 com cabecalho.
- Todas as insercoes usam `ON CONFLICT DO NOTHING` → pode correr repetidamente.
- Precos e taxas usam `decimal` (sem erros de ponto flutuante).
- O preco unitario e guardado **tambem** nos itens (snapshot historico da venda).
