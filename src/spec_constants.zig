//! Pure, zero-`@cImport` Single Source of Truth for external contract limits,
//! JSON format version, documented capacities/timers, and cross-subsystem timing budgets
//! shared across `src/`, `architecture.md`, and `check-arch`.
//! Fine-grained internal polling intervals and UI typography live in their owning modules.

pub const json_format_version: u32 = 2;

pub const worker_input_deadline_ms: u64 = 2500;
pub const worker_default_deadline_ms: u64 = 8000;
pub const worker_watchdog_slack_ms: u64 = 2500;
pub const worker_stop_deadline_ms: u64 = 2500;
pub const worker_shutdown_wait_ms: u64 = 1500;
pub const worker_quit_cancel_ms: u64 = 250;
pub const uia_timeout_ms: u32 = 2000;
pub const max_detached_workers: u32 = 4;
pub const oembed_cache_capacity: usize = 32;
pub const address_cache_max: usize = 16;
pub const page_session_slots: usize = 4;
pub const reaction_finish_hide_ms: u32 = 4000;

pub const palette_max_rows: usize = 500;

pub const shortcut_action_count: usize = 11;
pub const max_shortcut_slot: u8 = 2;
pub const reaction_token_count: usize = 5;
pub const reaction_kind_count: u8 = reaction_token_count + 1;
pub const shared_scope_id = "@shared";

pub const max_id_bytes: usize = 256;
pub const max_profiles: usize = 10_000;
pub const max_items: usize = 100_000;
pub const max_text_bytes: usize = 32 * 1024 * 1024;
pub const max_file_bytes: usize = 128 * 1024 * 1024;
pub const max_registration_bytes: usize = 8_192;
pub const max_registrations_bytes: usize = 24_000;
pub const max_browser_name_bytes: usize = 64;

comptime {
    if (worker_input_deadline_ms >= worker_default_deadline_ms) @compileError("worker_input_deadline_ms must be < worker_default_deadline_ms");
    if (uia_timeout_ms >= worker_watchdog_slack_ms) @compileError("uia_timeout_ms must be < worker_watchdog_slack_ms");
    if (worker_quit_cancel_ms == 0 or worker_quit_cancel_ms > worker_shutdown_wait_ms) @compileError("worker_quit_cancel_ms out of bounds");
    if (max_detached_workers == 0) @compileError("max_detached_workers must be >= 1");
    if (oembed_cache_capacity == 0) @compileError("oembed_cache_capacity must be >= 1");
    if (address_cache_max == 0) @compileError("address_cache_max must be >= 1");
    if (page_session_slots == 0) @compileError("page_session_slots must be >= 1");
    if (reaction_finish_hide_ms == 0) @compileError("reaction_finish_hide_ms must be >= 1");
    if (max_shortcut_slot < 1) @compileError("max_shortcut_slot must be >= 1");
    if (max_id_bytes == 0 or max_id_bytes >= max_registration_bytes) @compileError("max_id_bytes out of bounds");
    if (max_profiles >= max_items) @compileError("max_profiles must be < max_items");
    if (max_text_bytes >= max_file_bytes) @compileError("max_text_bytes must be < max_file_bytes");
    if (max_registration_bytes >= max_registrations_bytes) @compileError("max_registration_bytes must be < max_registrations_bytes");
    if (max_browser_name_bytes == 0 or max_browser_name_bytes >= max_registration_bytes) @compileError("max_browser_name_bytes out of bounds");
}
