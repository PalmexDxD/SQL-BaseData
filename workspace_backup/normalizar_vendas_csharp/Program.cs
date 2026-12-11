// ============================================================
// NormalizarVendas - Loja Online (v2 - PROTECCOES E EXCEPTIONS)
// Le um .xlsx/.csv desnormalizado, VALIDA linha a linha,
// reporta erros (com numero de linha) e popula as 4 tabelas 3FN.
//
// Modos:
//   --strict  -> aborta na 1a linha invalida (exit code 1)
//   (default) -> acumula erros, mostra o resumo, nao insere NADA
//                se existirem linhas invalidas (atomico)
//
// Uso:
//   dotnet run -- --arquivo vendas_desnormalizada.xlsx \
//       --host localhost --port 5432 --dbname vendas \
//       --user postgres --password segredo [--strict]
// ============================================================

using ClosedXML.Excel;
using Npgsql;

// ---------------- Opcoes ----------------
var opts = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
{
    ["arquivo"]  = "vendas_desnormalizada.xlsx",
    ["host"]     = "localhost",
    ["port"]     = "5432",
    ["dbname"]   = "vendas",
    ["user"]     = "postgres",
    ["password"] = "postgres",
    ["strict"]   = "false",
};
foreach (var a in args)
{
    if (a.StartsWith("--"))
    {
        if (opts.ContainsKey(a[2..])) opts[a[2..]] = "true";
        else throw new ArgumentException($"Opcao desconhecida: {a}");
    }
}
bool strict = bool.Parse(opts["strict"]);
string caminho = opts["arquivo"];

