//! Central SQLite prepared statement registry for DB5 storage operations.
const std = @import("std");
const types = @import("types.zig");

pub const delete_batch_size: usize = 128;
pub const upsert_batch_size: usize = 64;

pub const StmtId = enum(usize) {
    tx_begin,
    tx_begin_immediate,
    tx_commit,
    tx_rollback,
    tx_savepoint_direct,
    tx_rollback_to_direct,
    tx_release_direct,
    pragma_data_version,
    pragma_application_id,
    pragma_user_version,
    pragma_main_schema_version,
    pragma_temp_schema_version,
    select_scopes_ordered,
    select_items_ordered,
    select_preferences,
    select_shortcut_bindings,
    select_active_scope,
    exists_scope_by_id,
    upsert_preferences,
    update_shortcut_binding,
    update_active_scope,
    check_triggers_or_temp,
    check_standard_tables,
    check_normalized_scopes,
    select_scopes_sync,
    select_items_sync,
    release_scope_channel,
    upsert_scope,
    delete_item_by_id,
    delete_items_batch,
    delete_all_items,
    delete_scope_by_id,
    stage_scope_positions_bulk,
    stage_clear_slot,
    stage_item,
    update_item_position_rowid,
    update_item_positions_250,
    upsert_item,
    upsert_items_batch,
    delta_max_item_pos,
    delta_item_pos,
    delta_update_scope,
    delta_insert_scope,
    delta_delete_scope,
    delta_shift_scopes,
    delta_unshift_scopes,
    delta_clear_item_slot,
    delta_update_item,
    delta_set_item_slot,
    delta_insert_item,
    delta_insert_items_batch,
    delta_move_item,
    delta_delete_item,
    delta_swap_stage,
    delta_swap_move,
    delta_swap_finish,
    reg_read_all,
    reg_has_browser,
    reg_total_size,
    reg_upsert,
    reg_delete_all,

    pub fn sql(self: StmtId) [:0]const u8 {
        return switch (self) {
            .tx_begin => "BEGIN",
            .tx_begin_immediate => "BEGIN IMMEDIATE",
            .tx_commit => "COMMIT",
            .tx_rollback => "ROLLBACK",
            .tx_savepoint_direct => "SAVEPOINT direct_mutation",
            .tx_rollback_to_direct => "ROLLBACK TO direct_mutation",
            .tx_release_direct => "RELEASE direct_mutation",
            .pragma_data_version => "PRAGMA data_version",
            .pragma_application_id => "PRAGMA application_id",
            .pragma_user_version => "PRAGMA user_version",
            .pragma_main_schema_version => "PRAGMA main.schema_version",
            .pragma_temp_schema_version => "PRAGMA temp.schema_version",
            .select_scopes_ordered => "SELECT id,name,COALESCE(channel,''),position,channel IS NULL FROM scopes ORDER BY position,id",
            .select_items_ordered => "SELECT id,scope_id,position,name,body,COALESCE(slot,0) FROM items ORDER BY scope_id COLLATE BINARY,position",
            .select_preferences => "SELECT id,COALESCE(active_scope,''),auto_mode,reaction_kind,reaction_count,reaction_interval FROM preferences",
            .select_shortcut_bindings => "SELECT action,key FROM shortcut_bindings",
            .select_active_scope => "SELECT COALESCE(active_scope,'') FROM preferences WHERE id=1",
            .exists_scope_by_id => "SELECT EXISTS(SELECT 1 FROM scopes WHERE id=?)",
            .upsert_preferences =>
                \\INSERT INTO preferences VALUES(1,NULLIF(?,''),?,?,?,?) ON CONFLICT(id) DO UPDATE SET
                \\active_scope=excluded.active_scope,auto_mode=excluded.auto_mode,reaction_kind=excluded.reaction_kind,
                \\reaction_count=excluded.reaction_count,reaction_interval=excluded.reaction_interval
                \\WHERE active_scope IS NOT excluded.active_scope OR auto_mode IS NOT excluded.auto_mode
                \\OR reaction_kind IS NOT excluded.reaction_kind OR reaction_count IS NOT excluded.reaction_count
                \\OR reaction_interval IS NOT excluded.reaction_interval
            ,
            .update_shortcut_binding => "UPDATE shortcut_bindings SET key=?1 WHERE action=?2 AND key IS NOT ?1",
            .update_active_scope => "UPDATE preferences SET active_scope=NULLIF(?1,'') WHERE id=1 AND active_scope IS NOT NULLIF(?1,'')",
            .check_triggers_or_temp =>
                \\SELECT EXISTS(SELECT 1 FROM main.sqlite_master WHERE type='trigger'
                \\              UNION ALL SELECT 1 FROM temp.sqlite_master)
            ,
            .check_standard_tables =>
                \\SELECT COUNT(*) FROM main.sqlite_master WHERE type='table'
                \\AND ((name='scopes' AND sql=?1) OR (name='items' AND sql=?2)
                \\     OR (name='preferences' AND sql=?3))
            ,
            .check_normalized_scopes =>
                \\SELECT NOT EXISTS(SELECT 1 FROM main.scopes WHERE channel='')
                \\AND (SELECT COUNT(*)=COUNT(DISTINCT position) AND MAX(position)=COUNT(*)-1 FROM main.scopes)
                \\AND (SELECT active_scope IS NULLIF(?,'') FROM main.preferences WHERE id=1)
            ,
            .select_scopes_sync => "SELECT id,name,COALESCE(channel,''),position,channel IS NULL FROM scopes",
            .select_items_sync => "SELECT rowid,id,scope_id,position,name,body,COALESCE(slot,0) FROM items",
            .release_scope_channel => "UPDATE scopes SET channel=NULL WHERE id=?",
            .upsert_scope =>
                \\INSERT INTO scopes VALUES(?,?,NULLIF(?,''),?) ON CONFLICT(id) DO UPDATE SET
                \\name=excluded.name,channel=excluded.channel,position=excluded.position
                \\WHERE name IS NOT excluded.name OR channel IS NOT excluded.channel OR position IS NOT excluded.position
            ,
            .delete_item_by_id => "DELETE FROM items WHERE id=?",
            .delete_items_batch => comptime blk: {
                var out: [:0]const u8 = "DELETE FROM items WHERE id IN (?";
                for (1..delete_batch_size) |_| out = out ++ ",?";
                out = out ++ ")";
                break :blk out;
            },
            .delete_all_items => "DELETE FROM items",
            .delete_scope_by_id => "DELETE FROM scopes WHERE id=?",
            .stage_scope_positions_bulk => "UPDATE items SET position=-position WHERE scope_id COLLATE BINARY=? AND position>0",
            .stage_clear_slot => "UPDATE items SET slot=NULL WHERE id=?",
            .stage_item => "UPDATE items SET position=?,slot=NULL WHERE id=?",
            .update_item_position_rowid => "UPDATE items SET position=? WHERE rowid=?",
            .update_item_positions_250 => comptime blk: {
                var out: [:0]const u8 = "WITH v(rid,pos) AS (VALUES (?,?)";
                for (1..types.position_batch_size) |_| out = out ++ ",(?,?)";
                out = out ++ ") UPDATE items SET position=v.pos FROM v WHERE items.rowid=v.rid";
                break :blk out;
            },
            .upsert_item =>
                \\INSERT INTO items VALUES(?,?,?,?,?,NULLIF(?,0))
                \\ON CONFLICT(id) DO UPDATE SET scope_id=excluded.scope_id,position=excluded.position,name=excluded.name,body=excluded.body,slot=excluded.slot
            ,
            .upsert_items_batch => comptime blk: {
                var out: [:0]const u8 = "INSERT INTO items VALUES (?,?,?,?,?,NULLIF(?,0))";
                for (1..upsert_batch_size) |_| out = out ++ ",(?,?,?,?,?,NULLIF(?,0))";
                out = out ++ " ON CONFLICT(id) DO UPDATE SET scope_id=excluded.scope_id,position=excluded.position,name=excluded.name,body=excluded.body,slot=excluded.slot";
                break :blk out;
            },
            .delta_max_item_pos => "SELECT COALESCE(MAX(position),0) FROM main.items WHERE scope_id=?",
            .delta_item_pos => "SELECT position FROM main.items WHERE id=? AND scope_id=?",
            .delta_update_scope =>
                \\UPDATE main.scopes SET name=?,channel=NULLIF(?,'')
                \\WHERE id=? AND name=? AND channel IS NULLIF(?,'')
            ,
            .delta_insert_scope => "INSERT INTO main.scopes VALUES(?,?,NULLIF(?,''),?)",
            .delta_delete_scope => "DELETE FROM main.scopes WHERE id=? AND name=? AND channel IS NULLIF(?,'')",
            .delta_shift_scopes => "UPDATE main.scopes SET position=position-1 WHERE position>?",
            .delta_unshift_scopes => "UPDATE main.scopes SET position=position+1 WHERE position>=?",
            .delta_clear_item_slot => "UPDATE main.items SET slot=NULL WHERE id=? AND scope_id=? AND slot=?",
            .delta_update_item =>
                \\UPDATE main.items SET name=?,body=?,slot=NULLIF(?,0)
                \\WHERE id=? AND scope_id=? AND name=? AND body=? AND slot IS NULLIF(?,0)
            ,
            .delta_set_item_slot => "UPDATE main.items SET slot=? WHERE id=? AND scope_id=? AND slot IS NULL",
            .delta_insert_item => "INSERT INTO main.items VALUES(?,?,?,?,?,NULLIF(?,0))",
            .delta_insert_items_batch => comptime blk: {
                var out: [:0]const u8 = "INSERT INTO main.items VALUES (?,?,?,?,?,NULLIF(?,0))";
                for (1..upsert_batch_size) |_| out = out ++ ",(?,?,?,?,?,NULLIF(?,0))";
                break :blk out;
            },
            .delta_move_item =>
                \\UPDATE main.items SET scope_id=?,position=?,slot=NULLIF(?,0)
                \\WHERE id=? AND scope_id=? AND name=? AND body=? AND slot IS NULLIF(?,0)
            ,
            .delta_delete_item =>
                \\DELETE FROM main.items
                \\WHERE id=? AND scope_id=? AND name=? AND body=? AND slot IS NULLIF(?,0)
            ,
            .delta_swap_stage => "UPDATE main.items SET position=-1 WHERE id=? AND scope_id=? AND position=?",
            .delta_swap_move => "UPDATE main.items SET position=? WHERE id=? AND scope_id=? AND position=?",
            .delta_swap_finish => "UPDATE main.items SET position=? WHERE id=? AND scope_id=? AND position=-1",
            .reg_read_all => "SELECT browser,payload FROM reaction_registrations ORDER BY browser COLLATE BINARY",
            .reg_has_browser => "SELECT payload FROM reaction_registrations WHERE browser=?",
            .reg_total_size => std.fmt.comptimePrint(
                "SELECT COALESCE(SUM(length(CAST(payload AS BLOB)) + length(CAST(browser AS BLOB)) + {d}),0) FROM reaction_registrations",
                .{types.hydrated_browser_overhead},
            ),
            .reg_upsert =>
                \\INSERT INTO reaction_registrations VALUES(?,?)
                \\ON CONFLICT(browser) DO UPDATE SET payload=excluded.payload
                \\WHERE payload IS NOT excluded.payload
            ,
            .reg_delete_all => "DELETE FROM reaction_registrations",
        };
    }
};
