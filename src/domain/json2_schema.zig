//! Single source of truth for JSON format 2 field keys shared between `storage/codec.zig`,
//! `domain/reaction.zig`, and `tools/hygiene_tests.zig`.

pub fn enumKeys(comptime E: type) [@typeInfo(E).@"enum".fields.len][]const u8 {
    const fields = @typeInfo(E).@"enum".fields;
    var out: [fields.len][]const u8 = undefined;
    for (fields, 0..) |f, i| out[i] = f.name;
    return out;
}

pub fn keyLit(comptime KeyEnum: type, comptime key: KeyEnum) *const [3 + @tagName(key).len :0]u8 {
    return "\"" ++ @tagName(key) ++ "\":";
}

pub const RootKey = enum { format, version, profiles, sharedItems, preferences, reactionRegistrations };
pub const PrefKey = enum { inputProfileId, autoMode, reactionKind, reactionCount, reactionIntervalMs, shortcutKeys };
pub const ProfileKey = enum { id, name, channel, items };
pub const ItemKey = enum { id, name, text, slot };
pub const RegKey = enum { browser, tokens, groupClass, groupId };
pub const TokenKey = enum { name, id, class, type };

pub const root_keys = enumKeys(RootKey);
pub const pref_keys = enumKeys(PrefKey);
pub const profile_keys = enumKeys(ProfileKey);
pub const item_keys = enumKeys(ItemKey);
pub const reg_keys = enumKeys(RegKey);
pub const reg_required_mask: u32 = (@as(u32, 1) << @intFromEnum(RegKey.browser)) | (@as(u32, 1) << @intFromEnum(RegKey.tokens));
pub const token_keys = enumKeys(TokenKey);
