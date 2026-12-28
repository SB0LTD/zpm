//! WebP stills into RGBA (RFC 9649): with loss, without, with a mask, and the
//! first picture of a moving one. The colours are bit for bit those of
//! browsers and of Pillow.
//!
//! No heap: `readInfo` looks at the headers alone, `Info.workBytes` says how
//! much memory `decode` needs beside its output. Bytes are untrusted.
const std = @import("std");
const lossless = @import("webp_lossless.sig");
const lossy = @import("webp_lossy.sig");

pub const Error = error{NotWebp} || lossless.Error;

pub const Info = struct {
    width: u32,
    height: u32,
    /// Some of it can be seen through, or so the file says.
    alpha: bool,
    /// A TIFF block with what the camera says, or nothing.
    exif: []const u8 = "",

    // The picture inside: where it lies, its own size, its bytes.
    x: u32 = 0,
    y: u32 = 0,
    wide: u32 = 0,
    high: u32 = 0,
    is_lossless: bool = false,
    image: []const u8 = "",
    mask: []const u8 = "",

    fn hasMask(self: *const Info) bool {
        return self.mask.len > 0 and !self.is_lossless;
    }
    fn isWhole(self: *const Info) bool {
        return self.wide == self.width and self.high == self.height;
    }
    pub fn outBytes(self: *const Info) usize {
        return @as(usize, self.width) * self.height * 4;
    }
    pub fn workBytes(self: *const Info) usize {
        const w: usize = self.wide;
        const h: usize = self.high;
        const own = if (self.is_lossless)
            w * h * 4 + lossless.workBytes(w, h, self.image.len)
        else
            // The mask is read when the planes are not needed any more.
            @max(lossy.workBytes(w, h), if (self.hasMask()) w * h * 4 + lossless.workBytes(w, h, self.mask.len) else 0);
        return own + 64 + (if (self.isWhole()) 0 else w * h * 4 + 8);
    }
};

const Chunks = struct {
    data: []const u8,
    at: usize = 0,

    const Chunk = struct { name: *const [4]u8, body: []const u8 };
    /// Null at the end. The last one may miss the byte that makes it even.
    fn next(c: *Chunks) Error!?Chunk {
        if (c.data.len - c.at < 8) return null;
        const head = c.data[c.at..][0..8];
        const len: usize = std.mem.readInt(u32, head[4..8], .little);
        const left = c.data.len - c.at - 8;
        if (len > left) return error.Truncated;
        defer c.at += 8 + @min(left, len + (len & 1));
        return .{ .name = head[0..4], .body = c.data[c.at + 8 ..][0..len] };
    }
};
fn is(chunk: *const Chunks.Chunk, name: *const [4]u8) bool {
    return std.mem.eql(u8, chunk.name, name);
}
fn three(bytes: *const [3]u8) u32 {
    return std.mem.readInt(u24, bytes, .little);
}

pub fn isWebp(data: []const u8) bool {
    return data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP");
}

