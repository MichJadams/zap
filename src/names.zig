//! Generates plausible identifier names for new projects and for the variables
//! bound to imports. In the future the name will be regenerated with an STT call;
//! for now it is an adjective + animal pair drawn from these lists.

const std = @import("std");

const adjectives = [_][]const u8{
    "brave", "calm",  "eager",  "fuzzy", "gentle", "happy", "jolly",  "keen",
    "lively", "merry", "noble", "proud", "quiet",  "rapid", "silly", "swift",
    "tidy",  "vivid", "witty", "zesty",
};

const animals = [_][]const u8{
    "alpaca", "badger", "capybara", "dingo", "ferret", "gecko",  "heron",  "ibex",
    "jaguar", "koala",  "lemur",    "moose", "newt",   "otter",  "panda",  "quail",
    "raven",  "seal",   "tapir",    "urchin", "viper", "walrus", "yak",    "zebra",
};

pub const Name = struct {
    adjective: []const u8,
    animal: []const u8,

    /// Writes `adjective_animal` into `buf` and returns the written slice.
    pub fn write(self: Name, buf: []u8) ![]u8 {
        return std.fmt.bufPrint(buf, "{s}_{s}", .{ self.adjective, self.animal });
    }
};

pub fn random(rng: std.Random) Name {
    return .{
        .adjective = adjectives[rng.uintLessThan(usize, adjectives.len)],
        .animal = animals[rng.uintLessThan(usize, animals.len)],
    };
}

pub fn randomBuffer(rng: std.Random, buf: []u8) ![]u8 {
    return (random(rng)).write(buf);
}

test "random names stay valid identifiers" {
    var prng = std.Random.DefaultPrng.init(7);
    var buf: [32]u8 = undefined;
    const name = try randomBuffer(prng.random(), &buf);
    try std.testing.expect(name.len > 2);
    for (name) |ch| try std.testing.expect(ch == '_' or std.ascii.isAlphanumeric(ch));
}
