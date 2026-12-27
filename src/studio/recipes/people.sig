//! People who do not exist, for made-up data. Names are common ones, put
//! together by chance. Mail addresses end in example.com, and telephone
//! numbers are ones no one can have: from the ranges set aside for films
//! where a country has them, else with an area code that is not given out.
const std = @import("std");
const json = @import("json_pull");
const Dice = @import("sample.sig").Dice;

pub const Sex = enum { female, male };
pub const Want = struct { locale: []const u8, sex: ?Sex, age: i64, city: []const u8 };

const City = struct { name: []const u8, region: []const u8, code: []const u8 };
const Table = struct {
    locale: []const u8,
    country: []const u8,
    female: []const []const u8,
    male: []const []const u8,
    last: []const []const u8,
    /// In a postcode or number, # is any digit.
    cities: []const City,
    streets: []const []const u8,
    /// Number, then street.
    number_first: bool,
    phone: []const u8,
};

pub const work = [_][]const u8{ "accountant", "architect", "baker", "bus driver", "carpenter", "chef", "dentist", "electrician", "engineer", "farmer", "firefighter", "gardener", "graphic designer", "journalist", "lawyer", "librarian", "mechanic", "musician", "nurse", "pharmacist", "photographer", "plumber", "police officer", "receptionist", "sales assistant", "scientist", "social worker", "software developer", "teacher", "translator", "veterinarian", "waiter" };

