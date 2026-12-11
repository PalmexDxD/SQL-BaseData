"""
normalizar_vendas.py  (v2 - PROTECOES E EXCEPTIONS)
Le um .xlsx/.csv desnormalizado, VALIDA linha a linha,
reporta erros (com numero de linha) e popula as 4 tabelas 3FN.

Modos:
    --strict  -> aborta na 1a linha invalida (exit code 1)
    (default) -> acumula erros, NAO insere NADA se houver linhas invalidas

Uso:
    python normalizar_vendas.py --arquivo vendas_desnormalizada.xlsx \
        --host localhost --port 5432 --dbname vendas \
        --user postgres --password segredo [--strict]
"""
import argparse, re, sys
from decimal import Decimal, InvalidOperation
from datetime import date

NIF_RE   = re.compile(r"^[0-9]{9}$")
EMAIL_RE = re.compile(r"^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$", re.I)

MAX_PRECO = Decimal("99999999.99")
MAX_QTD   = 1_000_000


def ler_folha(caminho):
    """Devolve (cabecalho, [dict, ...]). Lanca FileNotFoundError/ValueError."""
    try:
        if caminho.lower().endswith((".xlsx", ".xlsm")):
            import openpyxl
            wb = openpyxl.load_workbook(caminho, data_only=True)
            ws = wb.active
            linhas = list(ws.iter_rows(values_only=True))
            if len(linhas) < 2:
                raise ValueError("Folha sem linhas de dados.")
            cab = [str(c).strip() if c else f"col{i}" for i, c in enumerate(linhas[0])]
            return cab, [dict(zip(cab, r)) for r in linhas[1:] if any(v is not None for v in r)]

        if caminho.lower().endswith(".csv"):
            import csv
            with open(caminho, newline="", encoding="utf-8-sig") as f:
                rd = csv.DictReader(f)
                if not rd.fieldnames:
                    raise ValueError("CSV vazio ou sem cabecalho.")
                return [c.strip() for c in rd.fieldnames], list(rd)

        raise ValueError(f"Formato nao suportado: {caminho}")
    except Exception as ex:
        if isinstance(ex, (FileNotFoundError, ValueError)):
            raise
        raise ValueError(f"Falha ao ler o ficheiro '{caminho}': {ex}") from ex


def validar(cab, rows):
    """Valida linha a linha. Devolve (validas, [erros])."""
    obrig = ["NumEncomenda", "DataEncomenda", "NIFCliente", "NomeCliente",
             "EmailCliente", "CidadeCliente", "CodigoArtigo", "NomeArtigo",
             "CategoriaArtigo", "PrecoUnitarioVenda", "Quantidade", "TaxaIVA"]
    faltam = [c for c in obrig if c not in cab]
    if faltam:
        raise ValueError(f"Colunas em falta no ficheiro: {', '.join(faltam)}")

    validas, erros = [], []
    for i, r in enumerate(rows, start=2):          # linha 1 = cabecalho
        e = []
        def S(c):
            v = r.get(c)
            return str(v).strip() if v is not None else ""

        if not NIF_RE.match(S("NIFCliente")):
            e.append(f"NIF invalido '{S('NIFCliente')}'")
        if not EMAIL_RE.match(S("EmailCliente")):
            e.append(f"Email invalido '{S('EmailCliente')}'")

        preco = 0
        try:
            preco = Decimal(S("PrecoUnitarioVenda").replace(",", "."))
        except (InvalidOperation, ValueError):
            e.append(f"Preco invalido '{S('PrecoUnitarioVenda')}'"); preco = None
        if preco is not None:
            if preco < 0: e.append("Preco negativo")
            if preco > MAX_PRECO: e.append("Preco fora do alcance NUMERIC(10,2)")

        qtd = 0
        try:
            qtd = int(S("Quantidade"))
        except ValueError:
            e.append(f"Quantidade invalida '{S('Quantidade')}'"); qtd = None
        if qtd is not None:
            if qtd <= 0: e.append("Quantidade deve ser > 0")
            if qtd > MAX_QTD: e.append("Quantidade irrealista")

        iva = 0
        try:
            iva = Decimal(S("TaxaIVA").replace(",", "."))
        except (InvalidOperation, ValueError):
            e.append(f"IVA invalido '{S('TaxaIVA')}'"); iva = None
        if iva is not None and not (0 <= iva <= 100):
            e.append("Taxa IVA fora de [0,100]")

        data = None
        try:
            data = date.fromisoformat(S("DataEncomenda")[:10])
        except ValueError:
            e.append(f"Data invalida '{S('DataEncomenda')}'")
        else:
            if data > date.today():
                e.append("Data de encomenda no futuro")

        if len(S("NomeCliente")) < 2: e.append("Nome de cliente demasiado curto")
        if len(S("NomeArtigo")) < 2: e.append("Nome de artigo demasiado curto")

        if e:
            msg = f"Linha {i}: " + "; ".join(e)
            if args.strict:
                raise ValueError(msg)
            erros.append(msg)
        else:
            validas.append(dict(r, _preco=preco, _qtd=qtd, _iva=iva, _data=data))

    if not validas:
        raise ValueError("Nenhuma linha valida no ficheiro.")
    return validas, erros


