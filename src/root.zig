//! Product modules shared with the clean-install scenario (preserved contract facade).
pub const domain = @import("domain");
pub const spec_constants = @import("spec_constants");
pub const ui_contract = @import("ui_contract");
pub const worker_frame = @import("worker_frame");

pub const desktop = @import("desktop");
pub const instance = desktop.exports.instance;
pub const management = desktop.exports.management;
pub const operations = desktop.exports.operations;
pub const palette = desktop.exports.palette;
pub const reaction_progress = desktop.exports.reaction_progress;
pub const status_tip = desktop.exports.status_tip;
pub const support = desktop.exports.support;
pub const windows = @import("desktop_win");
pub const worker_client = @import("worker_client_test_support");

pub const storage = @import("storage");
pub const sqlite = storage.sqlite_api;

pub const worker = @import("worker");
pub const keyboard = @import("worker_keyboard");
pub const uia = worker.uia_api;
