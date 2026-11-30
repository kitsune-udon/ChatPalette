//! Canonical test case definitions live in `tools/manifest.zig`.
//! This thin compatibility facade is retained so existing documentation links remain valid.
const manifest = @import("manifest.zig");

pub const Session = manifest.Session;
pub const TestCase = manifest.TestCase;
pub const cases = manifest.test_cases;
pub const find = manifest.testCaseByName;