pub fn readInfo(data: []const u8) Error!Info {
    if (!isWebp(data)) return error.NotWebp;
    const said = @as(usize, std.mem.readInt(u32, data[4..8], .little)) + 8;
    var chunks: Chunks = .{ .data = data[12..@max(12, @min(data.len, said))] };
    var info: Info = .{ .width = 0, .height = 0, .alpha = false };
    var frame: ?*const [16]u8 = null;
    while (true) {
        const chunk = (chunks.next() catch |e| {
            // Only what comes after the picture may be cut off.
            if (info.image.len > 0) break;
            return e;
        }) orelse break;
        if (is(&chunk, "VP8X")) {
            if (chunk.body.len < 10) return error.Corrupt;
            info.alpha = chunk.body[0] & 0x10 != 0;
            info.width = three(chunk.body[4..7]) + 1;
            info.height = three(chunk.body[7..10]) + 1;
        } else if (is(&chunk, "EXIF")) {
            if (info.exif.len == 0) info.exif = if (std.mem.startsWith(u8, chunk.body, "Exif\x00\x00")) chunk.body[6..] else chunk.body;
        } else if (is(&chunk, "ANMF")) {
            if (info.image.len > 0) continue;
            if (chunk.body.len < 16) return error.Corrupt;
            frame = chunk.body[0..16];
            var inner: Chunks = .{ .data = chunk.body[16..] };
            while (try inner.next()) |x| take(&info, &x);
        } else take(&info, &chunk);
        // A simple file has nothing else.
        if (info.width == 0 and info.image.len > 0) break;
    }
    if (info.image.len == 0) return error.Truncated;
    if (info.is_lossless) {
        const size = try lossless.sizeOf(info.image);
        info.wide = size.width;
        info.high = size.height;
        if (size.alpha) info.alpha = true;
    } else {
        const size = try lossy.sizeOf(info.image);
        info.wide = size.width;
        info.high = size.height;
        if (info.mask.len > 0) info.alpha = true;
    }
    if (info.width == 0) {
        info.width = info.wide;
        info.height = info.high;
    }
    if (frame) |f| {
        info.x = three(f[0..3]) * 2;
        info.y = three(f[3..6]) * 2;
        if (three(f[6..9]) + 1 != info.wide or three(f[9..12]) + 1 != info.high) return error.Corrupt;
        if (info.x + info.wide > info.width or info.y + info.high > info.height) return error.Corrupt;
        if (!info.isWhole()) info.alpha = true;
    } else if (!info.isWhole()) return error.Corrupt;
    return info;
}
fn take(info: *Info, chunk: *const Chunks.Chunk) void {
    if (info.image.len > 0) return;
    if (is(chunk, "ALPH")) {
        if (info.mask.len == 0) info.mask = chunk.body;
    } else if (is(chunk, "VP8 ") or is(chunk, "VP8L")) {
        info.image = chunk.body;
        info.is_lossless = chunk.name[3] == 'L';
    }
}

/// `info` is what `readInfo` said of the same bytes. `out` gets red, green,
/// blue and alpha of each pixel, from the top left; colours are not
/// multiplied by alpha.
pub fn decode(info: *const Info, work: []u8, out: []u8) Error!void {
    if (work.len < info.workBytes() or out.len < info.outBytes()) return error.NoRoom;
    var room: lossless.Room = .{ .bytes = work };
    const pixels = @as(usize, info.wide) * info.high;
    const whole = info.isWhole();
    const to = if (whole) out[0 .. pixels * 4] else try room.take(u8, pixels * 4);
    if (info.is_lossless) {
        const argb = try room.take(u32, pixels);
        try lossless.decode(info.image[5..], info.wide, info.high, &room, argb);
        for (argb, 0..) |v, i| to[i * 4 ..][0..4].* = .{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v), @truncate(v >> 24) };
    } else {
        var own = room;
        try lossy.decode(info.image, &own, to);
        if (info.hasMask()) try mask(info, &room, to);
    }
    if (whole) return;
    // The first picture of a moving one covers a part of an empty sheet.
    @memset(out[0..info.outBytes()], 0);
    const line = @as(usize, info.wide) * 4;
    for (0..info.high) |y| @memcpy(out[((info.y + y) * info.width + info.x) * 4 ..][0..line], to[y * line ..][0..line]);
}
/// The mask of a picture with loss, whose numbers are told from those above
/// or to the left.
fn mask(info: *const Info, room: *lossless.Room, to: []u8) Error!void {
    const kind = info.mask[0];
    const bytes = info.mask[1..];
    const w: usize = info.wide;
    const pixels = w * info.high;
    switch (kind & 3) {
        0 => {
            if (bytes.len < pixels) return error.Truncated;
            for (bytes[0..pixels], 0..) |v, i| to[i * 4 + 3] = v;
        },
        1 => {
            const argb = try room.take(u32, pixels);
            try lossless.decode(bytes, w, info.high, room, argb);
            for (argb, 0..) |v, i| to[i * 4 + 3] = @truncate(v >> 8);
        },
        else => return error.Corrupt,
    }
    const how = (kind >> 2) & 3;
    if (how == 0) return;
    for (0..info.high) |y| for (0..w) |x| {
        const at = (y * w + x) * 4 + 3;
        const up = w * 4;
        const from: u8 = if (y == 0) (if (x == 0) 0 else to[at - 4]) else if (x == 0) to[at - up] else switch (how) {
            1 => to[at - 4],
            2 => to[at - up],
            else => @intCast(std.math.clamp(@as(i32, to[at - 4]) + to[at - up] - to[at - up - 4], 0, 255)),
        };
        to[at] +%= from;
    };
}

