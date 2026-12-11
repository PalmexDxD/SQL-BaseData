-- =========================================================
-- Sistema de Vendas - Loja Online
-- Normalizado a 3a Forma Normal (PostgreSQL 12+)
-- Fichiero: schema.sql
-- =========================================================

BEGIN;

-- ---------- 1. CLIENTES ----------
CREATE TABLE clientes (
    id_cliente     BIGINT GENERATED ALWAYS AS IDENTITY,
    nif            VARCHAR(9)  NOT NULL UNIQUE,
    nome           VARCHAR(120) NOT NULL,
    email          VARCHAR(255) NOT NULL UNIQUE,
    cidade         VARCHAR(80) NOT NULL,
    criado_em      TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT pk_clientes        PRIMARY KEY (id_cliente),
    CONSTRAINT ck_clientes_nif    CHECK (nif ~ '^[0-9]{9}$')
);

-- ---------- 2. ARTIGOS (catalogo) ----------
CREATE TABLE artigos (
    id_artigo              BIGINT GENERATED ALWAYS AS IDENTITY,
    codigo_artigo          VARCHAR(30)   NOT NULL UNIQUE,
    nome_artigo            VARCHAR(150)  NOT NULL,
    categoria_artigo       VARCHAR(80)   NOT NULL,
    preco_unitario_venda   NUMERIC(10,2) NOT NULL,
    ativo                  BOOLEAN       NOT NULL DEFAULT TRUE,
    criado_em              TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT pk_artigos             PRIMARY KEY (id_artigo),
    CONSTRAINT ck_artigos_preco_pos   CHECK (preco_unitario_venda >= 0)
);

-- ---------- 3. ENCOMENDAS (cabecalho) ----------
CREATE TABLE encomendas (
    id_encomenda   BIGINT GENERATED ALWAYS AS IDENTITY,
    num_encomenda  VARCHAR(20)  NOT NULL UNIQUE,
    id_cliente     BIGINT       NOT NULL,
    data_encomenda DATE         NOT NULL,
    criado_em      TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT pk_encomendas         PRIMARY KEY (id_encomenda),
    CONSTRAINT fk_encomendas_cliente
        FOREIGN KEY (id_cliente) REFERENCES clientes (id_cliente)
        ON UPDATE CASCADE ON DELETE RESTRICT
);

-- ---------- 4. ITENS DA ENCOMENDA (linha / detalhe) ----------
CREATE TABLE itens_encomenda (
    id_item                 BIGINT GENERATED ALWAYS AS IDENTITY,
    id_encomenda            BIGINT       NOT NULL,
    id_artigo               BIGINT       NOT NULL,
    quantidade              INTEGER      NOT NULL,
    preco_unitario_venda    NUMERIC(10,2) NOT NULL,
    taxa_iva                NUMERIC(5,2) NOT NULL DEFAULT 21.00,

    CONSTRAINT pk_itens_encomenda          PRIMARY KEY (id_item),
    CONSTRAINT uq_itens_encomenda_artigo
        UNIQUE (id_encomenda, id_artigo),
    CONSTRAINT fk_itens_encomenda
        FOREIGN KEY (id_encomenda) REFERENCES encomendas (id_encomenda)
        ON UPDATE CASCADE ON DELETE CASCADE,
    CONSTRAINT fk_itens_artigo
        FOREIGN KEY (id_artigo) REFERENCES artigos (id_artigo)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT ck_itens_qtd_pos   CHECK (quantidade > 0),
    CONSTRAINT ck_itens_preco     CHECK (preco_unitario_venda >= 0),
    CONSTRAINT ck_itens_iva       CHECK (taxa_iva BETWEEN 0 AND 100)
);

-- ---------- INDICES DE SUPORTE ----------
CREATE INDEX idx_encomendas_cliente ON encomendas (id_cliente);
CREATE INDEX idx_encomendas_data    ON encomendas (data_encomenda);
CREATE INDEX idx_itens_artigo       ON itens_encomenda (id_artigo);
CREATE INDEX idx_artigos_categoria  ON artigos (categoria_artigo);
CREATE INDEX idx_clientes_cidade    ON clientes (cidade);

COMMIT;

-- =========================================================
-- Consulta util: extrair dados da tabela bruta (vendas_raw)
-- para as 4 tabelas normalizadas.
-- Executar depois de carregar o CSV com:
--   COPY vendas_raw FROM 'vendas_desnormalizada.csv'
--          WITH (FORMAT csv, HEADER true, ENCODE 'UTF8');
-- =========================================================

-- 1. Clientes unicos
INSERT INTO clientes (nif, nome, email, cidade)
SELECT DISTINCT nifcliente, nomecliente, emailcliente, cidadecliente
FROM vendas_raw
ON CONFLICT (nif) DO NOTHING;

-- 2. Artigos unicos
INSERT INTO artigos (codigo_artigo, nome_artigo, categoria_artigo, preco_unitario_venda)
SELECT DISTINCT codigoartigo, nomeartigo, categoriaartigo, precounitariovenda
FROM vendas_raw
ON CONFLICT (codigo_artigo) DO NOTHING;

-- 3. Encomendas unicas (cabecalho)
INSERT INTO encomendas (num_encomenda, id_cliente, data_encomenda)
SELECT DISTINCT r.numencomenda, c.id_cliente, r.dataencomenda
FROM vendas_raw r
JOIN clientes c ON c.nif = r.nifcliente
ON CONFLICT (num_encomenda) DO NOTHING;

-- 4. Itens (linhas)
INSERT INTO itens_encomenda
       (id_encomenda, id_artigo, quantidade, preco_unitario_venda, taxa_iva)
SELECT e.id_encomenda, a.id_artigo, r.quantidade, r.precounitariovenda, r.taxaiva
FROM vendas_raw r
JOIN encomendas e ON e.num_encomenda = r.numencomenda
JOIN artigos    a ON a.codigo_artigo = r.codigoartigo
ON CONFLICT (id_encomenda, id_artigo) DO NOTHING;

-- Verificacao: contagens
SELECT 'clientes'        AS tabela, COUNT(*) AS total FROM clientes
UNION ALL SELECT 'artigos',        COUNT(*) FROM artigos
UNION ALL SELECT 'encomendas',     COUNT(*) FROM encomendas
UNION ALL SELECT 'itens_encomenda', COUNT(*) FROM itens_encomenda;
