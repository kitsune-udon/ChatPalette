//! Pure Microsoft Japanese IME profile identifiers and matching predicate (zero `@cImport`).
const std = @import("std");

pub const Guid = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};

pub const ja: u16 = 0x0411;
pub const tf_profiletype_inputprocessor: u32 = 1;
pub const profile_for_process: u32 = 0x10000000;

pub fn guid(data1: u32, data2: u16, data3: u16, data4: [8]u8) Guid {
    return .{ .Data1 = data1, .Data2 = data2, .Data3 = data3, .Data4 = data4 };
}

pub const profile_manager_iid = guid(0x71c6e74c, 0x0f28, 0x11d8, .{ 0xa8, 0x2a, 0x00, 0x06, 0x5b, 0x84, 0x43, 0x5c });
pub const keyboard_category = guid(0x34745c63, 0xb2f0, 0x4784, .{ 0x8b, 0x67, 0x5e, 0x12, 0xc8, 0x70, 0x1a, 0x31 });
/// Microsoft IME for Japanese, listed in the Windows default input profiles.
pub const microsoft_ime = guid(0x03b5835f, 0xf03c, 0x411b, .{ 0x9c, 0xe2, 0xaa, 0x23, 0xe1, 0x17, 0x1e, 0x36 });
pub const japanese_profile = guid(0xa76c93d9, 0x5523, 0x4e90, .{ 0xaa, 0xfa, 0x4d, 0xb1, 0x12, 0xf9, 0xac, 0x76 });

pub fn matchesMicrosoftJapaneseIme(profile_type: u32, langid: u16, clsid: Guid, guid_profile: Guid) bool {
    return profile_type == tf_profiletype_inputprocessor and langid == ja and
        std.meta.eql(clsid, microsoft_ime) and std.meta.eql(guid_profile, japanese_profile);
}

test "provider selection validates both Microsoft identifiers and the Japanese profile type" {
    try std.testing.expect(matchesMicrosoftJapaneseIme(tf_profiletype_inputprocessor, ja, microsoft_ime, japanese_profile));
    var altered = japanese_profile;
    altered.Data1 +%= 1;
    try std.testing.expect(!matchesMicrosoftJapaneseIme(tf_profiletype_inputprocessor, ja, microsoft_ime, altered));
    try std.testing.expect(!matchesMicrosoftJapaneseIme(2, ja, microsoft_ime, japanese_profile));
    try std.testing.expect(!matchesMicrosoftJapaneseIme(tf_profiletype_inputprocessor, 0x0409, microsoft_ime, japanese_profile));
}