def normalizar(conn, validas):
    clientes   = {(v["NIFCliente"], v["NomeCliente"], v["EmailCliente"], v["CidadeCliente"]) for v in validas}
    artigos    = {(v["CodigoArtigo"], v["NomeArtigo"], v["CategoriaArtigo"], v["_preco"]) for v in validas}
    encomendas = {(v["NumEncomenda"], v["NIFCliente"], v["_data"].isoformat()) for v in validas}
    itens      = {(v["NumEncomenda"], v["CodigoArtigo"], v["_qtd"], v["_preco"], v["_iva"]) for v in validas}

    with conn.cursor() as cur:
        conn.set_isolation_level("SERIALIZABLE")
        try:
            cur.execute("BEGIN")

            cur.executemany(
                "INSERT INTO clientes (nif, nome, email, cidade) VALUES (%s,%s,%s,%s) "
                "ON CONFLICT (nif) DO NOTHING", clientes)

            cur.executemany(
                "INSERT INTO artigos (codigo_artigo, nome_artigo, categoria_artigo, preco_unitario_venda) "
                "VALUES (%s,%s,%s,%s) ON CONFLICT (codigo_artigo) DO NOTHING", artigos)

            cur.execute("SELECT nif, id_cliente FROM clientes")
            m_cli = {n: i for i, n in cur.fetchall()}
            cur.executemany(
                "INSERT INTO encomendas (num_encomenda, id_cliente, data_encomenda) VALUES (%s,%s,%s) "
                "ON CONFLICT (num_encomenda) DO NOTHING",
                [(n, m_cli[nif], d) for n, nif, d in encomendas if nif in m_cli])

            cur.execute("SELECT num_encomenda, id_encomenda FROM encomendas")
            m_enc = {n: i for i, n in cur.fetchall()}
            cur.execute("SELECT codigo_artigo, id_artigo FROM artigos")
            m_art = {c: i for i, c in cur.fetchall()}
            cur.executemany(
                "INSERT INTO itens_encomenda (id_encomenda, id_artigo, quantidade, preco_unitario_venda, taxa_iva) "
                "VALUES (%s,%s,%s,%s,%s) ON CONFLICT (id_encomenda, id_artigo) DO NOTHING",
                [(m_enc[n], m_art[c], q, p, t) for n, c, q, p, t in itens
                 if n in m_enc and c in m_art])

            conn.commit()
        except Exception:
            conn.rollback()
            raise

    with conn.cursor() as cur:
        cur.execute(
            "SELECT 'clientes', COUNT(*) FROM clientes UNION ALL "
            "SELECT 'artigos', COUNT(*) FROM artigos UNION ALL "
            "SELECT 'encomendas', COUNT(*) FROM encomendas UNION ALL "
            "SELECT 'itens_encomenda', COUNT(*) FROM itens_encomenda")
        for nome, total in cur.fetchall():
            print(f"[OK] {nome:<16} {total}")


def main():
    global args
    p = argparse.ArgumentParser(description="Normalizar vendas desnormalizadas para PostgreSQL (3FN)")
    p.add_argument("--arquivo",  required=True)
    p.add_argument("--host",     default="localhost")
    p.add_argument("--port",     type=int, default=5432)
    p.add_argument("--dbname",   default="vendas")
    p.add_argument("--user",     default="postgres")
    p.add_argument("--password", default="postgres")
    p.add_argument("--strict",   action="store_true", help="abortar na 1a linha invalida")
    args = p.parse_args()

    import psycopg2, psycopg2.extras
    try:
        cab, rows = ler_folha(args.arquivo)
        print(f"[..] {len(rows)} linhas lidas de {args.arquivo}")

        validas, erros = validar(cab, rows)
        if erros:
            print(f"[ERRO] {len(erros)} linhas invalidas (modo nao-strict, NADA foi inserido):")
            for m in erros:
                print("  - " + m)
            return 1
        if len(validas) < len(rows):
            print(f"[..] {len(rows) - len(validas)} linhas descartadas (duplicadas/invalidas)")

        conn = psycopg2.connect(
            host=args.host, port=args.port, dbname=args.dbname,
            user=args.user, password=args.password, connect_timeout=15)
        try:
            normalizar(conn, validas)
        finally:
            conn.close()

        print("[OK] Normalizacao concluida com sucesso.")
        return 0

    except FileNotFoundError as ex:
        print(f"[ERRO FICHEIRO] {ex}", file=sys.stderr); return 1
    except ValueError as ex:
        print(f"[ERRO DADOS] {ex}", file=sys.stderr); return 1
    except psycopg2.OperationalError as ex:
        print(f"[ERRO BD] {ex}", file=sys.stderr); return 2
    except psycopg2.Error as ex:
        print(f"[ERRO BD] {ex}", file=sys.stderr); return 2
    except Exception as ex:
        print(f"[ERRO INESPERADO] {ex!r}", file=sys.stderr); return 3


if __name__ == "__main__":
    sys.exit(main())
