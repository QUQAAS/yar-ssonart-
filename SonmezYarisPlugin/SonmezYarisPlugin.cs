using System.Globalization;
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using AssettoServer.Network.ClientMessages;
using AssettoServer.Network.Tcp;
using AssettoServer.Server;
using AssettoServer.Server.Configuration;
using AssettoServer.Server.Plugin;
using Autofac;
using Microsoft.Extensions.Hosting;
using Serilog;

namespace SonmezYarisPlugin;

public class SonmezYarisModule : AssettoServerModule
{
    protected override void Load(ContainerBuilder builder) =>
        builder.RegisterType<SonmezYaris>().AsSelf().As<IHostedService>().SingleInstance();
}

[OnlineEvent(Key = "sonmezResult")]
public class ResultEvent : OnlineEvent<ResultEvent>
{
    [OnlineEventField(Name = "mode")] public int Mode;
    [OnlineEventField(Name = "value")] public int Value;
    [OnlineEventField(Name = "meters")] public int Meters;
}

[OnlineEvent(Key = "sonmezTraps")]
public class TrapLayoutEvent : OnlineEvent<TrapLayoutEvent>
{
    [OnlineEventField(Name = "count")] public int Count;
    [OnlineEventField(Name = "seed")] public int Seed;
}

[OnlineEvent(Key = "sonmezTrapHit")]
public class TrapHitEvent : OnlineEvent<TrapHitEvent>
{
    [OnlineEventField(Name = "trap")] public int Trap;
    [OnlineEventField(Name = "speed")] public int Speed;
}

[OnlineEvent(Key = "sonmezGrup")]
public class GroupEvent : OnlineEvent<GroupEvent>
{
    [OnlineEventField(Name = "kind")] public int Kind;
    [OnlineEventField(Name = "meters")] public int Meters;
    [OnlineEventField(Name = "value")] public int Value;
    [OnlineEventField(Name = "dir")] public int Dir;
    [OnlineEventField(Name = "start")] public float Start;
}

public record TrapLayout(int Count, int Seed);
public record DayBoard(string Date, Dictionary<string, int> Wins);
public record DragRecord(string Player, string Car, int Ms);

public class SonmezYaris : IHostedService
{
    private const string FileName = "sonmez_yaris_skor.json";
    private static readonly string[] Modes = ["Drag", "Sprint", "Roll", "Polis-Hırsız", "Drift", "Maksimum Hız", "Fark", "Hız Kapanı"];

    private readonly EntryCarManager _cars;
    private readonly Lock _lock = new();
    private readonly Dictionary<string, int> _wins;
    private readonly Dictionary<byte, DateTime> _last = new();
    private const string TrapFile = "sonmez_yaris_kapan.json";
    private const string RecordFile = "sonmez_yaris_rekor.json";
    private Dictionary<int, int> _records = new();
    private TrapLayout _traps = new(5, 12345);
    private readonly List<ACTcpClient> _group = new();
    private readonly Dictionary<ACTcpClient, int> _times = new();
    private bool _groupBusy, _lobbyOpen;
    private const string DayFile = "sonmez_yaris_gunluk.json";
    private const string DragFile = "sonmez_yaris_drag.json";
    private DayBoard _day = new("", new());
    private Dictionary<int, DragRecord> _drag = new();

    public SonmezYaris(EntryCarManager cars, ACServerConfiguration server,
        CSPServerScriptProvider scripts, CSPClientMessageTypeManager messages)
    {
        if (!server.Extra.EnableClientMessages)
            throw new InvalidOperationException("SonmezYarisPlugin icin EnableClientMessages: true gerekli");

        _cars = cars;
        _wins = Load();

        var assembly = typeof(SonmezYaris).Assembly;
        var name = assembly.GetManifestResourceNames().Single(n => n.EndsWith("sonmez_yaris.lua"));
        using var stream = assembly.GetManifestResourceStream(name)!;
        using var reader = new StreamReader(stream);
        var script = ReadSpline(server.Server.Track, server.Server.TrackConfig) + reader.ReadToEnd();
        Log.Information("SonmezYaris v2 (yeni tasarim) yuklendi, pist: {Track} {Layout}", server.Server.Track, server.Server.TrackConfig);
        scripts.AddScript(new MemoryStream(Encoding.UTF8.GetBytes(script)), "sonmez_yaris.lua");

        messages.RegisterOnlineEvent<ResultEvent>(OnResult);
        messages.RegisterOnlineEvent<TrapLayoutEvent>(OnLayout);
        messages.RegisterOnlineEvent<TrapHitEvent>(OnTrapHit);
        messages.RegisterOnlineEvent<GroupEvent>(OnGroup);

        try
        {
            if (File.Exists(TrapFile))
                _traps = JsonSerializer.Deserialize<TrapLayout>(File.ReadAllText(TrapFile)) ?? _traps;
        }
        catch (Exception ex) { Log.Error(ex, "Kapan dosyasi okunamadi"); }

        try
        {
            if (File.Exists(RecordFile))
                _records = JsonSerializer.Deserialize<Dictionary<int, int>>(File.ReadAllText(RecordFile)) ?? new();
        }
        catch (Exception ex) { Log.Error(ex, "Rekor dosyasi okunamadi"); }

        try
        {
            if (File.Exists(DayFile)) _day = JsonSerializer.Deserialize<DayBoard>(File.ReadAllText(DayFile)) ?? _day;
            if (File.Exists(DragFile)) _drag = JsonSerializer.Deserialize<Dictionary<int, DragRecord>>(File.ReadAllText(DragFile)) ?? _drag;
        }
        catch (Exception ex) { Log.Error(ex, "Gunluk/drag dosyasi okunamadi"); }

        // yeni giren oyuncuya mevcut kapan düzenini gönder
        cars.ClientConnected += (client, _) => client.LuaReady += (c, _) => { c.SendPacket(LayoutPacket()); SendTop(c); };
    }