const tables = [_]Table{
    .{
        .locale = "en_US",
        .country = "United States",
        .female = &.{ "Mary", "Jennifer", "Linda", "Patricia", "Susan", "Jessica", "Sarah", "Karen", "Nancy", "Lisa", "Ashley", "Emily", "Megan", "Hannah", "Grace", "Olivia" },
        .male = &.{ "James", "Robert", "John", "Michael", "David", "William", "Richard", "Joseph", "Thomas", "Daniel", "Matthew", "Anthony", "Mark", "Steven", "Kevin", "Ethan" },
        .last = &.{ "Smith", "Johnson", "Williams", "Brown", "Jones", "Garcia", "Miller", "Davis", "Martinez", "Wilson", "Anderson", "Taylor", "Moore", "Jackson", "Lee", "Harris", "Clark", "Lewis", "Walker", "Young" },
        .cities = &.{ .{ .name = "New York", .region = "NY", .code = "100##" }, .{ .name = "Chicago", .region = "IL", .code = "606##" }, .{ .name = "Houston", .region = "TX", .code = "770##" }, .{ .name = "Phoenix", .region = "AZ", .code = "850##" }, .{ .name = "Seattle", .region = "WA", .code = "981##" }, .{ .name = "Denver", .region = "CO", .code = "802##" }, .{ .name = "Atlanta", .region = "GA", .code = "303##" }, .{ .name = "Boston", .region = "MA", .code = "021##" } },
        .streets = &.{ "Main Street", "Oak Avenue", "Maple Street", "Cedar Lane", "Park Avenue", "Pine Street", "Lake Drive", "Hill Road", "Elm Street", "River Road" },
        .number_first = true,
        .phone = "+1 555-01##",
    },
    .{
        .locale = "en_GB",
        .country = "United Kingdom",
        .female = &.{ "Olivia", "Amelia", "Emma", "Charlotte", "Sophie", "Lucy", "Alice", "Eleanor", "Freya", "Harriet", "Victoria", "Helen", "Fiona", "Margaret" },
        .male = &.{ "Oliver", "George", "Harry", "Jack", "Arthur", "Thomas", "Edward", "Henry", "Callum", "Stuart", "Graham", "Simon", "Alistair", "Peter" },
        .last = &.{ "Smith", "Jones", "Taylor", "Brown", "Williams", "Wilson", "Evans", "Thomas", "Roberts", "Walker", "Wright", "Hughes", "Green", "Hall", "Wood", "Clarke", "Patel", "Campbell" },
        .cities = &.{ .{ .name = "London", .region = "Greater London", .code = "E1 #ZZ" }, .{ .name = "Manchester", .region = "Greater Manchester", .code = "M1 #ZZ" }, .{ .name = "Leeds", .region = "West Yorkshire", .code = "LS1 #ZZ" }, .{ .name = "Bristol", .region = "Bristol", .code = "BS1 #ZZ" }, .{ .name = "Edinburgh", .region = "Scotland", .code = "EH1 #ZZ" }, .{ .name = "Cardiff", .region = "Wales", .code = "CF10 #ZZ" } },
        .streets = &.{ "High Street", "Station Road", "Church Lane", "Victoria Road", "Mill Lane", "Queen Street", "The Green", "Park Road", "Kings Road" },
        .number_first = true,
        .phone = "+44 7700 900###",
    },
    .{
        .locale = "de_DE",
        .country = "Deutschland",
        .female = &.{ "Anna", "Sabine", "Julia", "Katharina", "Lena", "Petra", "Monika", "Laura", "Claudia", "Susanne", "Jana", "Ursula", "Greta", "Heike" },
        .male = &.{ "Thomas", "Andreas", "Stefan", "Lukas", "Felix", "Jürgen", "Klaus", "Jonas", "Markus", "Tobias", "Sebastian", "Uwe", "Matthias", "Björn" },
        .last = &.{ "Müller", "Schmidt", "Schneider", "Fischer", "Weber", "Meyer", "Wagner", "Becker", "Schulz", "Hoffmann", "Koch", "Bauer", "Richter", "Klein", "Wolf", "Schröder", "Neumann", "Krüger" },
        .cities = &.{ .{ .name = "Berlin", .region = "Berlin", .code = "101##" }, .{ .name = "Hamburg", .region = "Hamburg", .code = "203##" }, .{ .name = "München", .region = "Bayern", .code = "803##" }, .{ .name = "Köln", .region = "Nordrhein-Westfalen", .code = "506##" }, .{ .name = "Leipzig", .region = "Sachsen", .code = "041##" }, .{ .name = "Bremen", .region = "Bremen", .code = "281##" } },
        .streets = &.{ "Hauptstraße", "Schulstraße", "Gartenstraße", "Bahnhofstraße", "Dorfstraße", "Bergstraße", "Lindenstraße", "Kirchstraße", "Waldweg" },
        .number_first = false,
        .phone = "+49 30 23125 ###",
    },
    .{
        .locale = "fr_FR",
        .country = "France",
        .female = &.{ "Marie", "Camille", "Léa", "Manon", "Chloé", "Sophie", "Isabelle", "Nathalie", "Claire", "Juliette", "Hélène", "Aurélie" },
        .male = &.{ "Jean", "Pierre", "Michel", "Nicolas", "Julien", "Antoine", "Louis", "Hugo", "Théo", "François", "Laurent", "Mathieu" },
        .last = &.{ "Martin", "Bernard", "Dubois", "Thomas", "Robert", "Richard", "Petit", "Durand", "Leroy", "Moreau", "Simon", "Laurent", "Lefebvre", "Garnier", "Rousseau", "Fontaine" },
        .cities = &.{ .{ .name = "Paris", .region = "Île-de-France", .code = "7501#" }, .{ .name = "Lyon", .region = "Auvergne-Rhône-Alpes", .code = "6900#" }, .{ .name = "Marseille", .region = "Provence-Alpes-Côte d'Azur", .code = "1300#" }, .{ .name = "Toulouse", .region = "Occitanie", .code = "31000" }, .{ .name = "Lille", .region = "Hauts-de-France", .code = "59000" }, .{ .name = "Nantes", .region = "Pays de la Loire", .code = "44000" } },
        .streets = &.{ "rue de la Paix", "rue Victor Hugo", "avenue de la République", "rue des Écoles", "place de l'Église", "rue du Moulin", "boulevard Voltaire", "rue Pasteur" },
        .number_first = true,
        .phone = "+33 1 99 00 ## ##",
    },
    .{
        .locale = "es_ES",
        .country = "España",
        .female = &.{ "María", "Carmen", "Ana", "Laura", "Lucía", "Marta", "Elena", "Paula", "Sara", "Cristina", "Pilar", "Rosa" },
        .male = &.{ "Antonio", "José", "Manuel", "David", "Javier", "Daniel", "Carlos", "Miguel", "Alejandro", "Pablo", "Sergio", "Álvaro" },
        .last = &.{ "García", "Fernández", "González", "Rodríguez", "López", "Martínez", "Sánchez", "Pérez", "Gómez", "Martín", "Jiménez", "Ruiz", "Hernández", "Díaz", "Moreno", "Muñoz" },
        .cities = &.{ .{ .name = "Madrid", .region = "Madrid", .code = "280##" }, .{ .name = "Barcelona", .region = "Cataluña", .code = "080##" }, .{ .name = "Valencia", .region = "Comunidad Valenciana", .code = "460##" }, .{ .name = "Sevilla", .region = "Andalucía", .code = "410##" }, .{ .name = "Bilbao", .region = "País Vasco", .code = "480##" }, .{ .name = "Zaragoza", .region = "Aragón", .code = "500##" } },
        .streets = &.{ "Calle Mayor", "Calle Real", "Avenida de la Constitución", "Calle del Sol", "Plaza de España", "Calle Nueva", "Calle San Juan", "Paseo del Prado" },
        .number_first = false,
        .phone = "+34 000 ### ###",
    },
    .{
        .locale = "it_IT",
        .country = "Italia",
        .female = &.{ "Maria", "Giulia", "Francesca", "Chiara", "Sofia", "Martina", "Elena", "Valentina", "Paola", "Silvia", "Alessia", "Lucia" },
        .male = &.{ "Marco", "Giuseppe", "Andrea", "Luca", "Francesco", "Alessandro", "Matteo", "Lorenzo", "Paolo", "Davide", "Stefano", "Giovanni" },
        .last = &.{ "Rossi", "Russo", "Ferrari", "Esposito", "Bianchi", "Romano", "Colombo", "Ricci", "Marino", "Greco", "Bruno", "Gallo", "Conti", "De Luca", "Costa", "Fontana" },
        .cities = &.{ .{ .name = "Roma", .region = "Lazio", .code = "001##" }, .{ .name = "Milano", .region = "Lombardia", .code = "201##" }, .{ .name = "Napoli", .region = "Campania", .code = "801##" }, .{ .name = "Torino", .region = "Piemonte", .code = "101##" }, .{ .name = "Firenze", .region = "Toscana", .code = "501##" }, .{ .name = "Bologna", .region = "Emilia-Romagna", .code = "401##" } },
        .streets = &.{ "Via Roma", "Via Garibaldi", "Corso Italia", "Via Mazzini", "Via Dante", "Piazza del Popolo", "Via Verdi", "Via dei Mille" },
        .number_first = false,
        .phone = "+39 000 ### ####",
    },
    .{
        .locale = "he_IL",
        .country = "ישראל",
        .female = &.{ "נועה", "תמר", "מאיה", "יעל", "שירה", "רחל", "מיכל", "אביגיל", "רונית", "ענת", "הילה", "דנה" },
        .male = &.{ "דוד", "יוסף", "אריאל", "איתי", "דניאל", "משה", "יונתן", "אורי", "עומר", "גיל", "אבי", "רון" },
        .last = &.{ "כהן", "לוי", "מזרחי", "פרץ", "ביטון", "דהן", "אברהם", "פרידמן", "מלכה", "אזולאי", "כץ", "יוסף", "עמר", "גבאי", "שפירא", "ברק" },
        .cities = &.{ .{ .name = "תל אביב", .region = "תל אביב", .code = "6######" }, .{ .name = "ירושלים", .region = "ירושלים", .code = "9######" }, .{ .name = "חיפה", .region = "חיפה", .code = "3######" }, .{ .name = "באר שבע", .region = "הדרום", .code = "8######" }, .{ .name = "ראשון לציון", .region = "המרכז", .code = "7######" } },
        .streets = &.{ "הרצל", "ויצמן", "בן גוריון", "ז'בוטינסקי", "ביאליק", "הנביאים", "הזית", "השקד" },
        .number_first = false,
        .phone = "+972 0## ### ####",
    },
};

