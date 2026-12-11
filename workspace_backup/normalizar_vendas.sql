-- =====================================================================
-- normalizar_vendas.sql  (v2 - PROTECCOES E EXCEPTIONS)
-- Programa em SQL: carrega a folha desnormalizada (12 colunas),
-- VALIDA, QUARENTENA linhas invalidas e popula as 4 tabelas 3FN.
--
-- Proteccoes implementadas:
--   * ON_ERROR_STOP            -> qualquer erro fatal interrompe o script
--   * Validacao campo a campo  -> NIF, email, preco, quantidade, IVA, datas
--   * Quarentena (vendas_raw_errores) -> linhas invalidas NAO perdem dados
--   * Modos: p_strict (fail fast) ou p_strict = false (quarentena + prossegue)
--   * SAVEPOINT por etapa + EXCEPTION blocks -> rollback cirurgico
--   * Log de auditoria (log_processamento)
--   * Idempotente (ON CONFLICT DO NOTHING) - pode correr repetidamente
--   * Trava de concorrencia (advisory lock) -> 2 execucoes em paralelo nao corrompem
--
-- Uso:
--   psql -U postgres -d vendas -f normalizar_vendas.sql
--   (o CSV 'vendas_desnormalizada.csv' deve estar na pasta do psql)
--
-- Para falhar na 1a linha invalida em vez de quarantear:
--   SET app.vendas_strict = 'true';   -- antes de correr o script
-- =====================================================================

\set ON_ERROR_STOP on

BEGIN;

-- ---------------------------------------------------------------------
-- 0. Trava de concorrencia (1 executao de cada vez)
-- ---------------------------------------------------------------------
PERFORM pg_advisory_xact_lock(hashtext('normalizar_vendas'));

INSERT INTO log_processamento (evento, detalhe)
VALUES ('INICIO', 'Inicio do processamento');

-- ---------------------------------------------------------------------
-- 1. Tabelas de suporte
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS vendas_raw (
    numencomenda        VARCHAR(20)   NOT NULL,
    dataencomenda       DATE          NOT NULL,
    nifcliente          VARCHAR(9)    NOT NULL,
    nomecliente         VARCHAR(120)  NOT NULL,
    emailcliente        VARCHAR(255)  NOT NULL,
    cidadecliente       VARCHAR(80)   NOT NULL,
    codigoartigo        VARCHAR(30)   NOT NULL,
    nomeartigo          VARCHAR(150)  NOT NULL,
    categoriaartigo     VARCHAR(80)   NOT NULL,
    precounitariovenda  NUMERIC(10,2) NOT NULL,
    quantidade          INTEGER       NOT NULL,
    taxaiva             NUMERIC(5,2)  NOT NULL
);