const known = [_]struct { what: []const u8, width: u32, height: u32, crc: u32, hex: []const u8 }{
    .{ .what = "with loss, coarse", .width = 37, .height = 29, .crc = 0xb209f82f, .hex = "52494646de0000005745425056503820d20000003006009d012a25001d003f1d78af53ad27a422bab99801a023896c009d32cbb848b9b97c1b2e961ccf80ba903d93386488ebe0b0cf9dca3d790000fecfe911f1625f21eb99989e66a834a15fb3fd4c97cff277606e9e06cd48390a479876301dbadc7837f0cb0a4e27d0a0c034604911db6f97fb747c86a533567e09943dde134f42d6b9d5a9bc3641a94edb3590f200b19752991964017ac3afbfaa06f3bf9b3bf21033a5844f9db62c93833dd3c2d4e74329de8ecc3c53fa2cf142a296d97e29bdf67996c0eb8670185d4cd941ad1d0000" },
    .{ .what = "with loss, fine", .width = 40, .height = 33, .crc = 0x1bbcbe7b, .hex = "524946468e0200005745425056503820820200001011009d012a280021003e31148742a2210c759b001001825b00274ca11c0de1df8c9fc03f68fe4128bfcb3ef4e4aff42df98fb80f735ea6ff207a15ee18f279ff33ece7c8afae7bd077f603d303f68fe117f67bf603d9b09750f50efe43feab8094a4c2063a8407f435c3dc7327996737cad5af4b7514cdb1cdff1697ba698e05ea4b43ab84e153629051ad99328d078000fefdf693b9cee2d49c46b5e0eb6eab9e398e6f49d528a4d2d7399f8fba7f982b877a1eef2a43171cef2da3e4e56fff9f163bbc4c58e5b86faa23b9a315254e11f53ab2636cb08a44341037e1f521bba0d530da4ba400fe6db0f757073e7fc62ff889ffd5bc2a73fffc1ad8c7ad7e83a8e20d412f98af0cd336fc89a9c8eec1816cb936f1f55ce504af9a0e28fe2d57fd0c9ffcb93b276e0635cb9af0af8dfe4bc9e42efc3f725f910d05ebfd93bfe3064fb2bfca78d693507f85bbe46740829feb540962216e07e811dcedd40a4f0a89564a7b9e3bfd0819722327f08226f9739fda1e1af5bfd0408d6ac6931f4b2218ccdf50f9f9704bd3a03cf8982db6f02fc77b25a6f0f7cdd20a08f7d70050add533d513af18f1b2c3c91ba2ba941a4ec0f5bf0dc9360c4d3b68797a62fa2c393d66a76bb4a9e142e46b377145b95eff6bbc0daab19373c3b74902d75873bdf7b866fab834cd2f528d1a0ef1f18d987ec7cbbf7749fc20db5f53c6a3c1ea4e7d3c542e59cb1f1f3505fcb6cd4d6207a29c3fa802e408a2486b43e7171b72297243c7d67067d8bcef502c950267ed36ef1f2498d3aca4966358e51dfafe1054cb59516d463eacfff35edffcfffffda65190f0b5e41120940a88df73378d9d00d51fc087b0285a722d44af193ebeb17f42603de49a3a8ea3a8e9f14778a2ce300000" },
    .{ .what = "smooth, with loss", .width = 64, .height = 50, .crc = 0x475db6fb, .hex = "52494646dc0000005745425056503820d00000007009009d012a400032003e9d3e9649bca3a22137e80390138947005578a61e4914fc0b174b86b3e8ade21323774c0abb9de3048fa315135fdca68aa1b447813ecaf07e4fdc78f45979ce0073b94dd329abc6060000fefaeec9d8282c866a9520e575d36378b9e459e34aecf8679c8bd1c747c6f98762d5022da24b97a0609ad6e8e5cc139a8271524fced8d3a2072883c0ec4a1e2a912c51f49a7e9f1109088964f7a382b745a79eb10d1ae8df75b9591a84c5967d35ea6bc930cf3583e2b0e6530e7d473641b3dc7eebb4469e720000" },
    .{ .what = "with loss and a mask", .width = 35, .height = 20, .crc = 0xe9a8b54e, .hex = "524946463601000057454250565038580a00000010000000220000130000414c5048150000000550dbb60d632753febfba972d222600e336577d370056503820fa0000005007009d012a230014003ec1549f4ba7a522a1b5580c00f018096c009d32848537b37101ede1881b00324e77974883cc5645d922dc5981c36885aaa3573d1032daab0000feb8ddd39f8af66640866eaecfbf99f124e77c655a062d3a5ffe39b4c422ea698afc0ed4892ce13de48693f541559bb76d6d8bf407f6fa18b2c03f4700507c3155ae10de94deba8fe431c5f6c51a04706c785b76ab10065ba5013171422d4e5a1f6cdbe86239f4bff7d83932c08e602205afd551a3a9b724bc7edef6bddf86a80ab36f5f7ff83019e7bb8a706eee7e504047967ff81f10426c1bfd05ecc5da3404fe5d01c1ef65599ebb28f1087966495fad9f470000" },
    .{ .what = "without loss", .width = 23, .height = 17, .crc = 0x005ce917, .hex = "5249464672020000574542505650384c650200002f16000400b93244f43f060281247fe20d5630d23652259c7f850f1f0e0a049250f6a71aa5ff29c480291e00a7e0158cda469264a91ec59ff21e1cba67644992ad5a5575f7c6f925182ed3d5e72e6b35646ddb0e37df6414e34f6adb5df568bab76ddb2bbb3d97ae6ddbd178fece9f2ba1b06d1ba430de239ed6fa28f4d1da0747efd55ed13d46a17aedeb310aee3faa9fb9bed37dfbe873469f85be187d49e8bbde4fb85f717fc6060908021c1a8107040a4c17183c04b26b293d13a302fd5ec4220197c1a494fa20a9010586221280359d74109288213f588a270e0498248a0994b2fa661de015a91dd770c1421fd827070dd22f3909d88acf3db01213b0629b61836a520c4a13f59d76602160a0d1c37d2c928d554a248dfd4a82dd462dd14f9bafb71680b00820782840b33cc5cf1cc3df4c10c7292168181b6359fba93e657500f08061578017b851e2e98ecbf89db46031c89e9b64ebb748b1028060188ec0de2b8419c9a1038e211492cca1c9b7112358d06980c2e37d7c659b2bc5219e43e7413159e6c2846d8a156d8c02603e5e07ae93ccafec61426a508dcf7f877159cd2ab647a70800e7ed1db8322475f22f2cff5366b0f8ff6028a31864ad4a29af40f0ed1d7028094b3c07b9947f036d90793585e6d1722aeb904eff205552211962e3089fb22f1023fa5f603eadcb1a56510b0debf0e7d369e6728791141184618670089a24c39b2b1b6f68b5eb23745a82998719645002dce5c48bdf9139c051064a0a89e6d808b6c0f8d566454d068337727013d3dc2e16f995e4e16f71889d0cba0b9a29b24f26d1fe59461db8d728655388ac248bce3eb1caab889c263cfdb1466e00" },
    .{ .what = "without loss, smooth", .width = 90, .height = 40, .crc = 0x18c2ea2e, .hex = "5249464638000000574542505650384c2b0000002f59c00900b90a44f43f7611d1ff0099b44d897fe9fba710400014340492b678db1f7b10186357877f363800" },
    .{ .what = "without loss, see-through", .width = 19, .height = 12, .crc = 0x5af79356, .hex = "52494646aa010000574542505650384c9d0100002f12c00210b93244f43f7611d1ff303068db4892a57dca1ff2de91e8409024d9b4d578fcf65feedfae6d4c37e46adb8e47cf87d8b693551ac82acd700a989dd5c09ce965cab06df3b7ff5f4890428c2a4cda80e9ee2baee6cba52697193957e494cac197ecc6651d140665203faff21e96e78cdc5fcb9d27d73eb9cecbcdbfdc242c044010ec821ea5200d74a0827f100631f0026438a41f10d0a421a8581028a371f0492d900626fd830df0408b9081083c8703f80c18d4a06e2141df68851090a0af0a3b00200701e2107001ca30032f5000842c3814244d1e29a31110a450048021400a05a4a0068ca1a0851f925ec4b5ba7cada9657bc033885bdc9a476365922661725f08309410e2278c1ed02a058022bc28f97104dda308962d641981fc321fa445da14fa5c8261a018167116abc8b6f0ca44982821cc3da9d355b049e1736901cf610ba770168916824c90618c4124f24b72fe43507ec53df4ce8262cec2b3e0329cff6fa64392e492802e4303007a30805d34c60e8b3c1630330b9c7f8b0933f74c9280bad4a14918807e74856ad8c322fe62d167718a4b0000" },
    .{ .what = "two colours", .width = 37, .height = 11, .crc = 0x29c98f28, .hex = "524946463c000000574542505650384c300000002f248002000f7081c9373c5ea26cfea305666adb3826a30614b5292a825180777e8688fe0f82579fc1ef442a6805ad00" },
    .{ .what = "four colours", .width = 29, .height = 9, .crc = 0x5356f19c, .hex = "5249464666000000574542505650384c5a0000002f1c0002001f202420f61ae7896c9b9886e85fd1dc2a780502642c42830d31e63fea030f0a881a400968068238a2382b600cfa38a3308310c0afaf9b1522faaf306d1b26bb3dc5edcdeb5611a2a37551ce586767140c7cff816f" },
    .{ .what = "eleven colours", .width = 30, .height = 14, .crc = 0xb0e4d0ec, .hex = "52494646f0000000574542505650384ce30000002f1d40030057a02800c8a88510771d39bdf491805dbfe55012499253752a0e9d95539fe1e368222345b16d5029dea78324f258aa69258116e63f9c3ffc8473bdd5ac9cce11405f20ab2d0a85054e6ddb36b6cf3fa291cc6445ff7f349399cc663433992f7a5e21a2ff0adbb641c60c6f48ef87f685affe72e7ca899d9701e12f1a13c3f48b9b0f3ce2a79ca568f15f5d97927535283722a7e5794954e9b1cd28a5dc496a118fbbc51af3e9de0e5e76566e98180c830e22d6fb0d4f86e6bb43f7b99b0814e0fb51cff5f0ec071d1d6180adadd18cdb36ab3fd4ad46a899e99b26a0411600" },
    .{ .what = "ninety colours", .width = 48, .height = 40, .crc = 0x3338cc08, .hex = "52494646dc050000574542505650384ccf0500002f2fc00900cfe2c6020052f9b6ed49b5f5dabb010fd6cdb4d9b6edaee1360000b2896d3b19b3a6e6d8b3fb8237dbb65bc71100904d6c3ba9bd41afbfcedb496cdbb68df98ff617fee777be9317a1257a0351a0f943d42f940105dbdf0d2faaf382f79c88c08ba188011ed6cd9ad0dd02c8c2c5b1baaea7727a08e053c1b485af6117c47d57e0e2dd189f7b478af332e0ddf49be128a0f4f188fd8cf0a37ff7a00f71e2b730606d798276bb37429454901cd4d12a74fae44c0cfd891be7b9a024aedea14be5f4f0b429c02bae9de07c7f365bda07798510739250475569039af510a2bcaeba523b6118a84832ae8e448b8defec962d8bd487f72a49736bf37b8eafcd2d3e1d8f4d49e29d92bac6e0c9bf0bfee31e87c8fe87876d20dadfa4bc975f710a15c8ff18f15a7924ff53e767159cd9b6b524264aa72069829dd809d8ad60ce7f28ef9f2388e83f03b76de30cf0cef4d826bb7fd0755d9307e75fa496b82299b96748967f5c51eae4e2e1a7871eb9d68dca5a56aaad13f71b7a1de1ff9ba669dd11c5dae39b39e955d15c3854d909af73adf9c96d926b6d3c21c2a7e3a8713192a28de42c4e966550446d4c8787cfd3497d93aea8fd148470426f415687688ae428b31e7d6311c639f50783016801c70c516c6db6ef2526b7130cdafac6c4c1adf7dca4fbec748ec7f8c5bd45c65996fdb5c7ea2d7145ee9f6c213aabc093c534938f764a713671f7663bbedd7c864afaed128dbd2291c858bd354c10ea1952e71df4bbb632ac17a424547ee8ce525399dcf63132e7922bd76ab55bc39c4e40451a2f277770dc1fb24639c68d6a081a4d0a8306b46427f9f2fa6c9ae6feda44984c3debd1a9efc97f6072bb31fce436a780ff99192fe4c7ed2b3c19436564381c22ccbdfa99e70b060eea6bbfdb24f30c6f7d4e568773c37a746b8c575eca8d4fcad7954c2653fd10e8d3a3a35219a49fd5e961ee84c8c70a8e52bacfee3f4652fc4d9edf07754551349bf70a7478f3b5c8dd1ad3ce8b3d43e4f08a8b0d6a081ab6969adacb874a7aed4e27b1f1c1711cda88e2d2d722fd40e0e59f0a4a7576a23cbe7e9caf8ffda675e3c4b15754726573bed96ca459b95321fde0d87f0ddab729681b13b4b6792f6ec8a37c3b7833383a15b1dd2b542a951399f64b4b017bc9ec22d1bccf0b782776d4ed04938d5696af48134d91e26f92954add04b1715d37781cb93eaf0d7e63e5ca7c9eb454d90920d4e8b8fc6fff69590f1940ef03b81886c5577a77746eab8d2902c69801e836805bde61e7c63df72dadc63dafbc1cedd1504051d419c055f64da63a0710d38ff8286202587e9f5298bc14c37e5774e3afd48cf1e61545010c874c9578e6005b97d3d9da1530df819ef85b3c9b9f30d9b7c1a63f86610e994b7dfeccb552a1cedb15f85124817c3cf8f1a014609b71ac23b59f4357f97cbe98735a617cd649c6026e35b26f934c9606acd8c6218f278f23e59e030c2fe1f4aa56952429f4dd5aa7f76e29603a1551ae07e8cae7ba917dc693de02e8eb6ab70c7d8286b158cc2f058fa3085dc16f27bc68f9bd8c53b5e6a7308b8903051abed443a173649bc56d3c1ee75f9a3c6021987a976c21fa25837eb70d0db760ec4ca1ecbe1660d4c1343b5bfedfd70882f4a0215a74c29b7272b7c6bab6d2ac425fe2088c5159cbb7032851c7775ac3f33c689992ca95f7eed1d7a9486378c91bdff451b74d28e4a844d5e9ac07661d6cfae9743a1680eeae455e83964c1d0a1f2b5641e600ae7d25c227e13c9de3a09420085c3fbed26500173077f04e6ccd5310ac12042502c107b6d8817cdbb6db5008d8127908a6128008b15d0956f6be0a2dc748f11b741bf0e0ff1cb65a2d8881d9f6942e3d4430f6f58e3a1b880db549b4b625be3d9947c9bedd7cce968369f6ff5cfd7f5d984c264d084a88d568c84a07dc0b820f6d7dd3476d3ca9d3db405f20f999abddaa608cffe798effb3b77b916faab2e65abe63033cfa5b6e9077fbe0debced7ef530d001d62cc126021fc7f6e1c0e873b0437c4fc0c9eac0663b3578765217e066393002e5d11ce5334148cf67ff7b50300" },
    .{ .what = "moving", .width = 24, .height = 16, .crc = 0xd33e704d, .hex = "524946465003000057454250565038580a000000020000001700000f0000414e494d06000000000000000000414e4d46ae0200000000000000001700000f0000000000025650384c960200002f17c00300cd7421a2ff0131691a1276083100d8b48d1d2cb71fefd6326d33c520599225d9dab6b68dac5fa61333332d2a294dbb809ece78ce9d7217c564668b59df6fbfbf22fab9ff897d4a7f70dfed9fe30775d51b372775cffe937e6fbfb36fe1e7dae7d597f84bfabbf32bf8ab6e6a2f4bec600dfbd840406994400255d119a5918204ce2319bbc4c7b9af1b229104c99029e1b8f9d1568fea19e6610a0ab0bd2a300669c8604f4d21191f718f702dadb95a864ad0193a8735e4aa02284028b19cbd69d7b6cc94e9ff9fffd02ffa7e835298b4b326e84077d4317de96586ab28071b6f7ebfae3cdaf792185a2cf1fd9e242800805f7f10b1349d3ee8327ad97831ac8c596cab04024591b868adab42777c7e260b44489001a102bffbf9801eea2de3feff9259983dcca1f14a48d5475568afe6739903071e0244c8004020a03cfdd2d036312bd3ba793470159202f12284eb127b35bd1889050b1e022428504140bff9efdaa49985b56c333b85f80f4cc981e8f1f99bc4b80c06ba100b0e024428504140437f65ba582b36495b6157c6dd1badb696d3d2991dffa13f0c74a133b1e0214201c4816818b9d9b12e1eb776f58b8a4f932495267f5298e358f07b77fc78a10b31e061810c1504f493d3da5cb0999d9be7d5c071e5e20f81b01bf8c0fd397e852f061a68200e16c88020d09d8cd5c1b0990c91436fd8e01892cc2ccdd3e25cbd4817d5efbdf1c34857bad2440a5490871319a6537cbd5c4bf6702860828a343d441c31d1e974f68660c84ff2f48cc742f2a3958a051d197237c7c6b63b4ddea8e3d986c9398bc2f7f7817f9c72fe24ffe7c959cc5566ad2a3e2cde13bdbfcf995b2bfd66d8317b86fbff6ab22356f8042798f6f1db9019cf8cbd6adf6d44ae188f78e2b4a4371e9ad6599bec72b02b03414e4d466e0000000000000000001700000f0000000000005650384c560000002f17c003001f402040b1b17fe188a1621a3276e960c2111210e38df3c20f6dfe03f8e29b82a2c8769a1888d108000b4d4833912f047c70eb370c44f45f6dda068c53a6e41175330e7d115b4d12746a8cb7dec9d71b00" },
    .{ .what = "a part of a sheet", .width = 34, .height = 13, .crc = 0x2e0f44bb, .hex = "524946469e00000057454250565038580a000000020000002100000c0000414e494d06000000000000000000414e4d46720000000100000100001c0000080000640000005650384c5a0000002f1c0002001f202420f61ae7896c9b9886e85fd1dc2a780502642c42830d31e63fea030f0a881a400968068238a2382b600cfa38a3308310c0afaf9b1522faaf306d1b26bb3dc5edcdeb5611a2a37551ce586767140c7cff816f" },
};