    // Sunucudaki pist çizgisi okunur (.ai ve .aip), scriptin başına eklenir
    private const string TracksDir = @"C:\Program Files (x86)\asettocorsa\server\content\tracks";

    private static string ReadSpline(string track, string? layout)
    {
        // "csp/1234/../pist" gibi adlarda asıl klasör adı son parçadır
        var folder = track.Split('/', '\\')[^1];
        var roots = new[]
        {
            TracksDir,
            Path.Combine(Directory.GetCurrentDirectory(), "content", "tracks"),
            Path.Combine(AppContext.BaseDirectory, "content", "tracks")
        }.Distinct();

        var dirs = new List<string>();
        foreach (var root in roots)
        {
            var dir = Path.Combine(root, folder);
            dirs.Add(Path.Combine(dir, layout ?? "", "ai"));
            dirs.Add(Path.Combine(dir, "ai"));
            // sunucuda layout yazılı değilse alt klasörlere de bak
            if (string.IsNullOrEmpty(layout) && Directory.Exists(dir))
                dirs.AddRange(Directory.GetDirectories(dir).Select(d => Path.Combine(d, "ai")));
        }

        foreach (var dir in dirs.Distinct())
        {
            if (!Directory.Exists(dir)) continue;

            // önce fast_lane.ai; yoksa klasördeki ve .aip içindeki en uzun çizgi
            var main = Path.Combine(dir, "fast_lane.ai");
            if (File.Exists(main) && Try(main, () => File.OpenRead(main)) is { } first) return Done(first.Text, main);

            var best = (Text: "", Length: 0f, Name: "");
            void Keep((string Text, float Length)? s, string name)
            {
                if (s is { } v && v.Length > best.Length) best = (v.Text, v.Length, name);
            }

            foreach (var file in Directory.GetFiles(dir))
            {
                var ext = Path.GetExtension(file).ToLowerInvariant();
                if (ext == ".ai" && !IsPit(file)) Keep(Try(file, () => File.OpenRead(file)), file);
                if (ext != ".aip") continue;
                try
                {
                    using var zip = ZipFile.OpenRead(file);
                    var entries = zip.Entries
                        .Where(e => e.Name.EndsWith(".ai", StringComparison.OrdinalIgnoreCase) && !IsPit(e.Name))
                        .OrderByDescending(e => e.Name.Equals("fast_lane.ai", StringComparison.OrdinalIgnoreCase));
                    foreach (var entry in entries)
                    {
                        var s = Try($"{file} > {entry.Name}", () => entry.Open());
                        Keep(s, $"{file} > {entry.Name}");
                        if (s != null && entry.Name.Equals("fast_lane.ai", StringComparison.OrdinalIgnoreCase)) break;
                    }
                }
                catch (Exception ex) { Log.Warning(ex, "SonmezYaris: {File} acilamadi", file); }
            }

            if (best.Length > 0) return Done(best.Text, best.Name);
        }

        Log.Warning("SonmezYaris: pist cizgisi bulunamadi, bakilan yerler: {Dirs}", string.Join(" | ", dirs.Distinct()));
        return "";

        static string Done(string text, string source)
        {
            Log.Information("SonmezYaris: spline yuklendi ({Path})", source);
            return text;
        }
    }

    private static bool IsPit(string name) => Path.GetFileName(name).Contains("pit", StringComparison.OrdinalIgnoreCase);

