using Npgsql;

const string defaultUser = "pgadmin";
const string defaultPassword = "P@ssw0rd1234!";
const string defaultDatabase = "webapp";
const int defaultPort = 5432;

Console.Write("Hostname: ");
var hostname = Console.ReadLine()?.Trim();
if (string.IsNullOrEmpty(hostname))
{
    Console.WriteLine("Hostname is required.");
    return 1;
}

Console.Write($"Username [{defaultUser}]: ");
var username = Console.ReadLine()?.Trim();
if (string.IsNullOrEmpty(username))
    username = defaultUser;

Console.Write($"Password [{defaultPassword}]: ");
var password = Console.ReadLine()?.Trim();
if (string.IsNullOrEmpty(password))
    password = defaultPassword;

var connectionString = $"Host={hostname};Port={defaultPort};Database={defaultDatabase};Username={username};Password={password}";

try
{
    await using var conn = new NpgsqlConnection(connectionString);
    await conn.OpenAsync();
    Console.WriteLine($"\nConnected to PostgreSQL {conn.PostgreSqlVersion} on {hostname}");

    await using var cmd = new NpgsqlCommand("SELECT product_id, product_description, product_price FROM products ORDER BY product_id", conn);
    await using var reader = await cmd.ExecuteReaderAsync();

    Console.WriteLine($"\n{"ID",-6} {"Description",-40} {"Price",10}");
    Console.WriteLine(new string('-', 58));

    int count = 0;
    while (await reader.ReadAsync())
    {
        var id = reader.GetInt32(0);
        var description = reader.GetString(1);
        var price = reader.GetDecimal(2);
        Console.WriteLine($"{id,-6} {description,-40} {price,10:F2}");
        count++;
    }

    Console.WriteLine($"\n{count} product(s) found.");
}
catch (Exception ex)
{
    Console.WriteLine($"\nError: {ex.Message}");
    return 1;
}

return 0;