pub const fields = [_][]const u8{ "name", "first_name", "last_name", "sex", "age", "occupation", "email", "phone", "street", "city", "region", "postcode", "country", "locale" };

pub fn write(w: *json.Writer, d: *Dice, want: Want) error{TextFull}!void {
    const t = for (&tables) |*t| {
        if (std.mem.eql(u8, t.locale, want.locale)) break t;
    } else &tables[0];
    const sex = want.sex orelse @as(Sex, if (d.below(2) == 0) .female else .male);
    const first = pick([]const u8, d, if (sex == .female) t.female else t.male);
    const last = pick([]const u8, d, t.last);
    const by_chance = pick(City, d, t.cities);
    const known = for (t.cities) |c| {
        if (std.mem.eql(u8, c.name, want.city)) break c;
    } else City{ .name = want.city, .region = "", .code = "" };
    const city = if (want.city.len == 0) by_chance else known;
    const street = pick([]const u8, d, t.streets);
    const house = d.between(1, 180);
    const job = if (want.age < 18) "student" else pick([]const u8, d, &work);
    var b: [256]u8 = undefined;
    w.beginObject();
    w.field("name", try print(&b, "{s} {s}", .{ first, last }));
    w.field("first_name", first);
    w.field("last_name", last);
    w.field("sex", @tagName(sex));
    w.key("age");
    w.int(want.age);
    w.field("occupation", job);
    // Latin letters without their marks; other scripts get a plain word.
    var m: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&m);
    latin(&out, first);
    if (out.end > 0) out.writeByte('.') catch {};
    latin(&out, last);
    if (out.end == 0) out.writeAll("person") catch {};
    w.field("email", try print(&b, "{s}{d}@example.com", .{ out.buffered(), d.between(1, 999) }));
    w.field("phone", digits(&b, d, t.phone));
    w.field("street", if (t.number_first) try print(&b, "{d} {s}", .{ house, street }) else try print(&b, "{s} {d}", .{ street, house }));
    w.field("city", city.name);
    w.field("region", city.region);
    w.field("postcode", digits(&b, d, city.code));
    w.field("country", t.country);
    w.field("locale", t.locale);
    w.endObject();
    if (w.overflow) return error.TextFull;
}

