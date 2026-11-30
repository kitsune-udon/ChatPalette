//! Pure, zero-`@cImport` Single Source of Truth for architectural limits, protocol
//! constants, timing budgets, and UI scale tokens shared across `src/` and `tools/`.
const std = @import("std");

pub const db_application_id: i64 = 1_129_335_892;
pub const db_schema_version: i64 = 5;
pub const json_format_version: u32 = 2;

pub const worker_frame_max_bytes: usize = 32 * 1024;
pub const inline_payload_max_bytes: usize = 16 * 1024;
pub const worker_input_deadline_ms: u64 = 2500;
pub const worker_default_deadline_ms: u64 = 8000;
pub const worker_close_wait_ms: u32 = 250;
pub const worker_kill_wait_ms: u32 = 2000;
pub const worker_acquisition_failure_count: usize = 4;
pub const resolve_reply_reserve_ms: u64 = 750;

pub const focus_wait_ms: u64 = 350;
pub const focus_poll_ms: u64 = 25;
pub const cold_document_wait_ms: u64 = 500;
pub const cold_document_poll_ms: u64 = 25;
pub const address_cache_max: usize = 16;
pub const chat_cache_slots: usize = 4;
pub const browser_cache_slots: usize = 8;
pub const reaction_group_cache_slots: usize = 8;

pub const font_heading_pt: i32 = 11;
pub const font_body_pt: i32 = 10;
pub const font_caption_pt: i32 = 9;

pub const palette_search_debounce_ms: u32 = 100;
pub const palette_max_rows: usize = 500;
pub const undo_limit: usize = 30;
pub const reaction_start_countdown_ms: u64 = 3000;
pub const reaction_check_countdown_ms: u64 = 5000;
pub const reaction_finish_hide_ms: u32 = 4000;
pub const status_tip_duration_ms: u32 = 3500;

pub const shortcut_action_count: usize = 11;
pub const max_shortcut_slot: u8 = 2;
pub const reaction_token_count: usize = 5;
pub const reaction_kind_count: u8 = reaction_token_count + 1;
pub const shared_scope_id = "@shared";

pub const max_profiles: usize = 10_000;
pub const max_items: usize = 100_000;
pub const max_text_bytes: usize = 32 * 1024 * 1024;
pub const max_file_bytes: usize = 128 * 1024 * 1024;
pub const max_registration_bytes: usize = 8_192;
pub const max_registrations_bytes: usize = 24_000;

test "spec_constants maintain internal ordering invariants" {
    try std.testing.expect(inline_payload_max_bytes < worker_frame_max_bytes);
    try std.testing.expect(worker_input_deadline_ms < worker_default_deadline_ms);
    try std.testing.expect(worker_close_wait_ms < worker_kill_wait_ms);
    try std.testing.expect(worker_acquisition_failure_count >= 1);
    try std.testing.expect(cold_document_poll_ms < cold_document_wait_ms);
    try std.testing.expect(font_heading_pt > font_body_pt and font_body_pt > font_caption_pt);
    try std.testing.expect(reaction_start_countdown_ms < reaction_check_countdown_ms);
    try std.testing.expect(max_shortcut_slot >= 1);
    try std.testing.expectEqual(@as(u8, reaction_token_count + 1), reaction_kind_count);
    try std.testing.expect(max_profiles < max_items);
    try std.testing.expect(max_text_bytes < max_file_bytes);
    try std.testing.expect(max_registration_bytes < max_registrations_bytes);
}