try
{
    // ---------------- 1. Ler ficheiro ----------------
    if (!File.Exists(caminho))
        throw new FileNotFoundException($"Ficheiro nao encontrado: {caminho}", caminho);

    List<(int Linha, Func<string, string> Col)> linhas = new();
    if (caminho.EndsWith(".xlsx", StringComparison.OrdinalIgnoreCase) ||
        caminho.EndsWith(".xlsm", StringComparison.OrdinalIgnoreCase))
    {
        try
        {
            using var wb = new XLWorkbook(caminho);
            var ws = wb.Worksheets.First();
            var cab = ws.Row(1).Cells().Select(c => c.GetString().Trim()).ToArray();
            int n = 0;
            foreach (var row in ws.RowsUsed().Skip(1))
            {
                n++;
                linhas.Add((n + 1, col => row.Cell(col).GetString().Trim()));
            }
        }
        catch (Exception ex) when (ex is not FileNotFoundException)
            throw new InvalidDataException($"Falha ao ler o Excel '{caminho}'.", ex);
    }
    else
    {
        var ls = File.ReadAllLines(caminho);
        if (ls.Length < 2) throw new InvalidDataException("CSV vazio ou sem dados.");
        var cab = ls[0].Split(',').Select(s => s.Trim().Trim('"')).ToArray();
        for (int i = 1; i < ls.Length; i++)
        {
            if (string.IsNullOrWhiteSpace(ls[i])) continue;
            var v = ls[i].Split(',').Select(s => s.Trim().Trim('"')).ToArray();
            if (v.Length != cab.Length)
                throw new InvalidDataException($"Linha {i + 1}: esperado {cab.Length} colunas, obtidas {v.Length}.");
            linhas.Add((i + 1, col => v[Array.IndexOf(cab, col)]));
        }
    }
    Console.WriteLine($"[..] {linhas.Count} linhas lidas de {caminho}");

    // ---------------- 2. Validacao (linha a linha, com numero de linha) ----------------
    record Venda(int Linha, string Num, string Data, string Nif, string Nome, string Email, string Cidade,
                 string Cod, string Anome, string Cat, decimal Preco, int Qtd, decimal Iva);
    var erros = new List<string>();
    var ok = new List<Venda>();

    foreach (var (n, C) in linhas)
    {
        string S(string c) => C(c);
        List<string> e = new();

        string nif = S("NIFCliente");
        if (!System.Text.RegularExpressions.Regex.IsMatch(nif, @"^[0-9]{9}$")) e.Add($"NIF invalido '{nif}'");
        if (!System.Text.RegularExpressions.Regex.IsMatch(S("EmailCliente"), @"^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$", System.Text.RegularExpressions.RegexOptions.IgnoreCase))
            e.Add($"Email invalido '{S("EmailCliente")}'");

        decimal preco;
        try { preco = decimal.Parse(S("PrecoUnitarioVenda"), System.Globalization.CultureInfo.InvariantCulture); }
        catch (FormatException) { preco = -1; e.Add($"Preco invalido '{S("PrecoUnitarioVenda")}'"); }
        if (preco < 0) e.Add("Preco negativo");
        if (preco > 99999999.99m) e.Add("Preco fora do alcance NUMERIC(10,2)");

        int qtd;
        try { qtd = int.Parse(S("Quantidade"), System.Globalization.CultureInfo.InvariantCulture); }
        catch (FormatException) { qtd = 0; e.Add($"Quantidade invalida '{S("Quantidade")}'"); }
        if (qtd <= 0) e.Add("Quantidade deve ser > 0");
        if (qtd > 1000000) e.Add("Quantidade irrealista");

        decimal iva;
        try { iva = decimal.Parse(S("TaxaIVA"), System.Globalization.CultureInfo.InvariantCulture); }
        catch (FormatException) { iva = -1; e.Add($"IVA invalido '{S("TaxaIVA")}'"); }
        if (iva < 0 || iva > 100) e.Add("Taxa IVA fora de [0,100]");

        if (!DateTime.TryParse(S("DataEncomenda"), out var data)) e.Add($"Data invalida '{S("DataEncomenda")}'");
        else if (data.Date > DateTime.Today) e.Add("Data de encomenda no futuro");

        if (S("NomeCliente").Length < 2) e.Add("Nome de cliente demasiado curto");
        if (S("NomeArtigo").Length < 2) e.Add("Nome de artigo demasiado curto");

        if (e.Count > 0)
        {
            string msg = $"Linha {n}: " + string.Join("; ", e);
            if (strict) throw new InvalidDataException(msg);
            erros.Add(msg);
        }
        else
            ok.Add(new Venda(n, S("NumEncomenda"), data.ToString("yyyy-MM-dd"), nif,
                             S("NomeCliente"), S("EmailCliente"), S("CidadeCliente"),
                             S("CodigoArtigo"), S("NomeArtigo"), S("CategoriaArtigo"),
                             preco, qtd, iva));
    }

    if (erros.Count > 0)
    {
        Console.WriteLine($"[ERRO] {erros.Count} linhas invalidas (modo nao-strict, NADA foi inserido):");
        erros.ForEach(x => Console.WriteLine("  - " + x));
        return 1;
    }
    if (ok.Count == 0) { Console.WriteLine("[ERRO] Nenhuma linha valida."); return 1; }

    // ---------------- 3. Normalizacao + insercao atomica ----------------
    var clientes   = ok.Select(v => new { v.Nif, v.Nome, v.Email, v.Cidade }).Distinct().ToList();
    var artigos    = ok.Select(v => new { v.Cod, v.Anome, v.Cat, Preco = v.Preco }).Distinct().ToList();
    var encomendas = ok.Select(v => new { v.Num, v.Nif, v.Data }).Distinct().ToList();
    var itens      = ok.Select(v => new { v.Num, v.Cod, v.Qtd, Preco = v.Preco, v.Iva }).Distinct().ToList();

    string cs = $"Host={opts["host"]};Port={opts["port"]};Database={opts["dbname"]};Username={opts["user"]};Password={opts["password"]};Timeout=15";
    using var conn = new NpgsqlConnection(cs);
    using var tx = await conn.BeginTransactionAsync();
    try
    {
        await conn.OpenAsync();

        await Exec(conn, tx,
            "INSERT INTO clientes (nif, nome, email, cidade) VALUES (@nif, @nome, @email, @cidade) " +
            "ON CONFLICT (nif) DO NOTHING",
            clientes.Select(c => new { c.Nif, c.Nome, c.Email, c.Cidade }));

        await Exec(conn, tx,
            "INSERT INTO artigos (codigo_artigo, nome_artigo, categoria_artigo, preco_unitario_venda) " +
            "VALUES (@cod, @anome, @cat, @preco) ON CONFLICT (codigo_artigo) DO NOTHING",
            artigos);

        var mapaCliente = await LerMapa(conn, tx, "SELECT id_cliente, nif FROM clientes");
        await Exec(conn, tx,
            "INSERT INTO encomendas (num_encomenda, id_cliente, data_encomenda) " +
            "VALUES (@num, @cid, @data) ON CONFLICT (num_encomenda) DO NOTHING",
            encomendas.Where(e => mapaCliente.ContainsKey(e.Nif))
                      .Select(e => new { e.Num, Cid = mapaCliente[e.Nif], e.Data }));

        var mapaEnc = await LerMapa(conn, tx, "SELECT id_encomenda, num_encomenda FROM encomendas");
        var mapaArt = await LerMapa(conn, tx, "SELECT id_artigo, codigo_artigo FROM artigos");
        await Exec(conn, tx,
            "INSERT INTO itens_encomenda (id_encomenda, id_artigo, quantidade, preco_unitario_venda, taxa_iva) " +
            "VALUES (@eid, @aid, @qtd, @preco, @iva) ON CONFLICT (id_encomenda, id_artigo) DO NOTHING",
            itens.Where(i => mapaEnc.ContainsKey(i.Num) && mapaArt.ContainsKey(i.Cod))
                 .Select(i => new { E = mapaEnc[i.Num], A = mapaArt[i.Cod], i.Qtd, Preco = i.Preco, Iva = i.Iva }));

        await tx.CommitAsync();
    }
    catch
    {
        await tx.RollbackAsync();
        throw;
    }

    // ---------------- 4. Resumo ----------------
    using (var rd = await new NpgsqlCommand(
            "SELECT 'clientes', COUNT(*) FROM clientes UNION ALL " +
            "SELECT 'artigos', COUNT(*) FROM artigos UNION ALL " +
            "SELECT 'encomendas', COUNT(*) FROM encomendas UNION ALL " +
            "SELECT 'itens_encomenda', COUNT(*) FROM itens_encomenda", conn).ExecuteReaderAsync())
        while (await rd.ReadAsync())
            Console.WriteLine($"[OK] {rd.GetString(0).PadRight(16)} {rd.GetInt64(1)}");
    Console.WriteLine("[OK] Normalizacao concluida com sucesso.");
    return 0;
}
catch (FileNotFoundException ex)        { Console.Error.WriteLine($"[ERRO FICHEIRO] {ex.Message}");      return 1; }
catch (InvalidDataException ex)       { Console.Error.WriteLine($"[ERRO DADOS] {ex.Message}");          return 1; }
catch (NpgsqlException ex)            { Console.Error.WriteLine($"[ERRO BD] {ex.Message} (SQLState: {ex.SqlState})"); return 2; }
catch (TimeoutException ex)           { Console.Error.WriteLine($"[ERRO TIMEOUT] {ex.Message}");        return 2; }
catch (Exception ex)                  { Console.Error.WriteLine($"[ERRO INESPERADO] {ex}");            return 3; }

// ---------------- Helpers ----------------
static async Task Exec<N>(NpgsqlConnection conn, NpgsqlTransaction tx, string sql, IEnumerable<N> rows) where N : notnull
{
    using var cmd = new NpgsqlCommand(sql, conn, tx);
    await cmd.PrepareAsync();
    foreach (var r in rows)
    {
        cmd.Parameters.Clear();
        foreach (var p in r.GetType().GetProperties())
            cmd.Parameters.Add(new NpgsqlParameter("@" + p.Name, (object?)p.GetValue(r) ?? DBNull.Value));
        await cmd.ExecuteNonQueryAsync();
    }
}

static async Task<Dictionary<string, long>> LerMapa(NpgsqlConnection conn, NpgsqlTransaction tx, string sql)
{
    var m = new Dictionary<string, long>();
    using var cmd = new NpgsqlCommand(sql, conn, tx);
    using var rd = await cmd.ExecuteReaderAsync();
    while (await rd.ReadAsync()) m[rd.GetString(1)] = rd.GetInt64(0);
    return m;
}