CREATE TABLE IF NOT EXISTS vendas_raw_errores (
    id              BIGINT GENERATED ALWAYS AS IDENTITY,
    linha_csv       INTEGER,
    valor_original  TEXT,
    coluna          TEXT,
    motivo          TEXT,
    registado_em    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS log_processamento (
    id              BIGINT GENERATED ALWAYS AS IDENTITY,
    momento         TIMESTAMPTZ NOT NULL DEFAULT now(),
    evento          TEXT        NOT NULL,
    detalhe         TEXT
);

TRUNCATE vendas_raw;
TRUNCATE vendas_raw_errores;

-- ---------------------------------------------------------------------
-- 2. Carregar o CSV
--    Se o ficheiro nao existir / estiver mal formado, o \copy falha e
--    o ON_ERROR_STOP interrompe o script ANTES de tocar em qualquer dado.
-- ---------------------------------------------------------------------
\copy vendas_raw FROM 'vendas_desnormalizada.csv' WITH (FORMAT csv, HEADER true, ENCODE 'UTF8')

-- ---------------------------------------------------------------------
-- 3. Validacao: move linhas invalidas para a quarentena
--    (p_strict via GUC app.vendas_strict: 'true' = falhar na 1a; 'false' = quarantear)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION validar_vendas_raw(p_strict BOOLEAN)
RETURNS TABLE(coluna TEXT, motivo TEXT)
LANGUAGE plpgsql
AS $$
DECLARE
    r        vendas_raw%ROWTYPE;
    v_linha  INTEGER;
    v_erro   TEXT;
BEGIN
    FOR r IN SELECT * FROM vendas_raw ORDER BY ctid LOOP
        v_linha := (SELECT COUNT(*) FROM vendas_raw WHERE ctid <= r.ctid);
        v_erro  := NULL;

        -- NIF: 9 digitos
        IF r.nifcliente !~ '^[0-9]{9}$' THEN
            v_erro := 'NIF invalido (esperado 9 digitos): ' || r.nifcliente;
        ELSIF r.emailcliente !~* '^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$' THEN
            v_erro := 'Email invalido: ' || r.emailcliente;
        ELSIF r.precounitariovenda < 0 THEN
            v_erro := 'Preco unitario negativo: ' || r.precounitariovenda;
        ELSIF r.precounitariovenda > 99999999.99 THEN
            v_erro := 'Preco unitario fora do alcance NUMERIC(10,2)';
        ELSIF r.quantidade <= 0 THEN
            v_erro := 'Quantidade deve ser > 0: ' || r.quantidade;
        ELSIF r.quantidade > 1000000 THEN
            v_erro := 'Quantidade irrealista: ' || r.quantidade;
        ELSIF r.taxaiva < 0 OR r.taxaiva > 100 THEN
            v_erro := 'Taxa IVA fora de [0,100]: ' || r.taxaiva;
        ELSIF r.dataencomenda IS NULL OR r.dataencomenda > CURRENT_DATE THEN
            v_erro := 'Data de encomenda invalida/no futuro: ' || r.dataencomenda;
        ELSIF r.nomecliente IS NULL OR length(trim(r.nomecliente)) < 2 THEN
            v_erro := 'Nome de cliente demasiado curto';
        ELSIF r.nomeartigo IS NULL OR length(trim(r.nomeartigo)) < 2 THEN
            v_erro := 'Nome de artigo demasiado curto';
        END IF;

        IF v_erro IS NOT NULL THEN
            IF p_strict THEN
                INSERT INTO log_processamento (evento, detalhe)
                VALUES ('ERRO_FATAL', 'Linha ' || v_linha || ' - ' || v_erro);
                RAISE EXCEPTION 'Linha % invalida: %', v_linha, v_erro;
            ELSE
                INSERT INTO vendas_raw_errores (linha_csv, valor_original, coluna, motivo)
                SELECT v_linha, r.*, 'linha', v_erro;
                DELETE FROM vendas_raw WHERE ctid = r.ctid;
                INSERT INTO log_processamento (evento, detalhe)
                VALUES ('QUARENTENA', 'Linha ' || v_linha || ' - ' || v_erro);
            END IF;
        END IF;
    END LOOP;

    -- Falha se ficou sem dados validos
    IF NOT EXISTS (SELECT 1 FROM vendas_raw) THEN
        IF p_strict THEN
            RAISE EXCEPTION 'Nenhuma linha valida no ficheiro';
        ELSE
            RAISE NOTICE 'Aviso: todas as linhas ficaram em quarentena; nada a normalizar';
        END IF;
    END IF;

    RETURN QUERY SELECT NULL, NULL;  -- tabela de saida (informativa)
END;
$$;

DO $$
DECLARE
    v_strict BOOLEAN := coalesce(current_setting('app.vendas_strict', true), 'false')::boolean;
    v_erros  INTEGER;
BEGIN
    PERFORM * FROM validar_vendas_raw(v_strict);
    GET DIAGNOSTICS v_erros = ROW_COUNT;
EXCEPTION
    WHEN OTHERS THEN
        INSERT INTO log_processamento (evento, detalhe)
        VALUES ('VALIDACAO_FALHOU', SQLSTATE || ' ' || SQLERRM);
        RAISE;  -- propagar: a transacao principal faz rollback
END;
$$;

-- ---------------------------------------------------------------------
-- 4. Normalizacao (SAVEPOINT por etapa + EXCEPTION blocks)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION normalizar_vendas()
RETURNS TABLE(tabela TEXT, registos BIGINT)
LANGUAGE plpgsql
AS $$
DECLARE
    v_clientes   BIGINT := 0;
    v_artigos    BIGINT := 0;
    v_encomendas BIGINT := 0;
    v_itens      BIGINT := 0;
    v_quarent    BIGINT;
BEGIN
    SELECT COUNT(*) INTO v_quarent FROM vendas_raw_errores;

    -- 4.1 Clientes
    SAVEPOINT sp_clientes;
    BEGIN
        WITH ins AS (
            INSERT INTO clientes (nif, nome, email, cidade)
            SELECT DISTINCT nifcliente, nomecliente, emailcliente, cidadecliente
            FROM vendas_raw
            ON CONFLICT (nif) DO NOTHING
            RETURNING 1
        ) SELECT COUNT(*) INTO v_clientes FROM ins;
    EXCEPTION WHEN OTHERS THEN
        ROLLBACK TO sp_clientes;
        INSERT INTO log_processamento (evento, detalhe)
        VALUES ('ERRO_ETAPA', 'clientes: ' || SQLSTATE || ' ' || SQLERRM);
        RAISE;
    END;

    -- 4.2 Artigos
    SAVEPOINT sp_artigos;
    BEGIN
        WITH ins AS (
            INSERT INTO artigos (codigo_artigo, nome_artigo, categoria_artigo, preco_unitario_venda)
            SELECT DISTINCT codigoartigo, nomeartigo, categoriaartigo, precounitariovenda
            FROM vendas_raw
            ON CONFLICT (codigo_artigo) DO NOTHING
            RETURNING 1
        ) SELECT COUNT(*) INTO v_artigos FROM ins;
    EXCEPTION WHEN OTHERS THEN
        ROLLBACK TO sp_artigos;
        INSERT INTO log_processamento (evento, detalhe)
        VALUES ('ERRO_ETAPA', 'artigos: ' || SQLSTATE || ' ' || SQLERRM);
        RAISE;
    END;

    -- 4.3 Encomendas
    SAVEPOINT sp_encomendas;
    BEGIN
        WITH ins AS (
            INSERT INTO encomendas (num_encomenda, id_cliente, data_encomenda)
            SELECT DISTINCT r.numencomenda, c.id_cliente, r.dataencomenda
            FROM vendas_raw r
            JOIN clientes c ON c.nif = r.nifcliente
            ON CONFLICT (num_encomenda) DO NOTHING
            RETURNING 1
        ) SELECT COUNT(*) INTO v_encomendas FROM ins;
    EXCEPTION WHEN OTHERS THEN
        ROLLBACK TO sp_encomendas;
        INSERT INTO log_processamento (evento, detalhe)
        VALUES ('ERRO_ETAPA', 'encomendas: ' || SQLSTATE || ' ' || SQLERRM);
        RAISE;
    END;

    -- 4.4 Itens
    SAVEPOINT sp_itens;
    BEGIN
        WITH ins AS (
            INSERT INTO itens_encomenda
                   (id_encomenda, id_artigo, quantidade, preco_unitario_venda, taxa_iva)
            SELECT e.id_encomenda, a.id_artigo, r.quantidade, r.precounitariovenda, r.taxaiva
            FROM vendas_raw r
            JOIN encomendas e ON e.num_encomenda = r.numencomenda
            JOIN artigos    a ON a.codigo_artigo = r.codigoartigo
            ON CONFLICT (id_encomenda, id_artigo) DO NOTHING
            RETURNING 1
        ) SELECT COUNT(*) INTO v_itens FROM ins;
    EXCEPTION WHEN OTHERS THEN
        ROLLBACK TO sp_itens;
        INSERT INTO log_processamento (evento, detalhe)
        VALUES ('ERRO_ETAPA', 'itens: ' || SQLSTATE || ' ' || SQLERRM);
        RAISE;
    END;

    INSERT INTO log_processamento (evento, detalhe)
    VALUES ('FIM',
            format('clientes=% artigos=% encomendas=% itens=% quarentena=%',
                   v_clientes, v_artigos, v_encomendas, v_itens, v_quarent));

    RAISE NOTICE '[OK] clientes=% artigos=% encomendas=% itens=% (quarentena: %)',
                v_clientes, v_artigos, v_encomendas, v_itens, v_quarent;

    RETURN QUERY
        SELECT 'clientes',        v_clientes::BIGINT
        UNION ALL SELECT 'artigos',        v_artigos::BIGINT
        UNION ALL SELECT 'encomendas',     v_encomendas::BIGINT
        UNION ALL SELECT 'itens_encomenda', v_itens::BIGINT;
END;
$$;

SELECT * FROM normalizar_vendas();

COMMIT;

-- =====================================================================
-- 5. Verificacao e consultas de exemplo
-- =====================================================================

-- 5.1 Totais por tabela
SELECT 'clientes'        AS tabela, COUNT(*) AS total FROM clientes
UNION ALL SELECT 'artigos',        COUNT(*) FROM artigos
UNION ALL SELECT 'encomendas',     COUNT(*) FROM encomendas
UNION ALL SELECT 'itens_encomenda', COUNT(*) FROM itens_encomenda
ORDER BY 1;

-- 5.2 Linhas em quarentena (se houver)
SELECT linha_csv, coluna, motivo, registado_em
FROM vendas_raw_errores ORDER BY linha_csv;

-- 5.3 Auditoria do processamento
SELECT momento, evento, detalhe FROM log_processamento ORDER BY id DESC LIMIT 20;

-- 5.4 Faturacao por encomenda (com IVA)
SELECT e.num_encomenda,
       e.data_encomenda,
       c.nome  AS cliente,
       c.cidade,
       SUM(i.quantidade * i.preco_unitario_venda)                          AS subtotal,
       SUM(i.quantidade * i.preco_unitario_venda * (1 + i.taxa_iva/100))   AS total_iva
FROM itens_encomenda i
JOIN encomendas e ON e.id_encomenda = i.id_encomenda
JOIN clientes   c ON c.id_cliente   = e.id_cliente
GROUP BY e.num_encomenda, e.data_encomenda, c.nome, c.cidade
ORDER BY e.data_encomenda DESC;

-- =====================================================================
-- Opcoes de manutencao (descomentar quando precisar):
--   * Recomecar do zero:
--     TRUNCATE itens_encomenda, encomendas, artigos, clientes,
--                vendas_raw, vendas_raw_errores RESTART IDENTITY CASCADE;
--   * Modos de execucao:
--     SET app.vendas_strict = 'true';   -- falhar na 1a linha invalida
--     SET app.vendas_strict = 'false';  -- (default) quarantear e prosseguir
-- =====================================================================