    private static (string Text, float Length)? Try(string name, Func<Stream> open)
    {
        try
        {
            using var stream = open();
            using var file = new BinaryReader(stream);
            var version = file.ReadInt32();
            var count = file.ReadInt32();
            file.ReadInt64();
            if (version != 7 || count is < 2 or > 1_000_000) throw new InvalidDataException("Desteklenmeyen spline");

            var points = new (float X, float Y, float Z, float Length)[count];
            for (var i = 0; i < count; i++)
            {
                points[i] = (file.ReadSingle(), file.ReadSingle(), file.ReadSingle(), file.ReadSingle());
                file.ReadInt32();
            }

            var step = Math.Max(5f, points[^1].Length / 12000f);
            var next = 0f;
            var text = new StringBuilder("local SPLINE_DATA = [[");
            foreach (var p in points)
            {
                if (p.Length < next) continue;
                next = p.Length + step;
                text.Append(CultureInfo.InvariantCulture, $"{p.X:0.00} {p.Y:0.00} {p.Z:0.00};");
            }
            return (text.Append("]]\n").ToString(), points[^1].Length);
        }
        catch (Exception ex)
        {
            Log.Warning(ex, "SonmezYaris: {Name} okunamadi", name);
            return null;
        }
    }

    private static Dictionary<string, int> Load()
    {
        try
        {
            if (File.Exists(FileName))
                return JsonSerializer.Deserialize<Dictionary<string, int>>(File.ReadAllText(FileName)) ?? new();
        }
        catch (Exception ex) { Log.Error(ex, "Skor dosyasi okunamadi"); }
        return new();
    }

    private void OnResult(ACTcpClient sender, ResultEvent e)
    {
        if (e.Mode < 1 || e.Mode > Modes.Length || e.Value < 0 || sender.Name is not { } player) return;

        lock (_lock)
        {
            if (_last.TryGetValue(sender.SessionId, out var t) && DateTime.UtcNow - t < TimeSpan.FromSeconds(10)) return;
            _last[sender.SessionId] = DateTime.UtcNow;

            var total = _wins.GetValueOrDefault(player) + 1;
            _wins[player] = total;
            try { File.WriteAllText(FileName, JsonSerializer.Serialize(_wins)); }
            catch (Exception ex) { Log.Error(ex, "Skor dosyasi yazilamadi"); }

            var top = string.Join(", ", _wins.OrderByDescending(x => x.Value).Take(3).Select(x => $"{x.Key} ({x.Value})"));
            _cars.BroadcastChat($"{player} {Modes[e.Mode - 1]} kazandı! Toplam: {total}");
            _cars.BroadcastChat($"Liderler: {top}");

            // günün şampiyonu: tarih değişince sıfırlanır
            var today = DateTime.Now.ToString("yyyy-MM-dd");
            if (_day.Date != today) _day = new DayBoard(today, new());
            _day.Wins[player] = _day.Wins.GetValueOrDefault(player) + 1;
            var best = _day.Wins.MaxBy(x => x.Value);
            _cars.BroadcastChat($"Günün şampiyonu: {best.Key} ({best.Value})");
            Save(DayFile, _day);

            // drag pist rekoru (400 / 800 / 1000 m)
            if (e.Mode == 1 && e.Meters is 400 or 800 or 1000 && e.Value > 3000
                && (!_drag.TryGetValue(e.Meters, out var old) || e.Value < old.Ms))
            {
                _drag[e.Meters] = new DragRecord(player, sender.EntryCar.Model, e.Value);
                _cars.BroadcastChat($"YENİ {e.Meters} m REKORU: {player} - {e.Value / 1000.0:0.00} sn ({sender.EntryCar.Model})");
                Save(DragFile, _drag);
            }
        }
    }

    private TrapLayoutEvent LayoutPacket() =>
        new() { SessionId = 255, Count = _traps.Count, Seed = _traps.Seed };

    private void OnLayout(ACTcpClient sender, TrapLayoutEvent e)
    {
        if (!sender.IsAdministrator) return;
        lock (_lock)
        {
            _traps = new TrapLayout(Math.Clamp(e.Count, 0, 20), Math.Max(1, e.Seed));
            _records.Clear();
            SaveRecords();
            try { File.WriteAllText(TrapFile, JsonSerializer.Serialize(_traps)); }
            catch (Exception ex) { Log.Error(ex, "Kapan dosyasi yazilamadi"); }
            _cars.BroadcastPacket(LayoutPacket());
        }
    }

    private void OnTrapHit(ACTcpClient sender, TrapHitEvent e)
    {
        lock (_lock)
        {
            if (e.Trap < 1 || e.Trap > _traps.Count || e.Speed is < 60 or > 500) return;
            if (e.Speed <= _records.GetValueOrDefault(e.Trap)) return;
            _records[e.Trap] = e.Speed;
            SaveRecords();
            _cars.BroadcastChat($"Hız kapanı {e.Trap} rekoru: {sender.Name} - {e.Speed} km/s");
        }
    }