test "webp: the pixels that Pillow makes of them, and damage" {
    const t = std.testing;
    const S = struct {
        var file: [4096]u8 = undefined;
        var work: [4 << 20]u8 = undefined;
        var out: [64 << 10]u8 = undefined;
        fn go(data: []const u8) Error!Info {
            const info = try readInfo(data);
            if (info.outBytes() > out.len or info.workBytes() > work.len) return error.NoRoom;
            try decode(&info, &work, &out);
            return info;
        }
    };
    for (known) |x| {
        const data = try std.fmt.hexToBytes(&S.file, x.hex);
        const info = S.go(data) catch |e| {
            std.debug.print("{s}: {t}\n", .{ x.what, e });
            return e;
        };
        try t.expect(info.width == x.width and info.height == x.height);
        t.expectEqual(x.crc, std.hash.Crc32.hash(S.out[0..info.outBytes()])) catch |e| {
            std.debug.print("{s}\n", .{x.what});
            return e;
        };
        // Whatever is in it, it ends.
        for (0..data.len) |n| _ = S.go(data[0..n]) catch {};
        for (data) |*byte| for ([_]u8{ 0x01, 0x10, 0x80, 0xff }) |flip| {
            byte.* ^= flip;
            _ = S.go(data) catch {};
            byte.* ^= flip;
        };
    }
}