fn print(b: []u8, comptime fmt: []const u8, args: anytype) error{TextFull}![]const u8 {
    return std.fmt.bufPrint(b, fmt, args) catch error.TextFull;
}
fn pick(comptime T: type, d: *Dice, list: []const T) T {
    return list[@intCast(d.below(list.len))];
}
/// # is any digit; Z any letter that postcodes have.
fn digits(b: []u8, d: *Dice, form: []const u8) []const u8 {
    for (form, b[0..form.len]) |f, *c| c.* = switch (f) {
        '#' => '0' + @as(u8, @intCast(d.below(10))),
        'Z' => "ABDEFGHJLNPQRSTUWXYZ"[@intCast(d.below(20))],
        else => f,
    };
    return b[0..form.len];
}
fn latin(w: *std.Io.Writer, s: []const u8) void {
    var it = (std.unicode.Utf8View.init(s) catch return).iterator();
    while (it.nextCodepoint()) |c| {
        const plain: []const u8 = switch (c) {
            'A'...'Z' => &.{@intCast(c + 32)},
            'a'...'z' => &.{@intCast(c)},
            'ü', 'Ü' => "ue",
            'ö', 'Ö' => "oe",
            'ä', 'Ä' => "ae",
            'ß' => "ss",
            'é', 'è', 'ê', 'É' => "e",
            'í', 'î', 'Í' => "i",
            'á', 'à', 'â', 'Á' => "a",
            'ó', 'ô', 'Ó' => "o",
            'ú', 'ù' => "u",
            'ñ' => "n",
            'ç' => "c",
            else => "",
        };
        w.writeAll(plain) catch return;
    }
}

test "people: whole in every language" {
    const t = std.testing;
    const rows = @import("rows.sig");
    var b: [2048]u8 = undefined;
    for (@import("steps.sig").locales) |l| {
        const known = for (&tables) |*x| {
            if (std.mem.eql(u8, x.locale, l.id)) break true;
        } else false;
        try t.expect(known);
        for (0..60) |i| {
            var d: Dice = .init(i, l.id, i);
            var w = json.Writer.init(&b);
            try write(&w, &d, .{ .locale = l.id, .sex = .male, .age = 40, .city = if (i == 0) "Springfield" else "" });
            const p = w.bytes();
            try t.expect(rows.valid(p));
            for (fields) |f| try t.expect(rows.get(p, f).kind() != .missing);
            try t.expect(rows.get(p, "sex").is("male") and std.mem.endsWith(u8, rows.get(p, "email").escaped().?, "@example.com"));
            if (i == 0) try t.expect(rows.get(p, "city").is("Springfield"));
        }
    }
}