    private void SaveRecords()
    {
        try { File.WriteAllText(RecordFile, JsonSerializer.Serialize(_records)); }
        catch (Exception ex) { Log.Error(ex, "Rekor dosyasi yazilamadi"); }
    }

    private static void Save<T>(string file, T data)
    {
        try { File.WriteAllText(file, JsonSerializer.Serialize(data)); }
        catch (Exception ex) { Log.Error(ex, "{File} yazilamadi", file); }
    }

    private void OnGroup(ACTcpClient sender, GroupEvent e)
    {
        lock (_lock)
        {
            if (e.Kind == 1 && !_groupBusy && e.Meters is > 0 and <= 20000 && float.IsFinite(e.Start))
            {
                _groupBusy = _lobbyOpen = true;
                _group.Clear();
                _group.Add(sender);
                var tour = e.Value == 1;
                _cars.BroadcastPacket(new GroupEvent { SessionId = 255, Kind = 10, Meters = e.Meters, Value = e.Value, Dir = 1 });
                _cars.BroadcastChat($"{sender.Name} {(tour ? "eleme turnuvası" : "grup yarışı")} kurdu, 15 sn içinde katıl!");
                _ = RunGroupAsync(e.Meters, e.Start, e.Dir < 0 ? -1 : 1, tour);
            }
            else if (e.Kind == 2 && _lobbyOpen && _group.Count < 5 && !_group.Contains(sender))
                _group.Add(sender);
            else if (e.Kind is 3 or 4 && _group.Contains(sender))
                _times.TryAdd(sender, e.Kind == 4 || e.Value <= 0 ? int.MaxValue : e.Value);
        }
    }

    private bool Online(ACTcpClient c) => _cars.EntryCars[c.SessionId].Client == c;

    private async Task RunGroupAsync(int meters, float start, int dir, bool tour)
    {
        try
        {
            await Task.Delay(TimeSpan.FromSeconds(15));
            List<ACTcpClient> players;
            lock (_lock) { _lobbyOpen = false; players = _group.Where(Online).ToList(); }
            if (players.Count < 2) { _cars.BroadcastChat("Yeterli katılım olmadı, yarış iptal"); return; }

            for (var round = 1; ; round++)
            {
                lock (_lock) _times.Clear();
                for (var i = 0; i < players.Count; i++)
                    players[i].SendPacket(new GroupEvent { SessionId = 255, Kind = 11, Meters = meters, Value = i, Dir = dir, Start = start });

                var deadline = DateTime.UtcNow.AddSeconds(190);
                while (DateTime.UtcNow < deadline)
                {
                    await Task.Delay(500);
                    lock (_lock) { if (players.All(p => _times.ContainsKey(p) || !Online(p))) break; }
                }

                List<(ACTcpClient Player, int Ms)> ranking;
                lock (_lock) ranking = players.Where(Online)
                    .Select(p => (p, _times.GetValueOrDefault(p, int.MaxValue)))
                    .OrderBy(x => x.Item2).ToList();
                if (ranking.Count == 0 || ranking[0].Ms == int.MaxValue) { _cars.BroadcastChat("Kimse bitiremedi, yarış bitti"); return; }

                _cars.BroadcastChat($"Tur {round}: " + string.Join(", ", ranking.Select((x, i) =>
                    $"{i + 1}. {x.Player.Name} {(x.Ms == int.MaxValue ? "DNF" : (x.Ms / 1000.0).ToString("0.00") + " sn")}")));

                if (!tour || ranking.Count <= 2) { _cars.BroadcastChat($"ŞAMPİYON: {ranking[0].Player.Name}"); return; }

                _cars.BroadcastChat($"Elenen: {ranking[^1].Player.Name}. Yeni tur 10 sn sonra");
                players = ranking.Take(ranking.Count - 1).Select(x => x.Player).ToList();
                await Task.Delay(TimeSpan.FromSeconds(10));
            }
        }
        catch (Exception ex) { Log.Error(ex, "Grup yarisi hatasi"); }
        finally { lock (_lock) { _groupBusy = _lobbyOpen = false; _group.Clear(); } }
    }

    private void SendTop(ACTcpClient client)
    {
        lock (_lock)
        {
            if (_wins.Count == 0) return;
            var top = string.Join(", ", _wins.OrderByDescending(x => x.Value).Take(3).Select(x => $"{x.Key} ({x.Value})"));
            client.SendPacket(new AssettoServer.Shared.Network.Packets.Shared.ChatMessage { SessionId = 255, Message = $"Liderler: {top}" });
        }
    }

    public Task StartAsync(CancellationToken cancellationToken) => Task.CompletedTask;
    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;
}
